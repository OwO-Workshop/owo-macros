import Foundation

/// All 18 Pillar 5 `owo_macros_*` tools shared identically across `control.sock` and `owod.sock`.
enum MacrosTool: String, CaseIterable, Equatable {
    case getStatus = "owo_macros_get_status"
    case listActions = "owo_macros_list_actions"
    case getProfile = "owo_macros_get_profile"
    case permissionStatus = "owo_macros_permission_status"
    case requestPermission = "owo_macros_request_permission"
    case openPermissionSettings = "owo_macros_open_permission_settings"
    case setAction = "owo_macros_set_action"
    case removeAction = "owo_macros_remove_action"
    case setProfile = "owo_macros_set_profile"
    case setHopHotkey = "owo_macros_set_hop_hotkey"
    case runAction = "owo_macros_run_action"
    case hop = "owo_macros_hop"
    case setEnabled = "owo_macros_set_enabled"
    case setHopSettings = "owo_macros_set_hop_settings"
    case reloadConfig = "owo_macros_reload_config"
    case repairConfig = "owo_macros_repair_config"
    case version = "owo_macros_version"
    case health = "owo_macros_health"

    /// Resolves the full wire name (`owo_macros_<action>`), short name (`<action>`), or `reset_config` alias.
    static func resolve(_ rawName: String) -> MacrosTool? {
        if rawName == "reset_config" || rawName == "owo_macros_reset_config" {
            return .repairConfig
        }
        if let exact = MacrosTool(rawValue: rawName) { return exact }
        return MacrosTool(rawValue: "owo_macros_" + rawName)
    }

    var isReadOnly: Bool {
        switch self {
        case .getStatus, .listActions, .getProfile, .permissionStatus, .version, .health:
            return true
        case .requestPermission, .openPermissionSettings,
             .setAction, .removeAction, .setProfile, .setHopHotkey, .runAction,
             .hop, .setEnabled, .setHopSettings, .reloadConfig, .repairConfig:
            return false
        }
    }

    var isDestructive: Bool {
        switch self {
        case .setAction, .removeAction, .setProfile, .setHopHotkey, .runAction,
             .hop, .setEnabled, .setHopSettings, .repairConfig:
            return true
        case .getStatus, .listActions, .getProfile, .permissionStatus,
             .requestPermission, .openPermissionSettings, .reloadConfig,
             .version, .health:
            return false
        }
    }

    var description: String {
        switch self {
        case .getStatus:
            return "Return OwO Macros daemon status, active profile, hotkey count, and Accessibility state."
        case .listActions:
            return "List configured macro actions keyed by slot (f16-f18, macro_1-macro_8)."
        case .getProfile:
            return "Return active keypad profile, default slots, hop hotkey, and fallback terminal order."
        case .permissionStatus:
            return "Return in-process macOS Accessibility and Automation TCC permission status."
        case .requestPermission:
            return "Raise macOS Accessibility or Automation TCC permission prompt in-process."
        case .openPermissionSettings:
            return "Open macOS System Settings to the Accessibility or Automation privacy pane."
        case .setAction:
            return "Add or update a macro action in macros.toml."
        case .removeAction:
            return "Remove a macro action from macros.toml."
        case .setProfile:
            return "Switch keypad_profile in macros.toml."
        case .setHopHotkey:
            return "Change hop_hotkey in macros.toml."
        case .runAction:
            return "Execute a configured macro action."
        case .hop:
            return "Trigger the F13 Hop flow across OwO Mux and configured fallback terminals."
        case .setEnabled:
            return "Enable or disable global hotkey handling in macros.toml."
        case .setHopSettings:
            return "Update mux_probe_timeout_ms (50..2000) and/or fallback_terminals order in macros.toml."
        case .reloadConfig:
            return "Force an immediate reload of macros.toml and hotkey registrations."
        case .repairConfig:
            return "Atomically back up malformed macros.toml (0600), write a valid default or replacement config, and reload."
        case .version:
            return "Return OwO Macros app version, bundle identifier, and control protocol version."
        case .health:
            return "Return OwO Macros daemon health, uptime, and subsystem status."
        }
    }

    var inputSchema: [String: Any] {
        let slotNames = MacroSlot.allCases.map(\.rawValue)
        switch self {
        case .getStatus, .listActions, .getProfile, .permissionStatus,
             .hop, .reloadConfig, .version, .health:
            return ["type": "object", "additionalProperties": false, "properties": [:]]
        case .requestPermission:
            return [
                "type": "object",
                "additionalProperties": false,
                "required": ["permission"],
                "properties": [
                    "permission": ["type": "string", "enum": ["accessibility", "automation"]],
                    "target_bundle_id": ["type": "string", "enum": allFallbackTerminalBundleIDs],
                ],
            ]
        case .openPermissionSettings:
            return [
                "type": "object",
                "additionalProperties": false,
                "required": ["permission"],
                "properties": [
                    "permission": ["type": "string", "enum": ["accessibility", "automation"]],
                ],
            ]
        case .setAction:
            return [
                "type": "object",
                "additionalProperties": false,
                "required": ["slot"],
                "properties": [
                    "slot": ["type": "string", "enum": slotNames],
                    "label": ["type": "string", "minLength": 1, "maxLength": 64],
                    "type": ["type": "string", "minLength": 1, "maxLength": 1024],
                    "run": ["type": "array", "minItems": 1, "maxItems": 32, "items": ["type": "string", "minLength": 1, "maxLength": 512]],
                    "script": ["type": "string", "minLength": 1, "maxLength": 512],
                ],
            ]
        case .removeAction, .runAction:
            return [
                "type": "object",
                "additionalProperties": false,
                "required": ["slot"],
                "properties": [
                    "slot": ["type": "string", "enum": slotNames],
                ],
            ]
        case .setProfile:
            return [
                "type": "object",
                "additionalProperties": false,
                "required": ["keypad_profile"],
                "properties": [
                    "keypad_profile": ["type": "string", "enum": KeypadProfile.allCases.map(\.rawValue)],
                ],
            ]
        case .setHopHotkey:
            return [
                "type": "object",
                "additionalProperties": false,
                "required": ["hop_hotkey"],
                "properties": [
                    "hop_hotkey": ["type": "string", "minLength": 1, "maxLength": 64],
                ],
            ]
        case .setEnabled:
            return [
                "type": "object",
                "additionalProperties": false,
                "required": ["enabled"],
                "properties": [
                    "enabled": ["type": "boolean"],
                ],
            ]
        case .setHopSettings:
            return [
                "type": "object",
                "additionalProperties": false,
                "minProperties": 1,
                "properties": [
                    "mux_probe_timeout_ms": [
                        "type": "integer",
                        "minimum": minMuxProbeTimeoutMs,
                        "maximum": maxMuxProbeTimeoutMs,
                    ],
                    "fallback_terminals": [
                        "type": "array",
                        "items": ["type": "string", "enum": FallbackTerminal.allCases.map(\.rawValue)],
                        "maxItems": FallbackTerminal.allCases.count,
                        "uniqueItems": true,
                    ],
                ],
            ]
        case .repairConfig:
            return [
                "type": "object",
                "additionalProperties": false,
                "properties": [
                    "toml": ["type": "string", "minLength": 1, "maxLength": 65_536],
                    "force": ["type": "boolean"],
                ],
            ]
        }
    }
}

/// Builds the `service/describe` response payload matching `owo-ipc::ServiceDescribeResult`.
func describeMacrosService(version: String) -> [String: Any] {
    let tools: [[String: Any]] = MacrosTool.allCases.map { tool in
        [
            "name": tool.rawValue,
            "description": tool.description,
            "inputSchema": tool.inputSchema,
            "read_only": tool.isReadOnly,
            "destructive": tool.isDestructive,
        ]
    }
    return [
        "service": macrosServiceName,
        "version": version,
        "protocol_version": serviceRpcVersion,
        "protocol_semver": serviceRpcProtocolSemver,
        "tools": tools,
    ]
}

/// Immutable daemon state snapshot passed to `dispatchRpcFrame` for pure request handling.
struct RpcRuntimeSnapshot {
    var version: String
    var pid: UInt32
    var uptimeSecs: UInt64
    var nowEpochSecs: UInt64
    var config: MacrosConfig
    var configWarning: String?
    var registeredHotkeyCount: Int
    var policy: MacrosMcpPolicy
    var accessibilityGranted: Bool
    var automationPermissions: [String: String]
    var negotiatedProtocolSemver: String? = nil
}

/// Concept C Micro-Approval Card staged for human confirmation in `owo ui approve`.
struct StagedApprovalCard: Equatable {
    let id: String
    let title: String
    let badge: String
    let summary: String
    let scope: String
    let command: String
    let tool: String
    let argumentsSha256: String
    let diffLines: [String]
    let danger: Bool
    let createdAtSecs: UInt64
    let expiresAtSecs: UInt64
    let proposedToml: String?
    let slot: String?

    /// Serializes this staged card as a JSON dictionary for `0600` persistence.
    func toJSONDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "id": id,
            "status": "pending",
            "service": macrosServiceName,
            "command": command,
            "tool": tool,
            "arguments_sha256": argumentsSha256,
            "title": title,
            "badge": badge,
            "summary": summary,
            "scope": scope,
            "diff_lines": diffLines,
            "danger": danger,
            "high_risk": danger,
            "created_at_secs": createdAtSecs,
            "expires_at_secs": expiresAtSecs,
            "ui_surface": "approve",
            "ui_command": "owo ui approve",
        ]
        if let proposedToml { dict["proposed_toml"] = proposedToml }
        if let slot { dict["slot"] = slot }
        return dict
    }
}

/// Structured routing outcome returned by `owo_macros_hop` (`macros.hop`).
struct MacrosHopOutcome: Equatable {
    let status: String // "ok" | "noop"
    let route: String  // "owod_mux" | "direct_mux" | "fallback_terminal" | "none"
    let action: String // "next_attention" | "cycle_sessions" | "focus" | "activate" | "nothing"
    let targetApp: String?
    let sessionId: String?
    let reason: String?

    func toJSONDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "status": status,
            "service": macrosServiceName,
            "tool": MacrosTool.hop.rawValue,
            "route": route,
            "action": action,
        ]
        if let targetApp { dict["target_app"] = targetApp }
        if let sessionId { dict["session_id"] = sessionId }
        if let reason { dict["reason"] = reason }
        return dict
    }
}

/// Structured refreshed status returned by `owo_macros_reload_config` (`macros.reload_config`).
struct MacrosReloadOutcome: Equatable {
    let config: MacrosConfig
    let configWarning: String?
    let registeredHotkeyCount: Int

    func toJSONDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "status": configWarning == nil ? "reloaded" : "degraded",
            "service": macrosServiceName,
            "tool": MacrosTool.reloadConfig.rawValue,
            "config_path": macrosDisplayPath,
            "enabled": config.enabled,
            "keypad_profile": config.keypadProfile.rawValue,
            "hop_hotkey": config.hopHotkey,
            "registered_hotkey_count": max(0, registeredHotkeyCount),
            "action_count": config.actions.count,
        ]
        if let configWarning { dict["config_warning"] = configWarning }
        return dict
    }
}

/// Structured result of atomically backing up and replacing `macros.toml`.
struct MacrosRepairOutcome: Equatable {
    let backupPath: String?
}

/// Typed error returned by atomic config repair/backup.
struct MacrosRepairError: Error, Equatable {
    let message: String
}

/// Runtime hooks injected by the thin Darwin/AppKit shell for tools whose response carries live execution outcomes.
struct RpcRuntimeHooks {
    var performHop: (RpcRuntimeSnapshot) -> MacrosHopOutcome
    var performReloadConfig: (RpcRuntimeSnapshot) -> MacrosReloadOutcome
    var performRepairConfig: (_ replacementToml: String, _ nowEpochSecs: UInt64) -> Result<MacrosRepairOutcome, MacrosRepairError>

    static let pureDefault = RpcRuntimeHooks(
        performHop: { snapshot in
            if let warning = snapshot.configWarning {
                return MacrosHopOutcome(
                    status: "noop",
                    route: "none",
                    action: "nothing",
                    targetApp: nil,
                    sessionId: nil,
                    reason: warning
                )
            }
            if !snapshot.config.enabled {
                return MacrosHopOutcome(
                    status: "noop",
                    route: "none",
                    action: "nothing",
                    targetApp: nil,
                    sessionId: nil,
                    reason: "macros are disabled in macros.toml"
                )
            }
            if let first = snapshot.config.fallbackTerminals.first {
                return MacrosHopOutcome(
                    status: "ok",
                    route: "fallback_terminal",
                    action: "activate",
                    targetApp: first.bundleID,
                    sessionId: nil,
                    reason: nil
                )
            }
            return MacrosHopOutcome(
                status: "noop",
                route: "none",
                action: "nothing",
                targetApp: nil,
                sessionId: nil,
                reason: "no active OwO Mux or fallback terminal sessions"
            )
        },
        performReloadConfig: { snapshot in
            MacrosReloadOutcome(
                config: snapshot.config,
                configWarning: snapshot.configWarning,
                registeredHotkeyCount: snapshot.registeredHotkeyCount
            )
        },
        performRepairConfig: { _, nowEpochSecs in
            .success(MacrosRepairOutcome(backupPath: "\(macrosDisplayPath).broken.\(nowEpochSecs).bak"))
        }
    )
}

/// Builds the canonical `macros.version` / `owo_macros_version` output payload.
func buildMacrosVersionOutput(snapshot: RpcRuntimeSnapshot) -> [String: Any] {
    var output: [String: Any] = [
        "service": macrosServiceName,
        "version": snapshot.version,
        "bundle_id": macrosBundleIdentifier,
        "protocol": "\(owoCtlProtocolName)/\(owoCtlProtocolSemver)",
        "protocol_semver": owoCtlProtocolSemver,
        "min_protocol_semver": owoCtlMinProtocolSemver,
    ]
    if let negotiated = snapshot.negotiatedProtocolSemver {
        output["negotiated_protocol_semver"] = negotiated
    }
    return output
}

/// Builds the canonical `macros.health` / `owo_macros_health` output payload.
func buildMacrosHealthOutput(snapshot: RpcRuntimeSnapshot) -> [String: Any] {
    let degraded = !snapshot.accessibilityGranted || snapshot.configWarning != nil || !snapshot.config.enabled
    let status = degraded ? "degraded" : "healthy"
    let subsystems: [[String: Any]] = [
        [
            "name": "hotkeys",
            "status": snapshot.config.enabled ? "healthy" : "degraded",
            "detail": "\(snapshot.registeredHotkeyCount) registered",
        ],
        [
            "name": "accessibility",
            "status": snapshot.accessibilityGranted ? "healthy" : "degraded",
            "detail": snapshot.accessibilityGranted ? "granted" : "not_granted",
        ],
        [
            "name": "config",
            "status": snapshot.configWarning == nil ? "healthy" : "degraded",
            "detail": String((snapshot.configWarning ?? "loaded").prefix(256)),
        ],
    ]
    return [
        "service_id": macrosServiceName,
        "status": status,
        "version": snapshot.version,
        "uptime_secs": snapshot.uptimeSecs,
        "subsystems": subsystems,
    ]
}
