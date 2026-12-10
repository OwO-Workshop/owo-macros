import Foundation

/// Side effect emitted by pure Service RPC v1 dispatch for the thin AppKit/Darwin shell to perform.
enum RpcSideEffect: Equatable {
    case none
    case requestAccessibilityPermission
    case requestAutomationPermission(bundleID: String)
    case openSystemSettings(url: String)
    case stageApproval(StagedApprovalCard)
    case applyConfigToml(toml: String, summary: String)
    case executeMacroAction(slot: MacroSlot, action: MacroAction)
}

/// Pure result of dispatching a single Service RPC v1 NDJSON frame.
struct RpcDispatchOutcome {
    let id: RpcId
    let responseData: Data
    let sideEffect: RpcSideEffect
}

/// Serializes a `MacroAction` into a JSON-friendly dictionary.
private func serializeMacroActionJSON(_ action: MacroAction) -> [String: Any] {
    var dict: [String: Any] = [:]
    if let label = action.label { dict["label"] = label }
    switch action.kind {
    case .type(let text):
        dict["kind"] = "type"
        dict["type"] = text
    case .run(let argv):
        dict["kind"] = "run"
        dict["run"] = argv
    case .script(let path):
        dict["kind"] = "script"
        dict["script"] = path
    }
    return dict
}

/// Formats a compact human-readable description of a `MacroAction` for approval card diff previews.
private func describeActionForDiff(_ action: MacroAction) -> String {
    let prefix = action.label.map { "[\($0)] " } ?? ""
    switch action.kind {
    case .type(let text): return "\(prefix)type(\(text.count) chars)"
    case .run(let argv): return "\(prefix)run \(argv.joined(separator: " "))"
    case .script(let path): return "\(prefix)script \(path)"
    }
}

private struct RpcArgError: Error {
    let message: String
}

/// Parses and strictly validates arguments for `owo_macros_set_action`.
private func parseSetActionArgs(_ args: [String: Any]) -> Result<(MacroSlot, MacroAction), RpcArgError> {
    let allowedKeys: Set<String> = ["slot", "label", "type", "run", "script"]
    for key in args.keys where !allowedKeys.contains(key) {
        return .failure(RpcArgError(message: "unknown argument '\(key)' for owo_macros_set_action"))
    }
    guard let slotName = args["slot"] as? String, let slot = MacroSlot(rawValue: slotName) else {
        return .failure(RpcArgError(message: "slot must be one of f16..f18 or macro_1..macro_8"))
    }
    var label: String?
    if let rawLabel = args["label"] {
        guard let str = rawLabel as? String, !str.isEmpty, str.count <= 64 else {
            return .failure(RpcArgError(message: "label must be a string of 1..64 characters"))
        }
        label = str
    }

    let hasType = args["type"] != nil
    let hasRun = args["run"] != nil
    let hasScript = args["script"] != nil
    let kindCount = (hasType ? 1 : 0) + (hasRun ? 1 : 0) + (hasScript ? 1 : 0)
    guard kindCount == 1 else {
        return .failure(RpcArgError(message: "action must specify exactly one of 'type', 'run', or 'script'"))
    }

    let kind: MacroActionKind
    if let rawType = args["type"] {
        guard let text = rawType as? String, !text.isEmpty, text.count <= 1024 else {
            return .failure(RpcArgError(message: "type must be a string of 1..1024 characters"))
        }
        kind = .type(text)
    } else if let rawRun = args["run"] {
        guard let argv = rawRun as? [String] else {
            return .failure(RpcArgError(message: "run must be an array of strings"))
        }
        if let err = validateRunArgv(argv) { return .failure(RpcArgError(message: err)) }
        kind = .run(argv)
    } else if let rawScript = args["script"] {
        guard let path = rawScript as? String else {
            return .failure(RpcArgError(message: "script must be a string path"))
        }
        if let err = validateScriptPath(path) { return .failure(RpcArgError(message: err)) }
        kind = .script(path)
    } else {
        return .failure(RpcArgError(message: "action must specify exactly one of 'type', 'run', or 'script'"))
    }

    return .success((slot, MacroAction(label: label, kind: kind)))
}

/// Builds the structured `approval_required` JSON response for a staged `prompt-user` Micro-Approval Card.
private func buildApprovalRequiredOutcome(id: RpcId, card: StagedApprovalCard) -> RpcDispatchOutcome {
    let payload: [String: Any] = [
        "status": "approval_required",
        "policy_tier": McpPolicyTier.promptUser.rawValue,
        "approval_id": card.id,
        "service": macrosServiceName,
        "command": card.command,
        "tool": card.tool,
        "arguments_sha256": card.argumentsSha256,
        "title": card.title,
        "summary": card.summary,
        "scope": card.scope,
        "diff_lines": card.diffLines,
        "danger": card.danger,
        "expires_at_secs": card.expiresAtSecs,
        "ui_surface": "approve",
        "ui_command": "owo ui approve",
        "approval_hint": "Approve or deny this action via the 1-click Micro-Approval Card in `owo ui approve`.",
    ]
    if containsSecretInJSON(payload) || containsSecretInJSON(card.toJSONDictionary()) {
        return RpcDispatchOutcome(
            id: id,
            responseData: encodeRpcError(
                id: id,
                code: rpcErrorSecretRejected,
                message: "SECRET_REJECTED: staged approval payload contains a secret pattern (RULE-036)"
            ),
            sideEffect: .none
        )
    }
    return RpcDispatchOutcome(
        id: id,
        responseData: encodeRpcSuccess(id: id, result: encodeToolResult(payload, isError: false)),
        sideEffect: .stageApproval(card)
    )
}

/// Purely dispatches one raw NDJSON Service RPC v1 frame against an immutable runtime snapshot.
func dispatchRpcFrame(
    _ frameData: Data,
    snapshot: RpcRuntimeSnapshot,
    nextApprovalId: () -> String,
    consumeApprovalToken: (ApprovalVerificationRequest) -> ApprovalVerificationResult = defaultFailClosedApprovalConsumer,
    hooks: RpcRuntimeHooks = .pureDefault
) -> RpcDispatchOutcome {
    let request: RpcRequest
    switch parseRpcRequestFrame(frameData) {
    case .success(let req):
        request = req
    case .failure(let err):
        return RpcDispatchOutcome(
            id: .null,
            responseData: encodeRpcError(id: .null, code: err.rpcCode, message: err.message),
            sideEffect: .none
        )
    }

    switch request.method {
    case "ping":
        let result: [String: Any] = [
            "ok": true,
            "service": macrosServiceName,
            "version": snapshot.version,
            "pid": snapshot.pid,
        ]
        return RpcDispatchOutcome(
            id: request.id,
            responseData: encodeRpcSuccess(id: request.id, result: result),
            sideEffect: .none
        )

    case "health":
        let degraded = !snapshot.accessibilityGranted || snapshot.configWarning != nil || !snapshot.config.enabled
        var details: [String: Any] = [
            "enabled": snapshot.config.enabled,
            "accessibility_granted": snapshot.accessibilityGranted,
            "registered_hotkey_count": snapshot.registeredHotkeyCount,
            "policy_tier": snapshot.policy.tier.rawValue,
        ]
        if let warning = snapshot.configWarning {
            details["config_warning"] = warning
        }
        let result: [String: Any] = [
            "status": degraded ? "degraded" : "ok",
            "service": macrosServiceName,
            "version": snapshot.version,
            "uptime_secs": snapshot.uptimeSecs,
            "details": details,
        ]
        return RpcDispatchOutcome(
            id: request.id,
            responseData: encodeRpcSuccess(id: request.id, result: result),
            sideEffect: .none
        )

    case "service/describe":
        return RpcDispatchOutcome(
            id: request.id,
            responseData: encodeRpcSuccess(id: request.id, result: describeMacrosService(version: snapshot.version)),
            sideEffect: .none
        )

    case "tools/call":
        return dispatchToolCall(
            request: request,
            snapshot: snapshot,
            nextApprovalId: nextApprovalId,
            consumeApprovalToken: consumeApprovalToken,
            hooks: hooks
        )

    default:
        return RpcDispatchOutcome(
            id: request.id,
            responseData: encodeRpcError(id: request.id, code: -32601, message: "method not found: \(request.method)"),
            sideEffect: .none
        )
    }
}

/// Returns an error message if `args` contains any key outside `allowed` (`additionalProperties: false`).
private func rejectUnknownArgs(_ args: [String: Any], allowed: Set<String>, tool: MacrosTool) -> String? {
    for key in args.keys.sorted() where !allowed.contains(key) {
        return "unknown argument '\(key)' for \(tool.rawValue)"
    }
    return nil
}

/// Computes saturating `now + approvalCardTtlSecs` so extreme timestamps never trap.
private func approvalExpiryEpochSecs(now: UInt64) -> UInt64 {
    let (sum, overflow) = now.addingReportingOverflow(approvalCardTtlSecs)
    return overflow ? UInt64.max : sum
}

private enum ParsedApprovalToken {
    case absent
    case malformed
    case present(String)
}

/// Extracts optional `approval_token` from `params["approval_token"]` (or legacy `arguments["approval_token"]`),
/// returning the cleaned arguments dictionary without `approval_token`.
private func extractApprovalToken(
    params: [String: Any],
    arguments: [String: Any]
) -> (token: ParsedApprovalToken, cleanArguments: [String: Any]) {
    var cleanArgs = arguments
    let rawToken: Any?
    if let topLevel = params["approval_token"], !(topLevel is NSNull) {
        rawToken = topLevel
        cleanArgs.removeValue(forKey: "approval_token")
    } else if let nested = arguments["approval_token"], !(nested is NSNull) {
        rawToken = nested
        cleanArgs.removeValue(forKey: "approval_token")
    } else {
        cleanArgs.removeValue(forKey: "approval_token")
        return (.absent, cleanArgs)
    }

    guard let tokenStr = rawToken as? String, isValidApprovalTokenFormat(tokenStr) else {
        return (.malformed, cleanArgs)
    }
    return (.present(tokenStr), cleanArgs)
}

/// Dispatches `tools/call` for all 18 `owo_macros_*` tools under `mcp-policy.toml` gating (default-open `allow` with opt-in restrictions).
private func dispatchToolCall(
    request: RpcRequest,
    snapshot: RpcRuntimeSnapshot,
    nextApprovalId: () -> String,
    consumeApprovalToken: (ApprovalVerificationRequest) -> ApprovalVerificationResult,
    hooks: RpcRuntimeHooks
) -> RpcDispatchOutcome {
    func rpcErr(_ code: Int, _ message: String) -> RpcDispatchOutcome {
        RpcDispatchOutcome(id: request.id, responseData: encodeRpcError(id: request.id, code: code, message: message), sideEffect: .none)
    }
    func rpcOk(_ payload: [String: Any], sideEffect: RpcSideEffect = .none) -> RpcDispatchOutcome {
        if containsSecretInJSON(payload) {
            return rpcErr(rpcErrorSecretRejected, "SECRET_REJECTED: response payload contains a secret pattern (RULE-036)")
        }
        return RpcDispatchOutcome(id: request.id, responseData: encodeRpcSuccess(id: request.id, result: encodeToolResult(payload)), sideEffect: sideEffect)
    }

    guard let rawToolName = request.params["name"] as? String, !rawToolName.isEmpty else {
        return rpcErr(-32602, "tools/call requires string 'name'")
    }
    let rawArguments: [String: Any]
    if let rawArgs = request.params["arguments"], !(rawArgs is NSNull) {
        guard let dict = rawArgs as? [String: Any] else {
            return rpcErr(-32602, "tools/call 'arguments' must be a JSON object")
        }
        rawArguments = dict
    } else {
        rawArguments = [:]
    }

    // Fail-closed RULE-036 secret scan on full inbound params (including arguments and approval_token) before policy or staging.
    if containsSecretInJSON(request.params) {
        return rpcErr(rpcErrorSecretRejected, "SECRET_REJECTED: request payload contains a secret pattern (RULE-036)")
    }

    let extracted = extractApprovalToken(params: request.params, arguments: rawArguments)
    let arguments = extracted.cleanArguments

    guard snapshot.policy.tier.isEnabled else {
        let defaultWhy = snapshot.policy.tier == .deny
            ? "services.macros is denied in \(mcpPolicyDisplayPath)"
            : "services.macros is disabled in \(mcpPolicyDisplayPath)"
        let why = snapshot.policy.reason ?? defaultWhy
        return rpcErr(rpcErrorPolicyDenied, "tool '\(rawToolName)' denied by mcp-policy: \(why)")
    }

    guard let tool = MacrosTool.resolve(rawToolName) else {
        return rpcErr(-32602, "unknown tool: \(rawToolName)")
    }

    // Fail-closed read-only enforcement: non-read-only tools require `prompt-user` or `allow` in mcp-policy.toml.
    if snapshot.policy.tier == .readOnly && !tool.isReadOnly {
        return rpcErr(rpcErrorPolicyDenied, "tool '\(tool.rawValue)' denied by mcp-policy: services.macros is read-only")
    }

    let expiresAt = approvalExpiryEpochSecs(now: snapshot.nowEpochSecs)
    let canonicalCommand = "\(macrosServiceName).\(tool.rawValue.dropFirst("owo_macros_".count))"

    func gateDestructiveAction(
        buildCard: (_ argsSha: String) -> StagedApprovalCard,
        onApproved: () -> RpcDispatchOutcome
    ) -> RpcDispatchOutcome {
        if !snapshot.policy.requiresApproval(for: tool) {
            return onApproved()
        }
        guard let argsSha = canonicalArgumentsSha256(arguments) else {
            return rpcErr(-32603, "failed to canonicalize arguments for approval binding")
        }
        switch extracted.token {
        case .absent:
            return buildApprovalRequiredOutcome(id: request.id, card: buildCard(argsSha))
        case .malformed:
            return rpcErr(rpcErrorUnauthorized, "UNAUTHORIZED: malformed approval_token")
        case .present(let token):
            let req = ApprovalVerificationRequest(
                token: token,
                command: canonicalCommand,
                tool: tool.rawValue,
                argumentsSha256: argsSha,
                nowEpochSecs: snapshot.nowEpochSecs
            )
            switch consumeApprovalToken(req) {
            case .approved:
                return onApproved()
            case .unauthorized(let why):
                return rpcErr(rpcErrorUnauthorized, "UNAUTHORIZED: \(why)")
            }
        }
    }

    switch tool {
    case .getStatus:
        if let err = rejectUnknownArgs(arguments, allowed: [], tool: tool) { return rpcErr(-32602, err) }
        var payload: [String: Any] = [
            "service": macrosServiceName,
            "bundle_id": macrosBundleIdentifier,
            "version": snapshot.version,
            "pid": snapshot.pid,
            "uptime_secs": snapshot.uptimeSecs,
            "enabled": snapshot.config.enabled,
            "keypad_profile": snapshot.config.keypadProfile.rawValue,
            "hop_hotkey": snapshot.config.hopHotkey,
            "mux_probe_timeout_ms": snapshot.config.muxProbeTimeoutMs,
            "fallback_terminals": snapshot.config.fallbackTerminals.map(\.rawValue),
            "registered_hotkey_count": snapshot.registeredHotkeyCount,
            "action_count": snapshot.config.actions.count,
            "config_path": macrosDisplayPath,
            "socket_path": macrosSocketDisplayPath,
            "policy_tier": snapshot.policy.tier.rawValue,
            "accessibility_granted": snapshot.accessibilityGranted,
        ]
        if let warning = snapshot.configWarning {
            payload["config_warning"] = warning
        }
        return rpcOk(payload)

    case .listActions:
        if let err = rejectUnknownArgs(arguments, allowed: [], tool: tool) { return rpcErr(-32602, err) }
        var actionsMap: [String: Any] = [:]
        for slot in MacroSlot.allCases {
            if let action = snapshot.config.actions[slot] {
                actionsMap[slot.rawValue] = serializeMacroActionJSON(action)
            }
        }
        return rpcOk([
            "keypad_profile": snapshot.config.keypadProfile.rawValue,
            "actions": actionsMap,
        ])

    case .getProfile:
        if let err = rejectUnknownArgs(arguments, allowed: [], tool: tool) { return rpcErr(-32602, err) }
        return rpcOk([
            "keypad_profile": snapshot.config.keypadProfile.rawValue,
            "default_slots": snapshot.config.keypadProfile.defaultSlots.map(\.rawValue),
            "hop_hotkey": snapshot.config.hopHotkey,
            "enabled": snapshot.config.enabled,
            "mux_probe_timeout_ms": snapshot.config.muxProbeTimeoutMs,
            "fallback_terminals": snapshot.config.fallbackTerminals.map(\.rawValue),
        ])

    case .permissionStatus:
        if let err = rejectUnknownArgs(arguments, allowed: [], tool: tool) { return rpcErr(-32602, err) }
        return rpcOk([
            "bundle_id": macrosBundleIdentifier,
            "accessibility": snapshot.accessibilityGranted ? "granted" : "not_granted",
            "automation": snapshot.automationPermissions,
        ])

    case .requestPermission:
        if let err = rejectUnknownArgs(arguments, allowed: ["permission", "target_bundle_id"], tool: tool) {
            return rpcErr(-32602, err)
        }
        guard let perm = arguments["permission"] as? String else {
            return rpcErr(-32602, "permission must be 'accessibility' or 'automation'")
        }
        switch perm {
        case "accessibility":
            if arguments["target_bundle_id"] != nil {
                return rpcErr(-32602, "target_bundle_id is only valid when permission is 'automation'")
            }
            return rpcOk([
                "permission": "accessibility",
                "prompted": true,
                "status": snapshot.accessibilityGranted ? "granted" : "prompted",
            ], sideEffect: .requestAccessibilityPermission)
        case "automation":
            let targetBundle: String
            if let rawTarget = arguments["target_bundle_id"] {
                guard let explicit = rawTarget as? String, allFallbackTerminalBundleIDs.contains(explicit) else {
                    return rpcErr(-32602, "target_bundle_id must be a string in allowed fallback terminals")
                }
                targetBundle = explicit
            } else {
                targetBundle = snapshot.config.fallbackTerminals.first?.bundleID ?? FallbackTerminal.ghostty.bundleID
            }
            return rpcOk([
                "permission": "automation",
                "target_bundle_id": targetBundle,
                "prompted": true,
                "status": snapshot.automationPermissions[targetBundle] ?? "not_determined",
            ], sideEffect: .requestAutomationPermission(bundleID: targetBundle))
        default:
            return rpcErr(-32602, "permission must be 'accessibility' or 'automation'")
        }

    case .openPermissionSettings:
        if let err = rejectUnknownArgs(arguments, allowed: ["permission"], tool: tool) {
            return rpcErr(-32602, err)
        }
        guard let perm = arguments["permission"] as? String else {
            return rpcErr(-32602, "permission must be 'accessibility' or 'automation'")
        }
        let settingsURL: String
        switch perm {
        case "accessibility":
            settingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case "automation":
            settingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
        default:
            return rpcErr(-32602, "permission must be 'accessibility' or 'automation'")
        }
        return rpcOk([
            "permission": perm,
            "opened": true,
            "url": settingsURL,
        ], sideEffect: .openSystemSettings(url: settingsURL))

    case .setAction:
        if let warning = snapshot.configWarning {
            return rpcErr(-32000, "refusing to stage config mutation while \(macrosDisplayPath) has a load error: \(warning)")
        }
        let parsed: (MacroSlot, MacroAction)
        switch parseSetActionArgs(arguments) {
        case .success(let pair): parsed = pair
        case .failure(let err): return rpcErr(-32602, err.message)
        }
        var candidate = snapshot.config
        let previous = candidate.actions[parsed.0]
        candidate.actions[parsed.0] = parsed.1
        switch validateMacrosConfig(candidate) {
        case .failure(let err):
            return rpcErr(-32602, err.description)
        case .success(let valid):
            let updatedToml = formatMacrosToml(valid)
            var diff: [String] = []
            if let previous {
                diff.append("- [macros.actions.\(parsed.0.rawValue)] \(describeActionForDiff(previous))")
            }
            diff.append("+ [macros.actions.\(parsed.0.rawValue)] \(describeActionForDiff(parsed.1))")
            return gateDestructiveAction(
                buildCard: { argsSha in
                    StagedApprovalCard(
                        id: nextApprovalId(),
                        title: "Update macro action \(parsed.0.rawValue)",
                        badge: McpPolicyTier.promptUser.rawValue,
                        summary: "Set \(parsed.0.rawValue) in \(macrosDisplayPath)",
                        scope: macrosDisplayPath,
                        command: canonicalCommand,
                        tool: tool.rawValue,
                        argumentsSha256: argsSha,
                        diffLines: diff,
                        danger: false,
                        createdAtSecs: snapshot.nowEpochSecs,
                        expiresAtSecs: expiresAt,
                        proposedToml: updatedToml,
                        slot: parsed.0.rawValue
                    )
                },
                onApproved: {
                    rpcOk([
                        "status": "applied",
                        "service": macrosServiceName,
                        "tool": tool.rawValue,
                        "slot": parsed.0.rawValue,
                        "config_path": macrosDisplayPath,
                    ], sideEffect: .applyConfigToml(toml: updatedToml, summary: "set_action \(parsed.0.rawValue)"))
                }
            )
        }

    case .removeAction:
        if let err = rejectUnknownArgs(arguments, allowed: ["slot"], tool: tool) { return rpcErr(-32602, err) }
        if let warning = snapshot.configWarning {
            return rpcErr(-32000, "refusing to stage config mutation while \(macrosDisplayPath) has a load error: \(warning)")
        }
        guard let slotName = arguments["slot"] as? String, let slot = MacroSlot(rawValue: slotName) else {
            return rpcErr(-32602, "slot must be one of f16..f18 or macro_1..macro_8")
        }
        guard let existing = snapshot.config.actions[slot] else {
            return rpcErr(-32602, "no action configured for slot '\(slot.rawValue)'")
        }
        var candidate = snapshot.config
        candidate.actions.removeValue(forKey: slot)
        let updatedToml = formatMacrosToml(candidate)
        return gateDestructiveAction(
            buildCard: { argsSha in
                StagedApprovalCard(
                    id: nextApprovalId(),
                    title: "Remove macro action \(slot.rawValue)",
                    badge: McpPolicyTier.promptUser.rawValue,
                    summary: "Remove \(slot.rawValue) from \(macrosDisplayPath)",
                    scope: macrosDisplayPath,
                    command: canonicalCommand,
                    tool: tool.rawValue,
                    argumentsSha256: argsSha,
                    diffLines: ["- [macros.actions.\(slot.rawValue)] \(describeActionForDiff(existing))"],
                    danger: false,
                    createdAtSecs: snapshot.nowEpochSecs,
                    expiresAtSecs: expiresAt,
                    proposedToml: updatedToml,
                    slot: slot.rawValue
                )
            },
            onApproved: {
                rpcOk([
                    "status": "applied",
                    "service": macrosServiceName,
                    "tool": tool.rawValue,
                    "slot": slot.rawValue,
                    "config_path": macrosDisplayPath,
                ], sideEffect: .applyConfigToml(toml: updatedToml, summary: "remove_action \(slot.rawValue)"))
            }
        )

    case .setProfile:
        if let err = rejectUnknownArgs(arguments, allowed: ["keypad_profile"], tool: tool) { return rpcErr(-32602, err) }
        if let warning = snapshot.configWarning {
            return rpcErr(-32000, "refusing to stage config mutation while \(macrosDisplayPath) has a load error: \(warning)")
        }
        guard let rawProfile = arguments["keypad_profile"] as? String,
              let profile = KeypadProfile(rawValue: rawProfile) else {
            return rpcErr(-32602, "keypad_profile must be 'owo-pad', 'wooting-uwu', or 'custom'")
        }
        var candidate = snapshot.config
        candidate.keypadProfile = profile
        switch validateMacrosConfig(candidate) {
        case .failure(let err):
            return rpcErr(-32602, err.description)
        case .success(let valid):
            let updatedToml = formatMacrosToml(valid)
            return gateDestructiveAction(
                buildCard: { argsSha in
                    StagedApprovalCard(
                        id: nextApprovalId(),
                        title: "Switch keypad profile to \(profile.rawValue)",
                        badge: McpPolicyTier.promptUser.rawValue,
                        summary: "Update keypad_profile in \(macrosDisplayPath)",
                        scope: macrosDisplayPath,
                        command: canonicalCommand,
                        tool: tool.rawValue,
                        argumentsSha256: argsSha,
                        diffLines: [
                            "- keypad_profile = \"\(snapshot.config.keypadProfile.rawValue)\"",
                            "+ keypad_profile = \"\(profile.rawValue)\"",
                        ],
                        danger: false,
                        createdAtSecs: snapshot.nowEpochSecs,
                        expiresAtSecs: expiresAt,
                        proposedToml: updatedToml,
                        slot: nil
                    )
                },
                onApproved: {
                    rpcOk([
                        "status": "applied",
                        "service": macrosServiceName,
                        "tool": tool.rawValue,
                        "keypad_profile": profile.rawValue,
                        "config_path": macrosDisplayPath,
                    ], sideEffect: .applyConfigToml(toml: updatedToml, summary: "set_profile \(profile.rawValue)"))
                }
            )
        }

    case .setHopHotkey:
        if let err = rejectUnknownArgs(arguments, allowed: ["hop_hotkey"], tool: tool) { return rpcErr(-32602, err) }
        if let warning = snapshot.configWarning {
            return rpcErr(-32000, "refusing to stage config mutation while \(macrosDisplayPath) has a load error: \(warning)")
        }
        guard let rawKey = arguments["hop_hotkey"] as? String else {
            return rpcErr(-32602, "hop_hotkey must be a string (F1-F20)")
        }
        var candidate = snapshot.config
        candidate.hopHotkey = rawKey
        switch validateMacrosConfig(candidate) {
        case .failure(let err):
            return rpcErr(-32602, err.description)
        case .success(let valid):
            let updatedToml = formatMacrosToml(valid)
            return gateDestructiveAction(
                buildCard: { argsSha in
                    StagedApprovalCard(
                        id: nextApprovalId(),
                        title: "Change hop hotkey to \(valid.hopHotkey)",
                        badge: McpPolicyTier.promptUser.rawValue,
                        summary: "Update hop_hotkey in \(macrosDisplayPath)",
                        scope: macrosDisplayPath,
                        command: canonicalCommand,
                        tool: tool.rawValue,
                        argumentsSha256: argsSha,
                        diffLines: [
                            "- hop_hotkey = \"\(snapshot.config.hopHotkey)\"",
                            "+ hop_hotkey = \"\(valid.hopHotkey)\"",
                        ],
                        danger: false,
                        createdAtSecs: snapshot.nowEpochSecs,
                        expiresAtSecs: expiresAt,
                        proposedToml: updatedToml,
                        slot: nil
                    )
                },
                onApproved: {
                    rpcOk([
                        "status": "applied",
                        "service": macrosServiceName,
                        "tool": tool.rawValue,
                        "hop_hotkey": valid.hopHotkey,
                        "config_path": macrosDisplayPath,
                    ], sideEffect: .applyConfigToml(toml: updatedToml, summary: "set_hop_hotkey \(valid.hopHotkey)"))
                }
            )
        }

    case .runAction:
        if let err = rejectUnknownArgs(arguments, allowed: ["slot"], tool: tool) { return rpcErr(-32602, err) }
        guard let slotName = arguments["slot"] as? String, let slot = MacroSlot(rawValue: slotName) else {
            return rpcErr(-32602, "slot must be one of f16..f18 or macro_1..macro_8")
        }
        guard let action = snapshot.config.actions[slot] else {
            return rpcErr(-32602, "no action configured for slot '\(slot.rawValue)'")
        }
        let kindStr: String
        switch action.kind {
        case .type: kindStr = "type"
        case .run: kindStr = "run"
        case .script: kindStr = "script"
        }
        return gateDestructiveAction(
            buildCard: { argsSha in
                StagedApprovalCard(
                    id: nextApprovalId(),
                    title: "Execute macro \(slot.rawValue)",
                    badge: McpPolicyTier.promptUser.rawValue,
                    summary: "Run configured macro \(slot.rawValue): \(describeActionForDiff(action))",
                    scope: "macros.actions.\(slot.rawValue)",
                    command: canonicalCommand,
                    tool: tool.rawValue,
                    argumentsSha256: argsSha,
                    diffLines: ["! execute \(slot.rawValue): \(describeActionForDiff(action))"],
                    danger: true,
                    createdAtSecs: snapshot.nowEpochSecs,
                    expiresAtSecs: expiresAt,
                    proposedToml: nil,
                    slot: slot.rawValue
                )
            },
            onApproved: {
                rpcOk([
                    "status": "executed",
                    "service": macrosServiceName,
                    "tool": tool.rawValue,
                    "slot": slot.rawValue,
                    "kind": kindStr,
                ], sideEffect: .executeMacroAction(slot: slot, action: action))
            }
        )

    case .hop:
        if let err = rejectUnknownArgs(arguments, allowed: [], tool: tool) { return rpcErr(-32602, err) }
        return gateDestructiveAction(
            buildCard: { argsSha in
                StagedApprovalCard(
                    id: nextApprovalId(),
                    title: "Trigger F13 Hop",
                    badge: McpPolicyTier.promptUser.rawValue,
                    summary: "Trigger F13 Hop across OwO Mux and configured fallback terminals",
                    scope: "macros.hop",
                    command: canonicalCommand,
                    tool: tool.rawValue,
                    argumentsSha256: argsSha,
                    diffLines: ["! hop via OwO Mux or fallback_terminals (\(snapshot.config.fallbackTerminals.map(\.rawValue).joined(separator: ", ")))"],
                    danger: false,
                    createdAtSecs: snapshot.nowEpochSecs,
                    expiresAtSecs: expiresAt,
                    proposedToml: nil,
                    slot: nil
                )
            },
            onApproved: {
                let outcome = hooks.performHop(snapshot)
                return rpcOk(outcome.toJSONDictionary())
            }
        )

    case .setEnabled:
        if let err = rejectUnknownArgs(arguments, allowed: ["enabled"], tool: tool) { return rpcErr(-32602, err) }
        if let warning = snapshot.configWarning {
            return rpcErr(-32000, "refusing to stage config mutation while \(macrosDisplayPath) has a load error: \(warning)")
        }
        guard let enabled = jsonStrictBool(arguments["enabled"]) else {
            return rpcErr(-32602, "enabled must be a boolean")
        }
        var candidate = snapshot.config
        candidate.enabled = enabled
        switch validateMacrosConfig(candidate) {
        case .failure(let err):
            return rpcErr(-32602, err.description)
        case .success(let valid):
            let updatedToml = formatMacrosToml(valid)
            return gateDestructiveAction(
                buildCard: { argsSha in
                    StagedApprovalCard(
                        id: nextApprovalId(),
                        title: enabled ? "Enable OwO Macros hotkeys" : "Disable OwO Macros hotkeys",
                        badge: McpPolicyTier.promptUser.rawValue,
                        summary: "Set macros.enabled = \(enabled) in \(macrosDisplayPath)",
                        scope: macrosDisplayPath,
                        command: canonicalCommand,
                        tool: tool.rawValue,
                        argumentsSha256: argsSha,
                        diffLines: [
                            "- enabled = \(snapshot.config.enabled)",
                            "+ enabled = \(enabled)",
                        ],
                        danger: false,
                        createdAtSecs: snapshot.nowEpochSecs,
                        expiresAtSecs: expiresAt,
                        proposedToml: updatedToml,
                        slot: nil
                    )
                },
                onApproved: {
                    rpcOk([
                        "status": "applied",
                        "service": macrosServiceName,
                        "tool": tool.rawValue,
                        "enabled": enabled,
                        "config_path": macrosDisplayPath,
                    ], sideEffect: .applyConfigToml(toml: updatedToml, summary: "set_enabled \(enabled)"))
                }
            )
        }

    case .setHopSettings:
        if let err = rejectUnknownArgs(arguments, allowed: ["mux_probe_timeout_ms", "fallback_terminals"], tool: tool) {
            return rpcErr(-32602, err)
        }
        if let warning = snapshot.configWarning {
            return rpcErr(-32000, "refusing to stage config mutation while \(macrosDisplayPath) has a load error: \(warning)")
        }
        let hasTimeout = arguments["mux_probe_timeout_ms"] != nil
        let hasTerminals = arguments["fallback_terminals"] != nil
        guard hasTimeout || hasTerminals else {
            return rpcErr(-32602, "set_hop_settings requires at least one of 'mux_probe_timeout_ms' or 'fallback_terminals'")
        }
        var candidate = snapshot.config
        var diffLines: [String] = []
        if let rawTimeout = arguments["mux_probe_timeout_ms"] {
            guard let timeout64 = jsonStrictInt64(rawTimeout),
                  timeout64 >= Int64(minMuxProbeTimeoutMs),
                  timeout64 <= Int64(maxMuxProbeTimeoutMs) else {
                return rpcErr(-32602, "mux_probe_timeout_ms must be an integer between \(minMuxProbeTimeoutMs) and \(maxMuxProbeTimeoutMs)")
            }
            let timeout = Int(timeout64)
            candidate.muxProbeTimeoutMs = timeout
            diffLines.append("- mux_probe_timeout_ms = \(snapshot.config.muxProbeTimeoutMs)")
            diffLines.append("+ mux_probe_timeout_ms = \(timeout)")
        }
        if let rawTerminals = arguments["fallback_terminals"] {
            guard let rawList = rawTerminals as? [Any] else {
                return rpcErr(-32602, "fallback_terminals must be an array of strings (ghostty, iterm2, terminal)")
            }
            var parsedTerminals: [FallbackTerminal] = []
            var seen = Set<FallbackTerminal>()
            for item in rawList {
                guard let name = item as? String, let term = FallbackTerminal(rawValue: name) else {
                    return rpcErr(-32602, "fallback_terminals items must be 'ghostty', 'iterm2', or 'terminal'")
                }
                guard seen.insert(term).inserted else {
                    return rpcErr(-32602, "fallback_terminals must not contain duplicate entries")
                }
                parsedTerminals.append(term)
            }
            candidate.fallbackTerminals = parsedTerminals
            diffLines.append("- fallback_terminals = [\(snapshot.config.fallbackTerminals.map(\.rawValue).joined(separator: ", "))]")
            diffLines.append("+ fallback_terminals = [\(parsedTerminals.map(\.rawValue).joined(separator: ", "))]")
        }
        switch validateMacrosConfig(candidate) {
        case .failure(let err):
            return rpcErr(-32602, err.description)
        case .success(let valid):
            let updatedToml = formatMacrosToml(valid)
            return gateDestructiveAction(
                buildCard: { argsSha in
                    StagedApprovalCard(
                        id: nextApprovalId(),
                        title: "Update F13 Hop settings",
                        badge: McpPolicyTier.promptUser.rawValue,
                        summary: "Update hop settings in \(macrosDisplayPath)",
                        scope: macrosDisplayPath,
                        command: canonicalCommand,
                        tool: tool.rawValue,
                        argumentsSha256: argsSha,
                        diffLines: diffLines,
                        danger: false,
                        createdAtSecs: snapshot.nowEpochSecs,
                        expiresAtSecs: expiresAt,
                        proposedToml: updatedToml,
                        slot: nil
                    )
                },
                onApproved: {
                    rpcOk([
                        "status": "applied",
                        "service": macrosServiceName,
                        "tool": tool.rawValue,
                        "mux_probe_timeout_ms": valid.muxProbeTimeoutMs,
                        "fallback_terminals": valid.fallbackTerminals.map(\.rawValue),
                        "config_path": macrosDisplayPath,
                    ], sideEffect: .applyConfigToml(toml: updatedToml, summary: "set_hop_settings"))
                }
            )
        }

    case .reloadConfig:
        if let err = rejectUnknownArgs(arguments, allowed: [], tool: tool) { return rpcErr(-32602, err) }
        let outcome = hooks.performReloadConfig(snapshot)
        return rpcOk(outcome.toJSONDictionary())

    case .repairConfig:
        if let err = rejectUnknownArgs(arguments, allowed: ["toml", "force"], tool: tool) { return rpcErr(-32602, err) }
        let force: Bool
        if let rawForce = arguments["force"] {
            guard let parsedForce = jsonStrictBool(rawForce) else {
                return rpcErr(-32602, "force must be a boolean")
            }
            force = parsedForce
        } else {
            force = false
        }
        let hadWarning = snapshot.configWarning != nil
        if !hadWarning && !force {
            return rpcErr(-32602, "\(macrosDisplayPath) has no load error; pass force: true to reset or replace a healthy config")
        }
        let mode: String
        let validatedConfig: MacrosConfig
        if let rawToml = arguments["toml"] {
            guard let tomlStr = rawToml as? String, !tomlStr.isEmpty, tomlStr.utf8.count <= 65_536 else {
                return rpcErr(-32602, "toml must be a non-empty string of at most 65536 bytes")
            }
            switch parseMacrosToml(tomlStr) {
            case .failure(let err):
                return rpcErr(-32602, "invalid replacement macros.toml: \(err.description)")
            case .success(let valid):
                validatedConfig = valid
                mode = "replace"
            }
        } else {
            validatedConfig = .default
            mode = "reset"
        }
        let replacementToml = formatMacrosToml(validatedConfig)
        return gateDestructiveAction(
            buildCard: { argsSha in
                StagedApprovalCard(
                    id: nextApprovalId(),
                    title: mode == "reset" ? "Reset macros.toml to defaults" : "Replace macros.toml",
                    badge: McpPolicyTier.promptUser.rawValue,
                    summary: "Back up \(macrosDisplayPath) (0600) and write validated \(mode) config",
                    scope: macrosDisplayPath,
                    command: canonicalCommand,
                    tool: tool.rawValue,
                    argumentsSha256: argsSha,
                    diffLines: [
                        "! backup \(macrosDisplayPath) -> \(macrosDisplayPath).broken.<ts>.bak (0600)",
                        "+ write validated \(mode) config (profile=\(validatedConfig.keypadProfile.rawValue), enabled=\(validatedConfig.enabled), hop=\(validatedConfig.hopHotkey))",
                    ],
                    danger: true,
                    createdAtSecs: snapshot.nowEpochSecs,
                    expiresAtSecs: expiresAt,
                    proposedToml: replacementToml,
                    slot: nil
                )
            },
            onApproved: {
                switch hooks.performRepairConfig(replacementToml, snapshot.nowEpochSecs) {
                case .failure(let err):
                    return rpcErr(-32000, "failed to repair \(macrosDisplayPath): \(err.message)")
                case .success(let repairOutcome):
                    var payload: [String: Any] = [
                        "status": "repaired",
                        "service": macrosServiceName,
                        "tool": tool.rawValue,
                        "mode": mode,
                        "config_path": macrosDisplayPath,
                        "had_config_warning": hadWarning,
                        "enabled": validatedConfig.enabled,
                        "keypad_profile": validatedConfig.keypadProfile.rawValue,
                        "hop_hotkey": validatedConfig.hopHotkey,
                    ]
                    if let backupPath = repairOutcome.backupPath {
                        payload["backup_path"] = backupPath
                    }
                    return rpcOk(payload)
                }
            }
        )

    case .version:
        if let err = rejectUnknownArgs(arguments, allowed: [], tool: tool) { return rpcErr(-32602, err) }
        return rpcOk(buildMacrosVersionOutput(snapshot: snapshot))

    case .health:
        if let err = rejectUnknownArgs(arguments, allowed: [], tool: tool) { return rpcErr(-32602, err) }
        return rpcOk(buildMacrosHealthOutput(snapshot: snapshot))
    }
}
