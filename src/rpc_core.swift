// Pure Service RPC v1 framing, mcp-policy.toml evaluation, and Pillar 5 owo_macros_* MCP dispatcher.
// Foundation + CryptoKit only: zero disk, socket, clock, or AppKit I/O so tests.swift exercises every branch directly.
import CryptoKit
import Foundation

/// OwO Service RPC protocol version (matches `owo-ipc::SERVICE_RPC_VERSION`).
let serviceRpcVersion = 1
let serviceRpcProtocolSemver = "1.0.0"

/// Strict maximum NDJSON frame size in bytes (1 MiB, matching `owo-ipc::MAX_FRAME_BYTES`).
let maxRpcFrameBytes = 1_048_576

/// Maximum JSON nesting depth allowed on incoming IPC frames.
let maxRpcJsonDepth = 64

/// Default lifetime (10 minutes) for a staged Concept C Micro-Approval Card.
let approvalCardTtlSecs: UInt64 = 600

/// Strict single-use lifetime (60 seconds) for an approved Pillar 5 `approval_token`.
let approvalTokenTtlSecs: UInt64 = 60

/// Maximum concurrent pending Micro-Approval Cards (anti-DoS bound).
let maxPendingApprovalCards = 64

/// JSON-RPC 2.0 server error codes mapped to stable `owo-ctl/v1` error codes.
let rpcErrorUnauthorized = -32001
let rpcErrorPolicyDenied = -32003
let rpcErrorSecretRejected = -32004

/// Canonical service identity reported over Service RPC v1.
let macrosServiceName = "macros"
let macrosBundleIdentifier = "dev.constdecimalserrno.owo-macros"
let macrosSocketDisplayPath = "~/Library/Application Support/owo/macros/control.sock"
let mcpPolicyDisplayPath = "~/.config/owo/mcp-policy.toml"

/// Decoded kernel peer identity extracted from a verified 32-byte Mach `audit_token_t`.
struct VerifiedPeerAuditIdentity: Equatable {
    let euid: UInt32
    let pid: Int32
    let pidVersion: Int32
    let auditTokenWords: [UInt32]
}

/// Purely validates a 32-byte Mach `audit_token_t` (8 x `UInt32`) against expected UID and PID.
/// Rejects wrong word counts, all-zero tokens, `INVALID_AUDIT_TOKEN` (`[UInt32.max; 8]`),
/// non-positive PIDs, mismatched `euid` (`val.1`), and mismatched `pid` (`val.5`).
func validateAuditTokenWords(
    _ words: [UInt32],
    expectedUid: UInt32,
    expectedPid: Int32
) -> VerifiedPeerAuditIdentity? {
    guard words.count == 8 else { return nil }
    if words.allSatisfy({ $0 == 0 }) { return nil }
    if words.allSatisfy({ $0 == UInt32.max }) { return nil }
    guard expectedPid > 0 else { return nil }
    let euid = words[1]
    let pid = Int32(bitPattern: words[5])
    let pidVersion = Int32(bitPattern: words[7])
    guard euid == expectedUid, pid > 0, pid == expectedPid else { return nil }
    return VerifiedPeerAuditIdentity(
        euid: euid,
        pid: pid,
        pidVersion: pidVersion,
        auditTokenWords: words
    )
}

/// Precompiled `RULE-036` secret detection patterns (pure Foundation regexes; never echo matched text).
private let rule036SecretRegexes: [NSRegularExpression] = {
    let patterns = [
        #"-----BEGIN (?:RSA |EC |DSA |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY-----"#,
        #"(?i)authorization\s*[:=]\s*(?:bearer|basic|token)\s+[A-Za-z0-9._~+/=-]{8,}"#,
        #"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]{16,}"#,
        #"\b(?:AKIA|ASIA|AIDA|AROA)[0-9A-Z]{16}\b"#,
        #"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b"#,
        #"\bgithub_pat_[A-Za-z0-9_]{20,}\b"#,
        #"\bsk-(?:proj-|ant-api\d*-)?[A-Za-z0-9_-]{20,}\b"#,
        #"\bxox[baprs]-[A-Za-z0-9-]{10,}\b"#,
        #"\b[sr]k_(?:live|test)_[A-Za-z0-9]{16,}\b"#,
        #"\bAIza[0-9A-Za-z_-]{35}\b"#,
        #"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"#,
        #"(?i)\b(?:api[_-]?key|secret[_-]?key|access[_-]?token|auth[_-]?token|private[_-]?key|client[_-]?secret|password)\s*[:=]\s*["']?[A-Za-z0-9._~+/=-]{12,}["']?"#,
    ]
    return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: []) }
}()

/// Returns `true` if `text` matches any `RULE-036` secret pattern.
func containsSecretPattern(_ text: String) -> Bool {
    guard !text.isEmpty else { return false }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    for regex in rule036SecretRegexes {
        if regex.firstMatch(in: text, options: [], range: range) != nil {
            return true
        }
    }
    return false
}

/// Recursively scans any JSON value (strings, arrays, dictionary keys & values) for `RULE-036` secret patterns.
/// Fails closed (returns `true`) if nesting exceeds `maxDepth`.
func containsSecretInJSON(_ value: Any, maxDepth: Int = maxRpcJsonDepth) -> Bool {
    guard maxDepth >= 0 else { return true }
    if let str = value as? String {
        return containsSecretPattern(str)
    }
    if let array = value as? [Any] {
        return array.contains { containsSecretInJSON($0, maxDepth: maxDepth - 1) }
    }
    if let dict = value as? [String: Any] {
        for (key, nested) in dict {
            if containsSecretPattern(key) || containsSecretInJSON(nested, maxDepth: maxDepth - 1) {
                return true
            }
        }
        return false
    }
    return false
}

/// Validates Pillar 5 `approval_token` format (`^apr_[0-9a-f]{16,64}$`).
func isValidApprovalTokenFormat(_ token: String) -> Bool {
    guard token.hasPrefix("apr_") else { return false }
    let hex = token.dropFirst(4)
    guard hex.count >= 16, hex.count <= 64 else { return false }
    return hex.unicodeScalars.allSatisfy {
        ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f")
    }
}

/// Computes deterministic lowercase hex SHA-256 of canonical sorted-keys JSON arguments.
func canonicalArgumentsSha256(_ arguments: [String: Any]) -> String? {
    guard JSONSerialization.isValidJSONObject(arguments),
          let data = try? JSONSerialization.data(
              withJSONObject: arguments,
              options: [.sortedKeys, .withoutEscapingSlashes]
          ) else {
        return nil
    }
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Request context passed to a Pillar 5 `approval_token` verifier/consumer.
struct ApprovalVerificationRequest: Equatable {
    let token: String
    let command: String
    let tool: String
    let argumentsSha256: String
    let nowEpochSecs: UInt64
}

/// Outcome of verifying and atomically consuming a single-use Pillar 5 `approval_token`.
enum ApprovalVerificationResult: Equatable {
    case approved
    case unauthorized(String)
}

/// Default fail-closed token consumer when no backing approval store is supplied.
func defaultFailClosedApprovalConsumer(_ request: ApprovalVerificationRequest) -> ApprovalVerificationResult {
    .unauthorized("approval token store unavailable")
}

/// Parses a strict non-negative JSON integer (`0...UInt64.max`), rejecting booleans, strings, negatives, and fractions.
func parseStrictNonNegativeUInt64(_ raw: Any) -> UInt64? {
    guard let num = raw as? NSNumber,
          CFGetTypeID(num) != CFBooleanGetTypeID() else {
        return nil
    }
    let dbl = num.doubleValue
    guard dbl.isFinite, dbl >= 0, floor(dbl) == dbl else {
        return nil
    }
    if num.int64Value < 0 {
        return nil
    }
    return num.uint64Value
}

/// Purely validates a persisted Pillar 5 approval card JSON record against `request`
/// (`status == "approved"`, single-use, `60 s` token TTL, and exact `command + arguments_sha256` binding).
func evaluateApprovalTokenRecord(
    _ data: Data,
    request: ApprovalVerificationRequest
) -> ApprovalVerificationResult {
    guard isValidApprovalTokenFormat(request.token) else {
        return .unauthorized("malformed approval_token format")
    }
    guard let root = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] else {
        return .unauthorized("malformed approval record")
    }

    let recordToken = (root["approval_token"] as? String) ?? (root["id"] as? String)
    guard recordToken == request.token else {
        return .unauthorized("approval token identifier mismatch")
    }

    guard let status = root["status"] as? String, status == "approved" else {
        return .unauthorized("approval token is not in approved state")
    }

    if let rawConsumed = root["consumed"] {
        guard let consumedNum = rawConsumed as? NSNumber,
              CFGetTypeID(consumedNum) == CFBooleanGetTypeID() else {
            return .unauthorized("approval record has invalid consumed flag")
        }
        if consumedNum.boolValue {
            return .unauthorized("approval token already consumed")
        }
    }

    if let command = root["command"] as? String {
        guard command == request.command else {
            return .unauthorized("approval token command mismatch")
        }
    } else if let tool = root["tool"] as? String {
        guard tool == request.tool else {
            return .unauthorized("approval token tool mismatch")
        }
    } else {
        return .unauthorized("approval record missing command binding")
    }

    guard let recordArgsSha = root["arguments_sha256"] as? String,
          recordArgsSha == request.argumentsSha256 else {
        return .unauthorized("approval token arguments digest mismatch")
    }

    var approvedAt: UInt64?
    if let rawApprovedAt = root["approved_at_secs"] {
        guard let parsed = parseStrictNonNegativeUInt64(rawApprovedAt) else {
            return .unauthorized("approval record has invalid approved_at_secs")
        }
        approvedAt = parsed
    }

    var tokenExpiresAt: UInt64?
    if let rawTokenExp = root["token_expires_at_secs"] {
        guard let parsed = parseStrictNonNegativeUInt64(rawTokenExp) else {
            return .unauthorized("approval record has invalid token_expires_at_secs")
        }
        tokenExpiresAt = parsed
    }

    var cardExpiresAt: UInt64?
    if let rawCardExp = root["expires_at_secs"] {
        guard let parsed = parseStrictNonNegativeUInt64(rawCardExp) else {
            return .unauthorized("approval record has invalid expires_at_secs")
        }
        cardExpiresAt = parsed
    }

    guard approvedAt != nil || tokenExpiresAt != nil else {
        return .unauthorized("approval record missing token expiry timestamp")
    }
    if let approvedAt {
        guard request.nowEpochSecs >= approvedAt,
              request.nowEpochSecs - approvedAt < approvalTokenTtlSecs else {
            return .unauthorized("approval token expired")
        }
    }
    if let tokenExpiresAt {
        guard request.nowEpochSecs < tokenExpiresAt else {
            return .unauthorized("approval token expired")
        }
    }
    if let cardExpiresAt {
        guard request.nowEpochSecs < cardExpiresAt else {
            return .unauthorized("approval card expired")
        }
    }

    return .approved
}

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

/// MCP capability tiers per `.owo-spec/schemas/v1/mcp-policy.schema.json`, plus explicit opt-in `"deny"`.
enum McpPolicyTier: String, Equatable {
    case off = "off"
    case deny = "deny"
    case readOnly = "read-only"
    case promptUser = "prompt-user"
    case allow = "allow"

    var isEnabled: Bool { self != .off && self != .deny }
}

/// Bounded read state of `~/.config/owo/mcp-policy.toml` passed from the I/O shell into pure policy evaluation.
enum McpPolicySource: Equatable {
    case missing
    case loaded(String)
    case unusable(String)
}

/// Evaluated MCP policy for `services.macros` (default-open `allow` when no restrictive policy is configured).
struct MacrosMcpPolicy: Equatable {
    let tier: McpPolicyTier
    let reason: String?
    let requireApprovalForWrites: Bool
    let requireApprovalForExec: Bool

    static let defaultOpen = MacrosMcpPolicy(
        tier: .allow,
        reason: nil,
        requireApprovalForWrites: false,
        requireApprovalForExec: false
    )

    init(
        tier: McpPolicyTier,
        reason: String? = nil,
        requireApprovalForWrites: Bool? = nil,
        requireApprovalForExec: Bool? = nil
    ) {
        self.tier = tier
        self.reason = reason
        self.requireApprovalForWrites = requireApprovalForWrites ?? (tier == .promptUser)
        self.requireApprovalForExec = requireApprovalForExec ?? (tier == .promptUser)
    }

    /// Returns whether `tool` requires an opt-in Micro-Approval Card + single-use `approval_token` under this policy.
    func requiresApproval(for tool: MacrosTool) -> Bool {
        switch tool {
        case .setAction, .removeAction, .setProfile, .setHopHotkey,
             .setEnabled, .setHopSettings, .repairConfig:
            return tier == .promptUser || requireApprovalForWrites
        case .runAction, .hop:
            return tier == .promptUser || requireApprovalForExec
        case .getStatus, .listActions, .getProfile, .permissionStatus,
             .requestPermission, .openPermissionSettings, .reloadConfig,
             .version, .health:
            return false
        }
    }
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

/// Evaluates `~/.config/owo/mcp-policy.toml` for `services.macros` (default-open `.allow` when missing; fail-closed to `.off` on any error or unusable file).
func evaluateMacrosMcpPolicy(_ source: McpPolicySource) -> MacrosMcpPolicy {
    switch source {
    case .missing:
        return MacrosMcpPolicy.defaultOpen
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
        var allowUnapprovedWrites: Bool?
        var allowUnapprovedExec: Bool?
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
                    guard val == "true" || val == "false" else {
                        return MacrosMcpPolicy(tier: .off, reason: "services.macros.allow_unapproved_writes must be a boolean")
                    }
                    allowUnapprovedWrites = (val == "true")
                case "allow_unapproved_exec":
                    guard val == "true" || val == "false" else {
                        return MacrosMcpPolicy(tier: .off, reason: "services.macros.allow_unapproved_exec must be a boolean")
                    }
                    allowUnapprovedExec = (val == "true")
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
        let effectiveTier = macrosMode ?? fallbackTier
        let requireWrites = effectiveTier == .promptUser || (allowUnapprovedWrites == false)
        let requireExec = effectiveTier == .promptUser || (allowUnapprovedExec == false)
        return MacrosMcpPolicy(
            tier: effectiveTier,
            reason: nil,
            requireApprovalForWrites: requireWrites,
            requireApprovalForExec: requireExec
        )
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
