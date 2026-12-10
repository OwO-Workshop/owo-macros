// Pure owo-ctl/v1 wire framing codec, schema validator, AbilityManifest builder, and inbound dispatcher.
// Foundation-only: zero disk, socket, clock, or AppKit I/O so tests/tests.swift exercises every branch directly.
import Foundation

/// Canonical `owo-ctl` SemVer 2.0.0 protocol constants per `.owo-spec/protocols/owo-ctl/v1/SPEC.md`.
let owoCtlProtocolName = "owo-ctl"
let owoCtlProtocolSemver = "2.0.0"
let owoCtlMinProtocolSemver = "2.0.0"
let owoCtlSpecVersion = "2.0.0"
let owoCtlMaxFrameBytes = 262_144
let owoCtlMaxEventPayloadBytes = 4_096
let owoCtlMaxJsonDepth = 64
let owoCtlDefaultHeartbeatSecs = 15
let owoCtlCapabilities = ["global-hotkeys", "mux-hop", "macros", "mcp-rpc"]

/// Strict SemVer 2.0.0 `MAJOR.MINOR.PATCH` wire protocol version (`u16` components, ASCII digits, no leading zeros).
struct OwoCtlSemVer: Equatable, Comparable, CustomStringConvertible {
    let major: UInt16
    let minor: UInt16
    let patch: UInt16

    var description: String {
        "\(major).\(minor).\(patch)"
    }

    static func < (lhs: OwoCtlSemVer, rhs: OwoCtlSemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }

    /// Parses a strict `^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$` string (max 32 UTF-8 bytes).
    static func parse(_ raw: String) -> OwoCtlSemVer? {
        guard !raw.isEmpty, raw.utf8.count <= 32 else { return nil }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        guard let major = parseComponent(parts[0]),
              let minor = parseComponent(parts[1]),
              let patch = parseComponent(parts[2]) else {
            return nil
        }
        return OwoCtlSemVer(major: major, minor: minor, patch: patch)
    }

    private static func parseComponent(_ sub: Substring) -> UInt16? {
        let bytes = sub.utf8
        guard !bytes.isEmpty else { return nil }
        for b in bytes where b < UInt8(ascii: "0") || b > UInt8(ascii: "9") {
            return nil
        }
        if bytes.count > 1 && bytes.first == UInt8(ascii: "0") {
            return nil
        }
        return UInt16(sub)
    }
}

/// Fleet protocol compatibility verdict (`hello.schema.json#/$defs/protocolCompat`).
enum OwoCtlProtocolCompat: String, Equatable {
    case current
    case minorBehind = "minor_behind"
    case minorAhead = "minor_ahead"
    case legacyV1 = "legacy_v1"
    case incompatible
    case unknown
}

/// Verified outcome of a SemVer 2.0.0 `hello` handshake negotiation.
struct NegotiatedOwoCtlVersion: Equatable {
    let negotiatedSemver: OwoCtlSemVer
    let compat: OwoCtlProtocolCompat
}

/// Fail-closed error returned by `negotiateOwoCtlHelloResult`.
enum OwoCtlVersionError: Error, Equatable {
    case invalidFormat(String)
    case unsupportedVersion(String)
}

/// Pure SemVer 2.0.0 `hello` result negotiator matching `owo-ctl/src/client.rs` and `version.rs`.
func negotiateOwoCtlHelloResult(
    _ helloResult: [String: Any],
    clientSemver: String = owoCtlProtocolSemver,
    minSemver: String = owoCtlMinProtocolSemver
) -> Result<NegotiatedOwoCtlVersion, OwoCtlVersionError> {
    guard let client = OwoCtlSemVer.parse(clientSemver),
          let clientMin = OwoCtlSemVer.parse(minSemver),
          clientMin <= client else {
        return .failure(.invalidFormat("invalid client SemVer range \(minSemver)..\(clientSemver)"))
    }
    guard (helloResult["protocol"] as? String) == owoCtlProtocolName else {
        return .failure(.invalidFormat("hello result protocol must be '\(owoCtlProtocolName)'"))
    }
    guard let negotiatedRaw = helloResult["negotiated_protocol_version"] as? String,
          let negotiated = OwoCtlSemVer.parse(negotiatedRaw) else {
        return .failure(.invalidFormat("hello result negotiated_protocol_version is missing or malformed"))
    }
    guard let serverRaw = helloResult["server_protocol_version"] as? String,
          let server = OwoCtlSemVer.parse(serverRaw) else {
        return .failure(.invalidFormat("hello result server_protocol_version is missing or malformed"))
    }
    guard let serverMinRaw = helloResult["server_min_protocol_version"] as? String,
          let serverMin = OwoCtlSemVer.parse(serverMinRaw),
          serverMin <= server else {
        return .failure(.invalidFormat("hello result server_min_protocol_version is missing or malformed"))
    }
    if let rawCompat = helloResult["protocol_compat"] {
        guard let compatStr = rawCompat as? String,
              let parsedCompat = OwoCtlProtocolCompat(rawValue: compatStr) else {
            return .failure(.invalidFormat("hello result protocol_compat is invalid"))
        }
        if parsedCompat == .incompatible {
            return .failure(.unsupportedVersion("server reported incompatible protocol_compat (server=\(server), client=\(client))"))
        }
    }
    guard negotiated.major == client.major, server.major == client.major else {
        return .failure(.unsupportedVersion("major version mismatch (client=\(client), server=\(server), negotiated=\(negotiated))"))
    }
    let expected = min(client, server)
    let floor = max(clientMin, serverMin)
    guard expected >= floor, negotiated == expected else {
        return .failure(.unsupportedVersion("negotiated version \(negotiated) outside supported bounds (client=\(clientMin)..\(client), server=\(serverMin)..\(server))"))
    }
    let compat: OwoCtlProtocolCompat
    if client.minor == server.minor {
        compat = .current
    } else if client.minor < server.minor {
        compat = .minorBehind
    } else {
        compat = .minorAhead
    }
    return .success(NegotiatedOwoCtlVersion(
        negotiatedSemver: negotiated,
        compat: compat
    ))
}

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
    "LOCKED_BY_HUMAN",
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

/// Canonical 6-state `summary_state` enum per `.owo-spec/protocols/owo-ctl/v1/schemas/state.schema.json`.
enum OwoSummaryState: String, Equatable, CaseIterable {
    case idle
    case thinking
    case working
    case happy
    case alert
    case sleeping
}

private let owoCtlSummaryStates: Set<String> = Set(OwoSummaryState.allCases.map(\.rawValue))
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

private func isValidEventTopic(_ value: String) -> Bool {
    value.count <= 64 && matchesAsciiRegex(value, pattern: "^[a-z][a-z0-9_]*(\\.[a-z][a-z0-9_]*){1,3}$")
}

private func isValidTopicPattern(_ value: String) -> Bool {
    value.count <= 64 && matchesAsciiRegex(value, pattern: "^([a-z][a-z0-9_]*(\\.[a-z][a-z0-9_]*){1,3}|[a-z][a-z0-9_]*\\.\\*)$")
}

private func isValidConfigFile(_ value: String) -> Bool {
    matchesAsciiRegex(value, pattern: "^[a-z0-9][a-z0-9_-]{0,31}\\.toml$")
}

private func isValidStateKey(_ value: String) -> Bool {
    matchesAsciiRegex(value, pattern: "^[a-z0-9][a-z0-9_.-]{0,63}$")
}

private func isValidSurfacePath(_ value: String) -> Bool {
    value.count <= 64 && matchesAsciiRegex(value, pattern: "^[a-z0-9][a-z0-9_-]*(/[a-z0-9][a-z0-9_-]*)*$")
}

private func isValidCapability(_ value: String) -> Bool {
    matchesAsciiRegex(value, pattern: "^[a-z][a-z0-9_.-]{1,63}$")
}

private func isValidSessionId(_ value: String) -> Bool {
    matchesAsciiRegex(value, pattern: "^ses_[0-9a-f]{16,64}$")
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
    case "hello":
        guard (params["protocol"] as? String) == owoCtlProtocolName else {
            return .failure(.schemaViolation("hello protocol must be '\(owoCtlProtocolName)'"))
        }
        guard let verStr = params["protocol_version"] as? String,
              let ver = OwoCtlSemVer.parse(verStr) else {
            return .failure(.schemaViolation("hello protocol_version must be a strict SemVer MAJOR.MINOR.PATCH string"))
        }
        guard let minStr = params["min_protocol_version"] as? String,
              let minVer = OwoCtlSemVer.parse(minStr) else {
            return .failure(.schemaViolation("hello min_protocol_version must be a strict SemVer MAJOR.MINOR.PATCH string"))
        }
        guard minVer <= ver else {
            return .failure(.schemaViolation("hello min_protocol_version must be <= protocol_version"))
        }
        if let rawSpec = params["spec_version"] {
            guard let spec = rawSpec as? String, !spec.isEmpty, spec.count <= 64 else {
                return .failure(.schemaViolation("hello spec_version must be 1..64 chars"))
            }
        }
        if let rawMaxFrame = params["max_frame_bytes"] {
            guard let maxFrame = jsonStrictInt64(rawMaxFrame), maxFrame >= 4096, maxFrame <= Int64(owoCtlMaxFrameBytes) else {
                return .failure(.schemaViolation("hello max_frame_bytes must be 4096..\(owoCtlMaxFrameBytes)"))
            }
        }
        guard let role = params["role"] as? String, (role == "product" || role == "client") else {
            return .failure(.schemaViolation("hello role must be 'product' or 'client'"))
        }
        guard let client = params["client"] as? [String: Any] else {
            return .failure(.schemaViolation("hello client must be a JSON object"))
        }
        guard let clientVer = client["version"] as? String, !clientVer.isEmpty, clientVer.count <= 64 else {
            return .failure(.schemaViolation("hello client.version must be 1..64 chars"))
        }
        guard let pid = jsonStrictInt64(client["pid"]), pid >= 1 else {
            return .failure(.schemaViolation("hello client.pid must be >= 1"))
        }
        guard let instanceId = client["instance_id"] as? String, !instanceId.isEmpty, instanceId.count <= 128 else {
            return .failure(.schemaViolation("hello client.instance_id must be 1..128 chars"))
        }
        if let rawSid = client["service_id"] {
            guard let sid = rawSid as? String, isValidServiceId(sid) else {
                return .failure(.schemaViolation("hello client.service_id is invalid"))
            }
        }
        if let rawCaps = params["capabilities"] {
            guard let caps = rawCaps as? [String], caps.count <= 64, caps.allSatisfy(isValidCapability) else {
                return .failure(.schemaViolation("hello capabilities must be an array of <= 64 valid capability strings"))
            }
        }
        return .success(())

    case "register":
        guard let sid = params["service_id"] as? String, isValidServiceId(sid) else {
            return .failure(.schemaViolation("register service_id is invalid"))
        }
        if let abilities = params["abilities"] as? [String: Any],
           let rawSurfaces = abilities["surfaces"] {
            guard let surfaces = rawSurfaces as? [[String: Any]] else {
                return .failure(.schemaViolation("register abilities.surfaces must be an array of objects"))
            }
            for surface in surfaces {
                guard let surfId = surface["surface"] as? String, isValidServiceId(surfId) else {
                    return .failure(.schemaViolation("register surface id is invalid"))
                }
                if let path = surface["path"] {
                    guard let p = path as? String, isValidSurfacePath(p) else {
                        return .failure(.schemaViolation("register surface path is invalid"))
                    }
                }
            }
        }
        return .success(())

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
        guard let topic = params["topic"] as? String, isValidEventTopic(topic) else {
            return .failure(.schemaViolation("invalid event topic in event.emit"))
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

    case "event.subscribe", "event.unsubscribe":
        guard let topics = params["topics"] as? [String], !topics.isEmpty, topics.count <= 32 else {
            return .failure(.schemaViolation("\(method) requires 1..32 topic strings"))
        }
        guard Set(topics).count == topics.count else {
            return .failure(.schemaViolation("\(method) topics must be unique"))
        }
        for topic in topics where !isValidTopicPattern(topic) {
            return .failure(.schemaViolation("invalid topic pattern in \(method)"))
        }
        return .success(())

    case "config.get":
        guard let file = params["file"] as? String, isValidConfigFile(file) else {
            return .failure(.schemaViolation("config.get file must match ^[a-z0-9][a-z0-9_-]{0,31}\\.toml$"))
        }
        return .success(())

    case "config.changed":
        guard let file = params["file"] as? String, isValidConfigFile(file) else {
            return .failure(.schemaViolation("config.changed file must match ^[a-z0-9][a-z0-9_-]{0,31}\\.toml$"))
        }
        guard let gen = jsonStrictInt64(params["generation"]), gen >= 1 else {
            return .failure(.schemaViolation("config.changed generation must be >= 1"))
        }
        guard let blake3 = params["blake3"] as? String, isValidHex64(blake3) else {
            return .failure(.schemaViolation("config.changed blake3 must be 64 lowercase hex chars"))
        }
        guard let changedKeys = params["changed_keys"] as? [String],
              changedKeys.count <= 128,
              changedKeys.allSatisfy({ !$0.isEmpty && $0.count <= 128 }) else {
            return .failure(.schemaViolation("config.changed changed_keys must be 0..128 strings of length 1..128"))
        }
        return .success(())

    case "state.publish":
        guard let sid = params["service_id"] as? String, isValidServiceId(sid) else {
            return .failure(.schemaViolation("state.publish service_id is invalid"))
        }
        guard let key = params["key"] as? String, isValidStateKey(key) else {
            return .failure(.schemaViolation("state.publish key is invalid"))
        }
        if let rawSummary = params["summary_state"] {
            guard let summary = rawSummary as? String, owoCtlSummaryStates.contains(summary) else {
                return .failure(.schemaViolation("state.publish summary_state must be one of the 6 canonical states"))
            }
        }
        guard let payload = params["payload"] as? [String: Any],
              JSONSerialization.isValidJSONObject(payload),
              let encoded = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return .failure(.schemaViolation("state.publish payload must be a JSON object"))
        }
        if encoded.count > owoCtlMaxEventPayloadBytes {
            return .failure(.frameTooLarge("state.publish payload \(encoded.count) exceeds \(owoCtlMaxEventPayloadBytes) byte limit"))
        }
        return .success(())

    case "state.get", "state.watch":
        if let rawSid = params["service_id"] {
            guard let sid = rawSid as? String, isValidServiceId(sid) else {
                return .failure(.schemaViolation("\(method) service_id is invalid"))
            }
        }
        if let rawKey = params["key"] {
            guard let key = rawKey as? String, isValidStateKey(key) else {
                return .failure(.schemaViolation("\(method) key is invalid"))
            }
        }
        return .success(())

    case "state.delta":
        guard let sid = params["service_id"] as? String, isValidServiceId(sid) else {
            return .failure(.schemaViolation("state.delta service_id is invalid"))
        }
        guard let key = params["key"] as? String, isValidStateKey(key) else {
            return .failure(.schemaViolation("state.delta key is invalid"))
        }
        guard jsonStrictBool(params["removed"]) != nil else {
            return .failure(.schemaViolation("state.delta removed must be a boolean"))
        }
        guard let ts = jsonStrictInt64(params["updated_at_unix_ms"]), ts >= 0 else {
            return .failure(.schemaViolation("state.delta updated_at_unix_ms must be >= 0"))
        }
        if let rawSummary = params["summary_state"] {
            guard let summary = rawSummary as? String, owoCtlSummaryStates.contains(summary) else {
                return .failure(.schemaViolation("state.delta summary_state is invalid"))
            }
        }
        if let rawPayload = params["payload"] {
            guard let payload = rawPayload as? [String: Any],
                  JSONSerialization.isValidJSONObject(payload),
                  let encoded = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
                return .failure(.schemaViolation("state.delta payload must be a JSON object"))
            }
            if encoded.count > owoCtlMaxEventPayloadBytes {
                return .failure(.frameTooLarge("state.delta payload \(encoded.count) exceeds \(owoCtlMaxEventPayloadBytes) byte limit"))
            }
        }
        return .success(())

    case "command.invoke":
        let allowedInvokeKeys: Set<String> = ["command", "arguments", "timeout_ms", "approval_token"]
        for key in params.keys where !allowedInvokeKeys.contains(key) {
            return .failure(.schemaViolation("command.invoke has unknown field '\(key)'"))
        }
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

    case "config.set":
        let hasPatch = params["patch"] != nil
        let hasConfig = params["config"] != nil
        guard hasPatch != hasConfig else {
            return .failure(.schemaViolation("config.set requires exactly one of patch or config"))
        }
        return .success(())

    case "approval.status":
        guard let aprId = params["approval_id"] as? String, isValidApprovalToken(aprId) else {
            return .failure(.schemaViolation("approval.status approval_id is invalid"))
        }
        return .success(())

    case let m where m.hasSuffix(".job.progress"):
        let validJobStates: Set<String> = ["queued", "running", "succeeded", "failed", "cancelled"]
        guard let state = params["state"] as? String, validJobStates.contains(state) else {
            return .failure(.schemaViolation("job.progress state is invalid"))
        }
        if let rawPct = params["progress_pct"] {
            guard let pct = jsonStrictInt64(rawPct), pct >= 0, pct <= 100 else {
                return .failure(.schemaViolation("job.progress progress_pct must be 0..100"))
            }
        }
        if let rawRef = params["result_ref"] {
            guard let ref = rawRef as? [String: Any],
                  let path = ref["path"] as? String, !path.isEmpty,
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains(".."),
                  let sha = ref["sha256"] as? String, isValidHex64(sha) else {
                return .failure(.schemaViolation("job.progress result_ref is invalid"))
            }
        }
        return .success(())

    default:
        return .success(())
    }
}

private func validateOwoCtlResultPayload(_ result: [String: Any]) -> Result<Void, OwoCtlFrameError> {
    let isHelloResult = result["protocol"] != nil
        || result["negotiated_protocol_version"] != nil
        || result["server_protocol_version"] != nil
        || result["server_min_protocol_version"] != nil
    if isHelloResult {
        guard (result["protocol"] as? String) == owoCtlProtocolName else {
            return .failure(.schemaViolation("hello result protocol must be '\(owoCtlProtocolName)'"))
        }
        guard let negStr = result["negotiated_protocol_version"] as? String,
              OwoCtlSemVer.parse(negStr) != nil else {
            return .failure(.schemaViolation("hello result negotiated_protocol_version must be a strict SemVer string"))
        }
        guard let srvStr = result["server_protocol_version"] as? String,
              let srv = OwoCtlSemVer.parse(srvStr) else {
            return .failure(.schemaViolation("hello result server_protocol_version must be a strict SemVer string"))
        }
        guard let minStr = result["server_min_protocol_version"] as? String,
              let srvMin = OwoCtlSemVer.parse(minStr),
              srvMin <= srv else {
            return .failure(.schemaViolation("hello result server_min_protocol_version must be a valid SemVer <= server_protocol_version"))
        }
        if let rawCompat = result["protocol_compat"] {
            guard let compatStr = rawCompat as? String, OwoCtlProtocolCompat(rawValue: compatStr) != nil else {
                return .failure(.schemaViolation("hello result protocol_compat is invalid"))
            }
        }
        guard let daemonVer = result["daemon_version"] as? String, !daemonVer.isEmpty, daemonVer.count <= 64 else {
            return .failure(.schemaViolation("hello result daemon_version must be 1..64 chars"))
        }
        guard let sessionId = result["session_id"] as? String, isValidSessionId(sessionId) else {
            return .failure(.schemaViolation("hello result session_id is invalid"))
        }
        guard let maxFrame = jsonStrictInt64(result["max_frame_bytes"]),
              maxFrame >= 4096, maxFrame <= Int64(owoCtlMaxFrameBytes) else {
            return .failure(.schemaViolation("hello result max_frame_bytes must be 4096..\(owoCtlMaxFrameBytes)"))
        }
        guard let pingMs = jsonStrictInt64(result["ping_interval_ms"]), pingMs >= 1000, pingMs <= 60_000 else {
            return .failure(.schemaViolation("hello result ping_interval_ms must be 1000..60000"))
        }
        guard let idleMs = jsonStrictInt64(result["idle_timeout_ms"]), idleMs >= 3000, idleMs <= 300_000 else {
            return .failure(.schemaViolation("hello result idle_timeout_ms must be 3000..300000"))
        }
        guard let caps = result["capabilities"] as? [String], caps.count <= 64, caps.allSatisfy(isValidCapability) else {
            return .failure(.schemaViolation("hello result capabilities must be <= 64 valid capability strings"))
        }
        guard let snapshot = result["snapshot"] as? [String: Any],
              let theme = snapshot["theme_preset"] as? String, owoCtlThemePresets.contains(theme),
              let configRev = jsonStrictInt64(snapshot["config_rev"]), configRev >= 0 else {
            return .failure(.schemaViolation("hello result snapshot must carry valid theme_preset and config_rev >= 0"))
        }
    }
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
                if !allowedCmdKeys.isSubset(of: Set(cmd.keys)) {
                    return .failure(.schemaViolation("CommandSpec is missing required fields"))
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
            if let rawSurfaces = abilities["surfaces"] {
                guard let surfaces = rawSurfaces as? [[String: Any]] else {
                    return .failure(.schemaViolation("abilities.surfaces must be an array of objects"))
                }
                for surface in surfaces {
                    guard let sid = surface["surface"] as? String, isValidServiceId(sid) else {
                        return .failure(.schemaViolation("SurfaceAbility.surface is invalid"))
                    }
                    if let path = surface["path"] {
                        guard let p = path as? String, isValidSurfacePath(p) else {
                            return .failure(.schemaViolation("SurfaceAbility.path is invalid"))
                        }
                    }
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
            if let topic = params["topic"] as? String {
                if topic == "ctl.evicted" {
                    return OwoCtlInboundOutcome(replyEnvelope: nil, sideEffect: .evicted)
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
                "output": buildMacrosVersionOutput(snapshot: snapshot),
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
        let output = buildMacrosHealthOutput(snapshot: snapshot)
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
