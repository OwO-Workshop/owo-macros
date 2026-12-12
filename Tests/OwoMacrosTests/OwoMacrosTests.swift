import Darwin
import Foundation
import XCTest
@testable import OwoCtlSwift
@testable import OwoMacros

private final class SpyControlPlaneSink: ControlPlaneSink {
    let clientId: String?
    var emittedLogs: [LogEmitParams] = []
    var serviceCalls: [ServiceCallParams] = []

    init(clientId: String? = "cli_macros_test") {
        self.clientId = clientId
    }

    func emitObservationLog(_ params: LogEmitParams) throws {
        emittedLogs.append(params)
    }

    func invokeServiceCall(_ params: ServiceCallParams) throws -> [String: JSONValue] {
        serviceCalls.append(params)
        return ["ok": .bool(true)]
    }
}

private final class MockGlobalHotkeySource: GlobalHotkeySource {
    var trusted: Bool
    private var handler: (@Sendable (UnifiedInputEvent) -> Void)?

    init(trusted: Bool = true) {
        self.trusted = trusted
    }

    func isAccessibilityTrusted() -> Bool {
        trusted
    }

    func start(handler: @escaping @Sendable (UnifiedInputEvent) -> Void) throws {
        guard trusted else {
            throw GlobalHotkeyError.accessibilityPermissionDenied
        }
        self.handler = handler
    }

    func stop() {
        handler = nil
    }

    func emit(_ event: UnifiedInputEvent) {
        handler?(event)
    }
}

final class OwoMacrosTests: XCTestCase {
    // MARK: - Gesture Timing Exact Boundaries (`<= 60 ms` chord, `<= 280 ms` double-tap, `>= 600 ms` hold)

    func testThreeKeyChordBoundary60msHitAnd61msMiss() {
        // Hit at exact 60 ms boundary.
        let engineHit = GestureEngine()
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 100)).isEmpty)
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k2", phase: .down, timestampMs: 130)).isEmpty)
        let hitRes = engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k3", phase: .down, timestampMs: 160))
        XCTAssertEqual(hitRes.count, 1)
        XCTAssertEqual(hitRes[0].kind, .chord(keys: ["k1", "k2", "k3"]))
        XCTAssertEqual(hitRes[0].latencyMs, 60)

        // Releasing all 3 chord keys MUST NOT emit spurious single-taps.
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: 170)).isEmpty)
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k2", phase: .up, timestampMs: 175)).isEmpty)
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k3", phase: .up, timestampMs: 180)).isEmpty)
        XCTAssertTrue(engineHit.tick(nowMs: 600).isEmpty)

        // Miss at 61 ms boundary.
        let engineMiss = GestureEngine()
        XCTAssertTrue(engineMiss.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 100)).isEmpty)
        XCTAssertTrue(engineMiss.process(UnifiedInputEvent(source: .hardwareKey, key: "k2", phase: .down, timestampMs: 130)).isEmpty)
        let missRes = engineMiss.process(UnifiedInputEvent(source: .hardwareKey, key: "k3", phase: .down, timestampMs: 161))
        XCTAssertTrue(missRes.isEmpty, "61 ms delta must not form a 3-key chord")
    }

    func testDoubleTapBoundary280msHitAnd281msMiss() {
        // Hit at exact 280 ms boundary after first tap release.
        let engineHit = GestureEngine()
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 0)).isEmpty)
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: 10)).isEmpty)
        let hitRes = engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 290))
        XCTAssertEqual(hitRes.count, 1)
        XCTAssertEqual(hitRes[0].kind, .doubleTap)
        // Releasing second press emits nothing extra.
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: 300)).isEmpty)
        XCTAssertTrue(engineHit.tick(nowMs: 1_000).isEmpty)

        // Miss at 281 ms boundary flushes first tap as singleTap.
        let engineMiss = GestureEngine()
        XCTAssertTrue(engineMiss.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 0)).isEmpty)
        XCTAssertTrue(engineMiss.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: 10)).isEmpty)
        XCTAssertTrue(engineMiss.tick(nowMs: 290).isEmpty, "at 280 ms window is still open")
        let flushed = engineMiss.tick(nowMs: 291)
        XCTAssertEqual(flushed.count, 1)
        XCTAssertEqual(flushed[0].kind, .singleTap)
    }

    func testHoldBoundary599msNotYetAnd600msFires() {
        let engine = GestureEngine()
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "k2", phase: .down, timestampMs: 1_000)).isEmpty)
        XCTAssertTrue(engine.tick(nowMs: 1_599).isEmpty, "599 ms must not fire hold")
        let held = engine.tick(nowMs: 1_600)
        XCTAssertEqual(held.count, 1)
        XCTAssertEqual(held[0].kind, .hold)
        XCTAssertEqual(held[0].latencyMs, 600)

        // Release after hold must not fire singleTap.
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "k2", phase: .up, timestampMs: 1_700)).isEmpty)
        XCTAssertTrue(engine.tick(nowMs: 2_500).isEmpty)
    }

    // MARK: - Per-Key Capability Mask Filtering

    func testPerKeyCapabilityMaskFiltering() {
        let engine = GestureEngine(
            defaultCapabilityMask: .allGestures,
            keyCapabilities: [
                "disabled_key": .none,
                "tap_only": [.singleTap],
                "hold_only": [.hold],
                "no_chord": [.singleTap, .doubleTap, .hold],
            ]
        )

        // Disabled key drops everything.
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "disabled_key", phase: .down, timestampMs: 0)).isEmpty)
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "disabled_key", phase: .up, timestampMs: 10)).isEmpty)
        XCTAssertTrue(engine.tick(nowMs: 1_000).isEmpty)

        // Tap-only key resolves immediately on key-up (zero 280 ms double-tap wait) and ignores hold.
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "tap_only", phase: .down, timestampMs: 1_000)).isEmpty)
        XCTAssertTrue(engine.tick(nowMs: 1_700).isEmpty, "tap_only must not emit hold")
        let tapImmediate = engine.process(UnifiedInputEvent(source: .hardwareKey, key: "tap_only", phase: .up, timestampMs: 1_710))
        XCTAssertEqual(tapImmediate.count, 1)
        XCTAssertEqual(tapImmediate[0].kind, .singleTap)

        // Hold-only key drops short tap and only fires on >= 600 ms.
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "hold_only", phase: .down, timestampMs: 2_000)).isEmpty)
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "hold_only", phase: .up, timestampMs: 2_100)).isEmpty)
        XCTAssertTrue(engine.tick(nowMs: 2_500).isEmpty)

        // Non-chord key cannot complete a 3-key chord with 2 chord-capable keys.
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 3_000)).isEmpty)
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "k2", phase: .down, timestampMs: 3_010)).isEmpty)
        let noChordRes = engine.process(UnifiedInputEvent(source: .hardwareKey, key: "no_chord", phase: .down, timestampMs: 3_020))
        XCTAssertTrue(noChordRes.isEmpty, "key without .chord capability must not join 3-key chord")
    }

    // MARK: - Unified Convergence (`hw.input.key`, `CGEventTap`, `macros.inject`)

    func testUnifiedInputConvergenceAndFailClosedCGEventTap() throws {
        // Real CGEventTap adapter fails closed when Accessibility TCC is not granted.
        let untrustedTap = CGEventTapHotkeySource(trustChecker: { false })
        XCTAssertFalse(untrustedTap.isAccessibilityTrusted())
        XCTAssertThrowsError(try untrustedTap.start { _ in }) { err in
            XCTAssertEqual(err as? GlobalHotkeyError, .accessibilityPermissionDenied)
        }

        // Converge hw.input.key, mock CGEventTap, and macros.inject through one MacroDispatcher.
        let clock = ManualClock(initialMs: 100)
        let sink = SpyControlPlaneSink(clientId: "cli_unified")
        let engine = GestureEngine(keyCapabilities: [
            "k1": [.singleTap],
            "hk_m": [.singleTap],
            "k2": [.singleTap],
        ])
        let dispatcher = MacroDispatcher(
            clock: clock,
            gestureEngine: engine,
            baseBindings: [
                MacroBinding(id: "b-hw", key: "k1", gesture: .singleTap, action: .observeOnly(label: "hw")),
                MacroBinding(id: "b-hk", key: "hk_m", modifiers: ["cmd"], gesture: .singleTap, action: .observeOnly(label: "hk")),
                MacroBinding(id: "b-inj", key: "k2", gesture: .singleTap, action: .serviceCall(serviceId: "buddy", action: "animate", arguments: ["animation": .string("wave")])),
            ],
            sink: sink
        )

        // 1. hw.input.key from owo-hw-broker
        _ = try dispatcher.handleHwInputKeyEvent(EventEmitParams(
            topic: "hw.input.key",
            sourceService: "hw",
            payload: ["key_id": .string("k1"), "pressed": .bool(true)]
        ))
        clock.advance(ms: 15)
        let hwOut = try dispatcher.handleHwInputKeyEvent(EventEmitParams(
            topic: "hw.input.key",
            sourceService: "hw",
            payload: ["key_id": .string("k1"), "pressed": .bool(false)]
        ))
        XCTAssertEqual(hwOut.count, 1)
        XCTAssertEqual(hwOut[0].gesture.source, .hardwareKey)
        XCTAssertEqual(hwOut[0].bindingId, "b-hw")

        // 2. CGEventTap global hotkey via injectable source
        final class EventCollector: @unchecked Sendable {
            var events: [UnifiedInputEvent] = []
        }
        let mockTap = MockGlobalHotkeySource(trusted: true)
        let collector = EventCollector()
        try mockTap.start { ev in
            collector.events.append(ev)
        }
        mockTap.emit(UnifiedInputEvent(source: .globalHotkey, key: "hk_m", modifiers: ["cmd"], phase: .down, timestampMs: clock.nowMs()))
        clock.advance(ms: 10)
        mockTap.emit(UnifiedInputEvent(source: .globalHotkey, key: "hk_m", modifiers: ["cmd"], phase: .up, timestampMs: clock.nowMs()))
        mockTap.stop()
        var hotkeyOutcomes: [DispatchOutcome] = []
        for ev in collector.events {
            hotkeyOutcomes.append(contentsOf: try dispatcher.handleGlobalHotkey(ev))
        }
        XCTAssertEqual(hotkeyOutcomes.count, 1)
        XCTAssertEqual(hotkeyOutcomes[0].gesture.source, .globalHotkey)
        XCTAssertEqual(hotkeyOutcomes[0].bindingId, "b-hk")

        // 3. In-process macros.inject batch (zero OS-global CGEvent synthesis)
        let injOut = try dispatcher.handleInjectBatch(InjectBatchParams(events: [
            .hardwareKey(keyId: "k2", pressed: true),
            .advanceMs(ms: 10),
            .hardwareKey(keyId: "k2", pressed: false),
        ]))
        XCTAssertEqual(injOut.count, 1)
        XCTAssertEqual(injOut[0].gesture.source, .injected)
        XCTAssertEqual(injOut[0].bindingId, "b-inj")
        XCTAssertTrue(injOut[0].controlCallDispatched)
        XCTAssertTrue(injOut[0].observationEmitted)

        XCTAssertEqual(sink.serviceCalls.count, 1)
        XCTAssertEqual(sink.emittedLogs.count, 3)
        XCTAssertTrue(sink.emittedLogs.allSatisfy { $0.message == "macro.fired" })
    }

    // MARK: - StateTable macro_layers[] (0 ms Down Lag, TTL & Real kqueue EVFILT_PROC Auto-Pop)

    func testStateTableMacroLayerZeroDownLagAndTTL() throws {
        let clock = ManualClock(initialMs: 1_000)
        let sink = SpyControlPlaneSink()
        let layers = MacroLayerManager(clock: clock)
        let dispatcher = MacroDispatcher(clock: clock, layerManager: layers, sink: sink)

        let layerSpec = MacroLayerSpec(
            layerId: "buddy.minigame",
            whenState: MacroLayerTrigger(serviceId: "buddy", key: "minigame", summaryState: .working),
            ttlMs: 5_000,
            priority: 10
        )
        try layers.registerLayer(RegisteredMacroLayer(
            spec: layerSpec,
            bindings: [
                MacroBinding(
                    id: "mg-k1",
                    key: "k1",
                    gesture: .keyDown,
                    action: .serviceCall(serviceId: "buddy", action: "minigame_input", arguments: ["key": .string("k1")])
                )
            ],
            zeroDownLag: true
        ))

        // Activate via StateTable delta.
        try layers.applyStateDelta(StateDeltaParams(
            serviceId: "buddy",
            key: "minigame",
            removed: false,
            summaryState: .working,
            payload: ["game": .string("flappy")],
            updatedAtUnixMs: 1_000
        ))
        XCTAssertEqual(layers.topActiveLayer()?.layerId, "buddy.minigame")

        // Key-down fires IMMEDIATELY with 0 ms down lag (even though default mask includes chord/doubleTap/hold).
        let outcomes = try dispatcher.handleHwInputKeyEvent(EventEmitParams(
            topic: "hw.input.key",
            sourceService: "hw",
            payload: ["key_id": .string("k1"), "pressed": .bool(true)]
        ))
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes[0].layerId, "buddy.minigame")
        XCTAssertEqual(outcomes[0].gesture.kind, .keyDown)
        XCTAssertEqual(outcomes[0].gesture.latencyMs, 0)
        XCTAssertTrue(outcomes[0].controlCallDispatched)

        // Advance past renewable ttl_ms (5000 ms) -> layer auto-pops.
        clock.advance(ms: 5_000)
        XCTAssertNil(layers.topActiveLayer())
    }

    func testRealKqueueEvfiltProcAutoPopsMacroLayerOnProcessExit() throws {
        let watcher = try KqueueProcessWatcher()
        defer { watcher.stop() }

        let clock = ManualClock(initialMs: 100)
        let layers = MacroLayerManager(clock: clock, processWatcher: watcher)

        // Spawn a real short-lived subprocess and bind a StateTable macro layer to its PID.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        proc.arguments = ["10"]
        try proc.run()
        let childPid = proc.processIdentifier
        XCTAssertGreaterThan(childPid, 0)

        let spec = MacroLayerSpec(
            layerId: "synth.perform",
            whenState: MacroLayerTrigger(serviceId: "synth", key: "mode", summaryState: .working),
            ttlMs: 60_000,
            priority: 5
        )
        try layers.registerLayer(RegisteredMacroLayer(spec: spec, ownerPid: childPid, zeroDownLag: true))
        try layers.applyStateDelta(StateDeltaParams(
            serviceId: "synth",
            key: "mode",
            removed: false,
            summaryState: .working,
            payload: ["owner_pid": .int(Int64(childPid))],
            updatedAtUnixMs: 100
        ))
        XCTAssertEqual(layers.topActiveLayer()?.layerId, "synth.perform")

        // Terminate the real process and verify EVFILT_PROC NOTE_EXIT auto-pops the layer promptly.
        proc.terminate()
        proc.waitUntilExit()

        let deadline = Date().addingTimeInterval(2.0)
        while layers.topActiveLayer() != nil && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertNil(layers.topActiveLayer(), "EVFILT_PROC must auto-pop macro layer when owner PID exits")
    }

    // MARK: - Loop Guardrails & `< 150 us` p99 Control Dispatch

    func testSelfLogSuppressionAndRecursionGuardrails() throws {
        let clock = ManualClock(initialMs: 500)
        let sink = SpyControlPlaneSink(clientId: "cli_macros_42")
        let engine = GestureEngine(keyCapabilities: ["k1": [.singleTap]])
        let dispatcher = MacroDispatcher(
            clock: clock,
            gestureEngine: engine,
            baseBindings: [
                MacroBinding(
                    id: "call-buddy",
                    key: "k1",
                    gesture: .singleTap,
                    action: .serviceCall(serviceId: "buddy", action: "animate", arguments: [:])
                )
            ],
            sink: sink
        )

        // Guardrail #2: Self-log suppression by service name and by origin_client_id.
        let ownServiceLog = LogRecord(
            seq: 1, tsMs: 500, tsMonoNs: 1, level: .info, service: "macros",
            kind: .event, message: "macro.fired", payload: .object([:])
        )
        XCTAssertFalse(dispatcher.observeLogRecord(ownServiceLog))

        let ownOriginLog = LogRecord(
            seq: 2, tsMs: 501, tsMonoNs: 2, level: .info, service: "other",
            kind: .event, message: "macro.fired", payload: .object(["origin_client_id": .string("cli_macros_42")])
        )
        XCTAssertFalse(dispatcher.observeLogRecord(ownOriginLog))

        let externalLog = LogRecord(
            seq: 3, tsMs: 502, tsMonoNs: 3, level: .info, service: "buddy",
            kind: .event, message: "buddy.cheered", payload: .object(["origin_client_id": .string("cli_buddy")])
        )
        XCTAssertTrue(dispatcher.observeLogRecord(externalLog))
        XCTAssertEqual(dispatcher.suppressedSelfLogCount, 2)
        XCTAssertEqual(dispatcher.observedExternalLogCount, 1)
        XCTAssertTrue(sink.serviceCalls.isEmpty, "observing logs must never trigger service.call")

        // Guardrail #3: Unbound key wildcard returns nil (no RPC, no log).
        _ = try dispatcher.processInput(UnifiedInputEvent(source: .hardwareKey, key: "k9", phase: .down, timestampMs: 600))
        let unboundOut = try dispatcher.processInput(UnifiedInputEvent(source: .hardwareKey, key: "k9", phase: .up, timestampMs: 610))
        XCTAssertTrue(unboundOut.allSatisfy { !$0.controlCallDispatched && !$0.observationEmitted })

        // Guardrail #4a: reaction_depth > 0 fails closed with cycleDetected.
        XCTAssertThrowsError(try dispatcher.processInput(
            UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 700),
            reactionDepth: 1
        )) { err in
            guard case OwoCtlError.cycleDetected = err else {
                return XCTFail("Expected cycleDetected for reactionDepth > 0, got \(err)")
            }
        }
        XCTAssertTrue(sink.serviceCalls.isEmpty)

        // Guardrail #4b: call_stack cycle targeting "buddy" when "buddy" is already on call_stack fails closed.
        _ = try dispatcher.processInput(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 800))
        XCTAssertThrowsError(try dispatcher.processInput(
            UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: 810),
            callStack: ["buddy"]
        )) { err in
            guard case OwoCtlError.cycleDetected = err else {
                return XCTFail("Expected cycleDetected on call_stack cycle, got \(err)")
            }
        }
        XCTAssertTrue(sink.serviceCalls.isEmpty)
    }

    func testControlDispatchLatencyUnder150MicrosecondsP99() throws {
        let clock = UptimeClock()
        let sink = SpyControlPlaneSink(clientId: "cli_bench")
        let layers = MacroLayerManager(clock: clock)
        let dispatcher = MacroDispatcher(clock: clock, layerManager: layers, sink: sink)

        try layers.registerLayer(RegisteredMacroLayer(
            spec: MacroLayerSpec(
                layerId: "buddy.minigame",
                whenState: MacroLayerTrigger(serviceId: "buddy", key: "minigame", summaryState: .working),
                ttlMs: 60_000,
                priority: 10
            ),
            bindings: [
                MacroBinding(
                    id: "fast-k1",
                    key: "k1",
                    gesture: .keyDown,
                    action: .serviceCall(serviceId: "buddy", action: "minigame_input", arguments: ["key": .string("k1")])
                )
            ],
            zeroDownLag: true
        ))
        try layers.applyStateDelta(StateDeltaParams(
            serviceId: "buddy",
            key: "minigame",
            removed: false,
            summaryState: .working,
            payload: [:],
            updatedAtUnixMs: clock.nowMs()
        ))

        // Warm up caches.
        for _ in 0..<50 {
            let now = clock.nowMs()
            _ = try dispatcher.processInput(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: now))
            _ = try dispatcher.processInput(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: now))
        }
        sink.serviceCalls.removeAll()
        sink.emittedLogs.removeAll()

        var samplesNs: [UInt64] = []
        samplesNs.reserveCapacity(500)
        for _ in 0..<500 {
            let now = clock.nowMs()
            let outcomes = try dispatcher.processInput(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: now))
            _ = try dispatcher.processInput(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: now))
            XCTAssertEqual(outcomes.count, 1)
            XCTAssertTrue(outcomes[0].controlCallDispatched)
            samplesNs.append(outcomes[0].dispatchLatencyNs)
        }

        samplesNs.sort()
        let p99Index = Int(Double(samplesNs.count - 1) * 0.99)
        let p99Ns = samplesNs[p99Index]
        XCTAssertLessThan(p99Ns, 150_000, "Control dispatch p99 (\(p99Ns) ns) exceeded 150 us budget")
    }

    func testMacrosInjectKeyTapAndKeyHoldAndLayerPriority() throws {
        let clock = ManualClock(initialMs: 100)
        let sink = SpyControlPlaneSink(clientId: "cli_inject_full")
        let layers = MacroLayerManager(clock: clock)
        let dispatcher = MacroDispatcher(
            clock: clock,
            layerManager: layers,
            baseBindings: [
                MacroBinding(id: "dt-k", key: "k", modifiers: ["cmd"], gesture: .doubleTap, action: .observeOnly(label: "dt")),
                MacroBinding(id: "hold-esc", key: "esc", gesture: .hold, action: .serviceCall(serviceId: "mux", action: "close", arguments: [:])),
            ],
            sink: sink
        )

        // Inject ⌘K ×2 double-tap and 600ms hold-Esc in-process.
        let out = try dispatcher.handleInjectBatch(InjectBatchParams(events: [
            .keyTap(key: "k", modifiers: ["cmd"], count: 2),
            .keyHold(key: "esc", modifiers: [], durationMs: 600),
        ]))
        XCTAssertEqual(out.map(\.bindingId), ["dt-k", "hold-esc"])
        XCTAssertEqual(out[0].gesture.kind, .doubleTap)
        XCTAssertEqual(out[1].gesture.kind, .hold)
        XCTAssertEqual(sink.serviceCalls.count, 1)
        XCTAssertEqual(sink.emittedLogs.count, 2)

        // Verify StateTable equals matching, priority ordering, and removal pop.
        try layers.registerLayer(RegisteredMacroLayer(
            spec: MacroLayerSpec(
                layerId: "low.layer",
                whenState: MacroLayerTrigger(serviceId: "app", key: "mode", equals: .object(["active": .bool(true)])),
                ttlMs: 10_000,
                priority: 1
            ),
            zeroDownLag: true
        ))
        try layers.registerLayer(RegisteredMacroLayer(
            spec: MacroLayerSpec(
                layerId: "high.layer",
                whenState: MacroLayerTrigger(serviceId: "app", key: "mode", equals: .object(["active": .bool(true)])),
                ttlMs: 10_000,
                priority: 9
            ),
            zeroDownLag: true
        ))
        try layers.applyStateDelta(StateDeltaParams(
            serviceId: "app", key: "mode", removed: false,
            payload: ["active": .bool(true)], updatedAtUnixMs: clock.nowMs()
        ))
        XCTAssertEqual(layers.topActiveLayer()?.layerId, "high.layer")

        try layers.applyStateDelta(StateDeltaParams(
            serviceId: "app", key: "mode", removed: true,
            payload: nil, updatedAtUnixMs: clock.nowMs()
        ))
        XCTAssertTrue(layers.activeLayers().isEmpty)
    }

    func testEndToEndMacroDispatcherOverRealUnixSocket() throws {
        let baseDir = "/tmp/owo-e2e-macros-\(UUID().uuidString.prefix(8))"
        let sockPath = "\(baseDir)/owod.sock"
        defer { try? FileManager.default.removeItem(atPath: baseDir) }

        let listener = try UnixSocketListener.bind(path: sockPath)
        defer { listener.close() }

        final class CaptureBox: @unchecked Sendable {
            private let lock = NSLock()
            var callAction: String?
            var logMsg: String?
            var err: Error?
            func set(call: String?, log: String?, err: Error?) {
                lock.lock()
                if let call { callAction = call }
                if let log { logMsg = log }
                if let err { self.err = err }
                lock.unlock()
            }
            func get() -> (String?, String?, Error?) {
                lock.lock()
                defer { lock.unlock() }
                return (callAction, logMsg, err)
            }
        }

        let box = CaptureBox()
        let done = expectation(description: "e2e mock owod finished")

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let conn = try listener.acceptVerified(timeoutMs: 3_000)
                defer { conn.close() }
                func recv() throws -> WireEnvelope {
                    let hdr = try conn.readExact(count: FRAME_HEADER_LEN)
                    let len = try WireCodec.validateJsonFrameHeader(WireCodec.readHeaderWord(hdr))
                    return try WireCodec.decodePayload(try conn.readExact(count: len))
                }
                guard case .req(let hId, "hello", _) = try recv() else {
                    throw OwoCtlError.invalidFrame("missing hello")
                }
                let hRes = HelloResult(
                    daemonVersion: "2.0.0", sessionId: "ses_1111222233334444",
                    pingIntervalMs: 0, idleTimeoutMs: 45_000,
                    clientId: "cli_e2e_macros", hubEpoch: 1
                )
                try conn.writeAll(try WireCodec.encodeEnvelope(.resOk(id: hId, result: try encodeToJSONObject(hRes))))

                guard case .req(let cId, "service.call", let cParams) = try recv() else {
                    throw OwoCtlError.invalidFrame("missing service.call")
                }
                box.set(call: cParams["action"]?.stringValue, log: nil, err: nil)
                try conn.writeAll(try WireCodec.encodeEnvelope(.resOk(id: cId, result: ["ok": .bool(true)])))

                guard case .notify("log.emit", _, _, let lParams) = try recv() else {
                    throw OwoCtlError.invalidFrame("missing log.emit")
                }
                box.set(call: nil, log: lParams["message"]?.stringValue, err: nil)
            } catch {
                box.set(call: nil, log: nil, err: error)
            }
            done.fulfill()
        }

        let client = try OwoCtlClient.connect(path: sockPath, timeoutMs: 3_000)
        defer { client.close() }
        _ = try client.handshake(HelloParams(
            role: .product,
            client: ClientIdentity(serviceId: "macros", version: "2.0.0", pid: UInt32(Darwin.getpid()), instanceId: "e2e"),
            features: []
        ))

        let clock = ManualClock(initialMs: 10)
        let sink = OwoCtlControlPlaneSink(client: client)
        let dispatcher = MacroDispatcher(
            clock: clock,
            gestureEngine: GestureEngine(keyCapabilities: ["k1": [.singleTap]]),
            baseBindings: [
                MacroBinding(
                    id: "e2e-k1",
                    key: "k1",
                    gesture: .singleTap,
                    action: .serviceCall(serviceId: "buddy", action: "minigame_start", arguments: [:])
                )
            ],
            sink: sink
        )

        _ = try dispatcher.handleHwInputKeyEvent(EventEmitParams(
            topic: "hw.input.key", sourceService: "hw",
            payload: ["key_id": .string("k1"), "pressed": .bool(true)]
        ))
        clock.advance(ms: 15)
        let outcomes = try dispatcher.handleHwInputKeyEvent(EventEmitParams(
            topic: "hw.input.key", sourceService: "hw",
            payload: ["key_id": .string("k1"), "pressed": .bool(false)]
        ))
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertTrue(outcomes[0].controlCallDispatched)
        XCTAssertTrue(outcomes[0].observationEmitted)

        wait(for: [done], timeout: 5.0)
        let (action, logMsg, err) = box.get()
        XCTAssertNil(err)
        XCTAssertEqual(action, "minigame_start")
        XCTAssertEqual(logMsg, "macro.fired")
    }
}
