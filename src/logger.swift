// Standardized structured JSONL logger for OwO Macros (policies/logging.md, ADR-0002).
// Foundation + Darwin only; zero network APIs, zero force unwraps, fail-closed 0700/0600 O_NOFOLLOW sink.
import Darwin
import Foundation

let owoLogRedacted = "[REDACTED]"
let owoLogDefaultMaxFileMb = 10
let owoLogMinMaxFileMb = 1
let owoLogMaxMaxFileMb = 256
let owoLogDefaultMaxRotatedFiles = 5
let owoLogMinMaxRotatedFiles = 1
let owoLogMaxMaxRotatedFiles = 32
private let owoTomlMaxBytes = 262_144

enum OwoLogLevel: Int, Comparable, Equatable {
    case trace = 0
    case debug = 1
    case info = 2
    case warn = 3
    case error = 4
    case off = 5

    static func < (lhs: OwoLogLevel, rhs: OwoLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var rawName: String {
        switch self {
        case .trace: return "trace"
        case .debug: return "debug"
        case .info: return "info"
        case .warn: return "warn"
        case .error: return "error"
        case .off: return "off"
        }
    }

    static func parse(_ raw: String) -> OwoLogLevel? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "trace": return .trace
        case "debug": return .debug
        case "info": return .info
        case "warn": return .warn
        case "error": return .error
        case "off": return .off
        default: return nil
        }
    }

    func allows(_ recordLevel: OwoLogLevel) -> Bool {
        self != .off && recordLevel != .off && recordLevel.rawValue >= self.rawValue
    }
}

struct OwoLoggingConfig: Equatable {
    var level: OwoLogLevel
    var serviceLevels: [String: OwoLogLevel]
    var maxFileMb: Int
    var maxRotatedFiles: Int

    init(
        level: OwoLogLevel = .info,
        serviceLevels: [String: OwoLogLevel] = [:],
        maxFileMb: Int = owoLogDefaultMaxFileMb,
        maxRotatedFiles: Int = owoLogDefaultMaxRotatedFiles
    ) {
        self.level = level
        self.serviceLevels = serviceLevels
        self.maxFileMb = max(owoLogMinMaxFileMb, min(owoLogMaxMaxFileMb, maxFileMb))
        self.maxRotatedFiles = max(owoLogMinMaxRotatedFiles, min(owoLogMaxMaxRotatedFiles, maxRotatedFiles))
    }

    static let `default` = OwoLoggingConfig()

    func level(for service: String) -> OwoLogLevel {
        serviceLevels[service] ?? level
    }
}

/// Parses `OWO_LOG` (`"debug"` or `"info,macros=trace,owod=warn"`). Exact `<service>=<level>` beats bare fallback.
func parseOwoLogEnv(_ raw: String, service: String) -> OwoLogLevel? {
    var fallback: OwoLogLevel?
    var specific: OwoLogLevel?
    for part in raw.split(separator: ",") {
        let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }
        if let eq = trimmed.firstIndex(of: "=") {
            let svc = String(trimmed[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
            let lvl = String(trimmed[trimmed.index(after: eq)...])
            if svc.lowercased() == service.lowercased(), let parsed = OwoLogLevel.parse(lvl) {
                specific = parsed
            }
        } else if let parsed = OwoLogLevel.parse(trimmed) {
            fallback = parsed
        }
    }
    return specific ?? fallback
}

/// Resolves effective level: `OWO_LOG` > `logging.services.<service>` > `logging.level` > `info`.
func resolveEffectiveLogLevel(service: String, envRaw: String?, config: OwoLoggingConfig) -> OwoLogLevel {
    if let envRaw, let envLevel = parseOwoLogEnv(envRaw, service: service) {
        return envLevel
    }
    return config.level(for: service)
}

private func stripTomlCommentAndQuotes(_ raw: String) -> String {
    var out = ""
    var inQuotes = false
    for ch in raw {
        if ch == "\"" {
            inQuotes.toggle()
            continue
        }
        if ch == "#" && !inQuotes { break }
        out.append(ch)
    }
    return out.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Extracts `[logging]` and `[logging.services]` from `~/.config/owo/owo.toml` without external TOML dependencies.
func parseOwoTomlLogging(_ toml: String) -> OwoLoggingConfig {
    var level = OwoLogLevel.info
    var serviceLevels: [String: OwoLogLevel] = [:]
    var maxFileMb = owoLogDefaultMaxFileMb
    var maxRotatedFiles = owoLogDefaultMaxRotatedFiles
    var section = ""

    for rawLine in toml.split(whereSeparator: \.isNewline) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        if line.hasPrefix("[") {
            let header = stripTomlCommentAndQuotes(line)
            if header.hasPrefix("[") && header.hasSuffix("]") {
                section = String(header.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            }
            continue
        }
        guard section == "logging" || section == "logging.services",
              let eq = line.firstIndex(of: "=") else {
            continue
        }
        let key = stripTomlCommentAndQuotes(String(line[..<eq]))
        let val = stripTomlCommentAndQuotes(String(line[line.index(after: eq)...]))
        if section == "logging" {
            switch key {
            case "level":
                if let parsed = OwoLogLevel.parse(val) { level = parsed }
            case "max_file_mb":
                if let n = Int(val) { maxFileMb = n }
            case "max_rotated_files":
                if let n = Int(val) { maxRotatedFiles = n }
            default:
                break
            }
        } else if section == "logging.services" {
            if !key.isEmpty, let parsed = OwoLogLevel.parse(val) {
                serviceLevels[key] = parsed
            }
        }
    }
    return OwoLoggingConfig(
        level: level,
        serviceLevels: serviceLevels,
        maxFileMb: maxFileMb,
        maxRotatedFiles: maxRotatedFiles
    )
}

/// Extracts `[logging]` settings from an `owod` `config.get` (`owo.toml`) JSON payload.
func parseOwoCtlLoggingConfig(_ configObj: [String: Any]) -> OwoLoggingConfig {
    guard let logging = configObj["logging"] as? [String: Any] else { return .default }
    let level = (logging["level"] as? String).flatMap(OwoLogLevel.parse) ?? .info
    let maxFileMb = (logging["max_file_mb"] as? NSNumber)?.intValue ?? owoLogDefaultMaxFileMb
    let maxRotated = (logging["max_rotated_files"] as? NSNumber)?.intValue ?? owoLogDefaultMaxRotatedFiles
    var serviceLevels: [String: OwoLogLevel] = [:]
    if let services = logging["services"] as? [String: Any] {
        for (svc, rawVal) in services {
            if let str = rawVal as? String, let parsed = OwoLogLevel.parse(str) {
                serviceLevels[svc] = parsed
            }
        }
    }
    return OwoLoggingConfig(
        level: level,
        serviceLevels: serviceLevels,
        maxFileMb: maxFileMb,
        maxRotatedFiles: maxRotated
    )
}

private let sensitiveLogKeyNeedles = [
    "token", "secret", "password", "passwd", "credential", "authorization",
    "api_key", "apikey", "access_code", "clipboard", "transcript",
    "raw_text", "typed_text", "macro_text", "characters", "private_key", "cookie",
]

private let sensitiveLogValueNeedles = [
    "-----BEGIN ", "ghp_", "gho_", "sk-ant-", "sk-proj-",
    "xoxb-", "xoxp-", "xoxa-", "xoxr-", "xoxs-", "Bearer ",
]

private func isSensitiveLogKey(_ key: String) -> Bool {
    let lower = key.lowercased()
    return sensitiveLogKeyNeedles.contains { lower.contains($0) }
}

private func isSensitiveLogValue(_ val: String) -> Bool {
    sensitiveLogValueNeedles.contains { val.contains($0) }
}

private func redactLogValue(_ value: Any) -> Any {
    if let str = value as? String {
        return isSensitiveLogValue(str) ? owoLogRedacted : str
    }
    if let dict = value as? [String: Any] {
        return redactLogFields(dict)
    }
    if let arr = value as? [Any] {
        return arr.map(redactLogValue)
    }
    if let num = value as? NSNumber {
        // Reject non-finite floats which cause JSONSerialization to throw NSInvalidArgumentException.
        let d = num.doubleValue
        return d.isFinite ? num : String(describing: d)
    }
    if value is NSNull {
        return value
    }
    // Coerce any other Swift struct/optional/enum to a JSON-safe string (and scrub sensitive substrings).
    let desc = String(describing: value)
    return isSensitiveLogValue(desc) ? owoLogRedacted : desc
}

/// Recursively redacts sensitive keys and values per `ADR-0002` (`policies/logging.md` §4).
func redactLogFields(_ fields: [String: Any]) -> [String: Any] {
    var out: [String: Any] = [:]
    out.reserveCapacity(fields.count)
    for (k, v) in fields {
        out[k] = isSensitiveLogKey(k) ? owoLogRedacted : redactLogValue(v)
    }
    return out
}

/// Howard Hinnant's civil-from-days algorithm (days since 1970-01-01 -> `(Y, M, D)`).
private func civilFromDays(_ days: Int64) -> (Int64, Int, Int) {
    let z = days + 719_468
    let era = (z >= 0 ? z : z - 146_096) / 146_097
    let doe = UInt64(z - era * 146_097)
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
    let y = Int64(yoe) + era * 400
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let d = doy - (153 * mp + 2) / 5 + 1
    let m = mp < 10 ? mp + 3 : mp - 9
    let year = m <= 2 ? y + 1 : y
    return (year, Int(m), Int(d))
}

/// Formats `date` as UTC RFC 3339 with millisecond precision (`YYYY-MM-DDTHH:MM:SS.mmmZ`).
func formatOwoLogTimestamp(_ date: Date) -> String {
    let epochMs = max(0, Int64((date.timeIntervalSince1970 * 1000.0).rounded(.down)))
    let totalSecs = epochMs / 1000
    let millis = Int(epochMs % 1000)
    let days = totalSecs / 86_400
    let secsOfDay = Int(totalSecs % 86_400)
    let (year, month, day) = civilFromDays(days)
    let hour = secsOfDay / 3_600
    let minute = (secsOfDay % 3_600) / 60
    let second = secsOfDay % 60
    return String(format: "%04lld-%02d-%02dT%02d:%02d:%02d.%03dZ", year, month, day, hour, minute, second, millis)
}

enum OwoLogError: Error, LocalizedError {
    case symlinkNotAllowed(String)
    case unsafeDirectory(String)
    case openFailed(String, Int32)
    case unsafeFile(String)
    case serializationFailed

    var errorDescription: String? {
        switch self {
        case .symlinkNotAllowed(let p): return "refusing symlink log path: \(p)"
        case .unsafeDirectory(let p): return "refusing unsafe log directory: \(p)"
        case .openFailed(let p, let e): return "failed to open log file \(p) (errno \(e))"
        case .unsafeFile(let p): return "refusing unsafe log file: \(p)"
        case .serializationFailed: return "failed to serialize JSONL log record"
        }
    }
}

func formatOwoLogRecordLine(
    now: Date,
    level: OwoLogLevel,
    service: String,
    target: String,
    event: String,
    sessionId: String? = nil,
    requestId: String? = nil,
    fields: [String: Any] = [:]
) throws -> String {
    var record: [String: Any] = [
        "ts": formatOwoLogTimestamp(now),
        "level": level.rawName,
        "service": service,
        "target": target,
        "event": event,
        "fields": redactLogFields(fields),
    ]
    if let sessionId, !sessionId.isEmpty { record["session_id"] = sessionId }
    if let requestId, !requestId.isEmpty { record["request_id"] = requestId }
    guard JSONSerialization.isValidJSONObject(record) else {
        throw OwoLogError.serializationFailed
    }
    let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes])
    guard var line = String(data: data, encoding: .utf8) else {
        throw OwoLogError.serializationFailed
    }
    line.append("\n")
    return line
}

final class OwoLogger {
    static let shared = OwoLogger(service: "macros")

    private let lock = NSLock()
    private let service: String
    private var logDir: String
    private var configuredLevel: OwoLogLevel
    private var envOverride: OwoLogLevel?
    private var maxFileBytes: UInt64
    private var maxRotatedFiles: Int
    private var didWarnSinkFailure = false

    init(
        service: String = "macros",
        logDir: String? = nil,
        config: OwoLoggingConfig = .default,
        envRaw: String? = ProcessInfo.processInfo.environment["OWO_LOG"],
        maxFileBytesOverride: UInt64? = nil
    ) {
        self.service = service
        self.logDir = logDir ?? NSString(string: "~/Library/Logs/OwO").expandingTildeInPath
        self.configuredLevel = config.level(for: service)
        self.envOverride = envRaw.flatMap { parseOwoLogEnv($0, service: service) }
        self.maxFileBytes = max(1, maxFileBytesOverride ?? UInt64(config.maxFileMb) * 1024 * 1024)
        self.maxRotatedFiles = config.maxRotatedFiles
    }

    var logPath: String {
        lock.lock()
        defer { lock.unlock() }
        return logDir + "/\(service).jsonl"
    }

    var effectiveLevel: OwoLogLevel {
        lock.lock()
        defer { lock.unlock() }
        return envOverride ?? configuredLevel
    }

    func setLevel(_ level: OwoLogLevel) {
        lock.lock()
        configuredLevel = level
        lock.unlock()
    }

    func applyConfig(_ config: OwoLoggingConfig) {
        lock.lock()
        configuredLevel = config.level(for: service)
        maxFileBytes = max(1, UInt64(config.maxFileMb) * 1024 * 1024)
        maxRotatedFiles = config.maxRotatedFiles
        lock.unlock()
    }

    func reconfigureForTesting(
        logDir: String,
        config: OwoLoggingConfig = .default,
        envRaw: String? = nil,
        maxFileBytesOverride: UInt64? = nil
    ) {
        lock.lock()
        self.logDir = logDir
        self.configuredLevel = config.level(for: service)
        self.envOverride = envRaw.flatMap { parseOwoLogEnv($0, service: service) }
        self.maxFileBytes = max(1, maxFileBytesOverride ?? UInt64(config.maxFileMb) * 1024 * 1024)
        self.maxRotatedFiles = config.maxRotatedFiles
        self.didWarnSinkFailure = false
        lock.unlock()
    }

    func isEnabled(_ level: OwoLogLevel) -> Bool {
        effectiveLevel.allows(level)
    }

    /// Reads `~/.config/owo/owo.toml` with fail-closed `O_NOFOLLOW` + parent `0700` verification and applies `[logging]`.
    func loadDiskOwoTomlConfig(at path: String = NSString(string: "~/.config/owo/owo.toml").expandingTildeInPath) {
        let parent = (path as NSString).deletingLastPathComponent
        var parentSt = stat()
        guard lstat(parent, &parentSt) == 0,
              (parentSt.st_mode & S_IFMT) == S_IFDIR,
              parentSt.st_uid == geteuid(),
              (parentSt.st_mode & 0o022) == 0 else {
            return
        }
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              st.st_size >= 0,
              Int(st.st_size) <= owoTomlMaxBytes else {
            return
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        do {
            guard let data = try handle.readToEnd(),
                  let text = String(data: data, encoding: .utf8) else {
                return
            }
            applyConfig(parseOwoTomlLogging(text))
        } catch {
            return
        }
    }

    @discardableResult
    func emit(
        _ level: OwoLogLevel,
        target: String,
        event: String,
        sessionId: String? = nil,
        requestId: String? = nil,
        fields: [String: Any] = [:]
    ) -> Result<Void, Error> {
        guard isEnabled(level) else { return .success(()) }
        let line: String
        do {
            line = try formatOwoLogRecordLine(
                now: Date(),
                level: level,
                service: service,
                target: target,
                event: event,
                sessionId: sessionId,
                requestId: requestId,
                fields: fields
            )
        } catch {
            return .failure(error)
        }
        return writeLine(Data(line.utf8))
    }

    private func writeLine(_ data: Data) -> Result<Void, Error> {
        lock.lock()
        defer { lock.unlock() }
        let dir = logDir
        let path = dir + "/\(service).jsonl"
        do {
            try ensureLogDir(dir)
            var (fd, currentLen) = try openLogFile(path)
            if currentLen > 0 && currentLen &+ UInt64(data.count) > maxFileBytes {
                _ = Darwin.close(fd)
                rotateLogFiles(base: path, maxRotatedFiles: maxRotatedFiles)
                (fd, _) = try openLogFile(path)
            }
            defer { _ = Darwin.close(fd) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try handle.write(contentsOf: data)
            return .success(())
        } catch {
            if !didWarnSinkFailure {
                didWarnSinkFailure = true
                let msg = "owo-macros: log sink disabled (\(error.localizedDescription))\n"
                FileHandle.standardError.write(Data(msg.utf8))
            }
            return .failure(error)
        }
    }
}

private func ensureLogDir(_ dir: String) throws {
    var st = stat()
    if lstat(dir, &st) == 0 {
        let ftype = st.st_mode & S_IFMT
        if ftype == S_IFLNK { throw OwoLogError.symlinkNotAllowed(dir) }
        guard ftype == S_IFDIR, st.st_uid == geteuid(), (st.st_mode & 0o022) == 0 else {
            throw OwoLogError.unsafeDirectory(dir)
        }
        return
    }
    guard errno == ENOENT else { throw OwoLogError.unsafeDirectory(dir) }
    try FileManager.default.createDirectory(
        atPath: dir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
    guard chmod(dir, 0o700) == 0 else { throw OwoLogError.unsafeDirectory(dir) }
    var createdSt = stat()
    guard lstat(dir, &createdSt) == 0,
          (createdSt.st_mode & S_IFMT) == S_IFDIR,
          createdSt.st_uid == geteuid(),
          (createdSt.st_mode & 0o022) == 0 else {
        throw OwoLogError.unsafeDirectory(dir)
    }
}

private func openLogFile(_ path: String) throws -> (Int32, UInt64) {
    let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
    if fd < 0 {
        if errno == ELOOP { throw OwoLogError.symlinkNotAllowed(path) }
        throw OwoLogError.openFailed(path, errno)
    }
    var st = stat()
    guard fstat(fd, &st) == 0,
          (st.st_mode & S_IFMT) == S_IFREG,
          st.st_uid == geteuid() else {
        _ = Darwin.close(fd)
        throw OwoLogError.unsafeFile(path)
    }
    if (st.st_mode & 0o077) != 0, fchmod(fd, 0o600) != 0 {
        _ = Darwin.close(fd)
        throw OwoLogError.unsafeFile(path)
    }
    return (fd, UInt64(max(0, st.st_size)))
}

private func rotateLogFiles(base: String, maxRotatedFiles: Int) {
    _ = unlink("\(base).\(maxRotatedFiles)")
    if maxRotatedFiles > 1 {
        for idx in stride(from: maxRotatedFiles - 1, through: 1, by: -1) {
            _ = rename("\(base).\(idx)", "\(base).\(idx + 1)")
        }
    }
    if rename(base, "\(base).1") == 0 {
        _ = chmod("\(base).1", 0o600)
    }
}

func owoLog(
    _ level: OwoLogLevel,
    target: String,
    event: String,
    sessionId: String? = nil,
    requestId: String? = nil,
    fields: [String: Any] = [:]
) {
    _ = OwoLogger.shared.emit(level, target: target, event: event, sessionId: sessionId, requestId: requestId, fields: fields)
}
