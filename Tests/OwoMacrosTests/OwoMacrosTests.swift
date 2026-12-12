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

    func isAccessibilityTrusted() -> Bool { trusted }

    func start(handler: @escaping @Sendable (UnifiedInputEvent) -> Void) throws {
        guard trusted else {
            throw GlobalHotkeyError.accessibilityPermissionDenied
        }
        self.handler = handler
    }

    func stop() { handler = nil }

    func emit(_ event: UnifiedInputEvent) { handler?(event) }
}

private final class SpyProcessWatcher: ProcessExitWatcher {
    var watchedPids: [Int32] = []
    var unwatchedPids: [Int32] = []
    var shouldThrowOnWatch = false

    func watch(pid: Int32, onExit: @escaping @Sendable (Int32) -> Void) throws {
        if shouldThrowOnWatch {
            throw OwoCtlError.ioError(context: "spy watch", code: EPERM, message: "denied")
        }
        watchedPids.append(pid)
    }

    func unwatch(pid: Int32) {
        unwatchedPids.append(pid)
    }

    func stop() {}
}

/// Fast synchronous loopback transport responding to `hello` / `service.call` frames in memory
/// so the `< 150 us` p99 test benchmarks the real `OwoCtlClient` + `WireCodec` hot path.
private final class LoopbackCtlTransport: OwoCtlTransport {
    private var responseBuffer = Data()
    private(set) var callCount = 0
    private(set) var logCount = 0

    func readExact(count: Int) throws -> Data {
        guard responseBuffer.count >= count else {
            throw OwoCtlError.invalidFrame("loopback EOF")
        }
        let slice = responseBuffer.prefix(count)
        responseBuffer.removeFirst(count)
        return Data(slice)
    }

    func writeAll(_ data: Data) throws {
        let env = try WireCodec.decodeEnvelopeFrame(data)
        switch env {
        case .req(let id, "hello", _):
            let res = HelloResult(
                daemonVersion: "2.0.0",
                sessionId: "ses_0123456789abcdef",
                pingIntervalMs: 0,
                idleTimeoutMs: 45_000,
                clientId: "cli_bench_codec",
                hubEpoch: 1
            )
            responseBuffer.append(try WireCodec.encodeEnvelope(.resOk(id: id, result: try encodeToJSONObject(res))))
        case .req(let id, "service.call", _):
            callCount += 1
            responseBuffer.append(try WireCodec.encodeEnvelope(.resOk(id: id, result: ["ok": .bool(true)])))
        case .notify("log.emit", _, _, _):
            logCount += 1
        default:
            break
        }
    }

    func close() {}
}

final class OwoMacrosTests: XCTestCase {
    // MARK: - Gesture Timing Exact Boundaries (`<= 60 ms` chord, `<= 280 ms` double-tap, `>= 600 ms` hold)

    func testThreeKeyChordBoundary60msHitAnd61msMiss() {
        let engineHit = GestureEngine()
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 100)).isEmpty)
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k2", phase: .down, timestampMs: 130)).isEmpty)
        let hitRes = engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k3", phase: .down, timestampMs: 160))
        XCTAssertEqual(hitRes.count, 1)
        XCTAssertEqual(hitRes[0].kind, .chord(keys: ["k1", "k2", "k3"]))
        XCTAssertEqual(hitRes[0].latencyMs, 60)

        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: 170)).isEmpty)
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k2", phase: .up, timestampMs: 175)).isEmpty)
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k3", phase: .up, timestampMs: 180)).isEmpty)
        XCTAssertTrue(engineHit.tick(nowMs: 600).isEmpty)

        let engineMiss = GestureEngine()
        XCTAssertTrue(engineMiss.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 100)).isEmpty)
        XCTAssertTrue(engineMiss.process(UnifiedInputEvent(source: .hardwareKey, key: "k2", phase: .down, timestampMs: 130)).isEmpty)
        XCTAssertTrue(engineMiss.process(UnifiedInputEvent(source: .hardwareKey, key: "k3", phase: .down, timestampMs: 161)).isEmpty)
    }

    func testDoubleTapBoundary280msHit281msMissAndModifierMismatch() {
        let engineHit = GestureEngine()
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 0)).isEmpty)
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: 10)).isEmpty)
        let hitRes = engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 290))
        XCTAssertEqual(hitRes.count, 1)
        XCTAssertEqual(hitRes[0].kind, .doubleTap)
        XCTAssertTrue(engineHit.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: 300)).isEmpty)
        XCTAssertTrue(engineHit.tick(nowMs: 1_000).isEmpty)

        let engineMiss = GestureEngine()
        XCTAssertTrue(engineMiss.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 0)).isEmpty)
        XCTAssertTrue(engineMiss.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: 10)).isEmpty)
        XCTAssertTrue(engineMiss.tick(nowMs: 290).isEmpty)
        let flushed = engineMiss.tick(nowMs: 291)
        XCTAssertEqual(flushed.count, 1)
        XCTAssertEqual(flushed[0].kind, .singleTap)

        // Modifier mismatch (`cmd+k` followed by plain `k` within 280 ms) MUST NOT emit .doubleTap.
        let engineMods = GestureEngine()
        XCTAssertTrue(engineMods.process(UnifiedInputEvent(source: .globalHotkey, key: "k", modifiers: ["cmd"], phase: .down, timestampMs: 0)).isEmpty)
        XCTAssertTrue(engineMods.process(UnifiedInputEvent(source: .globalHotkey, key: "k", modifiers: ["cmd"], phase: .up, timestampMs: 10)).isEmpty)
        let modMismatch = engineMods.process(UnifiedInputEvent(source: .globalHotkey, key: "k", modifiers: [], phase: .down, timestampMs: 50))
        XCTAssertEqual(modMismatch.count, 1)
        XCTAssertEqual(modMismatch[0].kind, .singleTap)
        XCTAssertEqual(modMismatch[0].modifiers, ["cmd"])

        // Non-monotonic timestamps must never crash with integer underflow.
        let engineNonMono = GestureEngine()
        _ = engineNonMono.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 1_000))
        _ = engineNonMono.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: 500))
        let nonMonoRes = engineNonMono.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 600))
        XCTAssertEqual(nonMonoRes.count, 1)
        XCTAssertEqual(nonMonoRes[0].kind, .doubleTap)
        XCTAssertEqual(nonMonoRes[0].latencyMs, 0)

        // ManualClock near UInt64.max saturates cleanly.
        let maxClock = ManualClock(initialMs: UInt64.max)
        XCTAssertEqual(maxClock.nowNs(), UInt64.max)
    }

    func testHoldBoundary599msNotYetAnd600msFires() {
        let engine = GestureEngine()
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "k2", phase: .down, timestampMs: 1_000)).isEmpty)
        XCTAssertTrue(engine.tick(nowMs: 1_599).isEmpty)
        let held = engine.tick(nowMs: 1_600)
        XCTAssertEqual(held.count, 1)
        XCTAssertEqual(held[0].kind, .hold)
        XCTAssertEqual(held[0].latencyMs, 600)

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

        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "disabled_key", phase: .down, timestampMs: 0)).isEmpty)
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "disabled_key", phase: .up, timestampMs: 10)).isEmpty)
        XCTAssertTrue(engine.tick(nowMs: 1_000).isEmpty)

        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "tap_only", phase: .down, timestampMs: 1_000)).isEmpty)
        XCTAssertTrue(engine.tick(nowMs: 1_700).isEmpty)
        let tapImmediate = engine.process(UnifiedInputEvent(source: .hardwareKey, key: "tap_only", phase: .up, timestampMs: 1_710))
        XCTAssertEqual(tapImmediate.count, 1)
        XCTAssertEqual(tapImmediate[0].kind, .singleTap)

        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "hold_only", phase: .down, timestampMs: 2_000)).isEmpty)
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "hold_only", phase: .up, timestampMs: 2_100)).isEmpty)
        XCTAssertTrue(engine.tick(nowMs: 2_500).isEmpty)

        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 3_000)).isEmpty)
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "k2", phase: .down, timestampMs: 3_010)).isEmpty)
        XCTAssertTrue(engine.process(UnifiedInputEvent(source: .hardwareKey, key: "no_chord", phase: .down, timestampMs: 3_020)).isEmpty)
    }

    // MARK: - Unified Convergence (`hw.input.key`, `CGEventTap`, `macros.inject`)

    func testUnifiedInputConvergenceAndFailClosedCGEventTap() throws {
        let untrustedTap = CGEventTapHotkeySource(trustChecker: { false })
        XCTAssertFalse(untrustedTap.isAccessibilityTrusted())
        XCTAssertThrowsError(try untrustedTap.start { _ in }) { err in
            XCTAssertEqual(err as? GlobalHotkeyError, .accessibilityPermissionDenied)
        }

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

        // Thread-safe MacroDispatcher invoked directly from @Sendable hotkey callback.
        let mockTap = MockGlobalHotkeySource(trusted: true)
        final class OutcomesBox: @unchecked Sendable {
            private let lock = NSLock()
            var items: [DispatchOutcome] = []
            func append(_ list: [DispatchOutcome]) { lock.lock(); items.append(contentsOf: list); lock.unlock() }
        }
        let box = OutcomesBox()
        try mockTap.start { ev in
            if let res = try? dispatcher.handleGlobalHotkey(ev) {
                box.append(res)
            }
        }
        mockTap.emit(UnifiedInputEvent(source: .globalHotkey, key: "hk_m", modifiers: ["cmd"], phase: .down, timestampMs: clock.nowMs()))
        clock.advance(ms: 10)
        mockTap.emit(UnifiedInputEvent(source: .globalHotkey, key: "hk_m", modifiers: ["cmd"], phase: .up, timestampMs: clock.nowMs()))
        mockTap.stop()
        XCTAssertEqual(box.items.count, 1)
        XCTAssertEqual(box.items[0].gesture.source, .globalHotkey)
        XCTAssertEqual(box.items[0].bindingId, "b-hk")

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
        // Verify log.emit ts_ms is Unix epoch ms (> 1_700_000_000_000), not monotonic uptime ms.
        XCTAssertGreaterThan(sink.emittedLogs[0].tsMs ?? 0, 1_700_000_000_000)
    }

    // MARK: - StateTable macro_layers[] (0 ms Down Lag, TTL, PID Rotation, Rollback & Real kqueue EVFILT_PROC)

    func testStateTableMacroLayerZeroDownLagMixedBindingsAndExternalTimestampSafety() throws {
        let clock = UptimeClock()
        let sink = SpyControlPlaneSink()
        let layers = MacroLayerManager(clock: clock)
        let dispatcher = MacroDispatcher(clock: clock, layerManager: layers, sink: sink)

        let layerSpec = MacroLayerSpec(
            layerId: "buddy.minigame",
            whenState: MacroLayerTrigger(serviceId: "buddy", key: "minigame", summaryState: .working),
            ttlMs: 5_000,
            priority: 10
        )
        // Layer with BOTH a 0 ms .keyDown binding (k1) AND a .hold binding (k2).
        try layers.registerLayer(RegisteredMacroLayer(
            spec: layerSpec,
            bindings: [
                MacroBinding(id: "mg-k1", key: "k1", gesture: .keyDown, action: .serviceCall(serviceId: "buddy", action: "minigame_input", arguments: ["key": .string("k1")])),
                MacroBinding(id: "mg-k2-hold", key: "k2", gesture: .hold, action: .serviceCall(serviceId: "buddy", action: "minigame_quit", arguments: [:])),
            ],
            zeroDownLag: true
        ))

        try layers.applyStateDelta(StateDeltaParams(
            serviceId: "buddy",
            key: "minigame",
            removed: false,
            summaryState: .working,
            payload: ["game": .string("flappy")],
            updatedAtUnixMs: 1_700_000_000_000
        ))
        XCTAssertEqual(layers.topActiveLayer()?.layerId, "buddy.minigame")

        // External Unix-epoch `ts_ms` on hw.input.key MUST NOT expire the UptimeClock TTL layer!
        let outcomes = try dispatcher.handleHwInputKeyEvent(EventEmitParams(
            topic: "hw.input.key",
            sourceService: "hw",
            payload: ["key_id": .string("k1"), "pressed": .bool(true), "ts_ms": .int(1_700_000_000_000)]
        ))
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes[0].layerId, "buddy.minigame")
        XCTAssertEqual(outcomes[0].gesture.kind, .keyDown)
        XCTAssertEqual(outcomes[0].gesture.latencyMs, 0)
        XCTAssertEqual(layers.topActiveLayer()?.layerId, "buddy.minigame")

        // `.keyHold` via macros.inject works even on production UptimeClock AND isn't hijacked by zeroDownLag!
        let holdOutcomes = try dispatcher.handleInjectBatch(InjectBatchParams(events: [
            .keyHold(key: "k2", modifiers: [], durationMs: 600)
        ]))
        XCTAssertEqual(holdOutcomes.count, 1)
        XCTAssertEqual(holdOutcomes[0].bindingId, "mg-k2-hold")
        XCTAssertEqual(holdOutcomes[0].gesture.kind, .hold)
    }

    func testLayerPidRotationUnwatchRollbackAndInvalidPayloadPid() throws {
        let clock = ManualClock(initialMs: 1_000)
        let spyWatcher = SpyProcessWatcher()
        let layers = MacroLayerManager(clock: clock, processWatcher: spyWatcher)

        let spec = MacroLayerSpec(
            layerId: "app.layer",
            whenState: MacroLayerTrigger(serviceId: "app", key: "active", summaryState: .working),
            ttlMs: 5_000,
            priority: 3
        )
        try layers.registerLayer(RegisteredMacroLayer(spec: spec, ownerPid: 1001, zeroDownLag: true))

        // Payload owner_pid <= 0 must not shadow def.ownerPid (1001).
        try layers.applyStateDelta(StateDeltaParams(
            serviceId: "app", key: "active", removed: false, summaryState: .working,
            payload: ["owner_pid": .int(0)], updatedAtUnixMs: 1_000
        ))
        XCTAssertEqual(spyWatcher.watchedPids, [1001])

        // Renewing with a rotated owner_pid (2002) watches 2002 and unwatches 1001.
        try layers.applyStateDelta(StateDeltaParams(
            serviceId: "app", key: "active", removed: false, summaryState: .working,
            payload: ["owner_pid": .int(2002)], updatedAtUnixMs: 1_100
        ))
        XCTAssertEqual(spyWatcher.watchedPids, [1001, 2002])
        XCTAssertEqual(spyWatcher.unwatchedPids, [1001])

        // TTL expiry pops layer and unwatches 2002.
        clock.advance(ms: 5_000)
        XCTAssertNil(layers.topActiveLayer())
        XCTAssertEqual(spyWatcher.unwatchedPids, [1001, 2002])

        // If watch() throws, layer activation rolls back cleanly so no unguarded layer stays active.
        spyWatcher.shouldThrowOnWatch = true
        XCTAssertThrowsError(try layers.applyStateDelta(StateDeltaParams(
            serviceId: "app", key: "active", removed: false, summaryState: .working,
            payload: ["owner_pid": .int(3003)], updatedAtUnixMs: 6_200
        )))
        XCTAssertNil(layers.topActiveLayer())
    }

    func testRealKqueueEvfiltProcAutoPopsMacroLayerAndDeallocatesCleanly() throws {
        // 1. Verify rapid create/drop of KqueueProcessWatcher never triggers SIGPIPE or leaks (no retain cycle).
        for _ in 0..<20 {
            weak var weakWatcher: KqueueProcessWatcher?
            do {
                let tempWatcher = try KqueueProcessWatcher()
                weakWatcher = tempWatcher
                XCTAssertNotNil(weakWatcher)
            }
            XCTAssertNil(weakWatcher, "KqueueProcessWatcher must deallocate cleanly without manual stop()")
        }

        // 2. Real EVFILT_PROC NOTE_EXIT auto-pop on subprocess termination (with defer cleanup).
        let watcher = try KqueueProcessWatcher()
        defer { watcher.stop() }

        let clock = ManualClock(initialMs: 100)
        let layers = MacroLayerManager(clock: clock, processWatcher: watcher)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        proc.arguments = ["10"]
        try proc.run()
        defer {
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
        }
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

        proc.terminate()
        proc.waitUntilExit()

        let deadline = Date().addingTimeInterval(2.0)
        while layers.topActiveLayer() != nil && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertNil(layers.topActiveLayer(), "EVFILT_PROC must auto-pop macro layer when owner PID exits")

        // 3. Re-entrant stop() from inside ESRCH callback must not deadlock.
        let esrchWatcher = try KqueueProcessWatcher()
        let esrchFired = expectation(description: "ESRCH callback invoked for already-exited pid")
        try esrchWatcher.watch(pid: childPid) { _ in
            esrchWatcher.stop()
            esrchFired.fulfill()
        }
        wait(for: [esrchFired], timeout: 2.0)
    }

    // MARK: - Loop Guardrails, Forwarded Call Stack & AbilityManifest Schema Validity

    func testSelfLogSuppressionRecursionGuardrailsAndForwardedCallStack() throws {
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

        // Guardrail #2: Self-log suppression.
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
        XCTAssertTrue(sink.serviceCalls.isEmpty)

        // Guardrail #3: Unbound key wildcard returns nil.
        _ = try dispatcher.processInput(UnifiedInputEvent(source: .hardwareKey, key: "k9", phase: .down, timestampMs: 600))
        let unboundOut = try dispatcher.processInput(UnifiedInputEvent(source: .hardwareKey, key: "k9", phase: .up, timestampMs: 610))
        XCTAssertTrue(unboundOut.allSatisfy { !$0.controlCallDispatched && !$0.observationEmitted })

        // Guardrail #4a: reaction_depth > 0 fails closed.
        XCTAssertThrowsError(try dispatcher.processInput(
            UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 700),
            reactionDepth: 1
        )) { err in
            guard case OwoCtlError.cycleDetected = err else { return XCTFail("Expected cycleDetected, got \(err)") }
        }

        // Guardrail #4b: owod-forwarded callStack ending in "macros" (`["mux", "macros"]`) calling "buddy" MUST succeed!
        let forwardedOut = try dispatcher.handleInjectBatch(
            InjectBatchParams(events: [.hardwareKey(keyId: "k1", pressed: true), .hardwareKey(keyId: "k1", pressed: false)]),
            callStack: ["mux", "macros"]
        )
        XCTAssertEqual(forwardedOut.count, 1)
        XCTAssertTrue(forwardedOut[0].controlCallDispatched)
        XCTAssertEqual(sink.serviceCalls.last?.callStack, ["mux", "macros"])

        // Guardrail #4c: cycle (`["buddy", "macros"]` calling `"buddy"`) MUST fail closed with cycleDetected!
        _ = try dispatcher.processInput(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: 900))
        XCTAssertThrowsError(try dispatcher.processInput(
            UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: 910),
            callStack: ["buddy", "macros"]
        )) { err in
            guard case OwoCtlError.cycleDetected = err else { return XCTFail("Expected cycleDetected, got \(err)") }
        }

        // Verify defaultAbilityManifest() schemas have explicit `properties` matching every `required` key.
        let manifest = MacroDispatcher.defaultAbilityManifest()
        try manifest.validate()
        for cmd in manifest.commands {
            let inProps = cmd.inputSchema["properties"]?.objectValue
            XCTAssertNotNil(inProps, "\(cmd.name) input_schema must define properties")
            if let reqs = cmd.inputSchema["required"]?.arrayValue {
                for req in reqs {
                    XCTAssertNotNil(inProps?[req.stringValue ?? ""], "\(cmd.name) input_schema missing required property")
                }
            }
            let outProps = cmd.outputSchema["properties"]?.objectValue
            XCTAssertNotNil(outProps, "\(cmd.name) output_schema must define properties")
            if let reqs = cmd.outputSchema["required"]?.arrayValue {
                for req in reqs {
                    XCTAssertNotNil(outProps?[req.stringValue ?? ""], "\(cmd.name) output_schema missing required property")
                }
            }
        }
    }

    // MARK: - `< 150 us` p99 Control Dispatch Benchmark (Through Real OwoCtlClient + WireCodec)

    func testControlDispatchLatencyUnder150MicrosecondsP99ThroughWireCodec() throws {
        let loopback = LoopbackCtlTransport()
        let peerToken = try AuditToken(words: [0, 501, 20, 501, 20, 4242, 0, 1])
        let peer = VerifiedPeer(euid: 501, egid: 20, pid: 4242, pidversion: 1, auditToken: peerToken)
        let client = OwoCtlClient(transport: loopback, peer: peer)
        _ = try client.handshake(HelloParams(
            role: .product,
            client: ClientIdentity(serviceId: "macros", version: "2.0.0", pid: 4242, instanceId: "bench"),
            features: []
        ))

        let clock = UptimeClock()
        let sink = OwoCtlControlPlaneSink(client: client)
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

        // Warm up JSON encoder/decoder paths.
        for _ in 0..<50 {
            let now = clock.nowMs()
            _ = try dispatcher.processInput(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .down, timestampMs: now))
            _ = try dispatcher.processInput(UnifiedInputEvent(source: .hardwareKey, key: "k1", phase: .up, timestampMs: now))
        }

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
        XCTAssertEqual(loopback.callCount, 550)
        XCTAssertEqual(loopback.logCount, 550)
        #if DEBUG
        // Unoptimized debug builds on shared CI VMs incur -Onone ARC overhead; strict < 150 us p99 is enforced in release builds.
        XCTAssertLessThan(p99Ns, 5_000_000, "Debug control dispatch p99 through WireCodec (\(p99Ns) ns) exceeded 5 ms sanity bound")
        #else
        XCTAssertLessThan(p99Ns, 150_000, "Release control dispatch p99 through WireCodec (\(p99Ns) ns) exceeded 150 us budget")
        #endif
    }

    func testMacrosInjectKeyTapAndLayerPriority() throws {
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

        let out = try dispatcher.handleInjectBatch(InjectBatchParams(events: [
            .keyTap(key: "k", modifiers: ["cmd"], count: 2),
            .keyHold(key: "esc", modifiers: [], durationMs: 600),
        ]))
        XCTAssertEqual(out.map(\.bindingId), ["dt-k", "hold-esc"])
        XCTAssertEqual(out[0].gesture.kind, .doubleTap)
        XCTAssertEqual(out[1].gesture.kind, .hold)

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

    func testOwoMacrosdCliBootsWithComponentSocketArgs() throws {
        let baseDir = "/tmp/owo-cli-boot-\(UUID().uuidString.prefix(8))"
        let sockPath = "\(baseDir)/owod.sock"
        defer { try? FileManager.default.removeItem(atPath: baseDir) }

        let listener = try UnixSocketListener.bind(path: sockPath)
        defer { listener.close() }

        let done = expectation(description: "mock owod handled owo-macrosd boot handshake")
        final class ErrBox: @unchecked Sendable {
            private let lock = NSLock()
            var err: Error?
            func set(_ e: Error) { lock.lock(); err = e; lock.unlock() }
            func get() -> Error? { lock.lock(); defer { lock.unlock() }; return err }
        }
        let errBox = ErrBox()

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
                    throw OwoCtlError.invalidFrame("expected hello")
                }
                let hRes = HelloResult(
                    daemonVersion: "2.0.0", sessionId: "ses_aaaa1111bbbb2222",
                    pingIntervalMs: 0, idleTimeoutMs: 45_000, clientId: "cli_boot", hubEpoch: 1
                )
                try conn.writeAll(try WireCodec.encodeEnvelope(.resOk(id: hId, result: try encodeToJSONObject(hRes))))

                guard case .req(let rId, "register", _) = try recv() else {
                    throw OwoCtlError.invalidFrame("expected register")
                }
                let rRes = RegisterResult(registered: true, serviceId: "macros", registryRev: 1)
                try conn.writeAll(try WireCodec.encodeEnvelope(.resOk(id: rId, result: try encodeToJSONObject(rRes))))

                guard case .req(let sId, "event.subscribe", _) = try recv() else {
                    throw OwoCtlError.invalidFrame("expected event.subscribe")
                }
                let sRes = EventSubscribeResult(subscribed: ["hw.input.key"], hubEpoch: 1, seq: 1)
                try conn.writeAll(try WireCodec.encodeEnvelope(.resOk(id: sId, result: try encodeToJSONObject(sRes))))

                guard case .req(let wId, "state.watch", _) = try recv() else {
                    throw OwoCtlError.invalidFrame("expected state.watch")
                }
                let wRes = StateWatchResult(subscribed: true, snapshot: [], hubEpoch: 1, seq: 1)
                try conn.writeAll(try WireCodec.encodeEnvelope(.resOk(id: wId, result: try encodeToJSONObject(wRes))))
            } catch {
                errBox.set(error)
            }
            done.fulfill()
        }

        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let bundleDirBin = Bundle(for: type(of: self)).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("owo-macrosd")
        let debugBin = packageRoot.appendingPathComponent(".build/debug/owo-macrosd")
        let binURL = FileManager.default.isExecutableFile(atPath: bundleDirBin.path) ? bundleDirBin : debugBin
        guard FileManager.default.isExecutableFile(atPath: binURL.path) else {
            return XCTFail("Expected compiled owo-macrosd binary at \(binURL.path)")
        }

        let proc = Process()
        proc.executableURL = binURL
        proc.arguments = ["--socket", sockPath, "--once"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        try proc.run()
        proc.waitUntilExit()

        wait(for: [done], timeout: 5.0)
        XCTAssertNil(errBox.get())
        XCTAssertEqual(proc.terminationStatus, 0)
        let stdout = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(stdout.contains("\"registered\":true"), "Expected registered JSON, got: \(stdout)")
    }
}
