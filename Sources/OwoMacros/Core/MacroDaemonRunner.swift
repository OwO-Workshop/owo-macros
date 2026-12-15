import CoreFoundation
import Darwin
import Foundation
import OwoCtlSwift

/// Parse errors raised by `MacrosCLIOptions.parse(_:)`.
public enum MacrosCLIParseError: Error, Sendable, Equatable, CustomStringConvertible {
    case missingValue(String)
    case unknownArguments([String])

    public var description: String {
        switch self {
        case .missingValue(let flag):
            return "\(flag) requires a value"
        case .unknownArguments(let args):
            return "unknown arguments: \(args.joined(separator: " "))"
        }
    }
}

/// Parsed CLI mode for `owo-macrosd` supporting `.app/Contents/MacOS/` auto-`--window`
/// and macOS LaunchServices `-psn_*` filtering while staying 100% backwards-compatible.
public enum MacrosCLIOptions: Sendable, Equatable {
    case help
    case validateManifest(path: String)
    case doctor
    case selfCheck
    case headless(socketArg: String?, once: Bool)
    case window(socketArg: String?)

    public static func parse(_ arguments: [String]) throws -> MacrosCLIOptions {
        let executablePath = arguments.first ?? ""
        let launchedFromAppBundle = executablePath.contains(".app/Contents/MacOS/")
        let args = arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }

        if args.contains("--help") || args.contains("-h") {
            return .help
        }

        if let idx = args.firstIndex(of: "--validate-manifest") {
            guard idx + 1 < args.count else {
                throw MacrosCLIParseError.missingValue("--validate-manifest")
            }
            return .validateManifest(path: args[idx + 1])
        }
        if args.contains("--doctor") {
            return .doctor
        }
        if args.contains("--self-check") {
            return .selfCheck
        }

        var socketArg: String?
        var explicitWindow = false
        var explicitHeadless = false
        var once = false
        var unknown: [String] = []

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--window":
                explicitWindow = true
                i += 1
            case "--headless":
                explicitHeadless = true
                i += 1
            case "--once":
                once = true
                i += 1
            case "--socket":
                guard i + 1 < args.count else {
                    throw MacrosCLIParseError.missingValue("--socket")
                }
                socketArg = args[i + 1]
                i += 2
            default:
                unknown.append(arg)
                i += 1
            }
        }

        if !unknown.isEmpty {
            throw MacrosCLIParseError.unknownArguments(unknown)
        }

        if explicitWindow {
            return .window(socketArg: socketArg)
        }
        if explicitHeadless || once {
            return .headless(socketArg: socketArg, once: once)
        }
        if launchedFromAppBundle {
            return .window(socketArg: socketArg)
        }
        if let socketArg {
            return .headless(socketArg: socketArg, once: false)
        }
        return .help
    }
}

/// Use a separate client role so the daemon stays free to handle the forwarded request.
public func callMacrosControl(_ call: ServiceCallParams, socketPath: String? = nil) async throws -> [String: JSONValue] {
    try await Task.detached(priority: .userInitiated) {
        let client = try OwoCtlClient.connect(path: socketPath)
        defer { client.close() }
        _ = try client.handshake(HelloParams(
            role: .client,
            client: ClientIdentity(
                serviceId: nil, version: "2.0.0", pid: UInt32(Darwin.getpid()),
                instanceId: "macros-studio-\(UUID().uuidString.lowercased())"
            )
        ))
        return try client.callService(call)
    }.value
}

/// Thread-safe bridge connecting the background `MacroDaemonRunner` poll loop to an optional UI host
/// without ever touching `OwoCtlClient` off the daemon thread or calling `MainActor.assumeIsolated`
/// from background threads.
public final class MacroDaemonRuntimeBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingConfigUpdates: [String: JSONValue] = [:]
    private var _latestConfig: MacroLKGConfig = .default
    private var _isSyncedToOwod: Bool = false

    public var onPauseChanged: (@Sendable (Bool) -> Void)?
    public var onCaptured: KeybindCaptureController.CaptureHandler?
    public var onBindingsChanged: (@Sendable ([MacroBinding]) -> Void)?
    public var onDevicesChanged: (@Sendable ([HidDeviceInfo]) -> Void)?
    public var onInputObserved: (@Sendable (UnifiedInputEvent) -> Void)?
    public var onConnectionChanged: (@Sendable (Bool) -> Void)?
    public var onConfigUpdated: (@Sendable (MacroLKGConfig) -> Void)?

    public init() {}

    public var latestConfig: MacroLKGConfig {
        lock.lock()
        defer { lock.unlock() }
        return _latestConfig
    }

    public var isSyncedToOwod: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isSyncedToOwod
    }

    /// Applies a local setting change immediately to `dispatcher`, `hidSource`, and `vault` (`0600` LKG),
    /// and queues `config.set` for the daemon loop to push to `owod` when connected.
    public func applyLocalSetting(
        key: String,
        value: JSONValue,
        vault: MacroVault?,
        dispatcher: MacroDispatcher?,
        hidSource: HidKeypadSource?
    ) throws -> MacroLKGConfig {
        lock.lock()
        let base = _latestConfig
        lock.unlock()

        let updated = try base.updating(key: key, value: value, markStandaloneDirty: true)
        if let vault {
            try vault.saveLKGConfig(updated)
        }
        dispatcher?.updateTimingConfig(updated.timingConfig)
        hidSource?.setSeizeWootingUwU(updated.seizeWootingUwU)

        lock.lock()
        _latestConfig = updated
        pendingConfigUpdates[key] = value
        let cb = onConfigUpdated
        lock.unlock()
        cb?(updated)
        return updated
    }

    func recordConfigFromDaemon(_ config: MacroLKGConfig) {
        lock.lock()
        _latestConfig = config
        let cb = onConfigUpdated
        lock.unlock()
        cb?(config)
    }

    func recordConnectionChanged(_ connected: Bool) {
        lock.lock()
        _isSyncedToOwod = connected
        let cb = onConnectionChanged
        lock.unlock()
        cb?(connected)
    }

    func drainPendingConfigEntries() -> [ConfigSetEntry] {
        lock.lock()
        defer { lock.unlock() }
        guard !pendingConfigUpdates.isEmpty else { return [] }
        let entries = pendingConfigUpdates.keys.sorted().compactMap { key in
            pendingConfigUpdates[key].map { ConfigSetEntry(key: key, value: $0) }
        }
        pendingConfigUpdates.removeAll()
        return entries
    }

    func requeuePendingConfigEntries(_ entries: [ConfigSetEntry]) {
        lock.lock()
        for entry in entries where pendingConfigUpdates[entry.key] == nil {
            pendingConfigUpdates[entry.key] = entry.value
        }
        lock.unlock()
    }
}

private struct HotkeySourceBox: @unchecked Sendable {
    let source: GlobalHotkeySource
    init(_ source: GlobalHotkeySource) { self.source = source }
}

/// Lock-guarded bounded FIFO bridging background `CGEventTap` / `IOHIDManager` callbacks to the
/// daemon poll loop so `OwoCtlClient` is never touched from a `CFRunLoop` thread.
private final class InputEventQueue: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var buffer: [UnifiedInputEvent] = []

    init(capacity: Int = 1024) {
        self.capacity = capacity
    }

    func push(_ event: UnifiedInputEvent) {
        lock.lock()
        if buffer.count >= capacity {
            buffer.removeFirst()
        }
        buffer.append(event)
        lock.unlock()
    }

    func drain() -> [UnifiedInputEvent] {
        lock.lock()
        defer { lock.unlock() }
        guard !buffer.isEmpty else { return [] }
        let items = buffer
        buffer.removeAll(keepingCapacity: true)
        return items
    }
}

/// Runs `GlobalHotkeySource` and optional `HidKeypadSource` independently on a dedicated `Thread`
/// with an active `CFRunLoop`, tearing both down deterministically on `stop()` and failing closed
/// per-source on TCC permission errors.
private final class DaemonInputLoop: @unchecked Sendable {
    typealias ErrorLogger = @Sendable (String, Error, [String: JSONValue]) -> Void

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        let startedSem = DispatchSemaphore(value: 0)
        let exitedSem = DispatchSemaphore(value: 0)
        let hotkeySource: GlobalHotkeySource
        let hidSource: HidKeypadSource?
        let onEvent: @Sendable (UnifiedInputEvent) -> Void
        let onDevicesChanged: @Sendable ([HidDeviceInfo]) -> Void
        let onError: ErrorLogger
        var runLoop: CFRunLoop?
        var threadStarted = false
        var stopped = false

        init(
            hotkeySource: GlobalHotkeySource,
            hidSource: HidKeypadSource?,
            onEvent: @escaping @Sendable (UnifiedInputEvent) -> Void,
            onDevicesChanged: @escaping @Sendable ([HidDeviceInfo]) -> Void,
            onError: @escaping ErrorLogger
        ) {
            self.hotkeySource = hotkeySource
            self.hidSource = hidSource
            self.onEvent = onEvent
            self.onDevicesChanged = onDevicesChanged
            self.onError = onError
        }
    }

    private let state: State

    init(
        hotkeySource: GlobalHotkeySource,
        hidSource: HidKeypadSource?,
        onEvent: @escaping @Sendable (UnifiedInputEvent) -> Void,
        onDevicesChanged: @escaping @Sendable ([HidDeviceInfo]) -> Void,
        onError: @escaping ErrorLogger
    ) {
        self.state = State(
            hotkeySource: hotkeySource,
            hidSource: hidSource,
            onEvent: onEvent,
            onDevicesChanged: onDevicesChanged,
            onError: onError
        )
    }

    deinit {
        stop()
    }

    func start() {
        state.lock.lock()
        if state.threadStarted || state.stopped {
            state.lock.unlock()
            return
        }
        state.threadStarted = true
        state.lock.unlock()

        let shared = state
        let thread = Thread {
            Self.runWorker(state: shared)
        }
        thread.name = "owo-macros.input-runloop"
        thread.start()
        shared.startedSem.wait()
    }

    func stop() {
        state.lock.lock()
        if state.stopped {
            state.lock.unlock()
            return
        }
        state.stopped = true
        let shouldWait = state.threadStarted
        let rl = state.runLoop
        state.lock.unlock()

        if let rl {
            CFRunLoopStop(rl)
            CFRunLoopWakeUp(rl)
        }
        if shouldWait {
            state.exitedSem.wait()
        } else {
            state.hotkeySource.stop()
            state.hidSource?.stop()
        }
    }

    private static func runWorker(state: State) {
        var signaledStart = false
        func signalStartOnce() {
            if !signaledStart {
                signaledStart = true
                state.startedSem.signal()
            }
        }

        defer {
            state.hotkeySource.stop()
            state.hidSource?.stop()
            state.lock.lock()
            state.runLoop = nil
            state.lock.unlock()
            signalStartOnce()
            state.exitedSem.signal()
        }

        guard let rl = CFRunLoopGetCurrent() else {
            state.onError("event_tap_failed", GlobalHotkeyError.eventTapCreationFailed, [:])
            return
        }

        var timerContext = CFRunLoopTimerContext()
        let keepAlive = CFRunLoopTimerCreate(
            kCFAllocatorDefault,
            CFAbsoluteTimeGetCurrent() + 86_400 * 365,
            86_400 * 365,
            0,
            0,
            { _, _ in },
            &timerContext
        )
        if let keepAlive {
            CFRunLoopAddTimer(rl, keepAlive, .commonModes)
        }
        defer {
            if let keepAlive {
                CFRunLoopTimerInvalidate(keepAlive)
            }
        }

        var anyStarted = false

        do {
            try state.hotkeySource.start(handler: state.onEvent)
            anyStarted = true
        } catch let err as GlobalHotkeyError {
            let eventName: String
            switch err {
            case .accessibilityPermissionDenied:
                eventName = "accessibility_denied"
            case .eventTapCreationFailed:
                eventName = "event_tap_failed"
            }
            state.onError(eventName, err, [:])
        } catch {
            state.onError("hotkey_start_error", error, [:])
        }

        if let hidSource = state.hidSource {
            do {
                try hidSource.start(onEvent: state.onEvent, onDevicesChanged: state.onDevicesChanged)
                anyStarted = true
            } catch let err as HidKeypadError {
                let eventName: String
                switch err {
                case .inputMonitoringPermissionDenied:
                    eventName = "input_monitoring_denied"
                case .hidManagerOpenFailed:
                    eventName = "hid_open_failed"
                }
                state.onError(eventName, err, [:])
            } catch {
                state.onError("hid_start_error", error, [:])
            }
        }

        guard anyStarted else {
            return
        }

        state.lock.lock()
        let alreadyStopped = state.stopped
        if !alreadyStopped {
            state.runLoop = rl
        }
        state.lock.unlock()
        if alreadyStopped {
            return
        }

        CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) {
            state.lock.lock()
            let stoppedEarly = state.stopped
            state.lock.unlock()
            signalStartOnce()
            if stoppedEarly {
                CFRunLoopStop(rl)
            }
        }
        CFRunLoopWakeUp(rl)
        CFRunLoopRun()
    }
}

/// Testable live daemon runner for `owo-macrosd` supporting injectable `GlobalHotkeySource` +
/// `HidKeypadSource`, `MacroVault` LKG standalone boot fallback + background `ReconnectMachine`,
/// dynamic `service.discover` `macro_layers[]` registration, and live `config.changed` hot-reload.
public enum MacroDaemonRunner {
    public static let configChangedTopic = "config.changed"
    public static let themeChangedTopic = "owo.theme.changed"
    public typealias ErrorLogger = @Sendable (String, Error, [String: JSONValue]) -> Void

    public static func printJSON(_ value: [String: JSONValue], toStderr: Bool = false) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(JSONValue.object(value)),
            let line = String(data: data, encoding: .utf8)
        else {
            return
        }
        if toStderr {
            FileHandle.standardError.write(Data((line + "\n").utf8))
        } else {
            FileHandle.standardOutput.write(Data((line + "\n").utf8))
        }
    }

    public static func logDaemonError(
        _ event: String,
        _ error: Error,
        extra: [String: JSONValue] = [:]
    ) {
        var payload = extra
        payload["ok"] = .bool(false)
        payload["event"] = .string(event)
        payload["error"] = .string("\(error)")
        printJSON(payload, toStderr: true)
    }

    private struct ConnectedSession {
        let client: OwoCtlClient<UnixSocketStream>
        let hello: HelloResult
        let reg: RegisterResult
        let watchSnapshot: [StateEntry]
    }

    private static func publishPause(_ paused: Bool, to client: OwoCtlClient<UnixSocketStream>) throws {
        _ = try client.publishState(StatePublishParams(
            serviceId: MacroDispatcher.canonicalServiceId, key: "macros.paused", payload: ["paused": .bool(paused)]
        ))
    }

    private static func connectAndRegister(
        socketPath: String,
        dispatcher: MacroDispatcher,
        capabilities: [String] = ["commands", "events", "state"]
    ) throws -> ConnectedSession {
        let client = try OwoCtlClient.connect(path: socketPath)
        do {
            let pid = UInt32(Darwin.getpid())
            let hello = try client.handshake(HelloParams(
                role: .product,
                client: ClientIdentity(
                    serviceId: MacroDispatcher.canonicalServiceId,
                    version: "2.0.0",
                    pid: pid,
                    instanceId: "macros-\(pid)"
                ),
                capabilities: capabilities
            ))

            let manifest = MacroDispatcher.defaultAbilityManifest()
            let reg = try client.register(RegisterParams(
                serviceId: MacroDispatcher.canonicalServiceId,
                version: "2.0.0",
                pid: pid,
                capabilities: capabilities,
                abilities: manifest
            ))

            try publishPause(dispatcher.isPaused, to: client)
            _ = try client.subscribeEvents(EventSubscribeParams(topics: [
                HwInputKeyParser.topicName,
                configChangedTopic,
                themeChangedTopic,
            ]))
            let watchRes = try client.watchState(StateWatchParams())
            return ConnectedSession(client: client, hello: hello, reg: reg, watchSnapshot: watchRes.snapshot)
        } catch {
            client.close()
            throw error
        }
    }

    /// Applies an incoming `owo.theme.changed` payload dictionary onto `baseConfig`.
    public static func applyThemeChangedPayload(
        _ payload: [String: JSONValue],
        baseConfig: MacroLKGConfig
    ) -> MacroLKGConfig {
        let mode = payload["mode"]?.stringValue
            ?? payload["display.mode"]?.stringValue
            ?? payload["appearance.mode"]?.stringValue
        let biome = payload["biome"]?.stringValue
            ?? payload["display.biome"]?.stringValue
            ?? payload["appearance.biome"]?.stringValue
        let palette = payload["palette"]?.stringValue
            ?? payload["display.palette"]?.stringValue
            ?? payload["appearance.palette"]?.stringValue
        return baseConfig.withDisplayTheme(
            mode: mode,
            biome: biome,
            palette: palette
        )
    }

    /// Applies an optional `HelloSnapshot.themePreset` hint when `owod` `config.get` did not supply display keys.
    public static func applyHelloThemeHint(
        _ themePreset: String?,
        to config: MacroLKGConfig
    ) -> MacroLKGConfig {
        guard let raw = themePreset?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty,
              raw != "owo_brass",
              raw != "default"
        else {
            return config
        }
        let boringSlugs: Set<String> = ["slate-dark", "graphite", "paper-light", "nord-clean", "high-contrast"]
        if boringSlugs.contains(raw) {
            return config.withDisplayTheme(palette: raw)
        }
        return config.withDisplayTheme(biome: raw)
    }

    /// Hydrates `config.get` from `owod`, reconciles `macros.*` `standalone_dirty_keys` via `config.set`,
    /// hot-applies timing + Wooting UwU seize config, and saves clean `0600` LKG to `vault`.
    @discardableResult
    public static func syncConfigWithOwod<Transport: OwoCtlTransport>(
        client: OwoCtlClient<Transport>,
        vault: MacroVault?,
        dispatcher: MacroDispatcher,
        hidSource: HidKeypadSource?,
        logError: ErrorLogger
    ) throws -> MacroLKGConfig {
        let localLKG: MacroLKGConfig?
        if let vault {
            localLKG = try vault.loadLKGConfig()
        } else {
            localLKG = nil
        }

        let rawRemote: [String: JSONValue]
        do {
            rawRemote = try client.getConfig(ConfigGetParams())
        } catch OwoCtlError.remoteError(let errObj) {
            logError("config_get_error", OwoCtlError.remoteError(errObj), [:])
            let fallback = localLKG ?? .default
            applyConfig(fallback, dispatcher: dispatcher, hidSource: hidSource)
            return fallback
        }

        var finalConfig = MacroLKGConfig.parse(fromConfigResult: rawRemote)
        if let localLKG, !localLKG.standaloneDirtyKeys.isEmpty {
            let plan = MacroLKGConfig.reconcileStandalone(localLKG: localLKG, remoteConfigResult: rawRemote)
            if !plan.entriesToSeed.isEmpty {
                do {
                    _ = try client.setConfig(ConfigSetParams(
                        entries: plan.entriesToSeed,
                        clientId: client.clientId
                    ))
                    finalConfig = plan.mergedConfig
                } catch OwoCtlError.remoteError(let errObj) {
                    logError("config_reconcile_error", OwoCtlError.remoteError(errObj), [:])
                    finalConfig = plan.mergedConfig.withStandaloneDirtyKeys(plan.entriesToSeed.map(\.key))
                }
            } else {
                finalConfig = plan.mergedConfig
            }
        }

        applyConfig(finalConfig, dispatcher: dispatcher, hidSource: hidSource)
        if let vault {
            do {
                try vault.saveLKGConfig(finalConfig)
            } catch {
                logError("lkg_save_error", error, [:])
            }
        }
        return finalConfig
    }

    private static func applyConfig(
        _ config: MacroLKGConfig,
        dispatcher: MacroDispatcher,
        hidSource: HidKeypadSource?
    ) {
        dispatcher.updateTimingConfig(config.timingConfig)
        hidSource?.setSeizeWootingUwU(config.seizeWootingUwU)
    }

    /// Runs the live `owo-macrosd` session against `socketPath` with optional standalone LKG fallback,
    /// `IOHIDManager` USB keypad ingestion, background `ReconnectMachine`, and live `config.changed` sync.
    public static func run(
        socketPath: String,
        once: Bool,
        hotkeySource: GlobalHotkeySource = CGEventTapHotkeySource(),
        hidSource: HidKeypadSource? = nil,
        baseBindings: [MacroBinding] = MacroDispatcher.defaultBaseBindings(),
        vault: MacroVault? = nil,
        actionExecutor: MacroActionExecutor = SystemMacroActionExecutor(),
        standaloneFallback: Bool = false,
        reconnectOnDisconnect: Bool = false,
        syncConfigOnConnect: Bool = false,
        seedWootingDefaultsIfMissing: Bool = false,
        onPanelOpen: MacroDispatcher.PanelHook? = nil,
        onPanelOpenTab: MacroDispatcher.PanelOpenTabHook? = nil,
        onPanelClose: MacroDispatcher.PanelHook? = nil,
        runtimeBridge: MacroDaemonRuntimeBridge? = nil,
        shouldContinue: (@Sendable () -> Bool)? = nil,
        onDispatcherReady: (@Sendable (MacroDispatcher) -> Void)? = nil,
        onError: ErrorLogger? = nil
    ) -> Int32 {
        let logError: ErrorLogger = onError ?? { event, error, extra in
            logDaemonError(event, error, extra: extra)
        }

        // Load persisted vault state (fail closed on symlink / permission tampering).
        // When `macros.json` does not exist yet in a vault-backed run, seed the UwU preset plus the global ⌘O compare binding.
        let initialLKG: MacroLKGConfig
        let initialBindings: [MacroBinding]
        do {
            if let vault {
                var loadedLKG = try vault.loadLKGConfig() ?? .default
                if let globalTheme = vault.loadGlobalDisplayConfig() {
                    loadedLKG = loadedLKG.withDisplayTheme(
                        mode: globalTheme.mode,
                        biome: globalTheme.biome,
                        palette: globalTheme.palette
                    )
                }
                initialLKG = loadedLKG
                if seedWootingDefaultsIfMissing {
                    initialBindings = try vault.loadOrSeedDefaultBindings()
                } else {
                    initialBindings = try vault.loadBindings() ?? baseBindings
                }
            } else {
                initialLKG = .default
                initialBindings = baseBindings
            }
        } catch let err as OwoCtlError {
            printJSON([
                "ok": .bool(false),
                "code": .string(err.errorCode.rawValue),
                "error": .string(err.description),
            ], toStderr: true)
            return 1
        } catch {
            printJSON([
                "ok": .bool(false),
                "code": .string(ErrorCode.unavailable.rawValue),
                "error": .string("\(error)"),
            ], toStderr: true)
            return 1
        }

        let clock = UptimeClock()
        let procWatcher: KqueueProcessWatcher
        do {
            procWatcher = try KqueueProcessWatcher()
        } catch {
            logError("kqueue_init_error", error, [:])
            return 1
        }
        defer { procWatcher.stop() }

        let layerManager = MacroLayerManager(clock: clock, processWatcher: procWatcher)
        let defaultLayers = MacroDispatcher.defaultRegisteredLayers()
        let defaultLayersById = Dictionary(
            uniqueKeysWithValues: defaultLayers.map { ($0.spec.layerId, $0) }
        )
        for layer in defaultLayers {
            do {
                try layerManager.registerLayer(layer)
            } catch {
                logError("layer_register_error", error, ["layer_id": .string(layer.spec.layerId)])
            }
        }

        var discoveredLayerIds = Set<String>()
        var cachedState: [String: StateEntry] = [:]
        var activeClient: OwoCtlClient<UnixSocketStream>? = nil
        var reconnectMachine = ReconnectMachine(
            seed: UInt64(Darwin.getpid()) ^ 0x4D41_4352_4F53
        )
        var nextReconnectAtMs: UInt64 = 0
        var startedInStandalone = false

        let switchableSink = SwitchableControlPlaneSink(initial: StandaloneControlPlaneSink())
        let gestureEngine = GestureEngine(config: initialLKG.timingConfig)
        let dispatcher = MacroDispatcher(
            clock: clock,
            gestureEngine: gestureEngine,
            layerManager: layerManager,
            baseBindings: initialBindings,
            sink: switchableSink,
            actionExecutor: actionExecutor,
            vault: vault,
            onCaptured: runtimeBridge?.onCaptured,
            onPanelOpen: onPanelOpen,
            onPanelClose: onPanelClose,
            onDispatchError: { binding, error in
                logError("dispatch_error", error, ["binding_id": .string(binding.id)])
            }
        )
        dispatcher.onPanelOpenTab = onPanelOpenTab

        let hotkeyBox = HotkeySourceBox(hotkeySource)
        dispatcher.devicesProvider = { [hidSource] in
            hidSource?.connectedDevices() ?? []
        }
        dispatcher.trustStatusProvider = { [hotkeyBox, hidSource] in
            (
                accessibility: hotkeyBox.source.isAccessibilityTrusted(),
                inputMonitoring: hidSource?.isInputMonitoringTrusted() ?? hotkeyBox.source.isInputMonitoringTrusted()
            )
        }
        dispatcher.onBindingsChanged = { [hotkeyBox, weak dispatcher, runtimeBridge] updated in
            if let shortcuts = dispatcher?.globalSwallowedShortcuts() {
                hotkeyBox.source.updateSwallowedShortcuts(shortcuts)
            }
            runtimeBridge?.onBindingsChanged?(updated)
        }
        hotkeySource.updateSwallowedShortcuts(dispatcher.globalSwallowedShortcuts())
        hidSource?.setSeizeWootingUwU(initialLKG.seizeWootingUwU)
        runtimeBridge?.recordConfigFromDaemon(initialLKG)

        // Attempt initial connection to `owod.sock`.
        do {
            reconnectMachine.onConnectStart()
            let session = try connectAndRegister(socketPath: socketPath, dispatcher: dispatcher)
            reconnectMachine.onHandshakeComplete()
            activeClient = session.client
            switchableSink.replace(with: OwoCtlControlPlaneSink(client: session.client))

            try discoverAndSyncLayers(
                client: session.client,
                layerManager: layerManager,
                defaultLayersById: defaultLayersById,
                discoveredLayerIds: &discoveredLayerIds,
                cachedState: cachedState,
                replayCachedState: false,
                errorEvent: "service_discover_error",
                logError: logError
            )

            for entry in session.watchSnapshot {
                cachedState[stateCacheKey(serviceId: entry.serviceId, key: entry.key)] = entry
                do {
                    try layerManager.applyStateEntry(entry)
                } catch {
                    logError(
                        "state_snapshot_error",
                        error,
                        ["service_id": .string(entry.serviceId), "key": .string(entry.key)]
                    )
                }
            }

            if syncConfigOnConnect || !initialLKG.standaloneDirtyKeys.isEmpty {
                let synced = try syncConfigWithOwod(
                    client: session.client,
                    vault: vault,
                    dispatcher: dispatcher,
                    hidSource: hidSource,
                    logError: logError
                )
                runtimeBridge?.recordConfigFromDaemon(synced)
            } else {
                let hinted = applyHelloThemeHint(session.hello.snapshot.themePreset, to: initialLKG)
                if hinted != initialLKG {
                    runtimeBridge?.recordConfigFromDaemon(hinted)
                }
            }
            runtimeBridge?.recordConnectionChanged(true)

            if once {
                printJSON([
                    "ok": .bool(true),
                    "registered": .bool(session.reg.registered),
                    "service_id": .string(session.reg.serviceId),
                    "registry_rev": .int(Int64(clamping: session.reg.registryRev)),
                ])
                session.client.close()
                return 0
            }
        } catch let err as OwoCtlError {
            if !once && standaloneFallback && !isSecurityError(err) {
                startedInStandalone = true
                runtimeBridge?.recordConnectionChanged(false)
                logError("standalone_fallback", err, [:])
                let delayMs = reconnectMachine.onError(err) ?? 0
                nextReconnectAtMs = clock.nowMs() &+ delayMs
            } else {
                printJSON([
                    "ok": .bool(false),
                    "code": .string(err.errorCode.rawValue),
                    "error": .string(err.description),
                ], toStderr: true)
                return 1
            }
        } catch {
            printJSON([
                "ok": .bool(false),
                "code": .string(ErrorCode.unavailable.rawValue),
                "error": .string("\(error)"),
            ], toStderr: true)
            return 1
        }

        defer {
            activeClient?.close()
        }

        let inputQueue = InputEventQueue()
        let inputLoop = DaemonInputLoop(
            hotkeySource: hotkeySource,
            hidSource: hidSource,
            onEvent: { event in inputQueue.push(event) },
            onDevicesChanged: { devices in
                runtimeBridge?.onDevicesChanged?(devices)
            },
            onError: logError
        )
        inputLoop.start()
        defer { inputLoop.stop() }
        if let hidSource {
            runtimeBridge?.onDevicesChanged?(hidSource.connectedDevices())
        }

        onDispatcherReady?(dispatcher)

        let pollIntervalMs: Int32 = 15
        while shouldContinue?() ?? true {
            for inputEvent in inputQueue.drain() {
                runtimeBridge?.onInputObserved?(inputEvent)
                do {
                    if inputEvent.source == .hidKeypad {
                        _ = try dispatcher.handleHidKeypadEvent(inputEvent)
                    } else {
                        _ = try dispatcher.handleGlobalHotkey(inputEvent)
                    }
                } catch {
                    logError("global_hotkey_error", error, ["key": .string(inputEvent.key)])
                }
            }

            do {
                _ = try dispatcher.tick()
            } catch {
                logError("tick_error", error, [:])
            }

            // Flush any queued UI settings changes to `owod` on the daemon loop thread.
            if let client = activeClient, let bridge = runtimeBridge {
                let entries = bridge.drainPendingConfigEntries()
                if !entries.isEmpty {
                    do {
                        _ = try client.setConfig(ConfigSetParams(entries: entries, clientId: client.clientId))
                        let cleaned = bridge.latestConfig.clearingStandaloneDirtyKeys()
                        if let vault {
                            try? vault.saveLKGConfig(cleaned)
                        }
                        bridge.recordConfigFromDaemon(cleaned)
                    } catch {
                        bridge.requeuePendingConfigEntries(entries)
                        logError("config_push_error", error, [:])
                    }
                }
            }

            // Standalone mode: sleep 15 ms and attempt background `ReconnectMachine` promotion.
            guard let client = activeClient else {
                if !reconnectMachine.isSecurityHalted && clock.nowMs() >= nextReconnectAtMs {
                    reconnectMachine.onConnectStart()
                    do {
                        let session = try connectAndRegister(socketPath: socketPath, dispatcher: dispatcher)
                        reconnectMachine.onHandshakeComplete()
                        activeClient = session.client
                        switchableSink.replace(with: OwoCtlControlPlaneSink(client: session.client))

                        try discoverAndSyncLayers(
                            client: session.client,
                            layerManager: layerManager,
                            defaultLayersById: defaultLayersById,
                            discoveredLayerIds: &discoveredLayerIds,
                            cachedState: cachedState,
                            replayCachedState: false,
                            errorEvent: "service_discover_error",
                            logError: logError
                        )

                        for entry in session.watchSnapshot {
                            cachedState[stateCacheKey(serviceId: entry.serviceId, key: entry.key)] = entry
                            try? layerManager.applyStateEntry(entry)
                        }

                        let synced = try syncConfigWithOwod(
                            client: session.client,
                            vault: vault,
                            dispatcher: dispatcher,
                            hidSource: hidSource,
                            logError: logError
                        )
                        runtimeBridge?.recordConfigFromDaemon(synced)
                        runtimeBridge?.recordConnectionChanged(true)
                        continue
                    } catch let err as OwoCtlError {
                        if let delayMs = reconnectMachine.onError(err) {
                            nextReconnectAtMs = clock.nowMs() &+ delayMs
                        } else {
                            logError("reconnect_security_halted", err, [:])
                        }
                    } catch {
                        let delayMs = reconnectMachine.onFailure()
                        nextReconnectAtMs = clock.nowMs() &+ delayMs
                    }
                }
                usleep(useconds_t(pollIntervalMs) * 1_000)
                continue
            }

            let maybeFrame: WireFrame?
            do {
                maybeFrame = try client.waitForNextFrame(timeoutMs: pollIntervalMs)
            } catch {
                logError("transport_closed", error, [:])
                if reconnectOnDisconnect || startedInStandalone {
                    client.close()
                    activeClient = nil
                    switchableSink.replace(with: StandaloneControlPlaneSink())
                    runtimeBridge?.recordConnectionChanged(false)
                    let delayMs = reconnectMachine.onFailure()
                    nextReconnectAtMs = clock.nowMs() &+ delayMs
                    continue
                }
                return 0
            }

            guard let frame = maybeFrame else {
                continue
            }

            switch frame {
            case .control(.ping(let tsMs)):
                do {
                    try client.sendEnvelope(.pong(tsMs: tsMs))
                } catch {
                    logError("pong_error", error, [:])
                    if reconnectOnDisconnect || startedInStandalone {
                        client.close()
                        activeClient = nil
                        switchableSink.replace(with: StandaloneControlPlaneSink())
                        runtimeBridge?.recordConnectionChanged(false)
                        let delayMs = reconnectMachine.onFailure()
                        nextReconnectAtMs = clock.nowMs() &+ delayMs
                        continue
                    }
                    return 0
                }

            case .control(.notify("event.emit", _, _, let params)):
                let ev: EventEmitParams
                do {
                    ev = try decodeFromJSONObject(EventEmitParams.self, from: params)
                } catch {
                    logError("event_emit_error", error, [:])
                    continue
                }
                if ev.topic == HwInputKeyParser.topicName {
                    do {
                        _ = try dispatcher.handleHwInputKeyEvent(ev)
                    } catch {
                        logError("hw_input_error", error, [:])
                    }
                } else if ev.topic == themeChangedTopic {
                    let base = runtimeBridge?.latestConfig ?? initialLKG
                    let patched = applyThemeChangedPayload(ev.payload, baseConfig: base)
                    if patched != base {
                        runtimeBridge?.recordConfigFromDaemon(patched)
                        if let vault {
                            try? vault.saveLKGConfig(patched)
                        }
                    } else if let synced = try? syncConfigWithOwod(
                        client: client,
                        vault: vault,
                        dispatcher: dispatcher,
                        hidSource: hidSource,
                        logError: logError
                    ) {
                        runtimeBridge?.recordConfigFromDaemon(synced)
                    }
                } else if ev.topic == configChangedTopic {
                    let changedKeys = ev.payload["changed_keys"]?.arrayValue?.compactMap { $0.stringValue } ?? []
                    do {
                        try handleConfigChanged(
                            originClientId: ev.payload["origin_client_id"]?.stringValue,
                            changedKeys: changedKeys,
                            client: client,
                            vault: vault,
                            dispatcher: dispatcher,
                            hidSource: hidSource,
                            layerManager: layerManager,
                            defaultLayersById: defaultLayersById,
                            discoveredLayerIds: &discoveredLayerIds,
                            cachedState: cachedState,
                            runtimeBridge: runtimeBridge,
                            logError: logError
                        )
                    } catch {
                        logError("transport_closed", error, [:])
                        if reconnectOnDisconnect || startedInStandalone {
                            client.close()
                            activeClient = nil
                            switchableSink.replace(with: StandaloneControlPlaneSink())
                            runtimeBridge?.recordConnectionChanged(false)
                            let delayMs = reconnectMachine.onFailure()
                            nextReconnectAtMs = clock.nowMs() &+ delayMs
                            continue
                        }
                        return 0
                    }
                }

            case .control(.notify(themeChangedTopic, _, _, let params)):
                let base = runtimeBridge?.latestConfig ?? initialLKG
                let patched = applyThemeChangedPayload(params, baseConfig: base)
                if patched != base {
                    runtimeBridge?.recordConfigFromDaemon(patched)
                    if let vault {
                        try? vault.saveLKGConfig(patched)
                    }
                } else if let synced = try? syncConfigWithOwod(
                    client: client,
                    vault: vault,
                    dispatcher: dispatcher,
                    hidSource: hidSource,
                    logError: logError
                ) {
                    runtimeBridge?.recordConfigFromDaemon(synced)
                }

            case .control(.notify(configChangedTopic, _, _, let params)):
                let changedKeys = params["changed_keys"]?.arrayValue?.compactMap { $0.stringValue } ?? []
                do {
                    try handleConfigChanged(
                        originClientId: params["origin_client_id"]?.stringValue,
                        changedKeys: changedKeys,
                        client: client,
                        vault: vault,
                        dispatcher: dispatcher,
                        hidSource: hidSource,
                        layerManager: layerManager,
                        defaultLayersById: defaultLayersById,
                        discoveredLayerIds: &discoveredLayerIds,
                        cachedState: cachedState,
                        runtimeBridge: runtimeBridge,
                        logError: logError
                    )
                } catch {
                    logError("transport_closed", error, [:])
                    if reconnectOnDisconnect || startedInStandalone {
                        client.close()
                        activeClient = nil
                        switchableSink.replace(with: StandaloneControlPlaneSink())
                        runtimeBridge?.recordConnectionChanged(false)
                        let delayMs = reconnectMachine.onFailure()
                        nextReconnectAtMs = clock.nowMs() &+ delayMs
                        continue
                    }
                    return 0
                }

            case .control(.notify("state.delta", _, _, let params)):
                do {
                    let delta = try decodeFromJSONObject(StateDeltaParams.self, from: params)
                    let cacheKey = stateCacheKey(serviceId: delta.serviceId, key: delta.key)
                    if delta.removed {
                        cachedState.removeValue(forKey: cacheKey)
                    } else {
                        cachedState[cacheKey] = StateEntry(
                            serviceId: delta.serviceId,
                            key: delta.key,
                            summaryState: delta.summaryState,
                            payload: delta.payload ?? [:],
                            updatedAtUnixMs: delta.updatedAtUnixMs,
                            hostId: delta.hostId
                        )
                    }
                    try layerManager.applyStateDelta(delta)
                } catch {
                    logError("state_delta_error", error, [:])
                }

            case .control(.req(let id, "service.call", let params)):
                do {
                    let call = try decodeFromJSONObject(ServiceCallParams.self, from: params)
                    let result = try dispatcher.handleServiceCall(
                        action: call.action,
                        arguments: call.arguments,
                        callStack: call.callStack
                    )
                    if call.action == "set_paused" {
                        let paused = dispatcher.isPaused
                        runtimeBridge?.onPauseChanged?(paused)
                        try publishPause(paused, to: client)
                    }
                    try client.sendEnvelope(.resOk(id: id, result: result))
                } catch let err as OwoCtlError {
                    do {
                        let errorObj: ErrorObject
                        if case .remoteError(let obj) = err {
                            errorObj = obj
                        } else {
                            errorObj = ErrorObject(code: err.errorCode, message: err.description)
                        }
                        try client.sendEnvelope(.resErr(id: id, error: errorObj))
                    } catch {
                        logError("service_call_reply_error", error, [:])
                        return 0
                    }
                } catch {
                    do {
                        try client.sendEnvelope(.resErr(
                            id: id,
                            error: ErrorObject(code: .internalError, message: "\(error)")
                        ))
                    } catch {
                        logError("service_call_reply_error", error, [:])
                        return 0
                    }
                }

            default:
                continue
            }
        }
        return 0
    }

    private static func stateCacheKey(serviceId: String, key: String) -> String {
        "\(serviceId)\0\(key)"
    }

    private static func handleConfigChanged<Transport: OwoCtlTransport>(
        originClientId: String?,
        changedKeys: [String],
        client: OwoCtlClient<Transport>,
        vault: MacroVault?,
        dispatcher: MacroDispatcher,
        hidSource: HidKeypadSource?,
        layerManager: MacroLayerManager,
        defaultLayersById: [String: RegisteredMacroLayer],
        discoveredLayerIds: inout Set<String>,
        cachedState: [String: StateEntry],
        runtimeBridge: MacroDaemonRuntimeBridge?,
        logError: ErrorLogger
    ) throws {
        if let originClientId, let mine = client.clientId, originClientId == mine {
            return
        }
        try discoverAndSyncLayers(
            client: client,
            layerManager: layerManager,
            defaultLayersById: defaultLayersById,
            discoveredLayerIds: &discoveredLayerIds,
            cachedState: cachedState,
            replayCachedState: true,
            errorEvent: "config_changed_discover_error",
            logError: logError
        )
        let hasRelevantConfigChange = changedKeys.isEmpty || changedKeys.contains { key in
            key == MacroLKGConfig.chordWindowKey
                || key == MacroLKGConfig.doubleTapWindowKey
                || key == MacroLKGConfig.holdThresholdKey
                || key == MacroLKGConfig.seizeWootingUwUKey
                || MacroLKGConfig.isDisplayOrAppearanceKey(key)
        }
        if hasRelevantConfigChange {
            let synced = try syncConfigWithOwod(
                client: client,
                vault: vault,
                dispatcher: dispatcher,
                hidSource: hidSource,
                logError: logError
            )
            runtimeBridge?.recordConfigFromDaemon(synced)
        }
    }

    private static func discoverAndSyncLayers<Transport: OwoCtlTransport>(
        client: OwoCtlClient<Transport>,
        layerManager: MacroLayerManager,
        defaultLayersById: [String: RegisteredMacroLayer],
        discoveredLayerIds: inout Set<String>,
        cachedState: [String: StateEntry],
        replayCachedState: Bool,
        errorEvent: String,
        logError: ErrorLogger
    ) throws {
        let discovered: ServiceDiscoverResult
        do {
            discovered = try client.discoverServices()
        } catch let err as OwoCtlError {
            switch err {
            case .remoteError, .invalidParams:
                logError(errorEvent, err, [:])
                return
            default:
                throw err
            }
        }

        var nextDiscovered = Set<String>()
        var seenDefaultOverrides = Set<String>()
        var changedTriggerKeys = Set<String>()

        for product in discovered.products where product.online {
            let ownerPid = product.pid
                .flatMap { Int32(exactly: $0) }
                .flatMap { $0 > 0 ? $0 : nil }
            for spec in product.abilities.macroLayers {
                let existing = layerManager.registeredLayer(id: spec.layerId)
                let defaultLayer = defaultLayersById[spec.layerId]
                let triggerChanged = existing.map { $0.spec.whenState != spec.whenState } ?? false
                let definition = RegisteredMacroLayer(
                    spec: spec,
                    ownerPid: ownerPid,
                    bindings: existing?.bindings ?? defaultLayer?.bindings ?? [],
                    zeroDownLag: existing?.zeroDownLag ?? defaultLayer?.zeroDownLag ?? false
                )
                do {
                    try spec.validate()
                    if triggerChanged {
                        layerManager.unregisterLayer(id: spec.layerId)
                    }
                    try layerManager.registerLayer(definition)
                    if defaultLayer != nil {
                        seenDefaultOverrides.insert(spec.layerId)
                    } else {
                        nextDiscovered.insert(spec.layerId)
                    }
                    if existing == nil || triggerChanged {
                        changedTriggerKeys.insert(
                            stateCacheKey(serviceId: spec.whenState.serviceId, key: spec.whenState.key)
                        )
                    }
                } catch {
                    logError(
                        "layer_register_error",
                        error,
                        ["service_id": .string(product.serviceId), "layer_id": .string(spec.layerId)]
                    )
                }
            }
        }

        for staleId in discoveredLayerIds.subtracting(nextDiscovered) {
            layerManager.unregisterLayer(id: staleId)
        }
        discoveredLayerIds = nextDiscovered

        for (layerId, defaultDef) in defaultLayersById where !seenDefaultOverrides.contains(layerId) {
            if let current = layerManager.registeredLayer(id: layerId), current != defaultDef {
                let triggerChanged = current.spec.whenState != defaultDef.spec.whenState
                if triggerChanged {
                    layerManager.unregisterLayer(id: layerId)
                }
                do {
                    try layerManager.registerLayer(defaultDef)
                    if triggerChanged {
                        changedTriggerKeys.insert(
                            stateCacheKey(serviceId: defaultDef.spec.whenState.serviceId, key: defaultDef.spec.whenState.key)
                        )
                    }
                } catch {
                    logError("layer_register_error", error, ["layer_id": .string(layerId)])
                }
            }
        }

        if replayCachedState {
            for key in changedTriggerKeys {
                guard let entry = cachedState[key] else { continue }
                do {
                    try layerManager.applyStateEntry(entry)
                } catch {
                    logError(
                        "state_replay_error",
                        error,
                        ["service_id": .string(entry.serviceId), "key": .string(entry.key)]
                    )
                }
            }
        }
    }
}
