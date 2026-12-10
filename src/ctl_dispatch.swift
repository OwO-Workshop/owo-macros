import Foundation

// MARK: - Brokered Logical Store (StateTable, state.get Hop, config.get, Unified Approvals)

/// Structured live state summary published to `owod` `StateTable` (`service_id = "macros"`, `key = "live"`).
struct MacrosStateSummary: Equatable {
    let summaryState: OwoSummaryState
    let hotkeyListenerStatus: String
    let activeProfile: String
    let hopHotkey: String
    let registeredHotkeyCount: Int
    let accessibilityGranted: Bool
    let configWarning: String?
}

/// Purely derives the canonical 6-state `summary_state` and structured `StateTable` fields for `OwO Macros`.
func deriveMacrosStateSummary(
    enabled: Bool,
    configWarning: String?,
    registeredHotkeyCount: Int,
    accessibilityGranted: Bool,
    activeProfile: KeypadProfile,
    hopHotkey: String,
    isMacroExecuting: Bool = false
) -> MacrosStateSummary {
    let summaryState: OwoSummaryState
    let listenerStatus: String
    if !enabled {
        summaryState = .sleeping
        listenerStatus = "disabled"
    } else if registeredHotkeyCount <= 0 {
        summaryState = .alert
        listenerStatus = "failed"
    } else if !accessibilityGranted || configWarning != nil {
        summaryState = .alert
        listenerStatus = "degraded"
    } else if isMacroExecuting {
        summaryState = .working
        listenerStatus = "active"
    } else {
        summaryState = .idle
        listenerStatus = "active"
    }

    let safeWarning: String?
    if let warning = configWarning, !warning.isEmpty {
        safeWarning = containsSecretPattern(warning) ? "configuration error (redacted)" : String(warning.prefix(256))
    } else {
        safeWarning = nil
    }

    return MacrosStateSummary(
        summaryState: summaryState,
        hotkeyListenerStatus: listenerStatus,
        activeProfile: activeProfile.rawValue,
        hopHotkey: hopHotkey,
        registeredHotkeyCount: max(0, registeredHotkeyCount),
        accessibilityGranted: accessibilityGranted,
        configWarning: safeWarning
    )
}

/// Builds a `state.publish` notification envelope for `owod`'s retained `StateTable` (`<= 4 KiB`, `RULE-036`-scanned).
func buildOwoCtlStatePublishEnvelope(
    snapshot: RpcRuntimeSnapshot,
    isMacroExecuting: Bool = false,
    nowMs: UInt64
) -> [String: Any]? {
    let summary = deriveMacrosStateSummary(
        enabled: snapshot.config.enabled,
        configWarning: snapshot.configWarning,
        registeredHotkeyCount: snapshot.registeredHotkeyCount,
        accessibilityGranted: snapshot.accessibilityGranted,
        activeProfile: snapshot.config.keypadProfile,
        hopHotkey: snapshot.config.hopHotkey,
        isMacroExecuting: isMacroExecuting
    )
    var payload: [String: Any] = [
        "active_profile": summary.activeProfile,
        "hop_hotkey": summary.hopHotkey,
        "hotkey_listener_status": summary.hotkeyListenerStatus,
        "registered_hotkey_count": summary.registeredHotkeyCount,
        "accessibility_granted": summary.accessibilityGranted,
    ]
    if let warning = summary.configWarning {
        payload["config_warning"] = warning
    }
    if containsSecretInJSON(payload) {
        return nil
    }
    guard let encoded = try? JSONSerialization.data(withJSONObject: payload, options: []),
          encoded.count <= owoCtlMaxEventPayloadBytes else {
        return nil
    }
    return [
        "type": "notify",
        "method": "state.publish",
        "ts_ms": nowMs,
        "params": [
            "service_id": macrosServiceName,
            "key": "live",
            "summary_state": summary.summaryState.rawValue,
            "payload": payload,
        ],
    ]
}

/// Builds a `state.get` request envelope to query live product state from `owod`'s `StateTable`.
func buildOwoCtlStateGetEnvelope(
    id: UInt64,
    serviceId: String? = nil,
    key: String? = nil
) -> [String: Any] {
    var params: [String: Any] = [:]
    if let serviceId { params["service_id"] = serviceId }
    if let key { params["key"] = key }
    return [
        "type": "req",
        "id": id,
        "method": "state.get",
        "params": params,
    ]
}

/// Parses `state.get` entries for `service_id == "mux"` into `(live, hasAttention)`.
/// Returns `nil` when `mux` has no retained entries in `StateTable` so callers fall back cleanly.
func parseOwoCtlMuxStateGetResult(_ result: [String: Any]) -> (live: Bool, hasAttention: Bool)? {
    guard let entries = result["entries"] as? [[String: Any]] else { return nil }
    let muxEntries = entries.filter { ($0["service_id"] as? String) == "mux" }
    guard !muxEntries.isEmpty else { return nil }

    var anyLive = false
    var hasAttention = false
    for entry in muxEntries {
        let summary = entry["summary_state"] as? String
        let payload = (entry["payload"] as? [String: Any]) ?? [:]
        let explicitLive = jsonStrictBool(payload["live"])
        let sessionCount = jsonStrictInt64(payload["session_count"])
        if let explicitLive {
            if explicitLive { anyLive = true }
        } else if let sessionCount {
            if sessionCount > 0 { anyLive = true }
        } else if let summary, summary != OwoSummaryState.sleeping.rawValue {
            anyLive = true
        }

        if summary == OwoSummaryState.alert.rawValue {
            hasAttention = true
        }
        if jsonStrictBool(payload["has_attention"]) == true {
            hasAttention = true
        }
        if let attnCount = jsonStrictInt64(payload["attention_count"]), attnCount > 0 {
            hasAttention = true
        }
        if let sessions = payload["sessions"] as? [[String: Any]] {
            let parsed = parseOwoCtlMuxSessionsOutput(["sessions": sessions])
            if parsed.live { anyLive = true }
            if parsed.hasAttention { hasAttention = true }
        }
    }
    return (anyLive, hasAttention)
}

/// Pure routing decision for `F13` Hop across `owod` (`state.get` + `command.invoke`), direct `mux/control.sock`, and `fallback_terminals`.
enum OwoMuxHopRoute: Equatable {
    case owodCommand(primary: String, alias: String, direction: String?)
    case directControlSock(method: String)
    case fallbackTerminals
}

/// Deterministically selects how `F13` Hop dispatches across `owod`, direct `mux/control.sock`, and fallback terminals.
func resolveOwoMuxHopRoute(
    owodConnected: Bool,
    stateTableMux: (live: Bool, hasAttention: Bool)?,
    directMux: (live: Bool, hasAttention: Bool)?,
    key: Key
) -> OwoMuxHopRoute {
    guard key == .cycle else { return .fallbackTerminals }
    if owodConnected, let stMux = stateTableMux, stMux.live {
        if stMux.hasAttention {
            return .owodCommand(primary: "mux.next_attention", alias: "mux.focus_next_attention", direction: nil)
        }
        return .owodCommand(primary: "mux.cycle_sessions", alias: "mux.cycle_session", direction: "next")
    }
    if let direct = directMux, direct.live {
        return .directControlSock(method: direct.hasAttention ? "focus_next_attention" : "cycle_session")
    }
    return .fallbackTerminals
}

/// Builds an `event.subscribe` request envelope (e.g., `["config.macros.changed"]`).
func buildOwoCtlEventSubscribeEnvelope(id: UInt64, topics: [String]) -> [String: Any] {
    [
        "type": "req",
        "id": id,
        "method": "event.subscribe",
        "params": ["topics": topics],
    ]
}

/// Builds a `config.get` request envelope for `~/.config/owo/<file>`.
func buildOwoCtlConfigGetEnvelope(id: UInt64, file: String = "macros.toml") -> [String: Any] {
    [
        "type": "req",
        "id": id,
        "method": "config.get",
        "params": ["file": file],
    ]
}

/// Validated `macros.toml` payload returned by `owod` `config.get`.
struct BrokeredMacrosConfig: Equatable {
    let generation: UInt64
    let blake3: String
    let config: MacrosConfig
}

/// Parses and validates a `config.get` result for `macros.toml` (fail-closed on any schema violation).
func parseOwoCtlConfigGetResult(_ result: [String: Any]) -> Result<BrokeredMacrosConfig, MacrosTomlError> {
    guard let file = result["file"] as? String, file == "macros.toml" else {
        return .failure(.invalidField("config.get result file must be macros.toml"))
    }
    guard let gen = jsonStrictInt64(result["generation"]), gen >= 0 else {
        return .failure(.invalidField("config.get result generation must be a non-negative integer"))
    }
    guard let blake3 = result["blake3"] as? String, isValidHex64(blake3) else {
        return .failure(.invalidField("config.get result blake3 must be 64 lowercase hex chars"))
    }
    guard let configObj = result["config"] as? [String: Any] else {
        return .failure(.invalidField("config.get result config must be a JSON object"))
    }
    switch parseMacrosConfigFromJSON(configObj) {
    case .success(let validConfig):
        return .success(BrokeredMacrosConfig(generation: UInt64(gen), blake3: blake3, config: validConfig))
    case .failure(let err):
        return .failure(err)
    }
}

/// Deduplicates brokered `config.get` reloads against the currently active `MacrosConfig`
/// (allowing valid reverts to a previously seen `blake3` after a local disk edit).
func shouldApplyBrokeredConfigReload(
    incomingConfig: MacrosConfig,
    currentConfig: MacrosConfig
) -> Bool {
    incomingConfig != currentConfig
}

/// Active approval store routing: unified `owod` store when connected, local `~/Library/Application Support/owo/approvals/` fallback when standalone.
enum OwoApprovalStoreRoute: Equatable {
    case owodUnified(approvalsDir: String, uiSurface: String)
    case localUnifiedFallback(approvalsDir: String, uiSurface: String)

    var approvalsDir: String {
        switch self {
        case .owodUnified(let dir, _), .localUnifiedFallback(let dir, _):
            return dir
        }
    }

    var uiSurface: String {
        switch self {
        case .owodUnified(_, let surface), .localUnifiedFallback(_, let surface):
            return surface
        }
    }
}

/// Resolves the unified approval store route (never targeting retired `macros/approvals/`).
func resolveApprovalStoreRoute(owodConnected: Bool, appSupportDir: String) -> OwoApprovalStoreRoute {
    let trimmed = appSupportDir.hasSuffix("/") ? String(appSupportDir.dropLast()) : appSupportDir
    let unifiedDir = trimmed + "/approvals"
    if owodConnected {
        return .owodUnified(approvalsDir: unifiedDir, uiSurface: "approve")
    }
    return .localUnifiedFallback(approvalsDir: unifiedDir, uiSurface: "approve")
}

// MARK: - Inbound owod.sock Dispatcher

/// Side effect emitted by pure `owo-ctl/v1` inbound message handling.
enum OwoCtlSideEffect: Equatable {
    case none
    case rpcSideEffect(RpcSideEffect)
    case reloadConfig(blake3: String)
    case reloadLoggingConfig
    case drainAndExit(deadlineMs: Int)
    case lifecycleQuit(reason: String?, deadlineMs: Int?)
    case hubDraining(reconnectAfterMs: Int)
    case evicted
}

/// Result of dispatching a single inbound `owo-ctl/v1` envelope from `owod`.
struct OwoCtlInboundOutcome {
    let replyEnvelope: [String: Any]?
    let sideEffect: OwoCtlSideEffect
}

private func ctlOkRes(id: Int64, result: [String: Any]) -> [String: Any] {
    ["type": "res", "id": id, "ok": true, "result": result]
}

private func ctlErrRes(
    id: Int64,
    code: String,
    message: String,
    retryable: Bool = false,
    approvalId: String? = nil,
    data: [String: Any]? = nil
) -> [String: Any] {
    var err: [String: Any] = [
        "code": code,
        "message": message,
        "retryable": retryable,
    ]
    if let approvalId { err["approval_id"] = approvalId }
    if let data { err["data"] = data }
    return ["type": "res", "id": id, "ok": false, "error": err]
}

/// Purely dispatches an inbound `owod` envelope (`ping`, `pong`, `req`, `notify`) against the runtime snapshot.
func dispatchOwoCtlInbound(
    envelope: [String: Any],
    snapshot: RpcRuntimeSnapshot,
    isMacroExecuting: Bool,
    lastConfigBlake3: String?,
    nextApprovalId: () -> String,
    consumeApprovalToken: (ApprovalVerificationRequest) -> ApprovalVerificationResult = defaultFailClosedApprovalConsumer,
    hooks: RpcRuntimeHooks = .pureDefault
) -> OwoCtlInboundOutcome {
    guard let type = envelope["type"] as? String else {
        return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)
    }

    switch type {
    case "ping":
        if let ts = jsonStrictInt64(envelope["ts_ms"]), ts >= 0 {
            return OwoCtlInboundOutcome(
                replyEnvelope: ["type": "pong", "ts_ms": ts],
                sideEffect: .none
            )
        }
        return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)

    case "pong":
        return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)

    case "notify":
        guard let method = envelope["method"] as? String,
              let params = envelope["params"] as? [String: Any] else {
            return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)
        }
        switch method {
        case "config.changed":
            if let file = params["file"] as? String {
                if file == "macros.toml" {
                    let blake3 = (params["blake3"] as? String) ?? ""
                    if !blake3.isEmpty && blake3 == lastConfigBlake3 {
                        return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)
                    }
                    return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .reloadConfig(blake3: blake3))
                }
                if file == "owo.toml" {
                    return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .reloadLoggingConfig)
                }
            }
            return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)

        case "theme.set":
            // OwO Macros is strictly headless; theme fan-out is a no-op.
            return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)

        case "hub.draining":
            let reconnectMs = Int(jsonStrictInt64(params["reconnect_after_ms"]) ?? 150)
            return OwoCtlInboundOutcome(
                replyEnvelope: nil,
                sideEffect: .hubDraining(reconnectAfterMs: max(100, min(250, reconnectMs)))
            )

        case "ctl.evicted":
            return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .evicted)

        case "event.emit":
            if let topic = params["topic"] as? String {
                if topic == "ctl.evicted" {
                    return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .evicted)
                }
                if topic == "config.owo.changed" {
                    return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .reloadLoggingConfig)
                }
                if topic == "config.macros.changed" {
                    let payload = params["payload"] as? [String: Any]
                    if let file = payload?["file"] as? String, file != "macros.toml" {
                        return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)
                    }
                    let blake3 = (payload?["blake3"] as? String) ?? ""
                    if !blake3.isEmpty && blake3 == lastConfigBlake3 {
                        return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)
                    }
                    return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .reloadConfig(blake3: blake3))
                }
            }
            return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)

        default:
            return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)
        }

    case "req":
        guard let id = jsonStrictInt64(envelope["id"]), id >= 1,
              let method = envelope["method"] as? String,
              let params = envelope["params"] as? [String: Any] else {
            return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)
        }
        switch method {
        case "abilities.get":
            if let requestedService = params["service_id"] as? String, requestedService != macrosServiceName {
                return OwoCtlInboundOutcome(
                    replyEnvelope: ctlOkRes(id: id, result: ["products": []]),
                    sideEffect: .none
                )
            }
            let product: [String: Any] = [
                "service_id": macrosServiceName,
                "version": snapshot.version,
                "online": true,
                "pid": snapshot.pid,
                "capabilities": owoCtlCapabilities,
                "abilities": buildMacrosAbilityManifest(policy: snapshot.policy),
            ]
            return OwoCtlInboundOutcome(
                replyEnvelope: ctlOkRes(id: id, result: ["products": [product]]),
                sideEffect: .none
            )

        case "theme.set":
            // Headless no-op ack if invoked as a request.
            let preset = (params["preset"] as? String) ?? "owo_brass"
            let gen = max(1, jsonStrictInt64(params["generation"]) ?? 1)
            return OwoCtlInboundOutcome(
                replyEnvelope: ctlOkRes(id: id, result: [
                    "preset": preset,
                    "generation": gen,
                    "notified_services": [macrosServiceName],
                ]),
                sideEffect: .none
            )

        case "update.prepare":
            let force = jsonStrictBool(params["force"]) ?? false
            if isMacroExecuting && !force {
                return OwoCtlInboundOutcome(
                    replyEnvelope: ctlOkRes(id: id, result: [
                        "ready": false,
                        "busy_reason": "active_macro_execution",
                        "retry_after_ms": 1000,
                    ]),
                    sideEffect: .none
                )
            }
            return OwoCtlInboundOutcome(
                replyEnvelope: ctlOkRes(id: id, result: ["ready": true]),
                sideEffect: .none
            )

        case "update.drain":
            let rawMs = params["deadline_ms"] ?? params["timeout_ms"]
            guard let ms = jsonStrictInt64(rawMs), ms >= 500, ms <= 60_000 else {
                return OwoCtlInboundOutcome(
                    replyEnvelope: ctlErrRes(id: id, code: "INVALID_PARAMS", message: "update.drain requires deadline_ms in 500..60000"),
                    sideEffect: .none
                )
            }
            let force = jsonStrictBool(params["force"]) ?? false
            if isMacroExecuting && !force {
                return OwoCtlInboundOutcome(
                    replyEnvelope: ctlOkRes(id: id, result: [
                        "ready": false,
                        "flushed": false,
                        "exiting": false,
                        "busy_reason": "active_macro_execution",
                    ]),
                    sideEffect: .none
                )
            }
            return OwoCtlInboundOutcome(
                replyEnvelope: ctlOkRes(id: id, result: [
                    "ready": true,
                    "flushed": true,
                    "exiting": true,
                ]),
                sideEffect: .drainAndExit(deadlineMs: Int(ms))
            )

        case "lifecycle.close_windows":
            if case .failure(let err) = validateLifecycleCloseWindowsParams(params, method: "lifecycle.close_windows") {
                return OwoCtlInboundOutcome(
                    replyEnvelope: ctlErrRes(id: id, code: "INVALID_PARAMS", message: err.message),
                    sideEffect: .none
                )
            }
            // Strictly headless daemon: zero native windows/WebViews/HUDs; keep daemon active.
            return OwoCtlInboundOutcome(
                replyEnvelope: ctlOkRes(id: id, result: ["closed_count": 0]),
                sideEffect: .none
            )

        case "lifecycle.quit":
            switch validateLifecycleQuitParams(params) {
            case .failure(let err):
                return OwoCtlInboundOutcome(
                    replyEnvelope: ctlErrRes(id: id, code: "INVALID_PARAMS", message: err.message),
                    sideEffect: .none
                )
            case .success(let validated):
                return OwoCtlInboundOutcome(
                    replyEnvelope: ctlOkRes(id: id, result: [
                        "accepted": true,
                        "exiting": true,
                    ]),
                    sideEffect: .lifecycleQuit(reason: validated.reason, deadlineMs: validated.deadlineMs)
                )
            }

        case "command.invoke":
            return dispatchOwoCtlCommandInvoke(
                id: id,
                params: params,
                snapshot: snapshot,
                nextApprovalId: nextApprovalId,
                consumeApprovalToken: consumeApprovalToken,
                hooks: hooks
            )

        default:
            return OwoCtlInboundOutcome(
                replyEnvelope: ctlErrRes(id: id, code: "METHOD_NOT_FOUND", message: "unknown method: \(method)"),
                sideEffect: .none
            )
        }

    default:
        return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)
    }
}

/// Bridges `command.invoke` (`macros.*`) to `macros.version`, `macros.health`, or the shared `rpc_core.swift` dispatcher.
private func dispatchOwoCtlCommandInvoke(
    id: Int64,
    params: [String: Any],
    snapshot: RpcRuntimeSnapshot,
    nextApprovalId: () -> String,
    consumeApprovalToken: (ApprovalVerificationRequest) -> ApprovalVerificationResult,
    hooks: RpcRuntimeHooks
) -> OwoCtlInboundOutcome {
    guard let command = params["command"] as? String,
          let arguments = params["arguments"] as? [String: Any] else {
        return OwoCtlInboundOutcome(
            replyEnvelope: ctlErrRes(id: id, code: "INVALID_PARAMS", message: "command.invoke requires string 'command' and object 'arguments'"),
            sideEffect: .none
        )
    }

    if containsSecretInJSON(params) {
        return OwoCtlInboundOutcome(
            replyEnvelope: ctlErrRes(id: id, code: "SECRET_REJECTED", message: "request payload contains a secret pattern (RULE-036)"),
            sideEffect: .none
        )
    }

    guard command.hasPrefix("macros.") else {
        return OwoCtlInboundOutcome(
            replyEnvelope: ctlErrRes(id: id, code: "METHOD_NOT_FOUND", message: "unknown command: \(command)"),
            sideEffect: .none
        )
    }

    let action = String(command.dropFirst("macros.".count))
    let rpcToolName = "owo_macros_\(action)"
    var syntheticParams: [String: Any] = [
        "name": rpcToolName,
        "arguments": arguments,
    ]
    if let rawApprovalToken = params["approval_token"] {
        syntheticParams["approval_token"] = rawApprovalToken
    }
    let syntheticReq: [String: Any] = [
        "jsonrpc": "2.0",
        "id": id,
        "method": "tools/call",
        "params": syntheticParams,
    ]
    guard let reqData = try? JSONSerialization.data(withJSONObject: syntheticReq, options: []) else {
        return OwoCtlInboundOutcome(
            replyEnvelope: ctlErrRes(id: id, code: "INTERNAL_ERROR", message: "failed to bridge command.invoke"),
            sideEffect: .none
        )
    }

    let rpcOutcome = dispatchRpcFrame(
        reqData,
        snapshot: snapshot,
        nextApprovalId: nextApprovalId,
        consumeApprovalToken: consumeApprovalToken,
        hooks: hooks
    )

    if case .stageApproval(let card) = rpcOutcome.sideEffect {
        return OwoCtlInboundOutcome(
            replyEnvelope: ctlErrRes(
                id: id,
                code: "APPROVAL_REQUIRED",
                message: "Action requires human confirmation via Micro-Approval Card.",
                retryable: false,
                approvalId: card.id,
                data: [
                    "ui_surface": "approve",
                    "expires_at_secs": card.expiresAtSecs,
                    "high_risk": card.danger,
                ]
            ),
            sideEffect: .rpcSideEffect(.stageApproval(card))
        )
    }

    guard let rawResp = try? JSONSerialization.jsonObject(with: rpcOutcome.responseData, options: []),
          let respDict = rawResp as? [String: Any] else {
        return OwoCtlInboundOutcome(
            replyEnvelope: ctlErrRes(id: id, code: "INTERNAL_ERROR", message: "invalid internal RPC response"),
            sideEffect: .none
        )
    }

    if let rpcErr = respDict["error"] as? [String: Any] {
        let rpcCode = (rpcErr["code"] as? NSNumber)?.intValue ?? -32000
        let msg = (rpcErr["message"] as? String) ?? "command failed"
        let ctlCode: String
        switch rpcCode {
        case rpcErrorUnauthorized: ctlCode = "UNAUTHORIZED"
        case rpcErrorPolicyDenied: ctlCode = "POLICY_DENIED"
        case rpcErrorSecretRejected: ctlCode = "SECRET_REJECTED"
        case -32601: ctlCode = "METHOD_NOT_FOUND"
        case -32602: ctlCode = "INVALID_PARAMS"
        default: ctlCode = "INTERNAL_ERROR"
        }
        return OwoCtlInboundOutcome(
            replyEnvelope: ctlErrRes(id: id, code: ctlCode, message: msg),
            sideEffect: .none
        )
    }

    // Unwrap MCP tool result text JSON back into a structured object for `command.invoke.result.output`.
    var outputObj: [String: Any] = [:]
    if let resultDict = respDict["result"] as? [String: Any],
       let content = resultDict["content"] as? [[String: Any]],
       let text = content.first?["text"] as? String,
       let textData = text.data(using: .utf8),
       let parsed = try? JSONSerialization.jsonObject(with: textData, options: []) as? [String: Any] {
        outputObj = parsed
    }

    return OwoCtlInboundOutcome(
        replyEnvelope: ctlOkRes(id: id, result: [
            "command": command,
            "service_id": macrosServiceName,
            "output": outputObj,
        ]),
        sideEffect: .rpcSideEffect(rpcOutcome.sideEffect)
    )
}
