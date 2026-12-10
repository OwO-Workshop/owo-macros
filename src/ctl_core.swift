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
let owoCtlCapabilities = ["global-hotkeys", "mux-hop", "macros", "mcp-rpc", "lifecycle"]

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

func isValidServiceId(_ value: String) -> Bool {
    matchesAsciiRegex(value, pattern: "^[a-z0-9][a-z0-9_-]{0,31}$")
}

private func isValidMethodName(_ value: String) -> Bool {
    value.count >= 2 && value.count <= 64 && matchesAsciiRegex(value, pattern: "^[a-z][a-z0-9_]*(\\.[a-z][a-z0-9_]*)*$")
}

private func isValidCommandName(_ value: String) -> Bool {
    matchesAsciiRegex(value, pattern: "^[a-z0-9][a-z0-9_-]{0,31}\\.[a-z][a-z0-9_]{0,63}$")
}

func isValidHex64(_ value: String) -> Bool {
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

    case "ui.close", "lifecycle.close_windows":
        return validateLifecycleCloseWindowsParams(params, method: method)

    case "lifecycle.quit":
        switch validateLifecycleQuitParams(params) {
        case .success:
            return .success(())
        case .failure(let err):
            return .failure(err)
        }

    default:
        return .success(())
    }
}

/// Validates `ui.close` and `lifecycle.close_windows` params per `lifecycle.schema.json` & `ui.schema.json`.
func validateLifecycleCloseWindowsParams(
    _ params: [String: Any],
    method: String = "lifecycle.close_windows"
) -> Result<Void, OwoCtlFrameError> {
    let allowedKeys: Set<String> = ["surface", "all"]
    for key in params.keys where !allowedKeys.contains(key) {
        return .failure(.schemaViolation("\(method) has unknown field '\(key)'"))
    }
    let hasSurface = params["surface"] != nil
    let hasAll = params["all"] != nil
    if hasSurface {
        guard let surface = params["surface"] as? String, isValidServiceId(surface) else {
            return .failure(.schemaViolation("\(method) surface must be a valid surfaceId"))
        }
        if hasAll {
            guard let allVal = jsonStrictBool(params["all"]), !allVal else {
                return .failure(.schemaViolation("\(method) cannot combine surface with all=true"))
            }
        }
        return .success(())
    }
    if hasAll {
        guard let allVal = jsonStrictBool(params["all"]), allVal else {
            return .failure(.schemaViolation("\(method) requires surface when all=false"))
        }
        return .success(())
    }
    return .failure(.schemaViolation("\(method) requires either surface or all=true"))
}

/// Validates `lifecycle.quit` params per `lifecycle.schema.json`.
func validateLifecycleQuitParams(
    _ params: [String: Any]
) -> Result<(reason: String?, deadlineMs: Int?), OwoCtlFrameError> {
    let allowedKeys: Set<String> = ["reason", "deadline_ms"]
    for key in params.keys where !allowedKeys.contains(key) {
        return .failure(.schemaViolation("lifecycle.quit has unknown field '\(key)'"))
    }
    var parsedReason: String? = nil
    if let rawReason = params["reason"] {
        guard let reason = rawReason as? String, !reason.isEmpty, reason.count <= 128 else {
            return .failure(.schemaViolation("lifecycle.quit reason must be 1..128 chars"))
        }
        parsedReason = reason
    }
    var parsedDeadlineMs: Int? = nil
    if let rawDeadline = params["deadline_ms"] {
        guard let ms = jsonStrictInt64(rawDeadline), ms >= 500, ms <= 60_000 else {
            return .failure(.schemaViolation("lifecycle.quit deadline_ms must be 500..60000"))
        }
        parsedDeadlineMs = Int(ms)
    }
    return .success((reason: parsedReason, deadlineMs: parsedDeadlineMs))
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
    if result["accepted"] != nil && result["exiting"] != nil {
        guard jsonStrictBool(result["accepted"]) == true,
              jsonStrictBool(result["exiting"]) == true else {
            return .failure(.schemaViolation("lifecycle.quit result requires accepted=true and exiting=true"))
        }
    }
    if let rawClosedCount = result["closed_count"] {
        guard let count = jsonStrictInt64(rawClosedCount), count >= 0 else {
            return .failure(.schemaViolation("closed_count must be an integer >= 0"))
        }
    }
    return .success(())
}
