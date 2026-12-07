// Pure Service RPC v1 framing, mcp-policy.toml evaluation, and Pillar 5 owo_macros_* MCP dispatcher.
// Foundation-only: zero disk, socket, clock, or AppKit I/O so tests.swift exercises every branch directly.
import Foundation

/// OwO Service RPC protocol version (matches `owo-ipc::SERVICE_RPC_VERSION`).
let serviceRpcVersion = 1

/// Strict maximum NDJSON frame size in bytes (1 MiB, matching `owo-ipc::MAX_FRAME_BYTES`).
let maxRpcFrameBytes = 1_048_576

/// Maximum JSON nesting depth allowed on incoming IPC frames.
let maxRpcJsonDepth = 64

/// Default lifetime (10 minutes) for a staged Concept C Micro-Approval Card.
let approvalCardTtlSecs: UInt64 = 600

/// Maximum concurrent pending Micro-Approval Cards (anti-DoS bound).
let maxPendingApprovalCards = 64

/// Canonical service identity reported over Service RPC v1.
let macrosServiceName = "macros"
let macrosBundleIdentifier = "dev.constdecimalserrno.owo-macros"
let macrosSocketDisplayPath = "~/Library/Application Support/owo/macros/control.sock"
let mcpPolicyDisplayPath = "~/.config/owo/mcp-policy.toml"

/// Validates a Unix socket path against emptiness, traversal (`..`), NUL/control bytes, and `sun_path` cap.
func validateControlSocketPath(_ path: String) -> String? {
    let bytes = Array(path.utf8)
    guard !bytes.isEmpty else { return "socket path is empty" }
    guard bytes.count <= maxUnixSocketPathBytes else {
        return "socket path is \(bytes.count) bytes, exceeding macOS \(maxUnixSocketPathBytes)-byte sun_path limit"
    }
    if bytes.contains(where: { $0 == 0 || $0 < 0x20 || $0 == 0x7F }) {
        return "socket path contains NUL or control characters"
    }
    if path.utf8.split(separator: UInt8(ascii: "/")).contains(where: { $0.elementsEqual("..".utf8) }) {
        return "socket path contains disallowed '..' traversal"
    }
    return nil
}

/// Fail-closed MCP capability tiers per `.owo-spec/schemas/v1/mcp-policy.schema.json`.
enum McpPolicyTier: String, Equatable {
    case off = "off"
    case readOnly = "read-only"
    case promptUser = "prompt-user"
    case allow = "allow"

    var isEnabled: Bool { self != .off }
}

/// Bounded read state of `~/.config/owo/mcp-policy.toml` passed from the I/O shell into pure policy evaluation.
enum McpPolicySource: Equatable {
    case missing
    case loaded(String)
    case unusable(String)
}

/// Evaluated MCP policy for `services.macros`.
struct MacrosMcpPolicy: Equatable {
    let tier: McpPolicyTier
    let reason: String?
}

/// Strips inline `#` comments outside quotes and trims ASCII whitespace from a single TOML line.
private func stripPolicyTomlComment(_ rawLine: String) -> String {
    var out = ""
    var inDouble = false
    var inSingle = false
    var escaped = false
    for ch in rawLine {
        if inDouble {
            out.append(ch)
            if escaped { escaped = false }
            else if ch == "\\" { escaped = true }
            else if ch == "\"" { inDouble = false }
            continue
        }
        if inSingle {
            out.append(ch)
            if ch == "'" { inSingle = false }
            continue
        }
        if ch == "\"" { inDouble = true; out.append(ch); continue }
        if ch == "'" { inSingle = true; out.append(ch); continue }
        if ch == "#" { break }
        out.append(ch)
    }
    return out.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Parses a quoted TOML string literal (basic or literal) on one line.
private func parsePolicyTomlString(_ raw: String) -> String? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("\"") && s.hasSuffix("\"") && s.count >= 2 {
        return String(s.dropFirst().dropLast())
    }
    if s.hasPrefix("'") && s.hasSuffix("'") && s.count >= 2 {
        return String(s.dropFirst().dropLast())
    }
    return nil
}

/// Returns whether a TOML table header belongs to the `mcp-policy.schema.json` root surface.
private func isAllowedPolicySection(_ section: String) -> Bool {
    if section == "services" || section == "profiles" || section == "audit" { return true }
    if section.hasPrefix("services.") {
        let name = String(section.dropFirst("services.".count))
        return ["control", "mux", "speak", "hardware", "macros", "print", "maker", "config", "harness"].contains(name)
    }
    if section.hasPrefix("profiles.") {
        let rest = String(section.dropFirst("profiles.".count))
        let parts = rest.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 2 else { return false }
        let profile = String(parts[0])
        guard !profile.isEmpty, profile.count <= 32,
              profile.unicodeScalars.allSatisfy({
                  ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "-" || $0 == "_"
              }) else {
            return false
        }
        return parts.count == 1 || parts[1] == "services"
    }
    return false
}

/// Counts net unquoted `[` / `]` bracket balance on one TOML line (for multi-line arrays in non-macros sections).
private func policyLineBracketDelta(_ line: String) -> Int {
    var delta = 0
    var inDouble = false
    var inSingle = false
    var escaped = false
    for ch in line {
        if inDouble {
            if escaped { escaped = false }
            else if ch == "\\" { escaped = true }
            else if ch == "\"" { inDouble = false }
            continue
        }
        if inSingle {
            if ch == "'" { inSingle = false }
            continue
        }
        if ch == "\"" { inDouble = true }
        else if ch == "'" { inSingle = true }
        else if ch == "[" { delta += 1 }
        else if ch == "]" { delta -= 1 }
    }
    return delta
}

/// Evaluates `~/.config/owo/mcp-policy.toml` for `services.macros` (fail-closed to `.off` on any error or violated const).
func evaluateMacrosMcpPolicy(_ source: McpPolicySource) -> MacrosMcpPolicy {
    switch source {
    case .missing:
        // Standalone default per products/owo-macros.md §3; read-only queries run directly, mutations/exec denied until opted in.
        return MacrosMcpPolicy(tier: .readOnly, reason: nil)
    case .unusable(let why):
        return MacrosMcpPolicy(tier: .off, reason: why)
    case .loaded(let text):
        var section = ""
        var seenSections: Set<String> = []
        var seenRootKeys: Set<String> = []
        var seenMacrosKeys: Set<String> = []
        var schemaVersion: Int?
        var defaultAction: McpPolicyTier?
        var sawMacrosSection = false
        var macrosMode: McpPolicyTier?
        var arrayDepth = 0

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = stripPolicyTomlComment(String(rawLine))
            if line.isEmpty { continue }

            // Continue skipping multi-line array elements in other valid sections (e.g. [profiles.dev].tool_allowlist).
            if arrayDepth > 0 {
                arrayDepth += policyLineBracketDelta(line)
                if arrayDepth < 0 {
                    return MacrosMcpPolicy(tier: .off, reason: "unbalanced array brackets in \(mcpPolicyDisplayPath)")
                }
                continue
            }

            if line.hasPrefix("[") {
                guard line.hasSuffix("]"), !line.hasPrefix("[[") else {
                    return MacrosMcpPolicy(tier: .off, reason: "invalid TOML table header in \(mcpPolicyDisplayPath)")
                }
                let header = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !header.isEmpty, !header.contains("["), isAllowedPolicySection(header) else {
                    return MacrosMcpPolicy(tier: .off, reason: "unknown or malformed TOML section '[\(header)]' in \(mcpPolicyDisplayPath)")
                }
                guard seenSections.insert(header).inserted else {
                    return MacrosMcpPolicy(tier: .off, reason: "duplicate TOML section '[\(header)]' in \(mcpPolicyDisplayPath)")
                }
                section = header
                if section == "services.macros" { sawMacrosSection = true }
                continue
            }

            guard let eqIdx = line.firstIndex(of: "=") else {
                return MacrosMcpPolicy(tier: .off, reason: "malformed TOML line in \(mcpPolicyDisplayPath)")
            }
            let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let val = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !val.isEmpty else {
                return MacrosMcpPolicy(tier: .off, reason: "empty key or value in \(mcpPolicyDisplayPath)")
            }

            if section.isEmpty {
                guard seenRootKeys.insert(key).inserted else {
                    return MacrosMcpPolicy(tier: .off, reason: "duplicate top-level key '\(key)' in \(mcpPolicyDisplayPath)")
                }
                switch key {
                case "schema_version":
                    guard let v = Int(val), v == 1 else {
                        return MacrosMcpPolicy(tier: .off, reason: "unsupported mcp-policy schema_version")
                    }
                    schemaVersion = v
                case "default_action":
                    guard let s = parsePolicyTomlString(val), let tier = McpPolicyTier(rawValue: s) else {
                        return MacrosMcpPolicy(tier: .off, reason: "invalid default_action in \(mcpPolicyDisplayPath)")
                    }
                    defaultAction = tier
                case "fail_closed_on_invalid":
                    guard val == "true" else {
                        return MacrosMcpPolicy(tier: .off, reason: "fail_closed_on_invalid must be true")
                    }
                case "immutable_via_mcp":
                    guard val == "true" else {
                        return MacrosMcpPolicy(tier: .off, reason: "immutable_via_mcp must be true")
                    }
                default:
                    return MacrosMcpPolicy(tier: .off, reason: "unknown top-level key '\(key)' in \(mcpPolicyDisplayPath)")
                }
            } else if section == "services.macros" {
                guard seenMacrosKeys.insert(key).inserted else {
                    return MacrosMcpPolicy(tier: .off, reason: "duplicate services.macros key '\(key)'")
                }
                switch key {
                case "mode":
                    guard let s = parsePolicyTomlString(val), let tier = McpPolicyTier(rawValue: s) else {
                        return MacrosMcpPolicy(tier: .off, reason: "invalid services.macros.mode")
                    }
                    macrosMode = tier
                case "allow_unapproved_writes":
                    guard val == "false" else {
                        return MacrosMcpPolicy(tier: .off, reason: "services.macros.allow_unapproved_writes must be false")
                    }
                case "allow_unapproved_exec":
                    guard val == "false" else {
                        return MacrosMcpPolicy(tier: .off, reason: "services.macros.allow_unapproved_exec must be false")
                    }
                default:
                    return MacrosMcpPolicy(tier: .off, reason: "unknown services.macros key '\(key)'")
                }
            } else {
                let delta = policyLineBracketDelta(val)
                if delta < 0 {
                    return MacrosMcpPolicy(tier: .off, reason: "unbalanced array brackets in \(mcpPolicyDisplayPath)")
                }
                arrayDepth = delta
            }
        }

        guard arrayDepth == 0 else {
            return MacrosMcpPolicy(tier: .off, reason: "unterminated array in \(mcpPolicyDisplayPath)")
        }
        guard schemaVersion == 1, let fallbackTier = defaultAction else {
            return MacrosMcpPolicy(tier: .off, reason: "missing required schema_version or default_action in \(mcpPolicyDisplayPath)")
        }
        if sawMacrosSection && macrosMode == nil {
            return MacrosMcpPolicy(tier: .off, reason: "services.macros section missing required mode")
        }
        return MacrosMcpPolicy(tier: macrosMode ?? fallbackTier, reason: nil)
    }
}

/// JSON-RPC 2.0 request identifier (`int`, `string`, or `null`).
enum RpcId: Equatable {
    case int(Int64)
    case string(String)
    case null

    var jsonValue: Any {
        switch self {
        case .int(let n): return NSNumber(value: n)
        case .string(let s): return s
        case .null: return NSNull()
        }
    }
}

/// Parsed Service RPC v1 JSON-RPC 2.0 request envelope.
struct RpcRequest {
    let id: RpcId
    let method: String
    let params: [String: Any]
}

/// Typed framing and envelope errors for incoming Service RPC v1 lines.
enum RpcFrameError: Equatable, Error {
    case emptyFrame
    case frameTooLarge(maxBytes: Int)
    case invalidUTF8
    case invalidJSON
    case jsonTooDeep(maxDepth: Int)
    case invalidRequest(String)

    var rpcCode: Int {
        switch self {
        case .emptyFrame, .frameTooLarge, .invalidUTF8, .invalidJSON, .jsonTooDeep:
            return -32700
        case .invalidRequest:
            return -32600
        }
    }

    var message: String {
        switch self {
        case .emptyFrame: return "empty NDJSON frame"
        case .frameTooLarge(let maxBytes): return "RPC frame exceeds \(maxBytes) byte limit"
        case .invalidUTF8: return "RPC frame is not valid UTF-8"
        case .invalidJSON: return "parse error: malformed JSON frame"
        case .jsonTooDeep(let maxDepth): return "JSON nesting exceeds maximum depth (\(maxDepth))"
        case .invalidRequest(let detail): return detail
        }
    }
}

/// Pure UTF-8 byte scanner verifying JSON object/array nesting depth does not exceed `maxDepth`.
func checkRpcJsonDepth(_ data: Data, maxDepth: Int = maxRpcJsonDepth) -> Bool {
    var depth = 0
    var inString = false
    var escaped = false
    for byte in data {
        if inString {
            if escaped { escaped = false }
            else if byte == 0x5C { escaped = true } // '\'
            else if byte == 0x22 { inString = false } // '"'
            continue
        }
        switch byte {
        case 0x22: // '"'
            inString = true
        case 0x7B, 0x5B: // '{', '['
            depth += 1
            if depth > maxDepth { return false }
        case 0x7D, 0x5D: // '}', ']'
            if depth > 0 { depth -= 1 }
        default:
            break
        }
    }
    return true
}

/// Parses one bounded NDJSON Service RPC v1 request frame without force unwraps.
func parseRpcRequestFrame(_ data: Data) -> Result<RpcRequest, RpcFrameError> {
    if data.count > maxRpcFrameBytes {
        return .failure(.frameTooLarge(maxBytes: maxRpcFrameBytes))
    }
    guard let rawStr = String(data: data, encoding: .utf8) else {
        return .failure(.invalidUTF8)
    }
    let trimmed = rawStr.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
        return .failure(.emptyFrame)
    }
    let trimmedData = Data(trimmed.utf8)
    guard checkRpcJsonDepth(trimmedData, maxDepth: maxRpcJsonDepth) else {
        return .failure(.jsonTooDeep(maxDepth: maxRpcJsonDepth))
    }
    guard let root = (try? JSONSerialization.jsonObject(with: trimmedData)) as? [String: Any] else {
        return .failure(.invalidJSON)
    }

    guard let version = root["jsonrpc"] as? String, version == "2.0" else {
        return .failure(.invalidRequest("invalid request: jsonrpc must be \"2.0\""))
    }
    guard let rawId = root["id"] else {
        return .failure(.invalidRequest("invalid request: missing id"))
    }
    let id: RpcId
    if rawId is NSNull {
        id = .null
    } else if let str = rawId as? String {
        id = .string(str)
    } else if let num = rawId as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
        let dbl = num.doubleValue
        let i64 = num.int64Value
        guard dbl.isFinite, Double(i64) == dbl else {
            return .failure(.invalidRequest("invalid request: id must be an integer, string, or null"))
        }
        id = .int(i64)
    } else {
        return .failure(.invalidRequest("invalid request: id must be string, number, or null"))
    }

    guard let method = root["method"] as? String, !method.isEmpty else {
        return .failure(.invalidRequest("invalid request: method must be a non-empty string"))
    }

    let params: [String: Any]
    if let rawParams = root["params"], !(rawParams is NSNull) {
        guard let dict = rawParams as? [String: Any] else {
            return .failure(.invalidRequest("invalid request: params must be a JSON object"))
        }
        params = dict
    } else {
        params = [:]
    }

    return .success(RpcRequest(id: id, method: method, params: params))
}

/// Serializes a JSON object as one bounded NDJSON line ending in `\n`.
private func encodeNdjsonLine(_ object: [String: Any]) -> Data? {
    guard JSONSerialization.isValidJSONObject(object),
          var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
        return nil
    }
    guard data.count + 1 <= maxRpcFrameBytes else { return nil }
    data.append(0x0A)
    return data
}

/// Encodes a JSON-RPC 2.0 success response frame.
func encodeRpcSuccess(id: RpcId, result: [String: Any]) -> Data {
    let envelope: [String: Any] = [
        "jsonrpc": "2.0",
        "id": id.jsonValue,
        "result": result,
    ]
    return encodeNdjsonLine(envelope) ?? encodeRpcError(id: id, code: -32603, message: "failed to encode RPC result")
}

/// Encodes a JSON-RPC 2.0 error response frame.
func encodeRpcError(id: RpcId, code: Int, message: String) -> Data {
    let envelope: [String: Any] = [
        "jsonrpc": "2.0",
        "id": id.jsonValue,
        "error": [
            "code": code,
            "message": message,
        ],
    ]
    return encodeNdjsonLine(envelope)
        ?? Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"internal error\"}}\n".utf8)
}

/// Encodes a `ToolCallResult` (`content: [{type: "text", text: "..."}], isError: bool`) matching `owo-ipc`.
private func encodeToolResult(_ payload: [String: Any], isError: Bool = false) -> [String: Any] {
    let text = compact(payload)
    return [
        "content": [
            ["type": "text", "text": text],
        ],
        "isError": isError,
    ]
}

/// All 11 mandatory Pillar 5 `owo_macros_*` tools per `.owo-spec/products/owo-macros.md` §3.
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

    /// Resolves either the full wire name (`owo_macros_<action>`) or the short action name (`<action>`).
    static func resolve(_ rawName: String) -> MacrosTool? {
        if let exact = MacrosTool(rawValue: rawName) { return exact }
        return MacrosTool(rawValue: "owo_macros_" + rawName)
    }

    var isReadOnly: Bool {
        switch self {
        case .getStatus, .listActions, .getProfile, .permissionStatus:
            return true
        case .requestPermission, .openPermissionSettings,
             .setAction, .removeAction, .setProfile, .setHopHotkey, .runAction:
            return false
        }
    }

    var isDestructive: Bool {
        switch self {
        case .setAction, .removeAction, .setProfile, .setHopHotkey, .runAction:
            return true
        case .getStatus, .listActions, .getProfile, .permissionStatus,
             .requestPermission, .openPermissionSettings:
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
            return "[Trust-boundary: prompt-user approval required] Stage a Micro-Approval Card to add or update a macro action in macros.toml."
        case .removeAction:
            return "[Trust-boundary: prompt-user approval required] Stage a Micro-Approval Card to remove a macro action from macros.toml."
        case .setProfile:
            return "[Trust-boundary: prompt-user approval required] Stage a Micro-Approval Card to switch keypad_profile in macros.toml."
        case .setHopHotkey:
            return "[Trust-boundary: prompt-user approval required] Stage a Micro-Approval Card to change hop_hotkey in macros.toml."
        case .runAction:
            return "[Trust-boundary: prompt-user approval required] Stage a Micro-Approval Card to execute a configured macro action."
        }
    }

    var inputSchema: [String: Any] {
        let slotNames = MacroSlot.allCases.map(\.rawValue)
        switch self {
        case .getStatus, .listActions, .getProfile, .permissionStatus:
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
}

/// Concept C Micro-Approval Card staged for human confirmation in `owo ui macros`.
struct StagedApprovalCard: Equatable {
    let id: String
    let title: String
    let badge: String
    let summary: String
    let scope: String
    let tool: String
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
            "tool": tool,
            "title": title,
            "badge": badge,
            "summary": summary,
            "scope": scope,
            "diff_lines": diffLines,
            "danger": danger,
            "high_risk": danger,
            "created_at_secs": createdAtSecs,
            "expires_at_secs": expiresAtSecs,
            "ui_command": "owo ui macros",
        ]
        if let proposedToml { dict["proposed_toml"] = proposedToml }
        if let slot { dict["slot"] = slot }
        return dict
    }
}

/// Side effect emitted by pure Service RPC v1 dispatch for the thin AppKit/Darwin shell to perform.
enum RpcSideEffect: Equatable {
    case none
    case requestAccessibilityPermission
    case requestAutomationPermission(bundleID: String)
    case openSystemSettings(url: String)
    case stageApproval(StagedApprovalCard)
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
        "tool": card.tool,
        "title": card.title,
        "summary": card.summary,
        "scope": card.scope,
        "diff_lines": card.diffLines,
        "danger": card.danger,
        "expires_at_secs": card.expiresAtSecs,
        "ui_command": "owo ui macros",
        "approval_hint": "Approve or deny this action via the 1-click Micro-Approval Card in `owo ui macros`.",
    ]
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
    nextApprovalId: () -> String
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
        return dispatchToolCall(request: request, snapshot: snapshot, nextApprovalId: nextApprovalId)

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

/// Dispatches `tools/call` for the 11 `owo_macros_*` tools under fail-closed `mcp-policy.toml` gating.
private func dispatchToolCall(
    request: RpcRequest,
    snapshot: RpcRuntimeSnapshot,
    nextApprovalId: () -> String
) -> RpcDispatchOutcome {
    func rpcErr(_ code: Int, _ message: String) -> RpcDispatchOutcome {
        RpcDispatchOutcome(id: request.id, responseData: encodeRpcError(id: request.id, code: code, message: message), sideEffect: .none)
    }
    func rpcOk(_ payload: [String: Any], sideEffect: RpcSideEffect = .none) -> RpcDispatchOutcome {
        RpcDispatchOutcome(id: request.id, responseData: encodeRpcSuccess(id: request.id, result: encodeToolResult(payload)), sideEffect: sideEffect)
    }

    guard let rawToolName = request.params["name"] as? String, !rawToolName.isEmpty else {
        return rpcErr(-32602, "tools/call requires string 'name'")
    }
    let arguments: [String: Any]
    if let rawArgs = request.params["arguments"], !(rawArgs is NSNull) {
        guard let dict = rawArgs as? [String: Any] else {
            return rpcErr(-32602, "tools/call 'arguments' must be a JSON object")
        }
        arguments = dict
    } else {
        arguments = [:]
    }

    guard snapshot.policy.tier.isEnabled else {
        let why = snapshot.policy.reason ?? "services.macros is disabled in \(mcpPolicyDisplayPath)"
        return rpcErr(-32003, "tool '\(rawToolName)' denied by mcp-policy: \(why)")
    }

    guard let tool = MacrosTool.resolve(rawToolName) else {
        return rpcErr(-32602, "unknown tool: \(rawToolName)")
    }

    // Fail-closed read-only enforcement: non-read-only tools require `prompt-user` or `allow` in mcp-policy.toml.
    if snapshot.policy.tier == .readOnly && !tool.isReadOnly {
        return rpcErr(-32003, "tool '\(tool.rawValue)' denied by mcp-policy: services.macros is read-only")
    }

    let expiresAt = approvalExpiryEpochSecs(now: snapshot.nowEpochSecs)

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
            var diff: [String] = []
            if let previous {
                diff.append("- [macros.actions.\(parsed.0.rawValue)] \(describeActionForDiff(previous))")
            }
            diff.append("+ [macros.actions.\(parsed.0.rawValue)] \(describeActionForDiff(parsed.1))")
            let card = StagedApprovalCard(
                id: nextApprovalId(),
                title: "Update macro action \(parsed.0.rawValue)",
                badge: McpPolicyTier.promptUser.rawValue,
                summary: "Set \(parsed.0.rawValue) in \(macrosDisplayPath)",
                scope: macrosDisplayPath,
                tool: tool.rawValue,
                diffLines: diff,
                danger: false,
                createdAtSecs: snapshot.nowEpochSecs,
                expiresAtSecs: expiresAt,
                proposedToml: formatMacrosToml(valid),
                slot: parsed.0.rawValue
            )
            return buildApprovalRequiredOutcome(id: request.id, card: card)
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
        let card = StagedApprovalCard(
            id: nextApprovalId(),
            title: "Remove macro action \(slot.rawValue)",
            badge: McpPolicyTier.promptUser.rawValue,
            summary: "Remove \(slot.rawValue) from \(macrosDisplayPath)",
            scope: macrosDisplayPath,
            tool: tool.rawValue,
            diffLines: ["- [macros.actions.\(slot.rawValue)] \(describeActionForDiff(existing))"],
            danger: false,
            createdAtSecs: snapshot.nowEpochSecs,
            expiresAtSecs: expiresAt,
            proposedToml: formatMacrosToml(candidate),
            slot: slot.rawValue
        )
        return buildApprovalRequiredOutcome(id: request.id, card: card)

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
            let card = StagedApprovalCard(
                id: nextApprovalId(),
                title: "Switch keypad profile to \(profile.rawValue)",
                badge: McpPolicyTier.promptUser.rawValue,
                summary: "Update keypad_profile in \(macrosDisplayPath)",
                scope: macrosDisplayPath,
                tool: tool.rawValue,
                diffLines: [
                    "- keypad_profile = \"\(snapshot.config.keypadProfile.rawValue)\"",
                    "+ keypad_profile = \"\(profile.rawValue)\"",
                ],
                danger: false,
                createdAtSecs: snapshot.nowEpochSecs,
                expiresAtSecs: expiresAt,
                proposedToml: formatMacrosToml(valid),
                slot: nil
            )
            return buildApprovalRequiredOutcome(id: request.id, card: card)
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
            let card = StagedApprovalCard(
                id: nextApprovalId(),
                title: "Change hop hotkey to \(valid.hopHotkey)",
                badge: McpPolicyTier.promptUser.rawValue,
                summary: "Update hop_hotkey in \(macrosDisplayPath)",
                scope: macrosDisplayPath,
                tool: tool.rawValue,
                diffLines: [
                    "- hop_hotkey = \"\(snapshot.config.hopHotkey)\"",
                    "+ hop_hotkey = \"\(valid.hopHotkey)\"",
                ],
                danger: false,
                createdAtSecs: snapshot.nowEpochSecs,
                expiresAtSecs: expiresAt,
                proposedToml: formatMacrosToml(valid),
                slot: nil
            )
            return buildApprovalRequiredOutcome(id: request.id, card: card)
        }

    case .runAction:
        if let err = rejectUnknownArgs(arguments, allowed: ["slot"], tool: tool) { return rpcErr(-32602, err) }
        guard let slotName = arguments["slot"] as? String, let slot = MacroSlot(rawValue: slotName) else {
            return rpcErr(-32602, "slot must be one of f16..f18 or macro_1..macro_8")
        }
        guard let action = snapshot.config.actions[slot] else {
            return rpcErr(-32602, "no action configured for slot '\(slot.rawValue)'")
        }
        let card = StagedApprovalCard(
            id: nextApprovalId(),
            title: "Execute macro \(slot.rawValue)",
            badge: McpPolicyTier.promptUser.rawValue,
            summary: "Run configured macro \(slot.rawValue): \(describeActionForDiff(action))",
            scope: "macros.actions.\(slot.rawValue)",
            tool: tool.rawValue,
            diffLines: ["! execute \(slot.rawValue): \(describeActionForDiff(action))"],
            danger: true,
            createdAtSecs: snapshot.nowEpochSecs,
            expiresAtSecs: expiresAt,
            proposedToml: nil,
            slot: slot.rawValue
        )
        return buildApprovalRequiredOutcome(id: request.id, card: card)
    }
}
