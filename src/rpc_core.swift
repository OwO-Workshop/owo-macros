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

/// Expected macOS `launchd` PID for socket-activated user daemons (`owod.sock`).
let launchdPid: Int32 = 1

/// Typed error for fail-closed `AF_UNIX` kernel peer verification.
struct LocalUnixPeerAuthError: Error, Equatable {
    let message: String
}

/// Purely validates client-side `owod.sock` peer credentials after the socket path has been verified
/// as a user-owned `0600` socket.
/// Accepts:
/// 1. Normal same-euid peer (`peerUid == expectedUid`) with matching `audit_token_t` euid and pid.
/// 2. Cold macOS `launchd` socket activation (`peerUid == 0`, `peerPid == 1`) with matching
///    `audit_token_t` (`euid == 0`, `pid == 1`).
/// 3. Warm `launchd` handoff (`peerUid == 0`, `peerPid > 1`) where `audit_token_t` proves
///    `euid == expectedUid` and `pid == peerPid`.
/// Rejects real root peers (`peerUid == 0`, `peerPid > 1`, `audit_token.euid != expectedUid`),
/// other UID mismatches, non-positive PIDs, and invalid/zero audit tokens.
func validateOwodPeerCredentials(
    peerUid: UInt32,
    expectedUid: UInt32,
    peerPid: Int32,
    auditTokenWords: [UInt32]
) -> Result<VerifiedPeerAuditIdentity, LocalUnixPeerAuthError> {
    guard peerPid > 0 else {
        return .failure(LocalUnixPeerAuthError(message: "invalid peer pid \(peerPid)"))
    }
    let expectedTokenUid: UInt32
    if peerUid == expectedUid {
        expectedTokenUid = expectedUid
    } else if peerUid == 0 && peerPid == launchdPid {
        expectedTokenUid = 0
    } else if peerUid == 0 {
        expectedTokenUid = expectedUid
    } else {
        return .failure(LocalUnixPeerAuthError(message: "peer uid \(peerUid) != expected \(expectedUid)"))
    }

    guard let identity = validateAuditTokenWords(
        auditTokenWords,
        expectedUid: expectedTokenUid,
        expectedPid: peerPid
    ) else {
        if peerUid == 0 && peerPid != launchdPid {
            return .failure(LocalUnixPeerAuthError(message: "rejected peer uid 0 with pid \(peerPid) (expected token euid \(expectedUid) or launchd pid \(launchdPid))"))
        }
        return .failure(LocalUnixPeerAuthError(message: "LOCAL_PEERTOKEN audit_token validation failed (all-zero, invalid, or uid/pid mismatch)"))
    }
    return .success(identity)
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

/// Typed `Codable` representation of a persisted Pillar 5 approval card record.
private struct ApprovalTokenRecordPayload: Decodable {
    let approvalToken: String?
    let id: String?
    let status: String
    let consumed: Bool?
    let command: String?
    let tool: String?
    let argumentsSha256: String
    let approvedAtSecs: UInt64?
    let tokenExpiresAtSecs: UInt64?
    let expiresAtSecs: UInt64?

    enum CodingKeys: String, CodingKey {
        case approvalToken = "approval_token"
        case id
        case status
        case consumed
        case command
        case tool
        case argumentsSha256 = "arguments_sha256"
        case approvedAtSecs = "approved_at_secs"
        case tokenExpiresAtSecs = "token_expires_at_secs"
        case expiresAtSecs = "expires_at_secs"
    }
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
    let record: ApprovalTokenRecordPayload
    do {
        record = try JSONDecoder().decode(ApprovalTokenRecordPayload.self, from: data)
    } catch {
        return .unauthorized("malformed approval record")
    }

    let recordToken = record.approvalToken ?? record.id
    guard recordToken == request.token else {
        return .unauthorized("approval token identifier mismatch")
    }
    guard record.status == "approved" else {
        return .unauthorized("approval token is not in approved state")
    }
    if record.consumed == true {
        return .unauthorized("approval token already consumed")
    }

    if let command = record.command {
        guard command == request.command else {
            return .unauthorized("approval token command mismatch")
        }
    } else if let tool = record.tool {
        guard tool == request.tool else {
            return .unauthorized("approval token tool mismatch")
        }
    } else {
        return .unauthorized("approval record missing command binding")
    }

    guard record.argumentsSha256 == request.argumentsSha256 else {
        return .unauthorized("approval token arguments digest mismatch")
    }

    guard record.approvedAtSecs != nil || record.tokenExpiresAtSecs != nil else {
        return .unauthorized("approval record missing token expiry timestamp")
    }
    if let approvedAt = record.approvedAtSecs {
        guard request.nowEpochSecs >= approvedAt,
              request.nowEpochSecs - approvedAt < approvalTokenTtlSecs else {
            return .unauthorized("approval token expired")
        }
    }
    if let tokenExpiresAt = record.tokenExpiresAtSecs {
        guard request.nowEpochSecs < tokenExpiresAt else {
            return .unauthorized("approval token expired")
        }
    }
    if let cardExpiresAt = record.expiresAtSecs {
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
        return isValidServiceId(String(section.dropFirst("services.".count)))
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
func encodeToolResult(_ payload: [String: Any], isError: Bool = false) -> [String: Any] {
    let text = compact(payload)
    return [
        "content": [
            ["type": "text", "text": text],
        ],
        "isError": isError,
    ]
}
