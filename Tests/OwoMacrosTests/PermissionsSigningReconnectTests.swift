import AppKit
import Foundation
import XCTest
@testable import OwoCtlSwift
@testable import OwoMacros
@testable import OwoMacrosUI

private final class MutableMockHotkeySource: GlobalHotkeySource, @unchecked Sendable {
    private let lock = NSLock()
    private var axTrusted: Bool
    private var imTrusted: Bool
    private var promptGrantsOnCall: Bool
    private(set) var promptCallCount = 0
    private(set) var startAttempts = 0
    private(set) var startedCount = 0
    private(set) var stopCount = 0

    init(axTrusted: Bool = false, imTrusted: Bool = false, promptGrantsOnCall: Bool = false) {
        self.axTrusted = axTrusted
        self.imTrusted = imTrusted
        self.promptGrantsOnCall = promptGrantsOnCall
    }

    func setAccessibilityTrusted(_ trusted: Bool) {
        lock.lock()
        axTrusted = trusted
        lock.unlock()
    }

    func isAccessibilityTrusted() -> Bool {
        lock.lock(); defer { lock.unlock() }; return axTrusted
    }

    func isInputMonitoringTrusted() -> Bool {
        lock.lock(); defer { lock.unlock() }; return imTrusted
    }

    func requestAccessibilityAccess() -> Bool {
        lock.lock()
        promptCallCount += 1
        if promptGrantsOnCall {
            axTrusted = true
        }
        let result = axTrusted
        lock.unlock()
        return result
    }

    func start(handler: @escaping @Sendable (UnifiedInputEvent) -> Void) throws {
        lock.lock()
        startAttempts += 1
        let ok = axTrusted
        if ok {
            startedCount += 1
        }
        lock.unlock()
        guard ok else {
            throw GlobalHotkeyError.accessibilityPermissionDenied
        }
    }

    func stop() {
        lock.lock()
        stopCount += 1
        lock.unlock()
    }

    func counts() -> (prompts: Int, attempts: Int, started: Int) {
        lock.lock(); defer { lock.unlock() }
        return (promptCallCount, startAttempts, startedCount)
    }
}

private final class MutableMockHidSource: HidKeypadSource, @unchecked Sendable {
    private let lock = NSLock()
    private var status: MacroPermissionStatus
    private var forceOpenDenied: Bool
    private var promptGrantsOnCall: Bool
    private(set) var promptCallCount = 0
    private(set) var startAttempts = 0
    private(set) var startedCount = 0

    init(
        status: MacroPermissionStatus = .denied,
        forceOpenDenied: Bool = false,
        promptGrantsOnCall: Bool = false
    ) {
        self.status = status
        self.forceOpenDenied = forceOpenDenied
        self.promptGrantsOnCall = promptGrantsOnCall
    }

    func setStatus(_ newStatus: MacroPermissionStatus, forceOpenDenied: Bool = false) {
        lock.lock()
        self.status = newStatus
        self.forceOpenDenied = forceOpenDenied
        lock.unlock()
    }

    func isInputMonitoringTrusted() -> Bool {
        lock.lock(); defer { lock.unlock() }; return status == .granted
    }

    func inputMonitoringAccessStatus() -> MacroPermissionStatus {
        lock.lock(); defer { lock.unlock() }; return status
    }

    func requestInputMonitoringAccess() -> Bool {
        lock.lock()
        promptCallCount += 1
        if promptGrantsOnCall {
            status = .granted
        }
        let ok = status == .granted
        lock.unlock()
        return ok
    }

    func connectedDevices() -> [HidDeviceInfo] { [] }
    func setSeizeWootingUwU(_ seize: Bool) {}

    func start(
        onEvent: @escaping @Sendable (UnifiedInputEvent) -> Void,
        onDevicesChanged: @escaping @Sendable ([HidDeviceInfo]) -> Void
    ) throws {
        lock.lock()
        startAttempts += 1
        let allow = (status == .granted && !forceOpenDenied)
        if allow {
            startedCount += 1
        }
        lock.unlock()
        guard allow else {
            throw HidKeypadError.inputMonitoringPermissionDenied
        }
    }

    func stop() {}

    func counts() -> (prompts: Int, attempts: Int, started: Int) {
        lock.lock(); defer { lock.unlock() }
        return (promptCallCount, startAttempts, startedCount)
    }
}

private final class ToggleableKeystrokeExecutor: MacroActionExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var trusted: Bool
    private var executedKeystrokes: [String] = []
    private var executedAutoPastes: [String] = []

    init(trusted: Bool) {
        self.trusted = trusted
    }

    func setTrusted(_ trusted: Bool) {
        lock.lock()
        self.trusted = trusted
        lock.unlock()
    }

    func executeShellCommand(
        command: String,
        args: [String],
        cwd: String?,
        completion: @escaping @Sendable (Result<Int32, Error>) -> Void
    ) {
        completion(.success(0))
    }

    func executeClipboardText(
        text: String,
        autoPaste: Bool,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        lock.lock()
        let ok = trusted
        if ok || !autoPaste {
            executedAutoPastes.append(text)
        }
        lock.unlock()
        if autoPaste && !ok {
            completion(.failure(GlobalHotkeyError.accessibilityPermissionDenied))
        } else {
            completion(.success(()))
        }
    }

    func executeKeystroke(
        key: String,
        modifiers: [String],
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        lock.lock()
        let ok = trusted
        if ok {
            executedKeystrokes.append(key)
        }
        lock.unlock()
        if ok {
            completion(.success(()))
        } else {
            completion(.failure(GlobalHotkeyError.accessibilityPermissionDenied))
        }
    }

    func repostKeystroke(
        key: String,
        modifiers: [String],
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        completion(.success(()))
    }

    func snapshot() -> (keystrokes: [String], autoPastes: [String]) {
        lock.lock(); defer { lock.unlock() }
        return (executedKeystrokes, executedAutoPastes)
    }
}

final class PermissionsSigningReconnectTests: XCTestCase {
    // MARK: - Shared Mock `owod` Handshake Helper

    private static func recvEnvelope(_ conn: UnixSocketStream) throws -> WireEnvelope {
        let hdr = try conn.readExact(count: FRAME_HEADER_LEN)
        let len = try WireCodec.validateJsonFrameHeader(WireCodec.readHeaderWord(hdr))
        return try WireCodec.decodePayload(try conn.readExact(count: len))
    }

    private static func sendEnvelope(_ conn: UnixSocketStream, _ env: WireEnvelope) throws {
        try conn.writeAll(try WireCodec.encodeEnvelope(env))
    }

    private static func performMockOwodHandshake(
        _ conn: UnixSocketStream,
        clientId: String,
        failOnDiscover: Bool = false,
        expectConfigGet: Bool = true
    ) throws {
        guard case .req(let hId, "hello", _) = try recvEnvelope(conn) else {
            throw OwoCtlError.invalidFrame("hello")
        }
        try sendEnvelope(conn, .resOk(id: hId, result: try encodeToJSONObject(HelloResult(
            daemonVersion: "2.0.0", sessionId: "ses_1111222233334444",
            pingIntervalMs: 0, idleTimeoutMs: 45_000, clientId: clientId, hubEpoch: 1
        ))))
        guard case .req(let rId, "service.register", _) = try recvEnvelope(conn) else {
            throw OwoCtlError.invalidFrame("service.register")
        }
        try sendEnvelope(conn, .resOk(id: rId, result: try encodeToJSONObject(RegisterResult(
            registered: true, serviceId: "macros", registryRev: 1
        ))))
        guard case .req(let pId, "state.publish", _) = try recvEnvelope(conn) else {
            throw OwoCtlError.invalidFrame("pause state.publish")
        }
        try sendEnvelope(conn, .resOk(id: pId, result: [:]))
        guard case .req(let permId, "state.publish", let permParams) = try recvEnvelope(conn),
              permParams["key"] == .string("permissions"),
              permParams["payload"]?.objectValue?["schema_version"] == .int(1)
        else {
            throw OwoCtlError.invalidFrame("permissions state.publish")
        }
        try sendEnvelope(conn, .resOk(id: permId, result: [:]))
        guard case .req(let sId, "events.subscribe", _) = try recvEnvelope(conn) else {
            throw OwoCtlError.invalidFrame("events.subscribe")
        }
        try sendEnvelope(conn, .resOk(id: sId, result: try encodeToJSONObject(EventSubscribeResult(
            subscribed: ["hw.input.key", "config.changed", "owo.theme.changed"], hubEpoch: 1, seq: 1
        ))))
        guard case .req(let wId, "state.watch", _) = try recvEnvelope(conn) else {
            throw OwoCtlError.invalidFrame("state.watch")
        }
        try sendEnvelope(conn, .resOk(id: wId, result: try encodeToJSONObject(StateWatchResult(
            subscribed: true, snapshot: [], hubEpoch: 1, seq: 1
        ))))
        guard case .req(let dId, "service.discover", _) = try recvEnvelope(conn) else {
            throw OwoCtlError.invalidFrame("service.discover")
        }
        if failOnDiscover {
            return
        }
        try sendEnvelope(conn, .resOk(id: dId, result: try encodeToJSONObject(ServiceDiscoverResult(products: []))))
        if expectConfigGet {
            guard case .req(let gId, "config.get", _) = try recvEnvelope(conn) else {
                throw OwoCtlError.invalidFrame("config.get")
            }
            try sendEnvelope(conn, .resOk(id: gId, result: ["config_rev": .int(1), "config": .object([:])]))
        }
    }

    // MARK: - 1. Persistent Auto-Rearming DaemonInputLoop (Zero-Restart & 0% Idle CPU Once Armed)

    func testDaemonInputLoopStaysAliveWhenDeniedAutoRearmsOnNotificationsAndStopsTimerOnceArmed() {
        let hotkey = MutableMockHotkeySource(axTrusted: false)
        let hid = MutableMockHidSource(status: .denied)
        let distCenter = NotificationCenter()
        let appCenter = NotificationCenter()

        final class EventCollector: @unchecked Sendable {
            private let lock = NSLock()
            var errors: [String] = []
            var transitions: [(Bool, Bool, Bool)] = []
            func addError(_ ev: String) { lock.lock(); errors.append(ev); lock.unlock() }
            func addTransition(_ ax: Bool, _ hid: Bool, _ restart: Bool) {
                lock.lock(); transitions.append((ax, hid, restart)); lock.unlock()
            }
            func snapshot() -> ([String], [(Bool, Bool, Bool)]) {
                lock.lock(); defer { lock.unlock() }; return (errors, transitions)
            }
        }
        let collector = EventCollector()
        let axArmedExp = expectation(description: "Accessibility re-armed via com.apple.accessibility.api")
        let allArmedExp = expectation(description: "Input Monitoring re-armed via didBecomeActive and timer stopped")

        let loop = DaemonInputLoop(
            hotkeySource: hotkey,
            hidSource: hid,
            rearmIntervalSec: 10.0, // Long timer proves notifications drive instant re-arm.
            distributedNotificationCenter: distCenter,
            appNotificationCenter: appCenter,
            onEvent: { _ in },
            onDevicesChanged: { _ in },
            onArmingStateChanged: { ax, im, restart in
                collector.addTransition(ax, im, restart)
                if ax && !im { axArmedExp.fulfill() }
                if ax && im && !restart { allArmedExp.fulfill() }
            },
            onError: { ev, _, _ in collector.addError(ev) }
        )
        loop.start()
        defer { loop.stop() }

        // Even with BOTH denied, the input loop MUST stay alive with the unarmed timer active.
        XCTAssertTrue(loop.isRunning, "DaemonInputLoop must not exit when both sources start denied")
        XCTAssertTrue(loop.isUnarmedTimerActive)
        XCTAssertEqual(loop.armingState.hotkeyArmed, false)
        XCTAssertEqual(loop.armingState.hidArmed, false)
        XCTAssertEqual(Set(collector.snapshot().0), ["accessibility_denied", "input_monitoring_denied"])

        // 1. Grant Accessibility and post synthetic com.apple.accessibility.api -> instant zero-restart re-arm.
        hotkey.setAccessibilityTrusted(true)
        distCenter.post(name: DaemonInputLoop.accessibilityNotificationName, object: nil)
        wait(for: [axArmedExp], timeout: 2.0)
        XCTAssertTrue(loop.armingState.hotkeyArmed)
        XCTAssertFalse(loop.armingState.hidArmed)
        XCTAssertTrue(loop.isUnarmedTimerActive, "timer remains active while HID is still unarmed")

        // 2. Grant Input Monitoring and post synthetic didBecomeActive -> HID arms and unarmed timer invalidates (0% idle CPU).
        hid.setStatus(.granted)
        appCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        wait(for: [allArmedExp], timeout: 2.0)
        XCTAssertTrue(loop.armingState.hotkeyArmed)
        XCTAssertTrue(loop.armingState.hidArmed)
        XCTAssertFalse(loop.armingState.hidRequiresRestart)
        XCTAssertFalse(loop.isUnarmedTimerActive, "unarmed timer must invalidate once all sources are armed")
        loop.stop()

        // 3. Live Accessibility revocation -> notification tears down dead tap and resumes unarmed timer, then re-grant re-arms.
        let revokedHotkey = MutableMockHotkeySource(axTrusted: true)
        let revokedDistCenter = NotificationCenter()
        let revokedExp = expectation(description: "Accessibility live revocation detected")
        let regrantedExp = expectation(description: "Accessibility re-granted after live revocation")
        let revokedLoop = DaemonInputLoop(
            hotkeySource: revokedHotkey,
            hidSource: nil,
            rearmIntervalSec: 10.0,
            distributedNotificationCenter: revokedDistCenter,
            appNotificationCenter: NotificationCenter(),
            onEvent: { _ in },
            onDevicesChanged: { _ in },
            onArmingStateChanged: { ax, _, _ in
                if !ax { revokedExp.fulfill() }
                else if revokedHotkey.counts().started >= 2 { regrantedExp.fulfill() }
            },
            onError: { _, _, _ in }
        )
        revokedLoop.start()
        defer { revokedLoop.stop() }
        XCTAssertTrue(revokedLoop.armingState.hotkeyArmed)
        revokedHotkey.setAccessibilityTrusted(false)
        revokedDistCenter.post(name: DaemonInputLoop.accessibilityNotificationName, object: nil)
        wait(for: [revokedExp], timeout: 2.0)
        XCTAssertFalse(revokedLoop.armingState.hotkeyArmed)
        XCTAssertTrue(revokedLoop.isUnarmedTimerActive)

        revokedHotkey.setAccessibilityTrusted(true)
        revokedDistCenter.post(name: DaemonInputLoop.accessibilityNotificationName, object: nil)
        wait(for: [regrantedExp], timeout: 2.0)
        XCTAssertTrue(revokedLoop.armingState.hotkeyArmed)
        XCTAssertFalse(revokedLoop.isUnarmedTimerActive)
    }

    func testDaemonInputLoopDetectsMacOS15CachedInputMonitoringDenialAsRequiresRestart() {
        let hotkey = MutableMockHotkeySource(axTrusted: true)
        // Simulates macOS 15: IOHIDCheckAccess reports .granted, yet IOHIDManagerOpen throws kIOReturnNotPermitted.
        let hid = MutableMockHidSource(status: .granted, forceOpenDenied: true)
        let restartExp = expectation(description: "requires_restart flagged on cached HID denial")

        let loop = DaemonInputLoop(
            hotkeySource: hotkey,
            hidSource: hid,
            rearmIntervalSec: 0.05,
            distributedNotificationCenter: NotificationCenter(),
            appNotificationCenter: NotificationCenter(),
            onEvent: { _ in },
            onDevicesChanged: { _ in },
            onArmingStateChanged: { ax, im, restart in
                if ax && !im && restart {
                    restartExp.fulfill()
                }
            },
            onError: { _, _, _ in }
        )
        loop.start()
        defer { loop.stop() }

        wait(for: [restartExp], timeout: 2.0)
        XCTAssertTrue(loop.armingState.hotkeyArmed)
        XCTAssertFalse(loop.armingState.hidArmed)
        XCTAssertTrue(loop.armingState.hidRequiresRestart)
        XCTAssertFalse(loop.isUnarmedTimerActive, "timer should stop spinning once restart is required")
    }

    // MARK: - 2. MacroPermissionCoordinator & macros.request_permission Tier 5 Parity

    func testRequestPermissionCoversAllModesAndSchemasWithoutRealTCCPopups() throws {
        let clock = ManualClock(initialMs: 10_000)
        let hotkey = MutableMockHotkeySource(axTrusted: false, promptGrantsOnCall: false)
        let hid = MutableMockHidSource(status: .notDetermined, promptGrantsOnCall: false)

        final class SpyState: @unchecked Sendable {
            private let lock = NSLock()
            var openedURLs: [String] = []
            var activations = 0
            var rearms = 0
            var snapshots: [MacroPermissionsSnapshot] = []
            func recordOpen(_ u: String) { lock.lock(); openedURLs.append(u); lock.unlock() }
            func recordActivate() { lock.lock(); activations += 1; lock.unlock() }
            func recordRearm() { lock.lock(); rearms += 1; lock.unlock() }
            func recordSnap(_ s: MacroPermissionsSnapshot) { lock.lock(); snapshots.append(s); lock.unlock() }
            func read() -> ([String], Int, Int, [MacroPermissionsSnapshot]) {
                lock.lock(); defer { lock.unlock() }; return (openedURLs, activations, rearms, snapshots)
            }
        }
        let spy = SpyState()
        let coordinator = MacroPermissionCoordinator(
            hotkeySource: hotkey,
            hidSource: hid,
            clock: clock,
            guiCapable: true,
            openSettingsURL: { url in spy.recordOpen(url); return true },
            activateAppBeforePrompt: { spy.recordActivate() },
            unixTimeProvider: { 1_700_000_000_000 },
            onRearmRequested: { spy.recordRearm() },
            onSnapshotChanged: { spy.recordSnap($0) }
        )

        let dispatcher = MacroDispatcher(clock: clock, sink: StandaloneControlPlaneSink())
        dispatcher.onRequestPermission = { perm, mode in
            coordinator.requestPermission(permission: perm, mode: mode)
        }
        dispatcher.permissionsSnapshotProvider = { coordinator.currentSnapshot() }

        // 1. Accessibility auto -> activates GUI app and calls injectable prompt.
        let axAuto = try dispatcher.handleServiceCall(
            action: "request_permission",
            arguments: ["permission": .string("accessibility"), "mode": .string("auto")]
        )
        XCTAssertEqual(axAuto["permission"], .string("accessibility"))
        XCTAssertEqual(axAuto["status"], .string("denied"))
        XCTAssertEqual(axAuto["action_taken"], .string("prompted"))
        XCTAssertEqual(axAuto["watching"], .bool(true))
        XCTAssertEqual(axAuto["requires_restart"], .bool(false))
        XCTAssertEqual(axAuto["settings_url"], .string(MacroPermissionId.accessibility.settingsURL))
        XCTAssertEqual(hotkey.counts().prompts, 1)

        // 2. Input Monitoring not_determined + auto -> calls injectable IOHIDRequestAccess.
        let hidUnknown = try dispatcher.handleServiceCall(
            action: "request_permission",
            arguments: ["permission": .string("input_monitoring"), "mode": .string("auto")]
        )
        XCTAssertEqual(hidUnknown["status"], .string("not_determined"))
        XCTAssertEqual(hidUnknown["action_taken"], .string("prompted"))
        XCTAssertEqual(hidUnknown["watching"], .bool(true))
        XCTAssertEqual(hid.counts().prompts, 1)

        // 3. Input Monitoring denied + auto -> opens Privacy_ListenEvent Settings instead of futile re-prompt.
        hid.setStatus(.denied)
        let hidDenied = try dispatcher.handleServiceCall(
            action: "request_permission",
            arguments: ["permission": .string("input_monitoring"), "mode": .string("auto")]
        )
        XCTAssertEqual(hidDenied["status"], .string("denied"))
        XCTAssertEqual(hidDenied["action_taken"], .string("opened_settings"))
        XCTAssertEqual(hid.counts().prompts, 1, "denied Input Monitoring must deep-link instead of re-prompting")
        XCTAssertEqual(spy.read().0, [MacroPermissionId.inputMonitoring.settingsURL])

        // 4. Grant Accessibility + recheck -> already_granted and watching clears.
        hotkey.setAccessibilityTrusted(true)
        let axGranted = try dispatcher.handleServiceCall(
            action: "request_permission",
            arguments: ["permission": .string("accessibility"), "mode": .string("recheck")]
        )
        XCTAssertEqual(axGranted["status"], .string("granted"))
        XCTAssertEqual(axGranted["action_taken"], .string("already_granted"))
        XCTAssertEqual(axGranted["watching"], .bool(false))

        // 5. mode: "open_settings" MUST open System Settings even when status == .granted (incl. requires_restart).
        let axOpenGranted = try dispatcher.handleServiceCall(
            action: "request_permission",
            arguments: ["permission": .string("accessibility"), "mode": .string("open_settings")]
        )
        XCTAssertEqual(axOpenGranted["status"], .string("granted"))
        XCTAssertEqual(axOpenGranted["action_taken"], .string("opened_settings"))
        XCTAssertEqual(axOpenGranted["watching"], .bool(false))
        XCTAssertEqual(spy.read().0.last, MacroPermissionId.accessibility.settingsURL)

        hid.setStatus(.granted)
        coordinator.updateHidRequiresRestart(true)
        let hidOpenRestart = try dispatcher.handleServiceCall(
            action: "request_permission",
            arguments: ["permission": .string("input_monitoring"), "mode": .string("open_settings")]
        )
        XCTAssertEqual(hidOpenRestart["status"], .string("granted"))
        XCTAssertEqual(hidOpenRestart["action_taken"], .string("opened_settings"))
        XCTAssertEqual(hidOpenRestart["requires_restart"], .bool(true))
        XCTAssertEqual(hidOpenRestart["watching"], .bool(true))

        // 6. Headless guiCapable == false MUST NEVER invoke OS TCC prompt APIs or openSettingsURL.
        let headlessAx = MutableMockHotkeySource(axTrusted: false)
        let headlessHid = MutableMockHidSource(status: .notDetermined)
        let headlessCoord = MacroPermissionCoordinator(
            hotkeySource: headlessAx,
            hidSource: headlessHid,
            clock: clock,
            guiCapable: false
        )
        let headlessAxRes = headlessCoord.requestPermission(permission: .accessibility, mode: .auto)
        let headlessHidRes = headlessCoord.requestPermission(permission: .inputMonitoring, mode: .auto)
        XCTAssertEqual(headlessAxRes.actionTaken, "settings_url_returned")
        XCTAssertEqual(headlessHidRes.actionTaken, "settings_url_returned")
        XCTAssertEqual(headlessAx.counts().prompts, 0, "headless mode must never pop Accessibility prompt")
        XCTAssertEqual(headlessHid.counts().prompts, 0, "headless mode must never pop Input Monitoring prompt")
        XCTAssertEqual(headlessCoord.currentSnapshot().item(for: .accessibility)?.canPrompt, false)
        XCTAssertEqual(headlessCoord.currentSnapshot().item(for: .inputMonitoring)?.canPrompt, false)

        // 7. Invalid permission/mode fail closed with invalidParams.
        XCTAssertThrowsError(try dispatcher.handleServiceCall(
            action: "request_permission",
            arguments: ["permission": .string("camera")]
        ))
        XCTAssertThrowsError(try dispatcher.handleServiceCall(
            action: "request_permission",
            arguments: ["permission": .string("accessibility"), "mode": .string("bogus")]
        ))

        // 8. Snapshot conforms to schema_version: 1 and missingItems respects item.required.
        hid.setStatus(.denied)
        coordinator.updateHidRequiresRestart(false)
        let snap = coordinator.currentSnapshot()
        XCTAssertEqual(snap.schemaVersion, 1)
        XCTAssertEqual(snap.serviceId, "macros")
        XCTAssertEqual(snap.guiCapable, true)
        XCTAssertEqual(snap.items.map(\.id), ["accessibility", "input_monitoring"])
        XCTAssertEqual(snap.summaryState, .alert)

        let optionalHidSnap = MacroPermissionsSnapshot.make(
            accessibilityTrusted: true,
            inputMonitoringStatus: .denied,
            guiCapable: true,
            inputMonitoringRequired: false
        )
        XCTAssertEqual(optionalHidSnap.summaryState, .idle)
        XCTAssertTrue(optionalHidSnap.missingItems.isEmpty)
    }

    // MARK: - 3. Action-Time Guards: 15s Pending Retry TTL & capture_start

    func testActionTimeSendKeystrokeAndAutoPasteRetryWithin15sTTLAndExpireAfter15s() throws {
        let clock = ManualClock(initialMs: 1_000)
        let executor = ToggleableKeystrokeExecutor(trusted: false)
        final class TestState: @unchecked Sendable {
            private let lock = NSLock()
            var trusted = false
            var requiredCalls: [MacroPermissionId] = []
            func setTrusted(_ val: Bool) { lock.lock(); trusted = val; lock.unlock() }
            func isTrusted() -> Bool { lock.lock(); defer { lock.unlock() }; return trusted }
            func appendRequired(_ p: MacroPermissionId) { lock.lock(); requiredCalls.append(p); lock.unlock() }
            func snapshotRequired() -> [MacroPermissionId] { lock.lock(); defer { lock.unlock() }; return requiredCalls }
        }
        let state = TestState()

        let keystrokeBinding = MacroBinding(
            id: "send-enter",
            name: "Enter",
            key: "c",
            gesture: .singleTap,
            action: .sendKeystroke(key: "return", modifiers: [])
        )
        let pasteBinding = MacroBinding(
            id: "paste-sig",
            name: "Paste",
            key: "v",
            gesture: .singleTap,
            action: .clipboardText(text: "hello", autoPaste: true)
        )
        let dispatcher = MacroDispatcher(
            clock: clock,
            baseBindings: [keystrokeBinding, pasteBinding],
            sink: StandaloneControlPlaneSink(),
            actionExecutor: executor
        )
        dispatcher.trustStatusProvider = { (accessibility: state.isTrusted(), inputMonitoring: true) }
        dispatcher.onPermissionRequired = { perm in state.appendRequired(perm) }

        // Fire both actions while Accessibility is denied -> queued + permission prompt triggered.
        _ = try dispatcher.triggerBinding(id: "send-enter")
        _ = try dispatcher.triggerBinding(id: "paste-sig")
        XCTAssertEqual(dispatcher.pendingPermissionRetryCount, 2)
        XCTAssertEqual(state.snapshotRequired(), [.accessibility, .accessibility])
        XCTAssertEqual(executor.snapshot().keystrokes, [])
        XCTAssertEqual(executor.snapshot().autoPastes, [])

        // Grant Accessibility 5 seconds later (within 15s TTL): paused dispatcher MUST NOT replay yet.
        clock.advance(ms: 5_000)
        state.setTrusted(true)
        executor.setTrusted(true)
        dispatcher.setPaused(true)
        _ = try dispatcher.tick()
        XCTAssertEqual(dispatcher.pendingPermissionRetryCount, 2, "paused dispatcher must not replay pending retries")
        XCTAssertEqual(executor.snapshot().keystrokes, [])

        // Unpause -> tick replays both once.
        dispatcher.setPaused(false)
        _ = try dispatcher.tick()
        XCTAssertEqual(dispatcher.pendingPermissionRetryCount, 0)
        XCTAssertEqual(executor.snapshot().keystrokes, ["return"])
        XCTAssertEqual(executor.snapshot().autoPastes, ["hello"])

        // If a replayed retry still fails with accessibilityPermissionDenied, it MUST NOT re-enqueue infinitely.
        state.setTrusted(false)
        executor.setTrusted(false)
        _ = try dispatcher.triggerBinding(id: "send-enter")
        XCTAssertEqual(dispatcher.pendingPermissionRetryCount, 1)
        state.setTrusted(true) // provider says trusted, executor still denies
        _ = try dispatcher.tick()
        XCTAssertEqual(dispatcher.pendingPermissionRetryCount, 0, "failed replay must not re-enqueue")

        // Deny again, trigger, advance past 15s TTL -> expired action MUST NOT replay when granted later.
        state.setTrusted(false)
        executor.setTrusted(false)
        _ = try dispatcher.triggerBinding(id: "send-enter")
        XCTAssertEqual(dispatcher.pendingPermissionRetryCount, 1)
        clock.advance(ms: MacroDispatcher.pendingPermissionActionTTLMs + 1)
        state.setTrusted(true)
        executor.setTrusted(true)
        _ = try dispatcher.tick()
        XCTAssertEqual(dispatcher.pendingPermissionRetryCount, 0)
        XCTAssertEqual(executor.snapshot().keystrokes, ["return"], "expired pending action must not replay")
    }

    func testCaptureStartTriggersPermissionGuardWhenAccessibilityMissing() throws {
        let clock = ManualClock(initialMs: 1_000)
        final class ReqBox: @unchecked Sendable {
            private let lock = NSLock()
            var items: [MacroPermissionId] = []
            func append(_ p: MacroPermissionId) { lock.lock(); items.append(p); lock.unlock() }
            func snapshot() -> [MacroPermissionId] { lock.lock(); defer { lock.unlock() }; return items }
        }
        let requested = ReqBox()
        let dispatcher = MacroDispatcher(clock: clock, sink: StandaloneControlPlaneSink())
        dispatcher.trustStatusProvider = { (accessibility: false, inputMonitoring: true) }
        dispatcher.onPermissionRequired = { requested.append($0) }

        let res = try dispatcher.handleServiceCall(action: "capture_start", arguments: ["timeout_ms": .int(3_000)])
        XCTAssertEqual(res["active"], .bool(true))
        XCTAssertEqual(requested.snapshot(), [.accessibility])
    }

    // MARK: - 4. Studio UI Missing-Permission Banner & Tier 5 Parity Wiring

    @MainActor
    func testStudioBannerVisibilityAndRequestPermissionRoutingThroughControlPlane() async throws {
        let dispatcher = MacroDispatcher(clock: ManualClock(), sink: StandaloneControlPlaneSink())
        var capturedCalls: [ServiceCallParams] = []
        let vm = MacrosStudioViewModel(
            dispatcher: dispatcher,
            isSyncedToOwod: true,
            controlCall: { call in
                capturedCalls.append(call)
                return [
                    "permission": call.arguments["permission"] ?? .string("accessibility"),
                    "status": .string("denied"),
                    "action_taken": .string("prompted"),
                    "watching": .bool(true),
                    "requires_restart": .bool(false),
                    "settings_url": .string(MacroPermissionId.accessibility.settingsURL),
                ]
            },
            onOpenSystemSettings: { _ in },
            onRevealVault: { _ in }
        )

        let controller = MacrosStudioWindowController(viewModel: vm)
        XCTAssertTrue(vm.showMissingPermissionBanner)
        XCTAssertTrue(controller.hasMissingPermissionBanner)
        XCTAssertTrue(controller.missingPermissionBannerText.contains("Accessibility"))

        // Connected Studio routes Allow / Settings strictly through service.call("macros", "request_permission").
        XCTAssertTrue(vm.requestPermission(.accessibility, mode: .auto))
        await vm.pendingCommand?.value
        XCTAssertTrue(vm.requestPermission(.inputMonitoring, mode: .openSettings))
        await vm.pendingCommand?.value
        XCTAssertEqual(capturedCalls.map(\.action), ["request_permission", "request_permission"])
        XCTAssertEqual(capturedCalls[0].arguments["permission"], .string("accessibility"))
        XCTAssertEqual(capturedCalls[0].arguments["mode"], .string("auto"))
        XCTAssertEqual(capturedCalls[1].arguments["permission"], .string("input_monitoring"))
        XCTAssertEqual(capturedCalls[1].arguments["mode"], .string("open_settings"))

        // When Accessibility is denied AND Input Monitoring requires restart, banner text must match primary (Accessibility).
        vm.applyPermissions(MacroPermissionsSnapshot.make(
            accessibilityTrusted: false,
            inputMonitoringStatus: .granted,
            guiCapable: true,
            inputMonitoringRequiresRestart: true
        ))
        XCTAssertTrue(controller.hasMissingPermissionBanner)
        XCTAssertTrue(controller.missingPermissionBannerText.contains("Accessibility"))

        // When only Input Monitoring requires restart, banner surfaces the restart notice.
        vm.applyPermissions(MacroPermissionsSnapshot.make(
            accessibilityTrusted: true,
            inputMonitoringStatus: .granted,
            guiCapable: true,
            inputMonitoringRequiresRestart: true
        ))
        XCTAssertTrue(controller.hasMissingPermissionBanner)
        XCTAssertTrue(controller.missingPermissionBannerText.contains("restart"))

        // All granted without restart clears the banner automatically.
        vm.applyPermissions(MacroPermissionsSnapshot.make(
            accessibilityTrusted: true,
            inputMonitoringStatus: .granted,
            guiCapable: true,
            inputMonitoringRequiresRestart: false
        ))
        XCTAssertFalse(vm.showMissingPermissionBanner)
        XCTAssertFalse(controller.hasMissingPermissionBanner)
    }

    // MARK: - 5. Reconnect Fixes: Half-Open Cleanup, service_call_reply_error Recovery & Dir/Wake Hooks

    func testPartialConnectDiscoverErrorDoesNotLeakActiveClientAndRecoversOnReconnect() throws {
        let baseDir = "/tmp/owo-rec-partial-\(UUID().uuidString.prefix(8))"
        let sockPath = "\(baseDir)/owod.sock"
        defer { try? FileManager.default.removeItem(atPath: baseDir) }

        let listener = try UnixSocketListener.bind(path: sockPath)
        defer { listener.close() }

        final class Control: @unchecked Sendable {
            private let lock = NSLock()
            var keepRunning = true
            var connStates: [Bool] = []
            var errors: [String] = []
            func stop() { lock.lock(); keepRunning = false; lock.unlock() }
            func shouldRun() -> Bool { lock.lock(); defer { lock.unlock() }; return keepRunning }
            func recordConn(_ c: Bool) { lock.lock(); connStates.append(c); lock.unlock() }
            func recordErr(_ e: String) { lock.lock(); errors.append(e); lock.unlock() }
            func snapshot() -> ([Bool], [String]) { lock.lock(); defer { lock.unlock() }; return (connStates, errors) }
        }
        let control = Control()
        let bridge = MacroDaemonRuntimeBridge()
        let secondConnected = expectation(description: "recovered cleanly after partial connect error")
        bridge.onConnectionChanged = { connected in
            control.recordConn(connected)
            if connected { secondConnected.fulfill() }
        }

        final class ServerErrBox: @unchecked Sendable {
            private let lock = NSLock()
            var err: Error?
            func set(_ e: Error) { lock.lock(); err = e; lock.unlock() }
            func get() -> Error? { lock.lock(); defer { lock.unlock() }; return err }
        }
        let serverErr = ServerErrBox()
        let serverDone = expectation(description: "server served broken attempt 1 and healthy attempt 2")

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let conn1 = try listener.acceptVerified(timeoutMs: 3_000)
                try Self.performMockOwodHandshake(conn1, clientId: "cli_p", failOnDiscover: true)
                conn1.close()

                let conn2 = try listener.acceptVerified(timeoutMs: 4_000)
                defer { conn2.close() }
                try Self.performMockOwodHandshake(conn2, clientId: "cli_p", failOnDiscover: false)
                try Self.sendEnvelope(conn2, .req(id: 99, method: "service.call", params: [
                    "service_id": .string("macros"),
                    "action": .string("status"),
                    "arguments": .object([:]),
                ]))
                guard case .resOk(let replyId, _) = try Self.recvEnvelope(conn2), replyId == 99 else {
                    throw OwoCtlError.invalidFrame("expected status reply on recovered session")
                }
            } catch {
                serverErr.set(error)
            }
            serverDone.fulfill()
        }

        let runnerDone = expectation(description: "runner exited cleanly")
        DispatchQueue.global(qos: .userInitiated).async {
            let code = MacroDaemonRunner.run(
                socketPath: sockPath,
                once: false,
                hotkeySource: MutableMockHotkeySource(axTrusted: true),
                standaloneFallback: true,
                reconnectOnDisconnect: true,
                distributedNotificationCenter: NotificationCenter(),
                appNotificationCenter: NotificationCenter(),
                wakeNotificationCenter: NotificationCenter(),
                runtimeBridge: bridge,
                shouldContinue: { control.shouldRun() },
                onError: { ev, _, _ in control.recordErr(ev) }
            )
            XCTAssertEqual(code, 0)
            runnerDone.fulfill()
        }

        wait(for: [secondConnected, serverDone], timeout: 6.0)
        control.stop()
        wait(for: [runnerDone], timeout: 3.0)

        XCTAssertNil(serverErr.get())
        let (conns, errs) = control.snapshot()
        XCTAssertTrue(errs.contains("standalone_fallback"))
        XCTAssertEqual(
            Array(conns.prefix(2)),
            [false, true],
            "initial partial failure must demote to false before clean true on attempt 2"
        )
    }

    func testServiceCallReplyErrorDemotesAndReconnectsInsteadOfExiting() throws {
        let baseDir = "/tmp/owo-rec-reply-\(UUID().uuidString.prefix(8))"
        let sockPath = "\(baseDir)/owod.sock"
        defer { try? FileManager.default.removeItem(atPath: baseDir) }

        let listener = try UnixSocketListener.bind(path: sockPath)
        defer { listener.close() }

        final class Control: @unchecked Sendable {
            private let lock = NSLock()
            var keepRunning = true
            var errors: [String] = []
            func stop() { lock.lock(); keepRunning = false; lock.unlock() }
            func shouldRun() -> Bool { lock.lock(); defer { lock.unlock() }; return keepRunning }
            func recordErr(_ e: String) { lock.lock(); errors.append(e); lock.unlock() }
            func allErrors() -> [String] { lock.lock(); defer { lock.unlock() }; return errors }
        }
        let control = Control()
        let reconnectedAfterReplyErr = expectation(description: "reconnected after service_call_reply_error")
        let serverDone = expectation(description: "mock server completed both sessions")
        final class ErrBox: @unchecked Sendable {
            private let lock = NSLock()
            var err: Error?
            func set(_ e: Error) { lock.lock(); err = e; lock.unlock() }
            func get() -> Error? { lock.lock(); defer { lock.unlock() }; return err }
        }
        let errBox = ErrBox()

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                // Session 1: send service.call("set_paused") and close immediately so reply/publish write hits EPIPE/EOF.
                let conn1 = try listener.acceptVerified(timeoutMs: 3_000)
                try Self.performMockOwodHandshake(conn1, clientId: "cli_r", expectConfigGet: false)
                try Self.sendEnvelope(conn1, .req(id: 7, method: "service.call", params: [
                    "service_id": .string("macros"),
                    "action": .string("set_paused"),
                    "arguments": .object(["paused": .bool(true)]),
                ]))
                conn1.close()

                // Session 2: daemon MUST still be alive and reconnect cleanly!
                let conn2 = try listener.acceptVerified(timeoutMs: 4_000)
                defer { conn2.close() }
                try Self.performMockOwodHandshake(conn2, clientId: "cli_r", expectConfigGet: true)
                reconnectedAfterReplyErr.fulfill()
            } catch {
                errBox.set(error)
            }
            serverDone.fulfill()
        }

        let runnerDone = expectation(description: "runner exited after stop")
        DispatchQueue.global(qos: .userInitiated).async {
            let code = MacroDaemonRunner.run(
                socketPath: sockPath,
                once: false,
                hotkeySource: MutableMockHotkeySource(axTrusted: true),
                standaloneFallback: true,
                reconnectOnDisconnect: true,
                distributedNotificationCenter: NotificationCenter(),
                appNotificationCenter: NotificationCenter(),
                wakeNotificationCenter: NotificationCenter(),
                shouldContinue: { control.shouldRun() },
                onError: { ev, _, _ in control.recordErr(ev) }
            )
            XCTAssertEqual(code, 0)
            runnerDone.fulfill()
        }

        wait(for: [reconnectedAfterReplyErr, serverDone], timeout: 6.0)
        control.stop()
        wait(for: [runnerDone], timeout: 3.0)

        XCTAssertNil(errBox.get())
        XCTAssertTrue(control.allErrors().contains("service_call_reply_error"))
    }

    func testSocketDirWatcherAndWakeNotificationAccelerateReconnect() throws {
        let baseDir = "/tmp/owo-rec-wake-\(UUID().uuidString.prefix(8))"
        let sockPath = "\(baseDir)/owod.sock"
        try FileManager.default.createDirectory(atPath: baseDir, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(baseDir, 0o700), 0)
        defer { try? FileManager.default.removeItem(atPath: baseDir) }

        let dirFired = expectation(description: "SocketDirWatcher observed initial directory change")
        let recreatedDirFired = expectation(description: "SocketDirWatcher survived directory delete + recreate at same path")
        final class EventCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var stage = 0
            func record(onFirst: () -> Void, onAfterRecreate: () -> Void) {
                lock.lock()
                let current = stage
                if current == 0 { stage = 1 }
                else if current == 2 { stage = 3 }
                lock.unlock()
                if current == 0 { onFirst() }
                else if current == 2 { onAfterRecreate() }
            }
            func armRecreateStage() {
                lock.lock(); stage = 2; lock.unlock()
            }
        }
        let counter = EventCounter()
        let watcher = SocketDirWatcher(socketPath: sockPath) {
            counter.record(
                onFirst: { dirFired.fulfill() },
                onAfterRecreate: { recreatedDirFired.fulfill() }
            )
        }
        watcher.start()
        defer { watcher.stop() }

        let probeFile = "\(baseDir)/probe"
        try Data("ok".utf8).write(to: URL(fileURLWithPath: probeFile))
        wait(for: [dirFired], timeout: 2.0)

        // Delete and recreate the exact directory path (new inode) -> watcher must reopen and observe new writes!
        try FileManager.default.removeItem(atPath: baseDir)
        try FileManager.default.createDirectory(atPath: baseDir, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(baseDir, 0o700), 0)
        usleep(100_000)
        counter.armRecreateStage()
        try Data("ok2".utf8).write(to: URL(fileURLWithPath: "\(baseDir)/probe2"))
        wait(for: [recreatedDirFired], timeout: 2.0)

        // End-to-end wake notification triggers prompt reconnect in MacroDaemonRunner.
        let wakeCenter = NotificationCenter()
        final class Control: @unchecked Sendable {
            private let lock = NSLock()
            var keepRunning = true
            func stop() { lock.lock(); keepRunning = false; lock.unlock() }
            func shouldRun() -> Bool { lock.lock(); defer { lock.unlock() }; return keepRunning }
        }
        let control = Control()
        let bridge = MacroDaemonRuntimeBridge()
        let bootedOffline = expectation(description: "booted in standalone")
        bootedOffline.assertForOverFulfill = false
        let wokeConnected = expectation(description: "reconnected quickly after wake + socket appearance")
        wokeConnected.assertForOverFulfill = false
        bridge.onConnectionChanged = { connected in
            if !connected { bootedOffline.fulfill() }
            else { wokeConnected.fulfill() }
        }

        let runnerDone = expectation(description: "runner stopped")
        DispatchQueue.global(qos: .userInitiated).async {
            let code = MacroDaemonRunner.run(
                socketPath: sockPath,
                once: false,
                hotkeySource: MutableMockHotkeySource(axTrusted: true),
                standaloneFallback: true,
                reconnectOnDisconnect: true,
                distributedNotificationCenter: NotificationCenter(),
                appNotificationCenter: NotificationCenter(),
                wakeNotificationCenter: wakeCenter,
                runtimeBridge: bridge,
                shouldContinue: { control.shouldRun() },
                onError: { _, _, _ in }
            )
            XCTAssertEqual(code, 0)
            runnerDone.fulfill()
        }

        wait(for: [bootedOffline], timeout: 3.0)
        usleep(400_000)
        let listener = try UnixSocketListener.bind(path: sockPath)
        defer { listener.close() }

        final class ErrBox: @unchecked Sendable {
            private let lock = NSLock()
            var err: Error?
            func set(_ e: Error) { lock.lock(); err = e; lock.unlock() }
            func get() -> Error? { lock.lock(); defer { lock.unlock() }; return err }
        }
        let serverErr = ErrBox()
        let serverDone = expectation(description: "server accepted wake-accelerated reconnect")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let conn = try listener.acceptVerified(timeoutMs: 3_000)
                defer { conn.close() }
                try Self.performMockOwodHandshake(conn, clientId: "cli_w", expectConfigGet: true)
            } catch {
                serverErr.set(error)
            }
            serverDone.fulfill()
        }

        wakeCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        wait(for: [wokeConnected, serverDone], timeout: 3.0)
        control.stop()
        wait(for: [runnerDone], timeout: 3.0)
        XCTAssertNil(serverErr.get())
    }

    func testDoctorReportExplicitlyReportsInputMonitoringTrustedAndStatus() {
        let axYes = MutableMockHotkeySource(axTrusted: true)
        let hidUnknown = MutableMockHidSource(status: .notDetermined)
        let reportUnknown = MacroDaemonRunner.doctorReport(
            hotkeySource: axYes,
            hidSource: hidUnknown,
            socketPath: "/tmp/owod.sock",
            verifySocket: { _ in true }
        )
        XCTAssertEqual(reportUnknown["ok"], .bool(false))
        XCTAssertEqual(reportUnknown["status"], .string("input_monitoring_denied"))
        XCTAssertEqual(reportUnknown["accessibility_trusted"], .bool(true))
        XCTAssertEqual(reportUnknown["input_monitoring_trusted"], .bool(false))
        XCTAssertEqual(reportUnknown["input_monitoring_status"], .string("not_determined"))
        XCTAssertEqual(reportUnknown["permissions"]?.objectValue?["schema_version"], .int(1))

        let hidGranted = MutableMockHidSource(status: .granted)
        let reportOk = MacroDaemonRunner.doctorReport(
            hotkeySource: axYes,
            hidSource: hidGranted,
            socketPath: "/tmp/owod.sock",
            verifySocket: { _ in true }
        )
        XCTAssertEqual(reportOk["ok"], .bool(true))
        XCTAssertEqual(reportOk["status"], .string("ok"))
        XCTAssertEqual(reportOk["input_monitoring_trusted"], .bool(true))
        XCTAssertEqual(reportOk["input_monitoring_status"], .string("granted"))
    }

    // MARK: - 6. bundle-app.sh Unified Signing Contract & Info.plist Metadata

    func testPackagingInfoPlistHasNonEmptyMicrophoneUsageDescription() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let plistURL = repoRoot.appendingPathComponent("Packaging/Info.plist")
        let plistData = try Data(contentsOf: plistURL)
        let plist = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        )
        let usageDescription = try XCTUnwrap(
            plist["NSMicrophoneUsageDescription"] as? String,
            "Packaging/Info.plist must declare NSMicrophoneUsageDescription so macOS TCC prompts instead of aborting mic-recording shell macros"
        )
        XCTAssertFalse(
            usageDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "NSMicrophoneUsageDescription must not be empty"
        )

        let entitlementsURL = repoRoot.appendingPathComponent("Packaging/OwOMacros.entitlements")
        let entitlementsData = try Data(contentsOf: entitlementsURL)
        let entitlements = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: entitlementsData, format: nil) as? [String: Any]
        )
        XCTAssertEqual(
            entitlements["com.apple.security.device.audio-input"] as? Bool,
            true,
            "Packaging/OwOMacros.entitlements must enable com.apple.security.device.audio-input for Hardened Runtime TCC microphone prompts"
        )
    }

    func testBundleAppScriptEnforcesSignOrderCanonicalIdUnifiedDRAndNoSignMode() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let scriptPath = repoRoot.appendingPathComponent("scripts/bundle-app.sh").path
        let tmpRoot = URL(fileURLWithPath: "/private/tmp/owo-bundle-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: tmpRoot) }

        let fakeBin = tmpRoot.appendingPathComponent("owo-macrosd")
        try "#!/bin/sh\nexit 0\n".write(to: fakeBin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.path)

        func runBundle(args: [String], env: [String: String]) throws -> (Int32, String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [scriptPath] + args
            p.environment = env
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            try p.run()
            p.waitUntilExit()
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return (p.terminationStatus, out)
        }

        // 1. --no-sign builds valid bundle with NSHighResolutionCapable = true, NSMicrophoneUsageDescription, and canonical CFBundleIdentifier.
        let (noSignRc, noSignOut) = try runBundle(
            args: ["--no-sign", fakeBin.path, tmpRoot.path],
            env: ["PATH": "/usr/bin:/bin"]
        )
        XCTAssertEqual(noSignRc, 0, noSignOut)
        XCTAssertTrue(noSignOut.contains("Skipped codesigning (--no-sign)"), noSignOut)
        let plistURL = tmpRoot.appendingPathComponent("OwO Macros.app/Contents/Info.plist")
        let plistData = try Data(contentsOf: plistURL)
        let plist = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        )
        XCTAssertEqual(plist["CFBundleIdentifier"] as? String, "dev.owo.macrosd")
        XCTAssertEqual(plist["NSHighResolutionCapable"] as? Bool, true)
        XCTAssertFalse(
            ((plist["NSMicrophoneUsageDescription"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        )

        // 2. Developer ID dry-run: --sign strictly precedes --options runtime, includes --timestamp, -i dev.owo.macrosd, unified Dev<->Prod DR.
        let (devIdRc, devIdOut) = try runBundle(
            args: ["--dry-run-sign", fakeBin.path, tmpRoot.path],
            env: [
                "PATH": "/usr/bin:/bin",
                "OWO_CODESIGN_IDENTITY": "Developer ID Application: Example Corp (TEAM123456)",
                "OWO_TEAM_ID": "TEAM123456",
            ]
        )
        XCTAssertEqual(devIdRc, 0, devIdOut)
        let signRange = try XCTUnwrap(devIdOut.range(of: "[--sign]"))
        let runtimeRange = try XCTUnwrap(devIdOut.range(of: "[--options] [runtime]"))
        XCTAssertLessThan(signRange.lowerBound, runtimeRange.lowerBound, "--sign MUST come before --options runtime")
        XCTAssertTrue(devIdOut.contains("[--timestamp]"), devIdOut)
        XCTAssertTrue(devIdOut.contains("[--entitlements] [\(repoRoot.appendingPathComponent("Packaging/OwOMacros.entitlements").path)]"), devIdOut)
        XCTAssertTrue(devIdOut.contains("[-i] [dev.owo.macrosd]"), devIdOut)
        XCTAssertTrue(devIdOut.contains("certificate leaf[subject.OU] = \"TEAM123456\""), devIdOut)
        XCTAssertTrue(devIdOut.contains("1.2.840.113635.100.6.2.6") && devIdOut.contains("1.2.840.113635.100.6.1.13"), devIdOut)
        XCTAssertTrue(devIdOut.contains("1.2.840.113635.100.6.2.1") && devIdOut.contains("1.2.840.113635.100.6.1.2"), devIdOut)

        // 3. Apple Development dry-run: uses --timestamp=none and the exact same unified Dev<->Prod DR.
        let (appleDevRc, appleDevOut) = try runBundle(
            args: ["--dry-run-sign", fakeBin.path, tmpRoot.path],
            env: [
                "PATH": "/usr/bin:/bin",
                "OWO_CODESIGN_IDENTITY": "Apple Development: Example Dev (TEAM123456)",
                "OWO_TEAM_ID": "TEAM123456",
            ]
        )
        XCTAssertEqual(appleDevRc, 0, appleDevOut)
        XCTAssertTrue(appleDevOut.contains("[--timestamp=none]"), appleDevOut)
        XCTAssertTrue(appleDevOut.contains("[--entitlements] [\(repoRoot.appendingPathComponent("Packaging/OwOMacros.entitlements").path)]"), appleDevOut)
        XCTAssertTrue(appleDevOut.contains("[-i] [dev.owo.macrosd]"), appleDevOut)
        XCTAssertTrue(appleDevOut.contains("1.2.840.113635.100.6.2.6") && appleDevOut.contains("1.2.840.113635.100.6.2.1"), appleDevOut)

        // 4. Fail-closed: refuses silent ad-hoc "-" signing when --no-sign is omitted.
        let (adhocRc, adhocOut) = try runBundle(
            args: [fakeBin.path, tmpRoot.path],
            env: [
                "PATH": "/usr/bin:/bin",
                "OWO_CODESIGN_IDENTITY": "-",
                "OWO_TEAM_ID": "TEAM123456",
            ]
        )
        XCTAssertNotEqual(adhocRc, 0, "ad-hoc signing must fail closed without --no-sign")
        XCTAssertTrue(adhocOut.contains("refusing ad-hoc"), adhocOut)

        // 5. Fail-closed: rejects malformed OWO_TEAM_ID (injection / invalid length).
        let (badTeamRc, badTeamOut) = try runBundle(
            args: ["--dry-run-sign", fakeBin.path, tmpRoot.path],
            env: [
                "PATH": "/usr/bin:/bin",
                "OWO_CODESIGN_IDENTITY": "Developer ID Application: Example Corp (TEAM123456)",
                "OWO_TEAM_ID": "BAD\"INJECT",
            ]
        )
        XCTAssertNotEqual(badTeamRc, 0, "malformed OWO_TEAM_ID must fail closed")
        XCTAssertTrue(badTeamOut.contains("10-character alphanumeric"), badTeamOut)
    }

    func testHeadlessLoadBindingsStripsLegacyCmdOButPreservesCustomizedSameIdBinding() throws {
        let root = URL(fileURLWithPath: "/private/tmp/owo-headless-mig-\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let vault = MacroVault(directoryURL: root.appendingPathComponent("products/macros", isDirectory: true))

        let stockLegacy = MacroBinding(
            id: "global_cmd_o_compare_wispr",
            name: "Compare Wispr start (⌘O ×2)",
            trigger: KeybindTrigger(scope: .global, key: "o", modifiers: ["cmd"], gesture: .doubleTap),
            action: .shellScript("echo old")
        )
        let editedSameId = MacroBinding(
            id: "global_cmd_o_compare_wispr_stop",
            name: "User Rebound Compare",
            trigger: KeybindTrigger(scope: .global, key: "f18", modifiers: ["cmd", "shift"], gesture: .singleTap),
            action: .shellScript("echo custom")
        )
        try vault.saveBindings([])
        let encoder = JSONEncoder()
        let v2Data = try encoder.encode(MacroVaultDocument(
            schemaVersion: 2,
            bindings: [stockLegacy, editedSameId]
        ))
        try v2Data.write(to: vault.macrosFileURL)

        let loaded = try XCTUnwrap(try vault.loadBindings())
        XCTAssertEqual(loaded, [editedSameId], "headless loadBindings must strip stock Cmd+O hijack while preserving user-rebound keys")
    }
}
