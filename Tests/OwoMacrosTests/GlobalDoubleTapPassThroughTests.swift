import Foundation
import XCTest
@testable import OwoCtlSwift
@testable import OwoMacros

private final class PassThroughSink: ControlPlaneSink, @unchecked Sendable {
    let clientId: String? = "cli_pass_through_test"

    func emitObservationLog(_ params: LogEmitParams) throws {}

    func invokeServiceCall(_ params: ServiceCallParams) throws -> [String: JSONValue] {
        ["ok": .bool(true)]
    }
}

private final class RepostSpyExecutor: MacroActionExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var reposted: [(key: String, modifiers: [String])] = []
    private var shellCommands: [(command: String, args: [String])] = []
    private let shellResult: Result<Int32, Error>

    init(shellResult: Result<Int32, Error> = .success(0)) {
        self.shellResult = shellResult
    }

    func executeShellCommand(
        command: String,
        args: [String],
        cwd: String?,
        completion: @escaping @Sendable (Result<Int32, Error>) -> Void
    ) {
        lock.lock()
        shellCommands.append((command, args))
        lock.unlock()
        completion(shellResult)
    }

    func executeClipboardText(
        text: String,
        autoPaste: Bool,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        completion(.success(()))
    }

    func executeKeystroke(
        key: String,
        modifiers: [String],
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        completion(.success(()))
    }

    func repostKeystroke(
        key: String,
        modifiers: [String],
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        lock.lock()
        reposted.append((key, modifiers))
        lock.unlock()
        completion(.success(()))
    }

    func repostedKeys() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return reposted.map { "\($0.modifiers.sorted().joined(separator: "+"))+\($0.key)" }
    }

    func shellCommandCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return shellCommands.count
    }

    func shellScripts() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return shellCommands.compactMap { $0.args.last }
    }
}

private struct FakeLaunchError: Error {}

private final class LockedSwallowSets: @unchecked Sendable {
    private let lock = NSLock()
    private var sets: [Set<GlobalShortcutMatch>] = []

    func append(_ set: Set<GlobalShortcutMatch>) {
        lock.lock()
        sets.append(set)
        lock.unlock()
    }

    func snapshot() -> [Set<GlobalShortcutMatch>] {
        lock.lock()
        defer { lock.unlock() }
        return sets
    }
}

final class GlobalDoubleTapPassThroughTests: XCTestCase {
    private let doubleTapWindowMs = DEFAULT_DOUBLE_TAP_WINDOW_MS

    private func makeDispatcher(executor: RepostSpyExecutor) -> MacroDispatcher {
        MacroDispatcher(
            clock: ManualClock(),
            baseBindings: MacroDispatcher.defaultCompareWisprBindings(),
            sink: PassThroughSink(),
            actionExecutor: executor
        )
    }

    private func press(
        _ dispatcher: MacroDispatcher,
        key: String,
        modifiers: Set<String>,
        downMs: UInt64,
        upMs: UInt64
    ) throws {
        _ = try dispatcher.processInput(
            UnifiedInputEvent(source: .globalHotkey, key: key, modifiers: modifiers, phase: .down, timestampMs: downMs)
        )
        _ = try dispatcher.processInput(
            UnifiedInputEvent(source: .globalHotkey, key: key, modifiers: modifiers, phase: .up, timestampMs: upMs)
        )
    }

    func testSingleCommandOWithNoActiveRunRepostsExactlyOneCommandOAfterTheWindow() throws {
        let executor = RepostSpyExecutor(shellResult: .success(MacroDispatcher.passThroughExitCode))
        let dispatcher = makeDispatcher(executor: executor)

        try press(dispatcher, key: "o", modifiers: ["cmd"], downMs: 0, upMs: 40)
        _ = try dispatcher.tick(atMs: 40 + doubleTapWindowMs)
        XCTAssertEqual(executor.shellCommandCount(), 0, "must wait the whole double-tap window")
        XCTAssertEqual(executor.repostedKeys(), [])

        _ = try dispatcher.tick(atMs: 40 + doubleTapWindowMs + 1)
        _ = try dispatcher.tick(atMs: 5_000)
        XCTAssertEqual(executor.shellScripts(), [try stopScript()])
        XCTAssertEqual(executor.repostedKeys(), ["cmd+o"])
    }

    func testSingleCommandOWithAnActiveRunStopsItAndRepostsNothing() throws {
        let executor = RepostSpyExecutor(shellResult: .success(0))
        let dispatcher = makeDispatcher(executor: executor)

        try press(dispatcher, key: "o", modifiers: ["cmd"], downMs: 0, upMs: 40)
        _ = try dispatcher.tick(atMs: 5_000)

        XCTAssertEqual(executor.shellScripts(), [try stopScript()])
        XCTAssertEqual(executor.repostedKeys(), [])
    }

    func testSingleCommandOWhoseCheckCannotLaunchRepostsExactlyOneCommandO() throws {
        let executor = RepostSpyExecutor(shellResult: .failure(FakeLaunchError()))
        let dispatcher = makeDispatcher(executor: executor)

        try press(dispatcher, key: "o", modifiers: ["cmd"], downMs: 0, upMs: 40)
        _ = try dispatcher.tick(atMs: 5_000)

        XCTAssertEqual(executor.repostedKeys(), ["cmd+o"])
    }

    func testGlobalSingleTapScriptFailingWithOtherExitCodesKeepsTheKey() throws {
        let executor = RepostSpyExecutor(shellResult: .success(1))
        let dispatcher = makeDispatcher(executor: executor)

        try press(dispatcher, key: "o", modifiers: ["cmd"], downMs: 0, upMs: 40)
        _ = try dispatcher.tick(atMs: 5_000)

        XCTAssertEqual(executor.shellCommandCount(), 1)
        XCTAssertEqual(executor.repostedKeys(), [], "only the pass-through exit code gives the key back")
    }

    func testDoubleCommandORunsStartOnceEvenWhenItExitsWithThePassThroughCode() throws {
        let executor = RepostSpyExecutor(shellResult: .success(MacroDispatcher.passThroughExitCode))
        let dispatcher = makeDispatcher(executor: executor)

        try press(dispatcher, key: "o", modifiers: ["cmd"], downMs: 0, upMs: 40)
        try press(dispatcher, key: "o", modifiers: ["cmd"], downMs: 150, upMs: 190)
        _ = try dispatcher.tick(atMs: 5_000)

        XCTAssertEqual(executor.shellScripts(), [try startScript()])
        XCTAssertEqual(executor.repostedKeys(), [])
    }

    func testDoubleCommandORepostsNothingAndFiresTheActionOnce() throws {
        let executor = RepostSpyExecutor()
        let dispatcher = makeDispatcher(executor: executor)

        try press(dispatcher, key: "o", modifiers: ["cmd"], downMs: 0, upMs: 40)
        try press(dispatcher, key: "o", modifiers: ["cmd"], downMs: 150, upMs: 190)
        _ = try dispatcher.tick(atMs: 5_000)

        XCTAssertEqual(executor.repostedKeys(), [])
        XCTAssertEqual(executor.shellCommandCount(), 1)
    }

    func testLongCommandOPressRepostsExactlyOneCommandO() throws {
        let executor = RepostSpyExecutor()
        let dispatcher = makeDispatcher(executor: executor)

        _ = try dispatcher.processInput(
            UnifiedInputEvent(source: .globalHotkey, key: "o", modifiers: ["cmd"], phase: .down, timestampMs: 0)
        )
        _ = try dispatcher.tick(atMs: DEFAULT_HOLD_THRESHOLD_MS)
        XCTAssertEqual(executor.repostedKeys(), ["cmd+o"])

        // Key repeat while held, then release: still one re-post.
        _ = try dispatcher.processInput(
            UnifiedInputEvent(source: .globalHotkey, key: "o", modifiers: ["cmd"], phase: .down, timestampMs: 700)
        )
        _ = try dispatcher.processInput(
            UnifiedInputEvent(source: .globalHotkey, key: "o", modifiers: ["cmd"], phase: .up, timestampMs: 900)
        )
        _ = try dispatcher.tick(atMs: 5_000)
        XCTAssertEqual(executor.repostedKeys(), ["cmd+o"])
        XCTAssertEqual(executor.shellCommandCount(), 0)
    }

    func testPauseStopsSwallowingSoCommandOReachesTheAppAtOnce() throws {
        let dispatcher = makeDispatcher(executor: RepostSpyExecutor())
        let commandO = GlobalShortcutMatch(key: "o", modifiers: ["cmd"])
        let pushedSets = LockedSwallowSets()
        dispatcher.onBindingsChanged = { [weak dispatcher] _ in
            pushedSets.append(dispatcher?.globalSwallowedShortcuts() ?? [])
        }

        dispatcher.setPaused(true)
        XCTAssertEqual(dispatcher.globalSwallowedShortcuts(), [])
        dispatcher.setPaused(true)
        dispatcher.setPaused(false)
        XCTAssertEqual(dispatcher.globalSwallowedShortcuts(), [commandO])
        XCTAssertEqual(pushedSets.snapshot(), [[], [commandO]], "the tap hears each pause change once")
    }

    func testUnboundKeysAreNeverSwallowedOrReposted() throws {
        let executor = RepostSpyExecutor()
        let dispatcher = makeDispatcher(executor: executor)
        let tap = CGEventTapHotkeySource(trustChecker: { false }, inputMonitoringChecker: { false })
        tap.updateSwallowedShortcuts(dispatcher.globalSwallowedShortcuts())

        XCTAssertTrue(tap.shouldSwallow(key: "o", modifiers: ["cmd"]))
        XCTAssertFalse(tap.shouldSwallow(key: "o", modifiers: []), "plain o reaches the app at once")
        XCTAssertFalse(tap.shouldSwallow(key: "o", modifiers: ["cmd", "shift"]))

        try press(dispatcher, key: "o", modifiers: [], downMs: 0, upMs: 40)
        try press(dispatcher, key: "o", modifiers: ["cmd", "shift"], downMs: 100, upMs: 140)
        _ = try dispatcher.tick(atMs: 5_000)
        XCTAssertEqual(executor.repostedKeys(), [])
    }

    func testFirstRunSeedIncludesTheCompareWisprBindingButResetUwUDoesNot() throws {
        let root = URL(fileURLWithPath: "/private/tmp/owo-compare-seed-\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let vault = MacroVault(directoryURL: root.appendingPathComponent("products/macros", isDirectory: true))

        let seeded = try vault.loadOrSeedDefaultBindings()
        XCTAssertEqual(Array(seeded.suffix(2)), MacroDispatcher.defaultCompareWisprBindings())
        XCTAssertFalse(MacroDispatcher.defaultWootingUwUBindings().contains { $0.id.hasPrefix("global_cmd_o_compare_wispr") })

        let stopBinding = try XCTUnwrap(MacroDispatcher.defaultCompareWisprBindings().last)
        XCTAssertEqual(stopBinding.id, "global_cmd_o_compare_wispr_stop")
        XCTAssertEqual(stopBinding.trigger?.scope, .global)
        XCTAssertEqual(stopBinding.key, "o")
        XCTAssertEqual(stopBinding.modifiers, ["cmd"])
        XCTAssertEqual(stopBinding.gesture, .singleTap)

        let binding = MacroDispatcher.defaultCompareWisprBinding()
        XCTAssertEqual(binding.trigger?.scope, .global)
        XCTAssertEqual(binding.key, "o")
        XCTAssertEqual(binding.modifiers, ["cmd"])
        XCTAssertEqual(binding.gesture, .doubleTap)
        XCTAssertTrue(
            binding.action.editableShellText?.contains("\(doubleTapWindowMs) ms") == true,
            "the script describes the single-press delay"
        )
    }

    // MARK: - compare-wispr resolution

    private func startScript() throws -> String {
        try XCTUnwrap(MacroDispatcher.defaultCompareWisprBinding().action.editableShellText)
    }

    private func stopScript() throws -> String {
        try XCTUnwrap(MacroDispatcher.defaultCompareWisprBindings().last?.action.editableShellText)
    }

    private func runCompareWisprScript(
        _ script: String? = nil,
        environment: [String: String]
    ) throws -> (status: Int32, output: String) {
        let script = try script ?? startScript()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-fc", script]
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func writeExecutable(_ url: URL, body: String) throws {
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func testMissingCompareWisprShowsAClearNoticeAndExitsNonZero() throws {
        let root = URL(fileURLWithPath: "/private/tmp/owo-compare-missing-\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try writeExecutable(bin.appendingPathComponent("osascript"), body: "echo \"notice: $*\"")

        let result = try runCompareWisprScript(environment: ["HOME": root.path, "PATH": "\(bin.path):/usr/bin:/bin"])

        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.output.contains("notice:"), result.output)
        XCTAssertTrue(result.output.contains("compare-wispr is not installed"), result.output)
    }

    func testConfiguredCompareWisprPathRunsStart() throws {
        let root = URL(fileURLWithPath: "/private/tmp/owo-compare-found-\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fakeCompareWispr = root.appendingPathComponent("compare-wispr")
        try writeExecutable(fakeCompareWispr, body: "echo \"ran $*\"")

        let result = try runCompareWisprScript(environment: [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin",
            "OWO_COMPARE_WISPR": fakeCompareWispr.path,
        ])

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "ran start\n")
    }

    // MARK: - single ⌘O stop check

    /// A fake compare-wispr whose `status` runs `statusBody`; every call is echoed.
    private func makeStopCheckSandbox(prefix: String, statusBody: String) throws -> (root: URL, environment: [String: String]) {
        let root = URL(fileURLWithPath: "/private/tmp/owo-compare-\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try writeExecutable(bin.appendingPathComponent("osascript"), body: "echo \"notice: $*\"")
        try writeExecutable(bin.appendingPathComponent("logger"), body: "echo \"logged: $*\"")
        let fakeCompareWispr = bin.appendingPathComponent("compare-wispr")
        try writeExecutable(fakeCompareWispr, body: "echo \"ran $1\"\nif [ \"$1\" = status ]; then \(statusBody); fi")
        // macOS checks a new executable on its first run (~150 ms), past the 100 ms status budget.
        let warmUp = Process()
        warmUp.executableURL = fakeCompareWispr
        warmUp.arguments = ["warm-up"]
        warmUp.standardOutput = FileHandle.nullDevice
        try warmUp.run()
        warmUp.waitUntilExit()
        return (root, ["HOME": root.path, "PATH": "\(bin.path):/usr/bin:/bin"])
    }

    func testStopCheckWithAnActiveRunRunsStopAndKeepsTheKey() throws {
        let sandbox = try makeStopCheckSandbox(prefix: "active", statusBody: "exit 0")
        addTeardownBlock { try FileManager.default.removeItem(at: sandbox.root) }

        let result = try runCompareWisprScript(try stopScript(), environment: sandbox.environment)

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "ran stop\n", "status output is discarded")
    }

    func testStopCheckWithNoRunPassesTheKeyThroughQuietly() throws {
        let sandbox = try makeStopCheckSandbox(prefix: "idle", statusBody: "exit 3")
        addTeardownBlock { try FileManager.default.removeItem(at: sandbox.root) }

        let result = try runCompareWisprScript(try stopScript(), environment: sandbox.environment)

        XCTAssertEqual(result.status, MacroDispatcher.passThroughExitCode)
        XCTAssertEqual(result.output, "")
    }

    func testStopCheckThatHangsPassesTheKeyThroughWithinTheBudget() throws {
        let sandbox = try makeStopCheckSandbox(prefix: "hang", statusBody: "sleep 5; exit 0")
        addTeardownBlock { try FileManager.default.removeItem(at: sandbox.root) }

        let started = Date()
        let result = try runCompareWisprScript(try stopScript(), environment: sandbox.environment)

        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "the status watchdog caps the wait")
        XCTAssertEqual(result.status, MacroDispatcher.passThroughExitCode)
        XCTAssertFalse(result.output.contains("ran stop"), result.output)
        XCTAssertTrue(result.output.contains("logged:"), result.output)
    }

    func testStopCheckThatErrorsPassesTheKeyThroughAndLogsANotice() throws {
        let sandbox = try makeStopCheckSandbox(prefix: "error", statusBody: "exit 2")
        addTeardownBlock { try FileManager.default.removeItem(at: sandbox.root) }

        let result = try runCompareWisprScript(try stopScript(), environment: sandbox.environment)

        XCTAssertEqual(result.status, MacroDispatcher.passThroughExitCode)
        XCTAssertFalse(result.output.contains("ran stop"), result.output)
        XCTAssertTrue(result.output.contains("logged:"), result.output)
    }

    func testStopCheckWithoutCompareWisprPassesTheKeyThroughWithoutANotification() throws {
        let sandbox = try makeStopCheckSandbox(prefix: "absent", statusBody: "exit 0")
        addTeardownBlock { try FileManager.default.removeItem(at: sandbox.root) }
        try FileManager.default.removeItem(at: sandbox.root.appendingPathComponent("bin/compare-wispr"))

        let result = try runCompareWisprScript(try stopScript(), environment: sandbox.environment)

        XCTAssertEqual(result.status, MacroDispatcher.passThroughExitCode)
        XCTAssertFalse(result.output.contains("notice:"), "every ⌘O must not pop a notification")
        XCTAssertTrue(result.output.contains("logged:"), result.output)
    }

    // MARK: - existing installs

    private func writeVersionOneMacrosFile(_ vault: MacroVault, bindings: [MacroBinding]) throws {
        try vault.saveBindings(bindings)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(MacroVaultDocument(schemaVersion: 1, bindings: bindings))
        // Non-atomic write rewrites in place, so the vault's 0600 file keeps its mode.
        try data.write(to: vault.macrosFileURL)
    }

    func testVersionOneMacrosFileGainsTheCompareBindingsOnceAndKeepsEverythingElse() throws {
        let root = URL(fileURLWithPath: "/private/tmp/owo-compare-migrate-\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let vault = MacroVault(directoryURL: root.appendingPathComponent("products/macros", isDirectory: true))
        let custom = MacroBinding(id: "user-key", key: "f18", gesture: .singleTap, action: .observeOnly(label: "custom"))
        let oldToggle = MacroBinding(
            id: "global_cmd_o_compare_wispr",
            name: "Compare Wispr (⌘O ×2)",
            trigger: KeybindTrigger(scope: .global, key: "o", modifiers: ["cmd"], gesture: .doubleTap),
            action: .shellScript("exec compare-wispr toggle")
        )
        let userBindings = MacroDispatcher.defaultWootingUwUBindings() + [custom, oldToggle]
        try writeVersionOneMacrosFile(vault, bindings: userBindings)

        let migrated = try vault.loadOrSeedDefaultBindings()

        let expected = MacroDispatcher.defaultWootingUwUBindings() + [custom] + MacroDispatcher.defaultCompareWisprBindings()
        XCTAssertEqual(migrated.map(\.id), expected.map(\.id))
        XCTAssertEqual(migrated, expected, "an old toggle binding becomes start")
        XCTAssertEqual(try vault.loadOrSeedDefaultBindings(), expected, "saved, and stable on the next load")

        // A user who deletes the binding after the migration keeps it deleted.
        try vault.saveBindings([custom])
        XCTAssertEqual(try vault.loadOrSeedDefaultBindings(), [custom])
    }
}
