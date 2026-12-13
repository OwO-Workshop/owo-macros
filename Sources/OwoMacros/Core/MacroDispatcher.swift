import Foundation
import OwoCtlSwift

/// Seam abstracting the `owod` Observation (`log.emit`) and Control (`service.call`) paths.
public protocol ControlPlaneSink: AnyObject {
    var clientId: String? { get }
    func emitObservationLog(_ params: LogEmitParams) throws
    func invokeServiceCall(_ params: ServiceCallParams) throws -> [String: JSONValue]
}

/// Production `ControlPlaneSink` adapter backed by `OwoCtlClient`.
public final class OwoCtlControlPlaneSink<Transport: OwoCtlTransport>: ControlPlaneSink {
    private let client: OwoCtlClient<Transport>

    public init(client: OwoCtlClient<Transport>) {
        self.client = client
    }

    public var clientId: String? {
        client.clientId
    }

    public func emitObservationLog(_ params: LogEmitParams) throws {
        try client.emitLog(params)
    }

    public func invokeServiceCall(_ params: ServiceCallParams) throws -> [String: JSONValue] {
        try client.callService(params)
    }
}

/// Result of dispatching a single resolved gesture through the unified pipeline.
public struct DispatchOutcome: Sendable, Equatable {
    public let gesture: ResolvedGesture
    public let layerId: String?
    public let bindingId: String?
    public let observationEmitted: Bool
    public let controlCallDispatched: Bool
    /// End-to-end dispatch duration in nanoseconds (for `< 150 us` p99 verification).
    public let dispatchLatencyNs: UInt64

    public init(
        gesture: ResolvedGesture,
        layerId: String?,
        bindingId: String?,
        observationEmitted: Bool,
        controlCallDispatched: Bool,
        dispatchLatencyNs: UInt64
    ) {
        self.gesture = gesture
        self.layerId = layerId
        self.bindingId = bindingId
        self.observationEmitted = observationEmitted
        self.controlCallDispatched = controlCallDispatched
        self.dispatchLatencyNs = dispatchLatencyNs
    }
}

/// Unified, thread-safe `OwO Macros` input dispatcher converging `hw.input.key`, `CGEventTap`,
/// and in-process `macros.inject` with split Observation (`log.emit("macro.fired")`) +
/// Control (`service.call`) planes and all 4 infinite-loop guardrails (`CHARTER.md` §6).
public final class MacroDispatcher: @unchecked Sendable {
    public typealias DispatchErrorHandler = @Sendable (MacroBinding, Error) -> Void

    public static let canonicalServiceId = "macros"
    public static let macroFiredLogMessage = "macro.fired"

    public let serviceId: String
    public let clock: MacroClock
    public let gestureEngine: GestureEngine
    public let layerManager: MacroLayerManager
    private let sink: ControlPlaneSink
    private let baseBindings: [MacroBinding]
    private let onDispatchError: DispatchErrorHandler?
    private let lock = NSLock()

    private var _suppressedSelfLogCount: UInt64 = 0
    private var _observedExternalLogCount: UInt64 = 0

    public var suppressedSelfLogCount: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _suppressedSelfLogCount
    }

    public var observedExternalLogCount: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _observedExternalLogCount
    }

    public init(
        serviceId: String = MacroDispatcher.canonicalServiceId,
        clock: MacroClock,
        gestureEngine: GestureEngine = GestureEngine(),
        layerManager: MacroLayerManager? = nil,
        baseBindings: [MacroBinding] = [],
        sink: ControlPlaneSink,
        onDispatchError: DispatchErrorHandler? = nil
    ) {
        self.serviceId = serviceId
        self.clock = clock
        self.gestureEngine = gestureEngine
        self.layerManager = layerManager ?? MacroLayerManager(clock: clock)
        self.baseBindings = baseBindings
        self.sink = sink
        self.onDispatchError = onDispatchError
    }

    /// Default hardware `K1`/`K2`/`K3` macro bindings routed over `owod` `service.call`.
    public static func defaultBaseBindings() -> [MacroBinding] {
        [
            MacroBinding(
                id: "hw-k1-single-tap",
                key: "k1",
                gesture: .singleTap,
                action: .serviceCall(serviceId: "speak", action: "dictation_toggle", arguments: [:])
            ),
            MacroBinding(
                id: "hw-k1-double-tap",
                key: "k1",
                gesture: .doubleTap,
                action: .serviceCall(serviceId: "speak", action: "dictation_cancel", arguments: [:])
            ),
            MacroBinding(
                id: "hw-k2-single-tap",
                key: "k2",
                gesture: .singleTap,
                action: .serviceCall(
                    serviceId: "mux",
                    action: "inject",
                    arguments: [
                        "surface": .string("mux"),
                        "events": .array([
                            .object([
                                "kind": .string("key_tap"),
                                "key": .string("ArrowDown"),
                                "modifiers": .array([.string("cmd")]),
                                "count": .int(1),
                            ])
                        ]),
                    ]
                )
            ),
            MacroBinding(
                id: "hw-k2-double-tap",
                key: "k2",
                gesture: .doubleTap,
                action: .serviceCall(
                    serviceId: "buddy",
                    action: "minigame_start",
                    arguments: ["game_id": .string("crabby-jump")]
                )
            ),
            MacroBinding(
                id: "hw-k2-hold",
                key: "k2",
                gesture: .hold,
                action: .serviceCall(
                    serviceId: "buddy",
                    action: "minigame_start",
                    arguments: ["game_id": .string("crabby-jump")]
                )
            ),
            MacroBinding(
                id: "hw-k3-single-tap",
                key: "k3",
                gesture: .singleTap,
                action: .serviceCall(
                    serviceId: "buddy",
                    action: "care",
                    arguments: ["action": .string("pet")]
                )
            ),
            MacroBinding(
                id: "hw-k3-double-tap",
                key: "k3",
                gesture: .doubleTap,
                action: .serviceCall(
                    serviceId: "buddy",
                    action: "care",
                    arguments: ["action": .string("feed")]
                )
            ),
            MacroBinding(
                id: "hw-k1-k2-k3-chord",
                key: "k1+k2+k3",
                gesture: .chord(keys: ["k1", "k2", "k3"]),
                action: .serviceCall(
                    serviceId: "buddy",
                    action: "minigame_start",
                    arguments: ["game_id": .string("crabby-jump")]
                )
            ),
        ]
    }

    /// Default `StateTable`-triggered `macro_layers[]` registered on `owo-macrosd` boot.
    public static func defaultRegisteredLayers() -> [RegisteredMacroLayer] {
        [
            RegisteredMacroLayer(
                spec: MacroLayerSpec(
                    layerId: "minigame",
                    whenState: MacroLayerTrigger(
                        serviceId: "buddy",
                        key: "buddy.minigame",
                        summaryState: .working
                    ),
                    ttlMs: 300_000,
                    priority: 2
                ),
                bindings: [
                    MacroBinding(
                        id: "minigame-k1-jump",
                        key: "k1",
                        gesture: .keyDown,
                        action: .serviceCall(
                            serviceId: "buddy",
                            action: "minigame_input",
                            arguments: ["input": .string("jump")]
                        )
                    ),
                    MacroBinding(
                        id: "minigame-k2-action",
                        key: "k2",
                        gesture: .keyDown,
                        action: .serviceCall(
                            serviceId: "buddy",
                            action: "minigame_input",
                            arguments: ["input": .string("action")]
                        )
                    ),
                    MacroBinding(
                        id: "minigame-k3-stop",
                        key: "k3",
                        gesture: .keyDown,
                        action: .serviceCall(
                            serviceId: "buddy",
                            action: "minigame_stop",
                            arguments: [:]
                        )
                    ),
                ],
                zeroDownLag: true
            )
        ]
    }

    /// Builds the v2 `AbilityManifest` for `service_id: "macros"` with Draft 2020-12 satisfiable schemas.
    public static func defaultAbilityManifest() -> AbilityManifest {
        AbilityManifest(
            commands: [
                CommandSpec(
                    name: "macros.inject",
                    description: "Inject synthetic key or hardware input events in-process without OS-global CGEvent synthesis.",
                    inputSchema: [
                        "type": .string("object"),
                        "required": .array([.string("events")]),
                        "additionalProperties": .bool(false),
                        "properties": .object([
                            "surface": .object(["type": .string("string")]),
                            "events": .object([
                                "type": .string("array"),
                                "minItems": .int(1),
                                "maxItems": .int(256),
                            ]),
                        ]),
                    ],
                    outputSchema: [
                        "type": .string("object"),
                        "required": .array([.string("dispatched")]),
                        "additionalProperties": .bool(false),
                        "properties": .object([
                            "dispatched": .object(["type": .string("integer"), "minimum": .int(0)])
                        ]),
                    ],
                    riskTier: .write,
                    requiresApproval: false,
                    idempotent: false
                ),
                CommandSpec(
                    name: "macros.list_layers",
                    description: "List active StateTable-triggered macro_layers[] sorted by priority.",
                    inputSchema: [
                        "type": .string("object"),
                        "additionalProperties": .bool(false),
                        "properties": .object([:]),
                    ],
                    outputSchema: [
                        "type": .string("object"),
                        "required": .array([.string("layers")]),
                        "additionalProperties": .bool(false),
                        "properties": .object([
                            "layers": .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("string")]),
                            ])
                        ]),
                    ],
                    riskTier: .readOnly,
                    requiresApproval: false,
                    idempotent: true
                ),
                CommandSpec(
                    name: "macros.status",
                    description: "Return read-only health and loop-guardrail telemetry for owo-macrosd.",
                    inputSchema: [
                        "type": .string("object"),
                        "additionalProperties": .bool(false),
                        "properties": .object([:]),
                    ],
                    outputSchema: [
                        "type": .string("object"),
                        "required": .array([.string("service_id"), .string("active_layers")]),
                        "additionalProperties": .bool(false),
                        "properties": .object([
                            "service_id": .object(["type": .string("string")]),
                            "active_layers": .object(["type": .string("integer"), "minimum": .int(0)]),
                            "suppressed_self_logs": .object(["type": .string("integer"), "minimum": .int(0)]),
                        ]),
                    ],
                    riskTier: .readOnly,
                    requiresApproval: false,
                    idempotent: true
                ),
            ],
            events: [
                EventSpec(
                    topic: "macros.fired",
                    description: "Emitted when a macro binding resolves and dispatches."
                ),
                EventSpec(
                    topic: "macros.layer_changed",
                    description: "Emitted when a StateTable-triggered macro layer activates or pops."
                ),
            ],
            surfaces: [
                SurfaceSpec(
                    surface: "macros",
                    title: "OwO Macros",
                    description: "Headless input dispatcher supporting in-process macros.inject.",
                    supportsCapture: false,
                    supportsInject: true
                )
            ],
            macroLayers: []
        )
    }

    // MARK: - Unified Input Entry Points

    /// Converges `hw.input.key` events from `owo-hw-broker` through the unified pipeline.
    public func handleHwInputKeyEvent(
        _ event: EventEmitParams,
        callStack: [String] = [],
        reactionDepth: Int = 0
    ) throws -> [DispatchOutcome] {
        let unified = try HwInputKeyParser.parse(event, nowMs: clock.nowMs())
        return try processInput(unified, callStack: callStack, reactionDepth: reactionDepth)
    }

    /// Converges `CGEventTap` global hotkey events through the unified pipeline.
    public func handleGlobalHotkey(
        _ event: UnifiedInputEvent,
        callStack: [String] = [],
        reactionDepth: Int = 0
    ) throws -> [DispatchOutcome] {
        return try processInput(event, callStack: callStack, reactionDepth: reactionDepth)
    }

    /// Executes an in-process `macros.inject` batch (`OwO-Workshop/owo-core-v2#2`) with zero
    /// OS-global `CGEvent` synthesis. Tracks a deterministic virtual timestamp offset so
    /// `.keyHold` and `.advanceMs` work identically under both `ManualClock` and `UptimeClock`.
    public func handleInjectBatch(
        _ batch: InjectBatchParams,
        callStack: [String] = [],
        reactionDepth: Int = 0
    ) throws -> [DispatchOutcome] {
        try batch.validate()
        var outcomes: [DispatchOutcome] = []
        let manualClock = clock as? ManualClock
        var virtualOffsetMs: UInt64 = 0

        func currentInjectMs() -> UInt64 {
            if let manualClock {
                return manualClock.nowMs()
            }
            let (sum, overflow) = clock.nowMs().addingReportingOverflow(virtualOffsetMs)
            return overflow ? UInt64.max : sum
        }

        func advanceInject(ms: UInt64) {
            if let manualClock {
                manualClock.advance(ms: ms)
            } else {
                let (sum, overflow) = virtualOffsetMs.addingReportingOverflow(ms)
                virtualOffsetMs = overflow ? UInt64.max : sum
            }
        }

        for ev in batch.events {
            switch ev {
            case .keyDown(let key, let mods):
                let input = UnifiedInputEvent(
                    source: .injected,
                    key: key,
                    modifiers: Set(mods),
                    phase: .down,
                    timestampMs: currentInjectMs()
                )
                outcomes.append(
                    contentsOf: try processInput(input, callStack: callStack, reactionDepth: reactionDepth)
                )

            case .keyUp(let key, let mods):
                let input = UnifiedInputEvent(
                    source: .injected,
                    key: key,
                    modifiers: Set(mods),
                    phase: .up,
                    timestampMs: currentInjectMs()
                )
                outcomes.append(
                    contentsOf: try processInput(input, callStack: callStack, reactionDepth: reactionDepth)
                )

            case .keyTap(let key, let mods, let count):
                let modSet = Set(mods)
                for idx in 0..<count {
                    let down = UnifiedInputEvent(
                        source: .injected,
                        key: key,
                        modifiers: modSet,
                        phase: .down,
                        timestampMs: currentInjectMs()
                    )
                    outcomes.append(
                        contentsOf: try processInput(down, callStack: callStack, reactionDepth: reactionDepth)
                    )
                    advanceInject(ms: 10)
                    let up = UnifiedInputEvent(
                        source: .injected,
                        key: key,
                        modifiers: modSet,
                        phase: .up,
                        timestampMs: currentInjectMs()
                    )
                    outcomes.append(
                        contentsOf: try processInput(up, callStack: callStack, reactionDepth: reactionDepth)
                    )
                    if idx + 1 < count {
                        advanceInject(ms: 40)
                    }
                }

            case .keyHold(let key, let mods, let durationMs):
                let modSet = Set(mods)
                let down = UnifiedInputEvent(
                    source: .injected,
                    key: key,
                    modifiers: modSet,
                    phase: .down,
                    timestampMs: currentInjectMs()
                )
                outcomes.append(
                    contentsOf: try processInput(down, callStack: callStack, reactionDepth: reactionDepth)
                )
                advanceInject(ms: durationMs)
                outcomes.append(
                    contentsOf: try tick(
                        atMs: currentInjectMs(),
                        callStack: callStack,
                        reactionDepth: reactionDepth
                    )
                )
                let up = UnifiedInputEvent(
                    source: .injected,
                    key: key,
                    modifiers: modSet,
                    phase: .up,
                    timestampMs: currentInjectMs()
                )
                outcomes.append(
                    contentsOf: try processInput(up, callStack: callStack, reactionDepth: reactionDepth)
                )

            case .hardwareKey(let keyId, let pressed):
                let input = UnifiedInputEvent(
                    source: .injected,
                    key: keyId,
                    modifiers: [],
                    phase: pressed ? .down : .up,
                    timestampMs: currentInjectMs()
                )
                outcomes.append(
                    contentsOf: try processInput(input, callStack: callStack, reactionDepth: reactionDepth)
                )

            case .advanceMs(let ms):
                advanceInject(ms: ms)
                outcomes.append(
                    contentsOf: try tick(
                        atMs: currentInjectMs(),
                        callStack: callStack,
                        reactionDepth: reactionDepth
                    )
                )
            }
        }
        return outcomes
    }

    /// Processes a single normalized input event through gesture resolution, layer lookup,
    /// loop guardrails, and split Observation + Control dispatch.
    public func processInput(
        _ event: UnifiedInputEvent,
        callStack: [String] = [],
        reactionDepth: Int = 0
    ) throws -> [DispatchOutcome] {
        try enforceReactionDepthGuard(reactionDepth)
        var dispatchErrors: [(MacroBinding, Error)] = []
        defer {
            if let onDispatchError {
                for (binding, err) in dispatchErrors {
                    onDispatchError(binding, err)
                }
            }
        }
        lock.lock()
        defer { lock.unlock() }
        let zeroDownLag = layerManager.requiresZeroDownLag(
            forKey: event.key,
            modifiers: event.modifiers,
            nowMs: event.timestampMs
        )
        let resolved = gestureEngine.process(event, zeroDownLag: zeroDownLag)
        return try dispatchResolvedLocked(resolved, callStack: callStack, errors: &dispatchErrors)
    }

    /// Advances time-based gesture timers and lease expirations at `atMs` (or `clock.nowMs()`).
    public func tick(
        atMs: UInt64? = nil,
        callStack: [String] = [],
        reactionDepth: Int = 0
    ) throws -> [DispatchOutcome] {
        try enforceReactionDepthGuard(reactionDepth)
        var dispatchErrors: [(MacroBinding, Error)] = []
        defer {
            if let onDispatchError {
                for (binding, err) in dispatchErrors {
                    onDispatchError(binding, err)
                }
            }
        }
        lock.lock()
        defer { lock.unlock() }
        let nowMs = atMs ?? clock.nowMs()
        _ = layerManager.expireLeases(nowMs: nowMs)
        let resolved = gestureEngine.tick(nowMs: nowMs)
        return try dispatchResolvedLocked(resolved, callStack: callStack, errors: &dispatchErrors)
    }

    // MARK: - Loop Guardrail #2: Self-Log Suppression

    /// Returns `true` iff `record` originated from this daemon (`service == "macros"` or matching
    /// `origin_client_id`) and MUST be suppressed to prevent observation feedback loops.
    public func shouldSuppressObservedLog(_ record: LogRecord) -> Bool {
        if record.service == serviceId {
            return true
        }
        if let mine = sink.clientId,
            let origin = record.payload.objectValue?["origin_client_id"]?.stringValue,
            origin == mine
        {
            return true
        }
        return false
    }

    /// Passive `log.subscribe` observer enforcing self-log suppression and wildcard -> `nil`
    /// (never emits `service.call` mutations in response to log streams).
    @discardableResult
    public func observeLogRecord(_ record: LogRecord) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if shouldSuppressObservedLog(record) {
            _suppressedSelfLogCount += 1
            return false
        }
        _observedExternalLogCount += 1
        return true
    }

    // MARK: - Internal Resolution & Dual Observation/Control Dispatch

    private func enforceReactionDepthGuard(_ reactionDepth: Int) throws {
        // Loop Guardrail #4: `reaction_depth == 0` fail-closed.
        if reactionDepth != 0 {
            throw OwoCtlError.cycleDetected(
                "reaction_depth \(reactionDepth) must be 0 to prevent recursive macro chains"
            )
        }
    }

    private func dispatchResolvedLocked(
        _ gestures: [ResolvedGesture],
        callStack: [String],
        errors: inout [(MacroBinding, Error)]
    ) throws -> [DispatchOutcome] {
        var outcomes: [DispatchOutcome] = []
        outcomes.reserveCapacity(gestures.count)

        for gesture in gestures {
            let startNs = clock.nowNs()
            let (matchedLayerId, matchedBinding) = resolveBinding(for: gesture)

            // Loop Guardrail #3: wildcard unmatched gestures return nil (zero fallback RPC mutations).
            guard let binding = matchedBinding else {
                let elapsedNs = clock.nowNs() &- startNs
                outcomes.append(
                    DispatchOutcome(
                        gesture: gesture,
                        layerId: matchedLayerId,
                        bindingId: nil,
                        observationEmitted: false,
                        controlCallDispatched: false,
                        dispatchLatencyNs: elapsedNs
                    )
                )
                continue
            }

            var controlDispatched = false
            var rpcFailed = false
            switch binding.action {
            case .serviceCall(let targetService, let action, let arguments):
                // Loop Guardrail #4: mirror `owod/src/registry.rs` — push `serviceId` only if not
                // already pushed by `owod` on an incoming forwarded `service.call`, then validate
                // `targetService` against cycles and depth >= 8.
                let outgoingStack: [String]
                if callStack.last == serviceId {
                    outgoingStack = callStack
                } else {
                    outgoingStack = try validateCallStack(callStack, targetService: serviceId)
                }
                _ = try validateCallStack(outgoingStack, targetService: targetService)
                let callParams = ServiceCallParams(
                    serviceId: targetService,
                    action: action,
                    arguments: arguments,
                    callStack: outgoingStack
                )
                do {
                    _ = try sink.invokeServiceCall(callParams)
                    controlDispatched = true
                } catch {
                    // Isolate per-gesture RPC errors so an offline optional service never stalls
                    // remaining gestures in the same tick or subsequent key presses.
                    rpcFailed = true
                    errors.append((binding, error))
                }

            case .observeOnly:
                break
            }

            if rpcFailed {
                let elapsedNs = clock.nowNs() &- startNs
                outcomes.append(
                    DispatchOutcome(
                        gesture: gesture,
                        layerId: matchedLayerId,
                        bindingId: binding.id,
                        observationEmitted: false,
                        controlCallDispatched: false,
                        dispatchLatencyNs: elapsedNs
                    )
                )
                continue
            }

            // Passive Observation path: `log.emit("macro.fired")` stamped with Unix epoch `ts_ms`,
            // monotonic `ts_mono_ns`, and `origin_client_id` for self-log suppression.
            var logPayload: [String: JSONValue] = [
                "binding_id": .string(binding.id),
                "key": .string(gesture.key),
                "keys": .array(gesture.keys.map { .string($0) }),
                "gesture": .string(gesture.kind.wireName),
                "source": .string(gesture.source.rawValue),
                "latency_ms": .int(Int64(clamping: gesture.latencyMs)),
            ]
            if let layerId = matchedLayerId {
                logPayload["layer_id"] = .string(layerId)
            }
            if let cid = sink.clientId {
                logPayload["origin_client_id"] = .string(cid)
            }

            let unixEpochMs = UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
            let logParams = LogEmitParams(
                tsMs: unixEpochMs,
                tsMonoNs: startNs,
                level: .info,
                service: serviceId,
                kind: .event,
                message: Self.macroFiredLogMessage,
                payload: .object(logPayload)
            )
            var observationEmitted = false
            do {
                try sink.emitObservationLog(logParams)
                observationEmitted = true
            } catch {
                errors.append((binding, error))
            }

            let elapsedNs = clock.nowNs() &- startNs
            outcomes.append(
                DispatchOutcome(
                    gesture: gesture,
                    layerId: matchedLayerId,
                    bindingId: binding.id,
                    observationEmitted: observationEmitted,
                    controlCallDispatched: controlDispatched,
                    dispatchLatencyNs: elapsedNs
                )
            )
        }

        return outcomes
    }

    private func resolveBinding(for gesture: ResolvedGesture) -> (String?, MacroBinding?) {
        let activeLayers = layerManager.activeLayers(nowMs: gesture.resolvedAtMs)
        for layer in activeLayers {
            if let hit = layer.bindings.first(where: { $0.matches(gesture) }) {
                return (layer.layerId, hit)
            }
        }
        if let baseHit = baseBindings.first(where: { $0.matches(gesture) }) {
            return (nil, baseHit)
        }
        return (activeLayers.first?.layerId, nil)
    }
}
