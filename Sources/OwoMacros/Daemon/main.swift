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
    let accessibilityTrusted = hotkey.isAccessibilityTrusted()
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

/// Runs the live `owo-macrosd` daemon connected to `owod.sock` over `0600` `AF_UNIX`.
/// Performs `hello`, `register`, `event.subscribe(["hw.input.key"])`, `state.watch`, and
/// serves incoming `event.emit`, `state.delta`, and `service.call` frames.
private func runDaemon(socketArg: String?, once: Bool) -> Int32 {
    do {
        let resolvedPath = try socketArg.map(expandSocketArg) ?? resolveSocketPath()
        let client = try OwoCtlClient.connect(path: resolvedPath)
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

        _ = try client.subscribeEvents(EventSubscribeParams(topics: [HwInputKeyParser.topicName]))
        let watchRes = try client.watchState(StateWatchParams())

        let clock = UptimeClock()
        let procWatcher = try KqueueProcessWatcher()
        defer { procWatcher.stop() }
        let layerManager = MacroLayerManager(clock: clock, processWatcher: procWatcher)
        let sink = OwoCtlControlPlaneSink(client: client)
        let dispatcher = MacroDispatcher(clock: clock, layerManager: layerManager, sink: sink)

        for entry in watchRes.snapshot {
            try layerManager.applyStateEntry(entry)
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

        // Main event loop servicing `owod` notifications and forwarded `service.call` RPCs.
        while true {
            let frame: WireFrame
            do {
                frame = try client.nextWireFrame()
            } catch OwoCtlError.timeout {
                _ = try? dispatcher.tick()
                continue
            } catch {
                return 0
            }

            switch frame {
            case .control(.ping(let tsMs)):
                try client.sendEnvelope(.pong(tsMs: tsMs))

            case .control(.notify("event.emit", _, _, let params)):
                if let ev = try? decodeFromJSONObject(EventEmitParams.self, from: params),
                    ev.topic == HwInputKeyParser.topicName
                {
                    _ = try? dispatcher.handleHwInputKeyEvent(ev)
                }

            case .control(.notify("state.delta", _, _, let params)):
                if let delta = try? decodeFromJSONObject(StateDeltaParams.self, from: params) {
                    try? layerManager.applyStateDelta(delta)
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
                    try? client.sendEnvelope(.resErr(
                        id: id,
                        error: ErrorObject(code: err.errorCode, message: err.description)
                    ))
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
