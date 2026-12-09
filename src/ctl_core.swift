// Pure owo-ctl/v1 wire framing codec, schema validator, AbilityManifest builder, and inbound dispatcher.
// Foundation-only: zero disk, socket, clock, or AppKit I/O so tests/tests.swift exercises every branch directly.
import Foundation

/// Canonical `owo-ctl/v1` protocol constants per `.owo-spec/protocols/owo-ctl/v1/SPEC.md`.
let owoCtlProtocolName = "owo-ctl"
let owoCtlProtocolVersion = 1
let owoCtlMinVersion = 1
let owoCtlMaxFrameBytes = 262_144
let owoCtlMaxEventPayloadBytes = 4_096
let owoCtlMaxJsonDepth = 64
let owoCtlDefaultHeartbeatSecs = 15
let owoCtlCapabilities = ["global-hotkeys", "mux-hop", "macros", "mcp-rpc"]

private let owoCtlErrorCodes: Set<String> = [
    "INVALID_FRAME",
    "FRAME_TOO_LARGE",
    "JSON_DEPTH_EXCEEDED",
    "INVALID_UTF8",
    "HANDSHAKE_REQUIRED",
    "UNSUPPORTED_VERSION",
    "METHOD_NOT_FOUND",
    "INVALID_PARAMS",
    "UNAUTHORIZED",
    "PTY_ANCESTRY_DENIED",
    "POLICY_DENIED",
    "APPROVAL_REQUIRED",
    "SECRET_REJECTED",
    "RATE_LIMITED",
    "TOO_MANY_INFLIGHT",
    "SLOW_CONSUMER",
    "TIMEOUT",
    "UNAVAILABLE",
    "CONFLICT",
    "INTERNAL_ERROR",
]

private let owoCtlThemePresets: Set<String> = [
    "owo_brass",
    "midnight",
    "nord",
    "gruvbox",
    "catppuccin",
    "tokyo_night",
    "monochrome_dark",
    "slate_light",
    "monochrome_light",
]

private let owoCtlEventTopics: Set<String> = [
    "speak.state.changed",
    "speak.dictation.committed",
    "speak.meeting.state",
    "speak.meeting.detected",
    "mux.session.attention",
    "print.job.state",
    "macros.trigger",
    "hardware.device.hotplug",
    "control.approval.staged",
    "ctl.evicted",
]

private let owoCtlUpdateChannels: Set<String> = ["release", "homebrew", "dev"]
private let owoCtlHubDrainingReasons: Set<String> = ["self_update", "daemon_drain", "version_mismatch", "shutdown"]
private let owoCtlHubHandoffModes: Set<String> = ["launchd_fd", "self_bound"]
private let owoCtlRiskTiers: Set<String> = ["read_only", "write", "privileged", "physical"]

/// Stable error classification matching `owo-ctl/v1` wire and schema conformance vectors.
enum OwoCtlFrameError: Error, Equatable {
    case invalidFrame(String)
    case frameTooLarge(String)
    case jsonDepthExceeded(String)
    case invalidUtf8(String)
    case schemaViolation(String)

    var code: String {
        switch self {
        case .invalidFrame: return "INVALID_FRAME"
        case .frameTooLarge: return "FRAME_TOO_LARGE"
        case .jsonDepthExceeded: return "JSON_DEPTH_EXCEEDED"
        case .invalidUtf8: return "INVALID_UTF8"
        case .schemaViolation: return "SCHEMA_VIOLATION"
        }
    }

    var message: String {
        switch self {
        case .invalidFrame(let m),
             .frameTooLarge(let m),
             .jsonDepthExceeded(let m),
             .invalidUtf8(let m),
             .schemaViolation(let m):
            return m
        }
    }
}

/// Returns true only when `value` is a JSON boolean (`CFBoolean`), never an integer `0`/`1`.
private func isJsonBool(_ value: Any) -> Bool {
    guard let num = value as? NSNumber else { return false }
    return CFGetTypeID(num) == CFBooleanGetTypeID()
}

/// Extracts a strict JSON boolean, rejecting integers such as `0` or `1`.
func jsonStrictBool(_ value: Any?) -> Bool? {
    guard let value, isJsonBool(value), let num = value as? NSNumber else { return nil }
    return num.boolValue
}

/// Extracts a strict JSON integer, rejecting booleans and floating-point numbers.
func jsonStrictInt64(_ value: Any?) -> Int64? {
    guard let value, !isJsonBool(value), let num = value as? NSNumber else { return nil }
    guard !CFNumberIsFloatType(num) else { return nil }
    return num.int64Value
}

/// Matches an ASCII regex pattern against the full string.
private func matchesAsciiRegex(_ value: String, pattern: String) -> Bool {
    guard let range = value.range(of: pattern, options: .regularExpression) else { return false }
    return range.lowerBound == value.startIndex && range.upperBound == value.endIndex
}

private func isValidServiceId(_ value: String) -> Bool {
    matchesAsciiRegex(value, pattern: "^[a-z0-9][a-z0-9_-]{0,31}$")
}

private func isValidMethodName(_ value: String) -> Bool {
    value.count >= 2 && value.count <= 64 && matchesAsciiRegex(value, pattern: "^[a-z][a-z0-9_]*(\\.[a-z][a-z0-9_]*)*$")
}

private func isValidCommandName(_ value: String) -> Bool {
    matchesAsciiRegex(value, pattern: "^[a-z0-9][a-z0-9_-]{0,31}\\.[a-z][a-z0-9_]{0,63}$")
}

private func isValidHex64(_ value: String) -> Bool {
    matchesAsciiRegex(value, pattern: "^[0-9a-f]{64}$")
}

private func isValidApprovalToken(_ value: String) -> Bool {
    matchesAsciiRegex(value, pattern: "^apr_[0-9a-f]{16,64}$")
}

/// Decodes and validates a 4-byte `u32 BE` frame length header before any payload allocation.
func decodeOwoCtlFrameHeader(_ header: Data, maxFrameBytes: Int = owoCtlMaxFrameBytes) -> Result<Int, OwoCtlFrameError> {
    guard header.count == 4 else {
        return .failure(.invalidFrame("frame header must be 4 bytes, got \(header.count)"))
    }
    let len = (UInt32(header[header.startIndex]) << 24)
        | (UInt32(header[header.startIndex + 1]) << 16)
        | (UInt32(header[header.startIndex + 2]) << 8)
        | UInt32(header[header.startIndex + 3])
    if len == 0 {
        return .failure(.invalidFrame("zero-length owo-ctl/v1 frame"))
    }
    if len > UInt32(maxFrameBytes) {
        return .failure(.frameTooLarge("frame length \(len) exceeds max \(maxFrameBytes) bytes"))
    }
    return .success(Int(len))
}

/// Iterative O(n) JSON nesting depth and root-object boundary check run before `JSONSerialization`.
func checkOwoCtlJsonDepthAndRoot(_ payload: Data, maxDepth: Int = owoCtlMaxJsonDepth) -> Result<Void, OwoCtlFrameError> {
    guard !payload.isEmpty else {
        return .failure(.invalidFrame("empty JSON payload"))
    }
    // SPEC.md §3.1: no trailing newline or trailing bytes after the root JSON object.
    if payload.last == 0x0A || payload.last == 0x0D {
        return .failure(.invalidFrame("trailing newline forbidden in owo-ctl/v1 frame"))
    }
    guard payload.first == 0x7B else {
        return .failure(.invalidFrame("owo-ctl/v1 payload must be a JSON object"))
    }

    var depth = 0
    var inString = false
    var escaped = false
    var rootClosedAt: Int? = nil

    for (idx, byte) in payload.enumerated() {
        if let closed = rootClosedAt {
            return .failure(.invalidFrame("trailing bytes after root JSON object at offset \(closed + 1)"))
        }
        if inString {
            if escaped {
                escaped = false
            } else if byte == 0x5C { // '\'
                escaped = true
            } else if byte == 0x22 { // '"'
                inString = false
            }
            continue
        }
        switch byte {
        case 0x22: // '"'
            inString = true
        case 0x7B, 0x5B: // '{', '['
            depth += 1
            if depth > maxDepth {
                return .failure(.jsonDepthExceeded("JSON nesting depth exceeds \(maxDepth)"))
            }
        case 0x7D, 0x5D: // '}', ']'
            depth -= 1
            if depth < 0 {
                return .failure(.invalidFrame("unbalanced JSON closing delimiter"))
            }
            if depth == 0 {
                rootClosedAt = idx
            }
        default:
            break
        }
    }

    if inString || depth != 0 || rootClosedAt == nil {
        return .failure(.invalidFrame("incomplete JSON object"))
    }
    return .success(())
}

/// Encodes a JSON envelope dictionary into a `u32 BE` length-prefixed `owo-ctl/v1` wire frame.
func encodeOwoCtlFrame(_ envelope: [String: Any], maxFrameBytes: Int = owoCtlMaxFrameBytes) -> Result<Data, OwoCtlFrameError> {
    guard JSONSerialization.isValidJSONObject(envelope),
          let payload = try? JSONSerialization.data(withJSONObject: envelope, options: []) else {
        return .failure(.invalidFrame("failed to serialize owo-ctl/v1 envelope"))
    }
    guard !payload.isEmpty else {
        return .failure(.invalidFrame("serialized frame is empty"))
    }
    guard payload.count <= maxFrameBytes else {
        return .failure(.frameTooLarge("encoded frame \(payload.count) exceeds max \(maxFrameBytes) bytes"))
    }
    var lenBE = UInt32(payload.count).bigEndian
    var frame = Data(bytes: &lenBE, count: 4)
    frame.append(payload)
    return .success(frame)
}

/// Validates a decoded `owo-ctl/v1` payload (UTF-8, depth <= 64, strict JSON object, envelope + payload schemas).
func decodeOwoCtlPayload(_ payload: Data) -> Result<[String: Any], OwoCtlFrameError> {
    guard String(bytes: payload, encoding: .utf8) != nil else {
        return .failure(.invalidUtf8("frame payload is not valid UTF-8"))
    }
    if case .failure(let err) = checkOwoCtlJsonDepthAndRoot(payload, maxDepth: owoCtlMaxJsonDepth) {
        return .failure(err)
    }
    guard let raw = try? JSONSerialization.jsonObject(with: payload, options: []),
          let dict = raw as? [String: Any] else {
        return .failure(.invalidFrame("malformed JSON object"))
    }
    if case .failure(let err) = validateOwoCtlEnvelope(dict) {
        return .failure(err)
    }
    return .success(dict)
}

/// Decodes a complete `u32 BE` length-prefixed `owo-ctl/v1` frame from memory.
func decodeOwoCtlFrame(_ frame: Data, maxFrameBytes: Int = owoCtlMaxFrameBytes) -> Result<[String: Any], OwoCtlFrameError> {
    guard frame.count >= 4 else {
        return .failure(.invalidFrame("truncated 4-byte frame header"))
    }
    let header = frame.subdata(in: 0..<4)
    let declaredLen: Int
    switch decodeOwoCtlFrameHeader(header, maxFrameBytes: maxFrameBytes) {
    case .success(let len): declaredLen = len
    case .failure(let err): return .failure(err)
    }
    guard frame.count == 4 + declaredLen else {
        return .failure(.invalidFrame("frame length mismatch: declared \(declaredLen), actual \(frame.count - 4)"))
    }
    return decodeOwoCtlPayload(frame.subdata(in: 4..<(4 + declaredLen)))
}

/// Validates top-level `envelope.schema.json` and known method payload schemas (fail-closed).
func validateOwoCtlEnvelope(_ envelope: [String: Any]) -> Result<Void, OwoCtlFrameError> {
    guard let type = envelope["type"] as? String else {
        return .failure(.schemaViolation("envelope missing string 'type'"))
    }

    switch type {
    case "req":
        let allowed: Set<String> = ["type", "id", "method", "params"]
        guard Set(envelope.keys) == allowed else {
            return .failure(.schemaViolation("req envelope must have exact keys type, id, method, params"))
        }
        guard let id = jsonStrictInt64(envelope["id"]), id >= 1 else {
            return .failure(.schemaViolation("req.id must be an integer >= 1"))
        }
        guard let method = envelope["method"] as? String, isValidMethodName(method) else {
            return .failure(.schemaViolation("req.method is invalid"))
        }
        guard let params = envelope["params"] as? [String: Any] else {
            return .failure(.schemaViolation("req.params must be a JSON object"))
        }
        return validateOwoCtlMethodParams(method: method, params: params)

    case "res":
        guard let id = jsonStrictInt64(envelope["id"]), id >= 1 else {
            return .failure(.schemaViolation("res.id must be an integer >= 1"))
        }
        guard let ok = jsonStrictBool(envelope["ok"]) else {
            return .failure(.schemaViolation("res.ok must be a strict boolean"))
        }
        if ok {
            let allowed: Set<String> = ["type", "id", "ok", "result"]
            guard Set(envelope.keys) == allowed, let result = envelope["result"] as? [String: Any] else {
                return .failure(.schemaViolation("ok:true res envelope must have exact keys type, id, ok, result"))
            }
            return validateOwoCtlResultPayload(result)
        } else {
            let allowed: Set<String> = ["type", "id", "ok", "error"]
            guard Set(envelope.keys) == allowed, let errObj = envelope["error"] as? [String: Any] else {
                return .failure(.schemaViolation("ok:false res envelope must have exact keys type, id, ok, error"))
            }
            return validateOwoCtlErrorObject(errObj)
        }

    case "notify":
        let allowed: Set<String> = ["type", "method", "params", "seq", "ts_ms"]
        for key in envelope.keys where !allowed.contains(key) {
            return .failure(.schemaViolation("notify envelope has forbidden field '\(key)'"))
        }
        guard let method = envelope["method"] as? String, isValidMethodName(method) else {
            return .failure(.schemaViolation("notify.method is invalid"))
        }
        guard let params = envelope["params"] as? [String: Any] else {
            return .failure(.schemaViolation("notify.params must be a JSON object"))
        }
        if let seq = envelope["seq"] {
            guard let v = jsonStrictInt64(seq), v >= 0 else {
                return .failure(.schemaViolation("notify.seq must be an integer >= 0"))
            }
        }
        if let ts = envelope["ts_ms"] {
            guard let v = jsonStrictInt64(ts), v >= 0 else {
                return .failure(.schemaViolation("notify.ts_ms must be an integer >= 0"))
            }
        }
        return validateOwoCtlMethodParams(method: method, params: params)

    case "ping", "pong":
        let allowed: Set<String> = ["type", "ts_ms"]
        guard Set(envelope.keys) == allowed,
              let ts = jsonStrictInt64(envelope["ts_ms"]), ts >= 0 else {
            return .failure(.schemaViolation("\(type) envelope requires exact keys type and non-negative integer ts_ms"))
        }
        return .success(())

    default:
        return .failure(.schemaViolation("unknown envelope type '\(type)'"))
    }
}

private func validateOwoCtlErrorObject(_ errObj: [String: Any]) -> Result<Void, OwoCtlFrameError> {
    let allowed: Set<String> = ["code", "message", "retryable", "approval_id", "data"]
    for key in errObj.keys where !allowed.contains(key) {
        return .failure(.schemaViolation("error object has unknown field '\(key)'"))
    }
    guard let code = errObj["code"] as? String, owoCtlErrorCodes.contains(code) else {
        return .failure(.schemaViolation("unknown owo-ctl/v1 error code"))
    }
    guard let message = errObj["message"] as? String, !message.isEmpty, message.count <= 1024 else {
        return .failure(.schemaViolation("error.message must be 1..1024 chars"))
    }
    if let retryable = errObj["retryable"], jsonStrictBool(retryable) == nil {
        return .failure(.schemaViolation("error.retryable must be a boolean"))
    }
    if let apr = errObj["approval_id"] {
        guard let s = apr as? String, isValidApprovalToken(s) else {
            return .failure(.schemaViolation("error.approval_id is malformed"))
        }
    }
    if let data = errObj["data"], !(data is [String: Any]) {
        return .failure(.schemaViolation("error.data must be a JSON object"))
    }
    return .success(())
}

private func validateOwoCtlMethodParams(method: String, params: [String: Any]) -> Result<Void, OwoCtlFrameError> {
    switch method {
    case "health.get":
        if let sid = params["service_id"] {
            guard let s = sid as? String, isValidServiceId(s) else {
                return .failure(.schemaViolation("invalid service_id in health.get"))
            }
        }
        return .success(())

    case "theme.set":
        guard let preset = params["preset"] as? String, owoCtlThemePresets.contains(preset) else {
            return .failure(.schemaViolation("unknown theme preset in theme.set"))
        }
        return .success(())

    case "event.emit":
        guard let topic = params["topic"] as? String, owoCtlEventTopics.contains(topic) else {
            return .failure(.schemaViolation("unlisted event topic in event.emit"))
        }
        guard let sid = params["source_service"] as? String, isValidServiceId(sid) else {
            return .failure(.schemaViolation("invalid source_service in event.emit"))
        }
        guard let payload = params["payload"] as? [String: Any],
              JSONSerialization.isValidJSONObject(payload),
              let encoded = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return .failure(.schemaViolation("event.emit payload must be a JSON object"))
        }
        if encoded.count > owoCtlMaxEventPayloadBytes {
            return .failure(.frameTooLarge("event.emit payload \(encoded.count) exceeds \(owoCtlMaxEventPayloadBytes) byte limit"))
        }
        return .success(())

    case "command.invoke":
        guard let cmd = params["command"] as? String, isValidCommandName(cmd) else {
            return .failure(.schemaViolation("command.invoke command must be namespaced <service>.<action>"))
        }
        guard params["arguments"] is [String: Any] else {
            return .failure(.schemaViolation("command.invoke arguments must be a JSON object"))
        }
        if let rawTimeout = params["timeout_ms"] {
            guard let t = jsonStrictInt64(rawTimeout), t >= 100, t <= 30_000 else {
                return .failure(.schemaViolation("command.invoke timeout_ms must be 100..30000"))
            }
        }
        if let rawApr = params["approval_token"] {
            guard let s = rawApr as? String, isValidApprovalToken(s) else {
                return .failure(.schemaViolation("command.invoke approval_token is malformed"))
            }
        }
        return .success(())

    case "update.check":
        if let rawChannel = params["channel"] {
            guard let ch = rawChannel as? String, owoCtlUpdateChannels.contains(ch) else {
                return .failure(.schemaViolation("invalid update channel"))
            }
        }
        return .success(())

    case "update.drain":
        guard let ver = params["target_version"] as? String, !ver.isEmpty, ver.count <= 64 else {
            return .failure(.schemaViolation("update.drain requires target_version"))
        }
        let hasDeadline = params["deadline_ms"] != nil
        let hasTimeout = params["timeout_ms"] != nil
        guard hasDeadline != hasTimeout else {
            return .failure(.schemaViolation("update.drain requires exactly one of deadline_ms or timeout_ms"))
        }
        let rawMs = params["deadline_ms"] ?? params["timeout_ms"]
        guard let ms = jsonStrictInt64(rawMs), ms >= 500, ms <= 60_000 else {
            return .failure(.schemaViolation("update.drain deadline_ms must be 500..60000"))
        }
        return .success(())

    case "update.apply":
        if let rawApr = params["approval_token"] {
            guard let s = rawApr as? String, isValidApprovalToken(s) else {
                return .failure(.schemaViolation("update.apply approval_token is malformed"))
            }
        }
        if let rawChannel = params["channel"] {
            guard let ch = rawChannel as? String, owoCtlUpdateChannels.contains(ch) else {
                return .failure(.schemaViolation("update.apply channel is invalid"))
            }
        }
        return .success(())

    case "hub.draining":
        guard let reason = params["reason"] as? String, owoCtlHubDrainingReasons.contains(reason) else {
            return .failure(.schemaViolation("invalid hub.draining reason"))
        }
        guard let mode = params["handoff_mode"] as? String, owoCtlHubHandoffModes.contains(mode) else {
            return .failure(.schemaViolation("invalid hub.draining handoff_mode"))
        }
        return .success(())

    default:
        return .success(())
    }
}

private func validateOwoCtlResultPayload(_ result: [String: Any]) -> Result<Void, OwoCtlFrameError> {
    if let diffs = result["diffs"] as? [[String: Any]] {
        for diff in diffs {
            if let sha = diff["sha256"] as? String, !isValidHex64(sha) {
                return .failure(.schemaViolation("update diff sha256 must be 64 lowercase hex chars"))
            }
            if let ch = diff["channel"] as? String, !owoCtlUpdateChannels.contains(ch) {
                return .failure(.schemaViolation("update diff channel is invalid"))
            }
        }
    }
    if let products = result["products"] as? [[String: Any]] {
        let allowedCmdKeys: Set<String> = [
            "name", "description", "input_schema", "output_schema", "risk_tier", "requires_approval"
        ]
        for prod in products {
            guard let abilities = prod["abilities"] as? [String: Any],
                  let commands = abilities["commands"] as? [[String: Any]] else { continue }
            for cmd in commands {
                if Set(cmd.keys) != allowedCmdKeys {
                    return .failure(.schemaViolation("CommandSpec has missing or unknown fields"))
                }
                guard let name = cmd["name"] as? String, isValidCommandName(name) else {
                    return .failure(.schemaViolation("CommandSpec.name is invalid"))
                }
                guard let desc = cmd["description"] as? String, !desc.isEmpty, desc.count <= 512 else {
                    return .failure(.schemaViolation("CommandSpec.description must be 1..512 chars"))
                }
                guard cmd["input_schema"] is [String: Any], cmd["output_schema"] is [String: Any] else {
                    return .failure(.schemaViolation("CommandSpec schemas must be JSON objects"))
                }
                guard let tier = cmd["risk_tier"] as? String, owoCtlRiskTiers.contains(tier) else {
                    return .failure(.schemaViolation("CommandSpec.risk_tier is invalid"))
                }
                guard jsonStrictBool(cmd["requires_approval"]) != nil else {
                    return .failure(.schemaViolation("CommandSpec.requires_approval must be a boolean"))
                }
            }
        }
    }
    return .success(())
}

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

/// Returns the `risk_tier` and `requires_approval` metadata for a `MacrosTool`.
func macrosToolRiskMetadata(_ tool: MacrosTool) -> (riskTier: String, requiresApproval: Bool) {
    switch tool {
    case .getStatus, .listActions, .getProfile, .permissionStatus:
        return ("read_only", false)
    case .requestPermission, .openPermissionSettings:
        return ("privileged", false)
    case .setAction, .removeAction, .setProfile, .setHopHotkey:
        return ("write", true)
    case .runAction:
        return ("privileged", true)
    }
}

/// Converts a `MacrosTool` (`owo_macros_<action>`) into its `owo-ctl/v1` namespaced name (`macros.<action>`).
func macrosCtlCommandName(for tool: MacrosTool) -> String {
    let suffix = String(tool.rawValue.dropFirst("owo_macros_".count))
    return "\(macrosServiceName).\(suffix)"
}

/// Builds the Draft 2020-12 `output_schema` for each `macros.*` command.
private func macrosCommandOutputSchema(for commandName: String) -> [String: Any] {
    switch commandName {
    case "macros.version":
        return [
            "type": "object",
            "required": ["service", "version", "bundle_id", "protocol"],
            "properties": [
                "service": ["type": "string"],
                "version": ["type": "string"],
                "bundle_id": ["type": "string"],
                "protocol": ["type": "string"],
            ],
        ]
    case "macros.health":
        return [
            "type": "object",
            "required": ["status", "service_id", "version", "uptime_secs", "subsystems"],
            "properties": [
                "status": ["type": "string", "enum": ["starting", "healthy", "degraded", "error", "stopping"]],
                "service_id": ["type": "string"],
                "version": ["type": "string"],
                "uptime_secs": ["type": "integer", "minimum": 0],
                "subsystems": ["type": "array", "items": ["type": "object"]],
            ],
        ]
    default:
        return [
            "type": "object",
            "description": "Structured JSON result payload for \(commandName).",
        ]
    }
}

/// Builds the canonical `owo-ctl/v1` `AbilityManifest` (`abilities.schema.json`) for OwO Macros.
func buildMacrosAbilityManifest() -> [String: Any] {
    var commands: [[String: Any]] = MacrosTool.allCases.map { tool in
        let name = macrosCtlCommandName(for: tool)
        let risk = macrosToolRiskMetadata(tool)
        return [
            "name": name,
            "description": tool.description,
            "input_schema": tool.inputSchema,
            "output_schema": macrosCommandOutputSchema(for: name),
            "risk_tier": risk.riskTier,
            "requires_approval": risk.requiresApproval,
        ]
    }

    commands.append([
        "name": "macros.version",
        "description": "Return OwO Macros app version, bundle identifier, and control protocol version.",
        "input_schema": ["type": "object", "additionalProperties": false, "properties": [:]],
        "output_schema": macrosCommandOutputSchema(for: "macros.version"),
        "risk_tier": "read_only",
        "requires_approval": false,
    ])

    commands.append([
        "name": "macros.health",
        "description": "Return OwO Macros daemon health, uptime, and subsystem status.",
        "input_schema": ["type": "object", "additionalProperties": false, "properties": [:]],
        "output_schema": macrosCommandOutputSchema(for: "macros.health"),
        "risk_tier": "read_only",
        "requires_approval": false,
    ])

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
            "protocol_version": owoCtlProtocolVersion,
            "min_version": owoCtlMinVersion,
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
    directSocketPath: String = macrosSocketDisplayPath
) -> [String: Any] {
    var params: [String: Any] = [
        "service_id": macrosServiceName,
        "version": version,
        "pid": pid,
        "capabilities": owoCtlCapabilities,
        "abilities": buildMacrosAbilityManifest(),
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
        "type": "notify",
        "method": "health.report",
        "ts_ms": nowMs,
        "params": [
            "service_id": macrosServiceName,
            "status": status,
            "version": snapshot.version,
            "uptime_secs": snapshot.uptimeSecs,
            "subsystems": subsystems,
        ],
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

// MARK: - Inbound owod.sock Dispatcher

/// Side effect emitted by pure `owo-ctl/v1` inbound message handling.
enum OwoCtlSideEffect: Equatable {
    case none
    case rpcSideEffect(RpcSideEffect)
    case reloadConfig(blake3: String)
    case drainAndExit(deadlineMs: Int)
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
    consumeApprovalToken: (ApprovalVerificationRequest) -> ApprovalVerificationResult = defaultFailClosedApprovalConsumer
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
            if let file = params["file"] as? String, file == "macros.toml" {
                let blake3 = (params["blake3"] as? String) ?? ""
                if !blake3.isEmpty && blake3 == lastConfigBlake3 {
                    return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .none)
                }
                return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .reloadConfig(blake3: blake3))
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
            if let topic = params["topic"] as? String, topic == "ctl.evicted" {
                return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .evicted)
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
                "abilities": buildMacrosAbilityManifest(),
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

        case "command.invoke":
            return dispatchOwoCtlCommandInvoke(
                id: id,
                params: params,
                snapshot: snapshot,
                nextApprovalId: nextApprovalId,
                consumeApprovalToken: consumeApprovalToken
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
    consumeApprovalToken: (ApprovalVerificationRequest) -> ApprovalVerificationResult
) -> OwoCtlInboundOutcome {
    guard let command = params["command"] as? String,
          let arguments = params["arguments"] as? [String: Any] else {
        return OwoCtlInboundOutcome(
            replyEnvelope: ctlErrRes(id: id, code: "INVALID_PARAMS", message: "command.invoke requires string 'command' and object 'arguments'"),
            sideEffect: .none
        )
    }

    if containsSecretInJSON(arguments) {
        return OwoCtlInboundOutcome(
            replyEnvelope: ctlErrRes(id: id, code: "SECRET_REJECTED", message: "request payload contains a secret pattern (RULE-036)"),
            sideEffect: .none
        )
    }

    if command == "macros.version" {
        if !arguments.isEmpty {
            return OwoCtlInboundOutcome(
                replyEnvelope: ctlErrRes(id: id, code: "INVALID_PARAMS", message: "macros.version accepts no arguments"),
                sideEffect: .none
            )
        }
        return OwoCtlInboundOutcome(
            replyEnvelope: ctlOkRes(id: id, result: [
                "command": command,
                "service_id": macrosServiceName,
                "output": [
                    "service": macrosServiceName,
                    "version": snapshot.version,
                    "bundle_id": macrosBundleIdentifier,
                    "protocol": "owo-ctl/v1",
                ],
            ]),
            sideEffect: .none
        )
    }

    if command == "macros.health" {
        if !arguments.isEmpty {
            return OwoCtlInboundOutcome(
                replyEnvelope: ctlErrRes(id: id, code: "INVALID_PARAMS", message: "macros.health accepts no arguments"),
                sideEffect: .none
            )
        }
        let report = buildOwoCtlHealthReportEnvelope(snapshot: snapshot, nowMs: snapshot.nowEpochSecs * 1000)
        let output = (report["params"] as? [String: Any]) ?? [:]
        if containsSecretInJSON(output) {
            return OwoCtlInboundOutcome(
                replyEnvelope: ctlErrRes(id: id, code: "SECRET_REJECTED", message: "response payload contains a secret pattern (RULE-036)"),
                sideEffect: .none
            )
        }
        return OwoCtlInboundOutcome(
            replyEnvelope: ctlOkRes(id: id, result: [
                "command": command,
                "service_id": macrosServiceName,
                "output": output,
            ]),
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
        consumeApprovalToken: consumeApprovalToken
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
    if containsSecretInJSON(outputObj) {
        return OwoCtlInboundOutcome(
            replyEnvelope: ctlErrRes(id: id, code: "SECRET_REJECTED", message: "response payload contains a secret pattern (RULE-036)"),
            sideEffect: .none
        )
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
