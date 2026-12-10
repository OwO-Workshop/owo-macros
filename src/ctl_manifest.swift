import Foundation

// MARK: - Deterministic owod.sock Path Resolution (SPEC.md §2.1)

/// Error returned by deterministic `owod.sock` path resolution.
struct OwoCtlPathError: Error, Equatable {
    let message: String
}

/// Resolves `owod.sock` deterministically per `SPEC.md §2.1`:
/// `$OWO_CTL_SOCK` -> `$OWO_RUNTIME_DIR/owod.sock` -> `~/Library/Application Support/owo/owod.sock`
/// -> `<confstr(_CS_DARWIN_USER_TEMP_DIR)>/owo/owod.sock` when `SUN_LEN > 103` (never `/tmp` or `$TMPDIR`).
func resolveOwoCtlSocketPath(
    envCtlSock: String?,
    envRuntimeDir: String?,
    homeDir: String,
    darwinUserTempDir: String?
) -> Result<String, OwoCtlPathError> {
    if let override = envCtlSock, !override.isEmpty {
        if let err = validateControlSocketPath(override) {
            return .failure(OwoCtlPathError(message: "invalid $OWO_CTL_SOCK: \(err)"))
        }
        return .success(override)
    }

    let baseDir: String
    if let runtimeDir = envRuntimeDir, !runtimeDir.isEmpty {
        baseDir = runtimeDir.hasSuffix("/") ? String(runtimeDir.dropLast()) : runtimeDir
    } else {
        let trimmedHome = homeDir.hasSuffix("/") ? String(homeDir.dropLast()) : homeDir
        baseDir = trimmedHome + "/Library/Application Support/owo"
    }

    let primary = baseDir + "/owod.sock"
    if primary.utf8.count <= maxUnixSocketPathBytes {
        if let err = validateControlSocketPath(primary) {
            return .failure(OwoCtlPathError(message: "invalid owod.sock path: \(err)"))
        }
        return .success(primary)
    }

    guard let userTemp = darwinUserTempDir, !userTemp.isEmpty else {
        return .failure(OwoCtlPathError(message: "owod.sock path exceeds \(maxUnixSocketPathBytes) bytes and _CS_DARWIN_USER_TEMP_DIR is unavailable"))
    }
    let trimmedTemp = userTemp.hasSuffix("/") ? String(userTemp.dropLast()) : userTemp
    let fallback = trimmedTemp + "/owo/owod.sock"
    if let err = validateControlSocketPath(fallback) {
        return .failure(OwoCtlPathError(message: "fallback owod.sock path invalid: \(err)"))
    }
    return .success(fallback)
}

// MARK: - Odd Client Request ID Generator (SPEC.md §5.1)

/// Generates strictly odd positive client-initiated `req.id` values (`1, 3, 5, ...`).
struct OwoCtlClientIdGenerator {
    private var nextId: UInt64 = 1

    mutating func next() -> UInt64 {
        let id = nextId
        nextId &+= 2
        if nextId == 0 || nextId % 2 == 0 {
            nextId = 1
        }
        return id
    }
}

// MARK: - AbilityManifest & Message Builders

/// Returns the `risk_tier` and policy-driven `requires_approval` metadata for a `MacrosTool`.
func macrosToolRiskMetadata(
    _ tool: MacrosTool,
    policy: MacrosMcpPolicy = .defaultOpen
) -> (riskTier: String, requiresApproval: Bool) {
    let requiresApproval = policy.requiresApproval(for: tool)
    switch tool {
    case .getStatus, .listActions, .getProfile, .permissionStatus, .version, .health:
        return ("read_only", requiresApproval)
    case .requestPermission, .openPermissionSettings, .runAction, .hop:
        return ("privileged", requiresApproval)
    case .setAction, .removeAction, .setProfile, .setHopHotkey,
         .setEnabled, .setHopSettings, .reloadConfig, .repairConfig:
        return ("write", requiresApproval)
    }
}

/// Converts a `MacrosTool` (`owo_macros_<action>`) into its `owo-ctl/v1` namespaced name (`macros.<action>`).
func macrosCtlCommandName(for tool: MacrosTool) -> String {
    let suffix = String(tool.rawValue.dropFirst("owo_macros_".count))
    return "\(macrosServiceName).\(suffix)"
}

/// Builds the concrete Draft 2020-12 `output_schema` for each of the 18 `macros.*` commands.
func macrosCommandOutputSchema(for commandName: String) -> [String: Any] {
    let slotEnum = MacroSlot.allCases.map(\.rawValue)
    let profileEnum = KeypadProfile.allCases.map(\.rawValue)
    let terminalEnum = FallbackTerminal.allCases.map(\.rawValue)
    let policyTierEnum = ["off", "deny", "read-only", "prompt-user", "allow"]
    let macroActionOutputSchema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "required": ["kind"],
        "properties": [
            "kind": ["type": "string", "enum": ["type", "run", "script"]],
            "label": ["type": "string", "minLength": 1, "maxLength": 64],
            "type": ["type": "string", "minLength": 1, "maxLength": 1024],
            "run": [
                "type": "array",
                "minItems": 1,
                "maxItems": 32,
                "items": ["type": "string", "minLength": 1, "maxLength": 512],
            ],
            "script": ["type": "string", "minLength": 1, "maxLength": 512],
        ],
    ]

    switch commandName {
    case "macros.get_status":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": [
                "service", "bundle_id", "version", "pid", "uptime_secs",
                "enabled", "keypad_profile", "hop_hotkey", "mux_probe_timeout_ms",
                "fallback_terminals", "registered_hotkey_count", "action_count",
                "config_path", "socket_path", "policy_tier", "accessibility_granted",
            ],
            "properties": [
                "service": ["type": "string"],
                "bundle_id": ["type": "string"],
                "version": ["type": "string"],
                "pid": ["type": "integer", "minimum": 1],
                "uptime_secs": ["type": "integer", "minimum": 0],
                "enabled": ["type": "boolean"],
                "keypad_profile": ["type": "string", "enum": profileEnum],
                "hop_hotkey": ["type": "string", "minLength": 1, "maxLength": 64],
                "mux_probe_timeout_ms": ["type": "integer", "minimum": minMuxProbeTimeoutMs, "maximum": maxMuxProbeTimeoutMs],
                "fallback_terminals": [
                    "type": "array",
                    "items": ["type": "string", "enum": terminalEnum],
                    "uniqueItems": true,
                ],
                "registered_hotkey_count": ["type": "integer", "minimum": 0],
                "action_count": ["type": "integer", "minimum": 0],
                "config_path": ["type": "string"],
                "socket_path": ["type": "string"],
                "policy_tier": ["type": "string", "enum": policyTierEnum],
                "accessibility_granted": ["type": "boolean"],
                "config_warning": ["type": "string"],
            ],
        ]

    case "macros.list_actions":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["keypad_profile", "actions"],
            "properties": [
                "keypad_profile": ["type": "string", "enum": profileEnum],
                "actions": [
                    "type": "object",
                    "additionalProperties": macroActionOutputSchema,
                ],
            ],
        ]

    case "macros.get_profile":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": [
                "keypad_profile", "default_slots", "hop_hotkey",
                "enabled", "mux_probe_timeout_ms", "fallback_terminals",
            ],
            "properties": [
                "keypad_profile": ["type": "string", "enum": profileEnum],
                "default_slots": ["type": "array", "items": ["type": "string", "enum": slotEnum]],
                "hop_hotkey": ["type": "string", "minLength": 1, "maxLength": 64],
                "enabled": ["type": "boolean"],
                "mux_probe_timeout_ms": ["type": "integer", "minimum": minMuxProbeTimeoutMs, "maximum": maxMuxProbeTimeoutMs],
                "fallback_terminals": [
                    "type": "array",
                    "items": ["type": "string", "enum": terminalEnum],
                    "uniqueItems": true,
                ],
            ],
        ]

    case "macros.permission_status":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["bundle_id", "accessibility", "automation"],
            "properties": [
                "bundle_id": ["type": "string"],
                "accessibility": ["type": "string", "enum": ["granted", "not_granted"]],
                "automation": [
                    "type": "object",
                    "additionalProperties": ["type": "string"],
                ],
            ],
        ]

    case "macros.request_permission":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["permission", "prompted", "status"],
            "properties": [
                "permission": ["type": "string", "enum": ["accessibility", "automation"]],
                "target_bundle_id": ["type": "string", "enum": allFallbackTerminalBundleIDs],
                "prompted": ["type": "boolean"],
                "status": ["type": "string"],
            ],
        ]

    case "macros.open_permission_settings":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["permission", "opened", "url"],
            "properties": [
                "permission": ["type": "string", "enum": ["accessibility", "automation"]],
                "opened": ["type": "boolean"],
                "url": ["type": "string"],
            ],
        ]

    case "macros.set_action", "macros.remove_action":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["status", "service", "tool", "slot", "config_path"],
            "properties": [
                "status": ["type": "string", "enum": ["applied"]],
                "service": ["type": "string"],
                "tool": ["type": "string"],
                "slot": ["type": "string", "enum": slotEnum],
                "config_path": ["type": "string"],
            ],
        ]

    case "macros.set_profile":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["status", "service", "tool", "keypad_profile", "config_path"],
            "properties": [
                "status": ["type": "string", "enum": ["applied"]],
                "service": ["type": "string"],
                "tool": ["type": "string"],
                "keypad_profile": ["type": "string", "enum": profileEnum],
                "config_path": ["type": "string"],
            ],
        ]

    case "macros.set_hop_hotkey":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["status", "service", "tool", "hop_hotkey", "config_path"],
            "properties": [
                "status": ["type": "string", "enum": ["applied"]],
                "service": ["type": "string"],
                "tool": ["type": "string"],
                "hop_hotkey": ["type": "string", "minLength": 1, "maxLength": 64],
                "config_path": ["type": "string"],
            ],
        ]

    case "macros.run_action":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["status", "service", "tool", "slot", "kind"],
            "properties": [
                "status": ["type": "string", "enum": ["executed"]],
                "service": ["type": "string"],
                "tool": ["type": "string"],
                "slot": ["type": "string", "enum": slotEnum],
                "kind": ["type": "string", "enum": ["type", "run", "script"]],
            ],
        ]

    case "macros.hop":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["status", "service", "tool", "route", "action"],
            "properties": [
                "status": ["type": "string", "enum": ["ok", "noop"]],
                "service": ["type": "string"],
                "tool": ["type": "string"],
                "route": ["type": "string", "enum": ["owod_mux", "direct_mux", "fallback_terminal", "none"]],
                "action": ["type": "string", "enum": ["next_attention", "cycle_sessions", "focus", "activate", "nothing"]],
                "target_app": ["type": "string"],
                "session_id": ["type": "string"],
                "reason": ["type": "string"],
            ],
        ]

    case "macros.set_enabled":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["status", "service", "tool", "enabled", "config_path"],
            "properties": [
                "status": ["type": "string", "enum": ["applied"]],
                "service": ["type": "string"],
                "tool": ["type": "string"],
                "enabled": ["type": "boolean"],
                "config_path": ["type": "string"],
            ],
        ]

    case "macros.set_hop_settings":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["status", "service", "tool", "mux_probe_timeout_ms", "fallback_terminals", "config_path"],
            "properties": [
                "status": ["type": "string", "enum": ["applied"]],
                "service": ["type": "string"],
                "tool": ["type": "string"],
                "mux_probe_timeout_ms": ["type": "integer", "minimum": minMuxProbeTimeoutMs, "maximum": maxMuxProbeTimeoutMs],
                "fallback_terminals": [
                    "type": "array",
                    "items": ["type": "string", "enum": terminalEnum],
                    "uniqueItems": true,
                ],
                "config_path": ["type": "string"],
            ],
        ]

    case "macros.reload_config":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": [
                "status", "service", "tool", "config_path",
                "enabled", "keypad_profile", "hop_hotkey",
                "registered_hotkey_count", "action_count",
            ],
            "properties": [
                "status": ["type": "string", "enum": ["reloaded", "degraded"]],
                "service": ["type": "string"],
                "tool": ["type": "string"],
                "config_path": ["type": "string"],
                "enabled": ["type": "boolean"],
                "keypad_profile": ["type": "string", "enum": profileEnum],
                "hop_hotkey": ["type": "string", "minLength": 1, "maxLength": 64],
                "registered_hotkey_count": ["type": "integer", "minimum": 0],
                "action_count": ["type": "integer", "minimum": 0],
                "config_warning": ["type": "string"],
            ],
        ]

    case "macros.repair_config":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": [
                "status", "service", "tool", "mode", "config_path",
                "had_config_warning", "enabled", "keypad_profile", "hop_hotkey",
            ],
            "properties": [
                "status": ["type": "string", "enum": ["repaired"]],
                "service": ["type": "string"],
                "tool": ["type": "string"],
                "mode": ["type": "string", "enum": ["reset", "replace"]],
                "config_path": ["type": "string"],
                "backup_path": ["type": "string"],
                "had_config_warning": ["type": "boolean"],
                "enabled": ["type": "boolean"],
                "keypad_profile": ["type": "string", "enum": profileEnum],
                "hop_hotkey": ["type": "string", "minLength": 1, "maxLength": 64],
            ],
        ]

    case "macros.version":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["service", "version", "bundle_id", "protocol", "protocol_semver", "min_protocol_semver"],
            "properties": [
                "service": ["type": "string"],
                "version": ["type": "string"],
                "bundle_id": ["type": "string"],
                "protocol": ["type": "string"],
                "protocol_semver": ["type": "string"],
                "min_protocol_semver": ["type": "string"],
                "negotiated_protocol_semver": ["type": "string"],
            ],
        ]

    case "macros.health":
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["status", "service_id", "version", "uptime_secs", "subsystems"],
            "properties": [
                "status": ["type": "string", "enum": ["starting", "healthy", "degraded", "error", "stopping"]],
                "service_id": ["type": "string"],
                "version": ["type": "string"],
                "uptime_secs": ["type": "integer", "minimum": 0],
                "subsystems": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "required": ["name", "status", "detail"],
                        "properties": [
                            "name": ["type": "string"],
                            "status": ["type": "string", "enum": ["healthy", "degraded", "error"]],
                            "detail": ["type": "string"],
                        ],
                    ],
                ],
            ],
        ]

    default:
        return [
            "type": "object",
            "additionalProperties": false,
            "properties": [:],
        ]
    }
}

/// Builds the canonical `owo-ctl/v1` `AbilityManifest` (`abilities.schema.json`) for OwO Macros.
func buildMacrosAbilityManifest(policy: MacrosMcpPolicy = .defaultOpen) -> [String: Any] {
    let commands: [[String: Any]] = MacrosTool.allCases.map { tool in
        let name = macrosCtlCommandName(for: tool)
        let risk = macrosToolRiskMetadata(tool, policy: policy)
        return [
            "name": name,
            "description": tool.description,
            "input_schema": tool.inputSchema,
            "output_schema": macrosCommandOutputSchema(for: name),
            "risk_tier": risk.riskTier,
            "requires_approval": risk.requiresApproval,
        ]
    }

    let events: [[String: Any]] = [
        [
            "topic": "macros.trigger",
            "description": "Metadata-only notification emitted when a macro hotkey fires (slot, action kind, optional label; never typed text or secrets).",
            "payload_schema": [
                "type": "object",
                "additionalProperties": false,
                "required": ["slot", "kind"],
                "properties": [
                    "slot": ["type": "string", "enum": MacroSlot.allCases.map(\.rawValue)],
                    "kind": ["type": "string", "enum": ["type", "run", "script"]],
                    "label": ["type": "string", "minLength": 1, "maxLength": 64],
                ],
            ],
        ]
    ]

    let surfaces: [[String: Any]] = [
        [
            "surface": "macros",
            "title": "OwO Macros",
            "description": "Configure macro slots, keypad profile, and F13 Hop hotkey.",
        ],
        [
            "surface": "macros",
            "path": "setup",
            "title": "OwO Macros Setup",
            "description": "First-run setup and macOS Accessibility/Automation permissions.",
        ],
    ]

    return [
        "commands": commands,
        "events": events,
        "surfaces": surfaces,
    ]
}

/// Builds the mandatory frame #1 `hello` request envelope (`role: "product"`, `service_id: "macros"`).
func buildOwoCtlHelloEnvelope(
    id: UInt64,
    version: String,
    pid: UInt32,
    instanceId: String
) -> [String: Any] {
    return [
        "type": "req",
        "id": id,
        "method": "hello",
        "params": [
            "protocol": owoCtlProtocolName,
            "protocol_version": owoCtlProtocolSemver,
            "min_protocol_version": owoCtlMinProtocolSemver,
            "spec_version": owoCtlSpecVersion,
            "max_frame_bytes": owoCtlMaxFrameBytes,
            "role": "product",
            "client": [
                "service_id": macrosServiceName,
                "version": version,
                "pid": pid,
                "instance_id": instanceId,
            ],
            "capabilities": owoCtlCapabilities,
        ],
    ]
}

/// Builds the `register` request envelope carrying the live `AbilityManifest` and standalone `direct_socket_path`.
func buildOwoCtlRegisterEnvelope(
    id: UInt64,
    version: String,
    pid: UInt32,
    directSocketPath: String = macrosSocketDisplayPath,
    policy: MacrosMcpPolicy = .defaultOpen
) -> [String: Any] {
    var params: [String: Any] = [
        "service_id": macrosServiceName,
        "version": version,
        "pid": pid,
        "capabilities": owoCtlCapabilities,
        "abilities": buildMacrosAbilityManifest(policy: policy),
    ]
    if directSocketPath.utf8.count <= maxUnixSocketPathBytes && !directSocketPath.isEmpty {
        params["direct_socket_path"] = directSocketPath
    }
    return [
        "type": "req",
        "id": id,
        "method": "register",
        "params": params,
    ]
}

/// Builds a `health.report` notification envelope from the current runtime snapshot.
func buildOwoCtlHealthReportEnvelope(snapshot: RpcRuntimeSnapshot, nowMs: UInt64) -> [String: Any] {
    return [
        "type": "notify",
        "method": "health.report",
        "ts_ms": nowMs,
        "params": buildMacrosHealthOutput(snapshot: snapshot),
    ]
}

/// Builds a metadata-only `macros.trigger` `event.emit` notification (`<= 4_096` B, never typed text or secrets).
func buildMacrosTriggerEventEnvelope(
    slot: MacroSlot,
    action: MacroAction,
    nowMs: UInt64
) -> [String: Any]? {
    let kindStr: String
    switch action.kind {
    case .type: kindStr = "type"
    case .run: kindStr = "run"
    case .script: kindStr = "script"
    }
    var payload: [String: Any] = [
        "slot": slot.rawValue,
        "kind": kindStr,
    ]
    if let label = action.label, !label.isEmpty {
        payload["label"] = String(label.prefix(64))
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
        "method": "event.emit",
        "ts_ms": nowMs,
        "params": [
            "topic": "macros.trigger",
            "source_service": macrosServiceName,
            "payload": payload,
        ],
    ]
}

/// Builds a `command.invoke` request envelope (e.g., for `F13` Hop -> `mux.list_sessions` / `mux.focus_next_attention` / `mux.cycle_session`).
func buildOwoCtlCommandInvokeEnvelope(
    id: UInt64,
    command: String,
    arguments: [String: Any] = [:],
    timeoutMs: Int? = nil
) -> [String: Any] {
    var params: [String: Any] = [
        "command": command,
        "arguments": arguments,
    ]
    if let timeoutMs {
        params["timeout_ms"] = max(100, min(30_000, timeoutMs))
    }
    return [
        "type": "req",
        "id": id,
        "method": "command.invoke",
        "params": params,
    ]
}

/// Parses `mux.list_sessions` output returned via `owod.sock` `command.invoke`.
func parseOwoCtlMuxSessionsOutput(_ output: [String: Any]) -> (live: Bool, hasAttention: Bool) {
    guard let sessions = output["sessions"] as? [[String: Any]], !sessions.isEmpty else {
        return (false, false)
    }
    let attentionStatuses: Set<String> = ["needs_attention", "error"]
    let hasAttention = sessions.contains { session in
        guard let status = session["status"] as? String else { return false }
        return attentionStatuses.contains(status)
    }
    return (true, hasAttention)
}
