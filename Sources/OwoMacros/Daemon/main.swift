import Darwin
import Foundation
import OwoCtlSwift
import OwoMacros

private final class SelfCheckSink: ControlPlaneSink {
    let clientId: String? = "cli_selfcheck"
    var logs: [LogEmitParams] = []
    var calls: [ServiceCallParams] = []

    func emitObservationLog(_ params: LogEmitParams) throws {
        logs.append(params)
    }

    func invokeServiceCall(_ params: ServiceCallParams) throws -> [String: JSONValue] {
        calls.append(params)
        return ["ok": .bool(true)]
    }
}

private func printJSON(_ value: [String: JSONValue], toStderr: Bool = false) {
    MacroDaemonRunner.printJSON(value, toStderr: toStderr)
}

private func redactHomePath(_ path: String) -> String {
    if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty, path.hasPrefix(home) {
        return "~" + path.dropFirst(home.count)
    }
    return path
}

/// Expands `${OWO_HOME}` and leading `~` in CLI socket arguments (since `launchd` does not shell-expand).
private func expandSocketArg(_ raw: String) -> String {
    let env = ProcessInfo.processInfo.environment
    let home = env["HOME"] ?? ""
    let owoHome = env["OWO_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? (home.isEmpty ? ".owo" : "\(home)/.owo")
    var expanded = raw.replacingOccurrences(of: "${OWO_HOME}", with: owoHome)
    if expanded.hasPrefix("~/") && !home.isEmpty {
        expanded = home + expanded.dropFirst(1)
    }
    return expanded
}

private func runValidateManifest(path: String) -> Int32 {
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let manifest = try ComponentManifest.loadAndValidate(data: data)
        printJSON([
            "ok": .bool(true),
            "service_id": .string(manifest.serviceId),
            "version": .string(manifest.version),
            "schema_version": .int(Int64(manifest.schemaVersion)),
        ])
        return 0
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
            "code": .string(ErrorCode.invalidParams.rawValue),
            "error": .string("\(error)"),
        ], toStderr: true)
        return 1
    }
}

private func runDoctor() -> Int32 {
    let hotkey = CGEventTapHotkeySource()
    let hid = IOHIDManagerKeypadSource()
    let accessibilityTrusted = hotkey.isAccessibilityTrusted()
    let inputMonitoringTrusted = hid.isInputMonitoringTrusted()
    let socketPath = try? resolveSocketPath()
    var socketReady = false
    if let socketPath {
        socketReady = (try? verifySocketFile(socketPath)) != nil
    }
    let healthy = accessibilityTrusted && socketReady
    let status = healthy ? "ok" : (!socketReady ? "owod_unreachable" : "accessibility_denied")
    printJSON([
        "ok": .bool(healthy),
        "status": .string(status),
        "service_id": .string(MacroDispatcher.canonicalServiceId),
        "accessibility_trusted": .bool(accessibilityTrusted),
        "input_monitoring_trusted": .bool(inputMonitoringTrusted),
        "socket_path": socketPath.map { .string(redactHomePath($0)) } ?? .null,
        "socket_verified": .bool(socketReady),
    ])
    return 0
}

private func runSelfCheck() -> Int32 {
    do {
        let clock = ManualClock(initialMs: 1_000)
        let sink = SelfCheckSink()
        let binding = MacroBinding(
            id: "chord-3",
            key: "k1+k2+k3",
            gesture: .chord(keys: ["k1", "k2", "k3"]),
            action: .serviceCall(serviceId: "buddy", action: "minigame_start", arguments: [:])
        )
        let dispatcher = MacroDispatcher(clock: clock, baseBindings: [binding], sink: sink)
        let batch = InjectBatchParams(events: [
            .hardwareKey(keyId: "k1", pressed: true),
            .advanceMs(ms: 20),
            .hardwareKey(keyId: "k2", pressed: true),
            .advanceMs(ms: 40),
            .hardwareKey(keyId: "k3", pressed: true),
        ])
        let outcomes = try dispatcher.handleInjectBatch(batch)
        let manifest = MacroDispatcher.defaultAbilityManifest()
        try manifest.validate()

        guard outcomes.count == 1,
            outcomes[0].controlCallDispatched,
            outcomes[0].observationEmitted,
            sink.calls.count == 1,
            sink.logs.count == 1,
            sink.logs[0].message == "macro.fired"
        else {
            printJSON([
                "ok": .bool(false),
                "error": .string("self-check assertion failed"),
            ], toStderr: true)
            return 1
        }

        printJSON([
            "ok": .bool(true),
            "service_id": .string(MacroDispatcher.canonicalServiceId),
            "commands": .int(Int64(manifest.commands.count)),
            "chord_dispatched": .bool(true),
            "log_message": .string(sink.logs[0].message),
        ])
        return 0
    } catch {
        printJSON([
            "ok": .bool(false),
            "error": .string("\(error)"),
        ], toStderr: true)
        return 1
    }
}

/// Runs the live `owo-macrosd` daemon connected to `owod.sock` over `0600` `AF_UNIX`,
/// falling back cleanly to standalone LKG mode when `owod.sock` is absent.
private func runDaemon(socketArg: String?, once: Bool) -> Int32 {
    do {
        let resolvedPath = try socketArg.map(expandSocketArg) ?? resolveSocketPath()
        return MacroDaemonRunner.run(
            socketPath: resolvedPath,
            once: once,
            hidSource: once ? nil : IOHIDManagerKeypadSource(),
            vault: MacroVault(),
            standaloneFallback: !once
        )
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

private func runMain() -> Int32 {
    // Defense-in-depth: ignore SIGPIPE so closed Unix sockets/pipes return EPIPE instead of terminating.
    Darwin.signal(SIGPIPE, SIG_IGN)
    let args = Array(CommandLine.arguments.dropFirst())
    if args.isEmpty || args.contains("--help") || args.contains("-h") {
        printJSON([
            "ok": .bool(true),
            "usage": .string("owo-macrosd [--socket <path> [--once] | --validate-manifest <path> | --doctor | --self-check]"),
        ])
        return 0
    }
    if let idx = args.firstIndex(of: "--validate-manifest") {
        guard idx + 1 < args.count else {
            printJSON([
                "ok": .bool(false),
                "error": .string("--validate-manifest requires a file path"),
            ], toStderr: true)
            return 2
        }
        return runValidateManifest(path: args[idx + 1])
    }
    if args.contains("--doctor") {
        return runDoctor()
    }
    if args.contains("--self-check") {
        return runSelfCheck()
    }
    if let idx = args.firstIndex(of: "--socket") {
        guard idx + 1 < args.count else {
            printJSON([
                "ok": .bool(false),
                "error": .string("--socket requires a socket path"),
            ], toStderr: true)
            return 2
        }
        return runDaemon(socketArg: args[idx + 1], once: args.contains("--once"))
    }
    printJSON([
        "ok": .bool(false),
        "error": .string("unknown arguments: \(args.joined(separator: " "))"),
    ], toStderr: true)
    return 2
}

exit(runMain())
