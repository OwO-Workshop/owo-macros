import CoreFoundation
import Darwin
import Foundation
import OwoCtlSwift

/// Lock-guarded bounded FIFO bridging background `CGEventTap` callbacks to the single-threaded
/// daemon poll loop so `OwoCtlClient` is never touched from a `CFRunLoop` thread.
private final class HotkeyEventQueue: @unchecked Sendable {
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

/// Runs a `GlobalHotkeySource` on a dedicated `Thread` with an active `CFRunLoop` and tears it
/// down deterministically on `stop()`, failing closed on TCC permission errors.
private final class GlobalHotkeyLoop: @unchecked Sendable {
    typealias ErrorLogger = @Sendable (String, Error, [String: JSONValue]) -> Void

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        let startedSem = DispatchSemaphore(value: 0)
        let exitedSem = DispatchSemaphore(value: 0)
        let source: GlobalHotkeySource
        let onEvent: @Sendable (UnifiedInputEvent) -> Void
        let onError: ErrorLogger
        var runLoop: CFRunLoop?
        var threadStarted = false
        var stopped = false

        init(
            source: GlobalHotkeySource,
            onEvent: @escaping @Sendable (UnifiedInputEvent) -> Void,
            onError: @escaping ErrorLogger
        ) {
            self.source = source
            self.onEvent = onEvent
            self.onError = onError
        }
    }

    private let state: State

    init(
        source: GlobalHotkeySource,
        onEvent: @escaping @Sendable (UnifiedInputEvent) -> Void,
        onError: @escaping ErrorLogger
    ) {
        self.state = State(source: source, onEvent: onEvent, onError: onError)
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
        thread.name = "owo-macros.hotkey-runloop"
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

        // Teardown `state.source` exclusively on the CFRunLoop thread after CFRunLoopRun exits so
        // an in-flight CGEventTap callback can never race against CallbackBox release.
        if let rl {
            CFRunLoopStop(rl)
            CFRunLoopWakeUp(rl)
        }
        if shouldWait {
            state.exitedSem.wait()
        } else {
            state.source.stop()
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
            state.source.stop()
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

        // Keep the CFRunLoop alive until CFRunLoopStop even when a test fake adds no CFRunLoopSource.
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

        do {
            try state.source.start(handler: state.onEvent)
        } catch let err as GlobalHotkeyError {
            let eventName: String
            switch err {
            case .accessibilityPermissionDenied:
                eventName = "accessibility_denied"
            case .eventTapCreationFailed:
                eventName = "event_tap_failed"
            }
            state.onError(eventName, err, [:])
            return
        } catch {
            state.onError("hotkey_start_error", error, [:])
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

        // Signal `startedSem` from inside `CFRunLoopRun()` so `stop()` can never race ahead of run entry.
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

/// Testable live daemon runner for `owo-macrosd` supporting injectable `GlobalHotkeySource`,
/// dynamic `service.discover` `macro_layers[]` registration, and `config.changed` refreshes.
public enum MacroDaemonRunner {
    public static let configChangedTopic = "config.changed"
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

    /// Runs the live `owo-macrosd` session against `socketPath`.
    /// Performs `hello`, `register`, `event.subscribe(["hw.input.key", "config.changed"])`,
    /// `state.watch`, `service.discover`, replays initial state, starts the `GlobalHotkeySource`
    /// on a dedicated `CFRunLoop` thread (fail-closed if Accessibility is denied), and services
    /// `event.emit`, `config.changed`, `state.delta`, `service.call`, and global hotkey events.
    public static func run(
        socketPath: String,
        once: Bool,
        hotkeySource: GlobalHotkeySource = CGEventTapHotkeySource(),
        baseBindings: [MacroBinding] = MacroDispatcher.defaultBaseBindings(),
        onError: ErrorLogger? = nil
    ) -> Int32 {
        let logError: ErrorLogger = onError ?? { event, error, extra in
            logDaemonError(event, error, extra: extra)
        }

        do {
            let client = try OwoCtlClient.connect(path: socketPath)
            defer { client.close() }

            let pid = UInt32(Darwin.getpid())
            _ = try client.handshake(HelloParams(
                role: .product,
                client: ClientIdentity(
                    serviceId: MacroDispatcher.canonicalServiceId,
                    version: "2.0.0",
                    pid: pid,
                    instanceId: "macros-\(pid)"
                ),
                capabilities: ["commands", "events", "state"]
            ))

            let manifest = MacroDispatcher.defaultAbilityManifest()
            let reg = try client.register(RegisterParams(
                serviceId: MacroDispatcher.canonicalServiceId,
                version: "2.0.0",
                pid: pid,
                capabilities: ["commands", "events", "state"],
                abilities: manifest
            ))

            _ = try client.subscribeEvents(EventSubscribeParams(topics: [
                HwInputKeyParser.topicName,
                configChangedTopic,
            ]))
            let watchRes = try client.watchState(StateWatchParams())

            let clock = UptimeClock()
            let procWatcher = try KqueueProcessWatcher()
            defer { procWatcher.stop() }
            let layerManager = MacroLayerManager(clock: clock, processWatcher: procWatcher)
            let defaultLayers = MacroDispatcher.defaultRegisteredLayers()
            let defaultLayersById = Dictionary(
                uniqueKeysWithValues: defaultLayers.map { ($0.spec.layerId, $0) }
            )
            for layer in defaultLayers {
                try layerManager.registerLayer(layer)
            }

            var discoveredLayerIds = Set<String>()
            var cachedState: [String: StateEntry] = [:]

            try discoverAndSyncLayers(
                client: client,
                layerManager: layerManager,
                defaultLayersById: defaultLayersById,
                discoveredLayerIds: &discoveredLayerIds,
                cachedState: cachedState,
                replayCachedState: false,
                errorEvent: "service_discover_error",
                logError: logError
            )

            for entry in watchRes.snapshot {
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

            if once {
                printJSON([
                    "ok": .bool(true),
                    "registered": .bool(reg.registered),
                    "service_id": .string(reg.serviceId),
                    "registry_rev": .int(Int64(clamping: reg.registryRev)),
                ])
                return 0
            }

            let sink = OwoCtlControlPlaneSink(client: client)
            let dispatcher = MacroDispatcher(
                clock: clock,
                layerManager: layerManager,
                baseBindings: baseBindings,
                sink: sink,
                onDispatchError: { binding, error in
                    logError("dispatch_error", error, ["binding_id": .string(binding.id)])
                }
            )

            let hotkeyQueue = HotkeyEventQueue()
            let hotkeyLoop = GlobalHotkeyLoop(
                source: hotkeySource,
                onEvent: { event in hotkeyQueue.push(event) },
                onError: logError
            )
            hotkeyLoop.start()
            defer { hotkeyLoop.stop() }

            // Main event loop servicing `owod` notifications, global hotkeys, and `service.call` RPCs.
            // Polls at 15 ms so GestureEngine.tick() drives 280 ms tap and 600 ms hold timers without
            // blocking on the 2,000 ms SO_RCVTIMEO read timeout.
            let pollIntervalMs: Int32 = 15
            while true {
                for hotkeyEvent in hotkeyQueue.drain() {
                    do {
                        _ = try dispatcher.handleGlobalHotkey(hotkeyEvent)
                    } catch {
                        logError("global_hotkey_error", error, ["key": .string(hotkeyEvent.key)])
                    }
                }

                do {
                    _ = try dispatcher.tick()
                } catch {
                    logError("tick_error", error, [:])
                }

                let maybeFrame: WireFrame?
                do {
                    maybeFrame = try client.waitForNextFrame(timeoutMs: pollIntervalMs)
                } catch {
                    // Fail closed on EOF, I/O error, or mid-frame SO_RCVTIMEO so we never read a desynced stream.
                    logError("transport_closed", error, [:])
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
                    } else if ev.topic == configChangedTopic {
                        do {
                            try handleConfigChanged(
                                originClientId: ev.payload["origin_client_id"]?.stringValue,
                                client: client,
                                layerManager: layerManager,
                                defaultLayersById: defaultLayersById,
                                discoveredLayerIds: &discoveredLayerIds,
                                cachedState: cachedState,
                                logError: logError
                            )
                        } catch {
                            logError("transport_closed", error, [:])
                            return 0
                        }
                    }

                case .control(.notify(configChangedTopic, _, _, let params)):
                    do {
                        try handleConfigChanged(
                            originClientId: params["origin_client_id"]?.stringValue,
                            client: client,
                            layerManager: layerManager,
                            defaultLayersById: defaultLayersById,
                            discoveredLayerIds: &discoveredLayerIds,
                            cachedState: cachedState,
                            logError: logError
                        )
                    } catch {
                        logError("transport_closed", error, [:])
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
                        switch call.action {
                        case "inject":
                            let batch = try decodeFromJSONObject(InjectBatchParams.self, from: call.arguments)
                            let outcomes = try dispatcher.handleInjectBatch(batch, callStack: call.callStack)
                            try client.sendEnvelope(.resOk(id: id, result: ["dispatched": .int(Int64(outcomes.count))]))
                        case "list_layers":
                            let ids = layerManager.activeLayers().map { JSONValue.string($0.layerId) }
                            try client.sendEnvelope(.resOk(id: id, result: ["layers": .array(ids)]))
                        case "status":
                            let count = layerManager.activeLayers().count
                            try client.sendEnvelope(.resOk(id: id, result: [
                                "service_id": .string(dispatcher.serviceId),
                                "active_layers": .int(Int64(count)),
                                "suppressed_self_logs": .int(Int64(clamping: dispatcher.suppressedSelfLogCount)),
                            ]))
                        default:
                            try client.sendEnvelope(.resErr(
                                id: id,
                                error: ErrorObject(code: .methodNotFound, message: "unknown macros action '\(call.action)'")
                            ))
                        }
                    } catch let err as OwoCtlError {
                        do {
                            try client.sendEnvelope(.resErr(
                                id: id,
                                error: ErrorObject(code: err.errorCode, message: err.description)
                            ))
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
    }

    private static func stateCacheKey(serviceId: String, key: String) -> String {
        "\(serviceId)\0\(key)"
    }

    private static func handleConfigChanged<Transport: OwoCtlTransport>(
        originClientId: String?,
        client: OwoCtlClient<Transport>,
        layerManager: MacroLayerManager,
        defaultLayersById: [String: RegisteredMacroLayer],
        discoveredLayerIds: inout Set<String>,
        cachedState: [String: StateEntry],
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
                // Propagate transport/framing errors so the daemon fails closed on a broken stream.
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
                // Only layers with explicit `.keyDown` bindings (e.g. default `minigame`) enable
                // zeroDownLag; bindingless discovered layers stay false so base gestures keep working.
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

        // Restore any default layer whose overriding product went offline or stopped advertising it.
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
