// Local 0600 AF_UNIX Service RPC v1 server for OwO Macros (`~/Library/Application Support/owo/macros/control.sock`).
// Authenticates every connection via getpeereid() + LOCAL_PEERTOKEN before reading any bytes,
// executes in-process TCC permission prompts, and enforces opt-in prompt-user Micro-Approval Cards.
import AppKit
import ApplicationServices
import Carbon
import Darwin

private let localPeerPidOption: Int32 = 0x002
private let localPeerTokenOption: Int32 = 0x006
private let rpcClientTimeoutSecs = 5
private let maxConcurrentRpcClients = 16
private let maxPolicyFileBytes = 65_536

var owoAppSupportFolder = NSString(string: "~/Library/Application Support/owo").expandingTildeInPath
var owoApprovalsFolder: String { owoAppSupportFolder + "/approvals" }
var macrosRuntimeFolder: String { owoAppSupportFolder + "/macros" }
var macrosControlSocketPath: String { macrosRuntimeFolder + "/control.sock" }
private var legacyMacrosApprovalsFolder: String { macrosRuntimeFolder + "/approvals" }
let mcpPolicyFile = owoFolder + "/mcp-policy.toml"

/// Verified peer credentials from a connected macOS `AF_UNIX` stream socket.
struct VerifiedRpcPeer {
    let pid: pid_t
    let pidVersion: Int32
    let auditToken: audit_token_t
}

/// Process-wide lock guarding `umask(0o077)` around `bind()`.
private let umaskBindLock = NSLock()

/// Process-wide lock serializing Micro-Approval Card pruning, cap checks, and writes.
private let approvalsLock = NSLock()

/// Process-wide lock serializing read-modify-write config mutations across `control.sock` and `owod.sock`.
private let configMutationLock = NSLock()

/// Runs `body` while holding `configMutationLock` to prevent concurrent approved config mutations from clobbering each other.
func withConfigMutationLock<T>(_ body: () -> T) -> T {
    configMutationLock.lock()
    defer { configMutationLock.unlock() }
    return body()
}

/// Generates a CSPRNG Concept C approval card identifier (`apr_<32 hex>`).
func generateApprovalCardId() -> String {
    var bytes = [UInt8](repeating: 0, count: 16)
    arc4random_buf(&bytes, bytes.count)
    let hex = bytes.map { String(format: "%02x", $0) }.joined()
    return "apr_" + hex
}

/// Verifies `path` is a non-symlink directory owned by `geteuid()` with strict `0700` permissions.
private func verifyPrivateDirectory(_ path: String) -> Bool {
    var st = stat()
    guard lstat(path, &st) == 0 else { return false }
    guard (st.st_mode & S_IFMT) == S_IFDIR,
          st.st_uid == geteuid(),
          (st.st_mode & 0o077) == 0 else {
        return false
    }
    return true
}

/// Ensures `owoAppSupportFolder` and `macrosRuntimeFolder` exist as non-symlink `0700` directories.
private func ensureMacrosRuntimeDirectory() throws {
    try ensurePrivateDirectory(owoAppSupportFolder)
    guard verifyPrivateDirectory(owoAppSupportFolder) else {
        throw LocalFileError.permissionFailed(owoAppSupportFolder)
    }
    try ensurePrivateDirectory(macrosRuntimeFolder)
    guard verifyPrivateDirectory(macrosRuntimeFolder) else {
        throw LocalFileError.permissionFailed(macrosRuntimeFolder)
    }
}

private enum StrictPrivateFileRead {
    case missing
    case loaded(Data)
    case unusable(String)
}

/// Reads a bounded `0600` user-owned non-symlink regular file without following symlinks.
private func readStrictPrivateRegularFile(at path: String, displayPath: String) -> StrictPrivateFileRead {
    let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0 {
        if errno == ENOENT { return .missing }
        if errno == ELOOP { return .unusable("refusing symlink at \(displayPath)") }
        return .unusable("couldn't open \(displayPath)")
    }
    defer { _ = Darwin.close(fd) }

    var st = stat()
    guard fstat(fd, &st) == 0 else {
        return .unusable("couldn't inspect \(displayPath)")
    }
    guard (st.st_mode & S_IFMT) == S_IFREG else {
        return .unusable("\(displayPath) is not a regular file")
    }
    guard st.st_uid == geteuid(), (st.st_mode & 0o077) == 0 else {
        return .unusable("\(displayPath) must be owned by current user with mode 0600")
    }
    guard st.st_size >= 0, Int(st.st_size) <= maxPolicyFileBytes else {
        return .unusable("\(displayPath) exceeds \(maxPolicyFileBytes) byte safety limit")
    }

    var data = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let remaining = (maxPolicyFileBytes + 1) - data.count
        if remaining <= 0 {
            return .unusable("\(displayPath) exceeds \(maxPolicyFileBytes) byte safety limit")
        }
        let n = Darwin.read(fd, &buf, min(buf.count, remaining))
        if n > 0 {
            data.append(contentsOf: buf[0..<n])
            continue
        }
        if n == 0 { break }
        if errno == EINTR { continue }
        return .unusable("couldn't read \(displayPath)")
    }
    guard data.count <= maxPolicyFileBytes else {
        return .unusable("\(displayPath) exceeds \(maxPolicyFileBytes) byte safety limit")
    }
    return .loaded(data)
}

/// Reads `~/.config/owo/mcp-policy.toml` (or an explicit path in tests) with strict `0600` non-symlink verification for fail-closed policy gating.
private func readStrictMcpPolicySource(at path: String) -> McpPolicySource {
    let parent = (path as NSString).deletingLastPathComponent
    var parentStat = stat()
    if lstat(parent, &parentStat) != 0 {
        if errno == ENOENT { return .missing }
        return .unusable("couldn't inspect parent folder of \(mcpPolicyDisplayPath)")
    }
    if (parentStat.st_mode & S_IFMT) == S_IFLNK {
        return .unusable("refusing symlink parent folder for \(mcpPolicyDisplayPath)")
    }
    guard (parentStat.st_mode & S_IFMT) == S_IFDIR,
          parentStat.st_uid == geteuid(),
          (parentStat.st_mode & 0o077) == 0 else {
        return .unusable("unsafe parent folder permissions for \(mcpPolicyDisplayPath)")
    }

    switch readStrictPrivateRegularFile(at: path, displayPath: mcpPolicyDisplayPath) {
    case .missing:
        return .missing
    case .unusable(let reason):
        return .unusable(reason)
    case .loaded(let data):
        guard let text = String(data: data, encoding: .utf8) else {
            return .unusable("\(mcpPolicyDisplayPath) is invalid UTF-8")
        }
        return .loaded(text)
    }
}

/// Checks AppleEvents Automation permission for a single bundle ID without prompting unless `askUser` is true.
private func checkAutomationPermission(bundleID: String, askUser: Bool) -> String {
    guard let targetData = bundleID.data(using: .utf8) else { return "error" }
    var targetDesc = AEDesc()
    let createStatus = targetData.withUnsafeBytes { raw -> OSErr in
        guard let ptr = raw.baseAddress else { return OSErr(paramErr) }
        return AECreateDesc(DescType(typeApplicationBundleID), ptr, raw.count, &targetDesc)
    }
    guard createStatus == noErr else { return "error" }
    defer { AEDisposeDesc(&targetDesc) }

    let status = AEDeterminePermissionToAutomateTarget(
        &targetDesc,
        AEEventClass(typeWildCard),
        AEEventID(typeWildCard),
        askUser
    )
    switch Int(status) {
    case Int(noErr): return "granted"
    case -1743: return "denied" // errAEEventNotPermitted
    case -1744: return "not_determined" // errAEEventWouldRequireUserConsent
    case -600: return "not_running" // procNotFound
    default: return "unknown(\(status))"
    }
}

/// Verifies `path` is a non-symlink `0600` Unix domain socket owned by the current effective UID in a safe owned directory.
/// When `requirePrivateParent` is `true`, the parent directory must also be `0700` (no group/other bits).
func isSafeLocalSocket(_ path: String, requirePrivateParent: Bool = false) -> Bool {
    let sunPathCapacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
    guard path.utf8.count < sunPathCapacity else { return false }
    let expectedUid = geteuid()
    let parent = (path as NSString).deletingLastPathComponent
    var parentStat = stat()
    let forbiddenParentBits: mode_t = requirePrivateParent ? 0o077 : 0o022
    guard lstat(parent, &parentStat) == 0,
          (parentStat.st_mode & S_IFMT) == S_IFDIR,
          parentStat.st_uid == expectedUid,
          (parentStat.st_mode & forbiddenParentBits) == 0 else {
        return false
    }
    var sockStat = stat()
    guard lstat(path, &sockStat) == 0,
          (sockStat.st_mode & S_IFMT) == S_IFSOCK,
          sockStat.st_uid == expectedUid,
          (sockStat.st_mode & 0o077) == 0 else {
        return false
    }
    return true
}

/// Typed error for fail-closed `AF_UNIX` kernel peer verification.
struct LocalUnixPeerAuthError: Error {
    let message: String
}

/// Fail-closed kernel peer verification (`getpeereid()` + `LOCAL_PEERPID` + `LOCAL_PEERTOKEN`) on a connected `AF_UNIX` fd.
func verifyLocalUnixPeer(_ fd: Int32) -> Result<VerifiedRpcPeer, LocalUnixPeerAuthError> {
    var peerUid: uid_t = 0
    var peerGid: gid_t = 0
    guard getpeereid(fd, &peerUid, &peerGid) == 0 else {
        return .failure(LocalUnixPeerAuthError(message: "getpeereid() failed (errno \(errno))"))
    }
    let expectedUid = geteuid()
    guard peerUid == expectedUid else {
        return .failure(LocalUnixPeerAuthError(message: "peer uid \(peerUid) != expected \(expectedUid)"))
    }

    var peerPid: pid_t = 0
    var pidLen = socklen_t(MemoryLayout<pid_t>.size)
    let pidRc = withUnsafeMutablePointer(to: &peerPid) { ptr in
        getsockopt(fd, SOL_LOCAL, localPeerPidOption, ptr, &pidLen)
    }
    guard pidRc == 0, Int(pidLen) == MemoryLayout<pid_t>.size, peerPid > 0 else {
        return .failure(LocalUnixPeerAuthError(message: "LOCAL_PEERPID verification failed (errno \(errno))"))
    }

    var token = audit_token_t()
    var tokenLen = socklen_t(MemoryLayout<audit_token_t>.size)
    let tokenRc = withUnsafeMutablePointer(to: &token) { ptr in
        getsockopt(fd, SOL_LOCAL, localPeerTokenOption, ptr, &tokenLen)
    }
    guard tokenRc == 0, Int(tokenLen) == MemoryLayout<audit_token_t>.size else {
        return .failure(LocalUnixPeerAuthError(message: "LOCAL_PEERTOKEN getsockopt failed (errno \(errno))"))
    }

    let words: [UInt32] = [
        token.val.0, token.val.1, token.val.2, token.val.3,
        token.val.4, token.val.5, token.val.6, token.val.7,
    ]
    guard let identity = validateAuditTokenWords(words, expectedUid: expectedUid, expectedPid: peerPid) else {
        return .failure(LocalUnixPeerAuthError(message: "LOCAL_PEERTOKEN audit_token validation failed (all-zero, invalid, or uid/pid mismatch)"))
    }
    return .success(VerifiedRpcPeer(pid: identity.pid, pidVersion: identity.pidVersion, auditToken: token))
}

/// Checks if an existing socket path is actively listened on (non-blocking so a wedged listener never stalls startup).
private func isSocketActivelyListening(_ path: String) -> Bool {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { _ = Darwin.close(fd) }
    let flags = fcntl(fd, F_GETFL, 0)
    if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8CString)
    let cap = MemoryLayout.size(ofValue: addr.sun_path)
    guard pathBytes.count <= cap else { return false }
    withUnsafeMutableBytes(of: &addr.sun_path) { dst in
        pathBytes.withUnsafeBytes { src in dst.copyMemory(from: src) }
    }
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    return rc == 0 || errno == EINPROGRESS
}

/// Writes all bytes of `data` to `fd`, retrying on `EINTR`.
private func writeAllBytes(fd: Int32, data: Data) -> Bool {
    let bytes = Array(data)
    var sent = 0
    while sent < bytes.count {
        let rc = bytes.withUnsafeBytes { raw -> Int in
            guard let ptr = raw.baseAddress else { return -1 }
            return Darwin.write(fd, ptr.advanced(by: sent), bytes.count - sent)
        }
        if rc > 0 {
            sent += rc
            continue
        }
        if rc < 0 && errno == EINTR { continue }
        return false
    }
    return true
}

/// Returns whether a regular non-symlink staged approval card file has expired (`expires_at_secs <= nowEpochSecs`).
private func isApprovalCardExpired(at path: String, nowEpochSecs: UInt64) -> Bool {
    var st = stat()
    guard lstat(path, &st) == 0,
          (st.st_mode & S_IFMT) == S_IFREG,
          st.st_size >= 0,
          st.st_size <= maxPolicyFileBytes else {
        return false
    }
    guard let data = FileManager.default.contents(atPath: path),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let rawExp = obj["expires_at_secs"],
          let expSecs = parseStrictNonNegativeUInt64(rawExp) else {
        return false
    }
    return expSecs <= nowEpochSecs
}

/// Safely prunes expired `apr_*.json` cards from the retired legacy `macros/approvals/` folder if present.
func pruneExpiredLegacyApprovalCards(nowEpochSecs: UInt64) {
    guard verifyPrivateDirectory(legacyMacrosApprovalsFolder),
          let legacyFiles = try? FileManager.default.contentsOfDirectory(atPath: legacyMacrosApprovalsFolder) else {
        return
    }
    for name in legacyFiles where name.hasPrefix("apr_") && name.hasSuffix(".json") {
        let fullPath = legacyMacrosApprovalsFolder + "/" + name
        if isApprovalCardExpired(at: fullPath, nowEpochSecs: nowEpochSecs) {
            _ = unlink(fullPath)
        }
    }
    _ = rmdir(legacyMacrosApprovalsFolder)
}

/// Persists a staged Concept C Micro-Approval Card at mode `0600` inside canonical `0700` `owoApprovalsFolder`.
private func persistStagedApprovalCard(_ card: StagedApprovalCard, nowEpochSecs: UInt64) throws {
    approvalsLock.lock()
    defer { approvalsLock.unlock() }

    let route = resolveApprovalStoreRoute(owodConnected: owoCtlClient?.isConnected == true, appSupportDir: owoAppSupportFolder)
    let approvalsDir = route.approvalsDir
    try ensurePrivateDirectory(owoAppSupportFolder)
    guard verifyPrivateDirectory(owoAppSupportFolder) else {
        throw LocalFileError.permissionFailed(owoAppSupportFolder)
    }
    try ensurePrivateDirectory(approvalsDir)
    guard verifyPrivateDirectory(approvalsDir) else {
        throw LocalFileError.permissionFailed(approvalsDir)
    }
    pruneExpiredLegacyApprovalCards(nowEpochSecs: nowEpochSecs)

    let existingFiles = try FileManager.default.contentsOfDirectory(atPath: approvalsDir)
    var activeCount = 0
    for name in existingFiles where name.hasPrefix("apr_") && name.hasSuffix(".json") {
        let fullPath = approvalsDir + "/" + name
        if isApprovalCardExpired(at: fullPath, nowEpochSecs: nowEpochSecs) {
            _ = unlink(fullPath)
        } else {
            activeCount += 1
        }
    }
    if activeCount >= maxPendingApprovalCards {
        throw LocalFileError.writeFailed("approval queue full (max \(maxPendingApprovalCards) pending cards)")
    }

    let jsonDict = card.toJSONDictionary()
    guard JSONSerialization.isValidJSONObject(jsonDict),
          let data = try? JSONSerialization.data(withJSONObject: jsonDict, options: [.prettyPrinted, .sortedKeys]),
          let text = String(data: data, encoding: .utf8) else {
        throw LocalFileError.writeFailed("failed to encode Micro-Approval Card")
    }
    let targetPath = approvalsDir + "/" + card.id + ".json"
    try writePrivateFile(text + "\n", to: targetPath)
}

/// Verifies and atomically consumes a single-use Pillar 5 `approval_token` from `0600` non-symlink
/// `~/Library/Application Support/owo/approvals/apr_<hex>.json` before any mutation or macro execution.
func consumeOnDiskApprovalToken(_ request: ApprovalVerificationRequest) -> ApprovalVerificationResult {
    guard isValidApprovalTokenFormat(request.token) else {
        return .unauthorized("malformed approval_token format")
    }
    approvalsLock.lock()
    defer { approvalsLock.unlock() }

    let approvalsDir = resolveApprovalStoreRoute(
        owodConnected: owoCtlClient?.isConnected == true,
        appSupportDir: owoAppSupportFolder
    ).approvalsDir
    guard verifyPrivateDirectory(owoAppSupportFolder),
          verifyPrivateDirectory(approvalsDir) else {
        return .unauthorized("approvals directory missing or unsafe permissions")
    }

    let targetPath = approvalsDir + "/" + request.token + ".json"
    let data: Data
    switch readStrictPrivateRegularFile(at: targetPath, displayPath: "approval record") {
    case .missing:
        return .unauthorized("approval token unknown or already consumed")
    case .unusable(let reason):
        return .unauthorized(reason)
    case .loaded(let bytes):
        data = bytes
    }

    let verdict = evaluateApprovalTokenRecord(data, request: request)
    guard case .approved = verdict else {
        return verdict
    }
    // Atomically consume via POSIX unlink(2) before execution; only one caller can unlink a given token file.
    guard unlink(targetPath) == 0 else {
        return .unauthorized("approval token already consumed")
    }
    return .approved
}

/// Atomically writes `data` to `path` at mode `0600`, refusing symlinks at both parent and target.
private func writePrivateRawBytes(_ data: Data, to path: String) throws {
    let parent = (path as NSString).deletingLastPathComponent
    try ensurePrivateDirectory(parent)
    var st = stat()
    if lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
        throw LocalFileError.symlinkNotAllowed(path)
    }

    var template = Array((parent + "/.owo-bak.XXXXXX").utf8CString)
    let fd = template.withUnsafeMutableBufferPointer { buf -> Int32 in
        guard let base = buf.baseAddress else { return -1 }
        return mkstemp(base)
    }
    guard fd >= 0 else { throw LocalFileError.writeFailed(path) }

    let tempPath = template.withUnsafeBufferPointer { buf -> String in
        guard let base = buf.baseAddress else { return "" }
        return String(cString: base)
    }
    var closed = false
    var renamed = false
    defer {
        if !closed { _ = Darwin.close(fd) }
        if !renamed, !tempPath.isEmpty { _ = unlink(tempPath) }
    }

    guard fchmod(fd, 0o600) == 0 else { throw LocalFileError.permissionFailed(path) }
    var written = 0
    while written < data.count {
        let rc = data.withUnsafeBytes { raw -> Int in
            guard let ptr = raw.baseAddress else { return -1 }
            return Darwin.write(fd, ptr.advanced(by: written), data.count - written)
        }
        if rc <= 0 {
            if rc < 0 && errno == EINTR { continue }
            throw LocalFileError.writeFailed(path)
        }
        written += rc
    }
    _ = fsync(fd)
    _ = Darwin.close(fd)
    closed = true

    guard rename(tempPath, path) == 0 else { throw LocalFileError.writeFailed(path) }
    renamed = true
}

/// Atomically backs up an existing regular `macros.toml` at mode `0600` (refusing symlinks at source, parent, and backup targets),
/// writes `replacementToml` atomically at mode `0600`, and invokes `reload`.
func repairMacrosConfigAtPath(
    macrosFilePath: String = macrosFile,
    replacementToml: String,
    nowEpochSecs: UInt64,
    reload: () -> Void
) -> Result<MacrosRepairOutcome, MacrosRepairError> {
    let parent = (macrosFilePath as NSString).deletingLastPathComponent
    do {
        try ensurePrivateDirectory(parent)
    } catch {
        return .failure(MacrosRepairError(message: error.localizedDescription))
    }

    var parentStat = stat()
    guard lstat(parent, &parentStat) == 0,
          (parentStat.st_mode & S_IFMT) == S_IFDIR,
          parentStat.st_uid == getuid(),
          (parentStat.st_mode & 0o022) == 0 else {
        return .failure(MacrosRepairError(message: "refusing unsafe config directory permissions/ownership"))
    }

    var srcStat = stat()
    let srcExists: Bool
    if lstat(macrosFilePath, &srcStat) == 0 {
        let fileType = srcStat.st_mode & S_IFMT
        if fileType == S_IFLNK {
            return .failure(MacrosRepairError(message: "refusing symlink at \(macrosDisplayPath)"))
        }
        if fileType != S_IFREG {
            return .failure(MacrosRepairError(message: "\(macrosDisplayPath) is not a regular file"))
        }
        srcExists = true
    } else if errno == ENOENT {
        srcExists = false
    } else {
        return .failure(MacrosRepairError(message: "couldn't inspect \(macrosDisplayPath) (errno \(errno))"))
    }

    var backupDisplayPath: String? = nil
    if srcExists {
        let fd = Darwin.open(macrosFilePath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            return .failure(MacrosRepairError(message: "couldn't open \(macrosDisplayPath) for backup (errno \(errno))"))
        }
        defer { _ = Darwin.close(fd) }

        var fdStat = stat()
        guard fstat(fd, &fdStat) == 0, (fdStat.st_mode & S_IFMT) == S_IFREG else {
            return .failure(MacrosRepairError(message: "\(macrosDisplayPath) is not a regular file"))
        }
        let maxBackupBytes = 1_048_576
        guard fdStat.st_size >= 0, Int(fdStat.st_size) <= maxBackupBytes else {
            return .failure(MacrosRepairError(message: "\(macrosDisplayPath) exceeds the \(maxBackupBytes) byte backup safety limit"))
        }

        var existingData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let remaining = (maxBackupBytes + 1) - existingData.count
            if remaining <= 0 {
                return .failure(MacrosRepairError(message: "\(macrosDisplayPath) exceeds the \(maxBackupBytes) byte backup safety limit"))
            }
            let n = Darwin.read(fd, &buf, min(buf.count, remaining))
            if n > 0 {
                existingData.append(contentsOf: buf[0..<n])
                continue
            }
            if n == 0 { break }
            if errno == EINTR { continue }
            return .failure(MacrosRepairError(message: "couldn't read \(macrosDisplayPath) for backup (errno \(errno))"))
        }

        let baseFilename = (macrosFilePath as NSString).lastPathComponent
        var chosenBackupPath: String? = nil
        var chosenBackupName: String? = nil
        for attempt in 0..<100 {
            let suffix = attempt == 0 ? "" : ".\(attempt)"
            let candidateName = "\(baseFilename).broken.\(nowEpochSecs)\(suffix).bak"
            let candidatePath = parent + "/" + candidateName
            var bakStat = stat()
            if lstat(candidatePath, &bakStat) == 0 {
                if (bakStat.st_mode & S_IFMT) == S_IFLNK {
                    return .failure(MacrosRepairError(message: "refusing symlink backup target \(candidateName)"))
                }
                continue
            } else if errno == ENOENT {
                chosenBackupPath = candidatePath
                chosenBackupName = candidateName
                break
            } else {
                return .failure(MacrosRepairError(message: "couldn't inspect backup path \(candidateName) (errno \(errno))"))
            }
        }
        guard let backupPath = chosenBackupPath, let backupName = chosenBackupName else {
            return .failure(MacrosRepairError(message: "could not allocate unique backup filename for \(macrosDisplayPath)"))
        }
        do {
            try writePrivateRawBytes(existingData, to: backupPath)
        } catch {
            return .failure(MacrosRepairError(message: "failed to write 0600 backup \(backupName): \(error.localizedDescription)"))
        }
        backupDisplayPath = (parent == owoFolder) ? "~/.config/owo/\(backupName)" : backupPath
    }

    do {
        try writePrivateFile(replacementToml, to: macrosFilePath)
    } catch {
        return .failure(MacrosRepairError(message: "failed to write repaired \(macrosDisplayPath): \(error.localizedDescription)"))
    }

    reload()
    return .success(MacrosRepairOutcome(backupPath: backupDisplayPath))
}

/// Builds live Darwin/AppKit runtime hooks backed by `main.swift` (or test hooks in `ipc_tests.swift`).
func makeLiveRpcRuntimeHooks() -> RpcRuntimeHooks {
    RpcRuntimeHooks(
        performHop: { _ in
            performHopFromRpc()
        },
        performReloadConfig: { _ in
            reloadConfigFromRpc()
        },
        performRepairConfig: { replacementToml, nowEpochSecs in
            repairMacrosConfigAtPath(
                macrosFilePath: macrosFile,
                replacementToml: replacementToml,
                nowEpochSecs: nowEpochSecs,
                reload: {
                    if Thread.isMainThread {
                        reloadConfigIfChanged()
                    } else {
                        DispatchQueue.main.sync {
                            reloadConfigIfChanged()
                        }
                    }
                }
            )
        }
    )
}

/// Local `0600` `AF_UNIX` Service RPC v1 server owned by `OwO Macros.app`.
final class ControlSocketServer {
    private let socketPath: String
    private let policyFilePath: String
    private let version: String
    private let runtimeHooks: RpcRuntimeHooks
    private let startTimeUptimeNs: UInt64
    private let acceptQueue = DispatchQueue(label: "dev.constdecimalserrno.owo-macros.rpc.accept", qos: .utility)
    private let workerQueue = DispatchQueue(label: "dev.constdecimalserrno.owo-macros.rpc.worker", qos: .utility, attributes: .concurrent)
    private let clientSemaphore = DispatchSemaphore(value: maxConcurrentRpcClients)
    private let stateLock = NSLock()
    private var listenFd: Int32 = -1
    private var stopped = false

    init(
        socketPath: String = macrosControlSocketPath,
        policyFilePath: String = mcpPolicyFile,
        version: String,
        runtimeHooks: RpcRuntimeHooks = makeLiveRpcRuntimeHooks()
    ) {
        self.socketPath = socketPath
        self.policyFilePath = policyFilePath
        self.version = version
        self.runtimeHooks = runtimeHooks
        self.startTimeUptimeNs = DispatchTime.now().uptimeNanoseconds
    }

    /// Binds `0600` `control.sock` inside `0700` non-symlink parent dir and starts the background accept loop.
    func start() -> Bool {
        if let pathErr = validateControlSocketPath(socketPath) {
            log("control.sock refused invalid path: \(pathErr)")
            return false
        }
        do {
            if socketPath == macrosControlSocketPath {
                try ensureMacrosRuntimeDirectory()
            } else {
                let parentDir = (socketPath as NSString).deletingLastPathComponent
                try ensurePrivateDirectory(parentDir)
                guard verifyPrivateDirectory(parentDir) else {
                    throw LocalFileError.permissionFailed(parentDir)
                }
            }
        } catch {
            log("control.sock failed to prepare runtime directory: \(error.localizedDescription)")
            return false
        }

        // Refuse symlinks or non-socket files; unlink only genuinely stale sockets.
        var existingStat = stat()
        if lstat(socketPath, &existingStat) == 0 {
            let fileType = existingStat.st_mode & S_IFMT
            if fileType == S_IFLNK {
                log("control.sock refusing symlink at \(socketPath)")
                return false
            }
            if fileType != S_IFSOCK {
                log("control.sock refusing to overwrite non-socket file at \(socketPath)")
                return false
            }
            if isSocketActivelyListening(socketPath) {
                log("control.sock already in use by an active listener")
                return false
            }
            if unlink(socketPath) != 0 {
                log("control.sock failed to unlink stale socket (errno \(errno))")
                return false
            }
        } else if errno != ENOENT {
            log("control.sock couldn't inspect existing path (errno \(errno))")
            return false
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("control.sock failed to create AF_UNIX socket (errno \(errno))")
            return false
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= cap else {
            _ = Darwin.close(fd)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            pathBytes.withUnsafeBytes { src in dst.copyMemory(from: src) }
        }

        umaskBindLock.lock()
        let prevMask = umask(0o077)
        let bindRc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        _ = umask(prevMask)
        umaskBindLock.unlock()

        guard bindRc == 0 else {
            log("control.sock bind() failed (errno \(errno))")
            _ = Darwin.close(fd)
            return false
        }
        guard chmod(socketPath, 0o600) == 0,
              isSafeLocalSocket(socketPath, requirePrivateParent: true) else {
            log("control.sock failed 0600 permission verification")
            _ = Darwin.close(fd)
            _ = unlink(socketPath)
            return false
        }
        guard Darwin.listen(fd, 16) == 0 else {
            log("control.sock listen() failed (errno \(errno))")
            _ = Darwin.close(fd)
            _ = unlink(socketPath)
            return false
        }

        stateLock.lock()
        listenFd = fd
        stopped = false
        stateLock.unlock()

        log("listening on \(macrosSocketDisplayPath) (0600 AF_UNIX, Service RPC v1)")
        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFd: fd)
        }
        return true
    }

    /// Stops accepting connections, closes the listener fd, and removes `control.sock` if still a non-symlink socket.
    func stop() {
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        stopped = true
        let fd = listenFd
        listenFd = -1
        stateLock.unlock()

        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
            var st = stat()
            if lstat(socketPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK {
                _ = unlink(socketPath)
            }
        }
    }

    private func isStopped() -> Bool {
        stateLock.lock()
        let value = stopped
        stateLock.unlock()
        return value
    }

    private func acceptLoop(listenFd: Int32) {
        while !isStopped() {
            let clientFd = Darwin.accept(listenFd, nil, nil)
            if clientFd < 0 {
                if errno == EINTR { continue }
                if isStopped() { break }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            _ = fcntl(clientFd, F_SETFD, FD_CLOEXEC)

            guard clientSemaphore.wait(timeout: .now()) == .success else {
                log("control.sock concurrency cap reached; rejecting client")
                _ = Darwin.close(clientFd)
                continue
            }

            let semaphore = self.clientSemaphore
            workerQueue.async { [weak self] in
                defer {
                    _ = Darwin.close(clientFd)
                    semaphore.signal()
                }
                self?.handleClient(fd: clientFd)
            }
        }
    }

    private func handleClient(fd: Int32) {
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: rpcClientTimeoutSecs, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }
        _ = withUnsafePointer(to: &timeout) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }

        // Authenticate peer via getpeereid() + LOCAL_PEERPID + LOCAL_PEERTOKEN BEFORE reading any bytes.
        let peer: VerifiedRpcPeer
        switch verifyLocalUnixPeer(fd) {
        case .success(let verified):
            peer = verified
        case .failure(let err):
            log("control.sock rejecting peer: \(err.message)")
            return
        }

        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 4096)

        while !isStopped() {
            while let nlIdx = pending.firstIndex(of: 0x0A) {
                let lineData = Data(pending[..<nlIdx])
                pending.removeSubrange(...nlIdx)
                if !processFrame(lineData, fd: fd, peer: peer) {
                    return
                }
            }

            if pending.count > maxRpcFrameBytes {
                let errFrame = encodeRpcError(id: .null, code: -32700, message: "RPC frame exceeds \(maxRpcFrameBytes) byte limit")
                _ = writeAllBytes(fd: fd, data: errFrame)
                return
            }

            let readCap = min(buf.count, (maxRpcFrameBytes + 1) - pending.count)
            let n = Darwin.read(fd, &buf, readCap)
            if n > 0 {
                pending.append(contentsOf: buf[0..<n])
                continue
            }
            if n == 0 {
                if !pending.isEmpty {
                    _ = processFrame(pending, fd: fd, peer: peer)
                }
                return
            }
            if errno == EINTR { continue }
            return
        }
    }

    func captureSnapshot(includeConfig: Bool, includeAutomation: Bool) -> RpcRuntimeSnapshot {
        let nowUptime = DispatchTime.now().uptimeNanoseconds
        let uptimeSecs = nowUptime >= startTimeUptimeNs ? (nowUptime - startTimeUptimeNs) / 1_000_000_000 : 0
        let nowEpochSecs = UInt64(max(0, Int64(Date().timeIntervalSince1970)))

        var config = MacrosConfig.default
        var configWarning: String? = nil
        var hotkeyCount = 0
        var policy = MacrosMcpPolicy.defaultOpen
        if includeConfig {
            policy = evaluateMacrosMcpPolicy(readStrictMcpPolicySource(at: policyFilePath))
            let loaded = loadConfigFromDisk()
            config = loaded.config
            configWarning = loaded.warning
            hotkeyCount = currentRegisteredHotkeyCount()
        }

        let axGranted = includeConfig ? AXIsProcessTrusted() : false
        var automation: [String: String] = [:]
        if includeAutomation {
            for bundleID in allFallbackTerminalBundleIDs {
                automation[bundleID] = checkAutomationPermission(bundleID: bundleID, askUser: false)
            }
        }

        return RpcRuntimeSnapshot(
            version: version,
            pid: UInt32(getpid()),
            uptimeSecs: uptimeSecs,
            nowEpochSecs: nowEpochSecs,
            config: config,
            configWarning: configWarning,
            registeredHotkeyCount: hotkeyCount,
            policy: policy,
            accessibilityGranted: axGranted,
            automationPermissions: automation
        )
    }

    /// Executes a side effect produced by pure RPC or `owo-ctl/v1` dispatch. Returns an error message on failure, or `nil` on success.
    func executeSideEffect(_ sideEffect: RpcSideEffect, nowEpochSecs: UInt64, sourceLabel: String) -> String? {
        switch sideEffect {
        case .none:
            return nil

        case .requestAccessibilityPermission:
            DispatchQueue.main.async {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
            return nil

        case .requestAutomationPermission(let bundleID):
            DispatchQueue.global(qos: .userInitiated).async {
                _ = checkAutomationPermission(bundleID: bundleID, askUser: true)
            }
            return nil

        case .openSystemSettings(let urlStr):
            if let url = URL(string: urlStr) {
                DispatchQueue.main.async {
                    _ = NSWorkspace.shared.open(url)
                }
            }
            return nil

        case .stageApproval(let card):
            do {
                try persistStagedApprovalCard(card, nowEpochSecs: nowEpochSecs)
                log("\(sourceLabel) staged prompt-user Micro-Approval Card \(card.id) for \(card.tool)")
                DispatchQueue.main.async {
                    openApprovalUI()
                }
                return nil
            } catch {
                log("\(sourceLabel) failed to stage Micro-Approval Card for \(card.tool): \(error.localizedDescription)")
                return "failed to stage Micro-Approval Card: \(error.localizedDescription)"
            }

        case .applyConfigToml(let toml, let summary):
            do {
                try writePrivateFile(toml, to: macrosFile)
                if Thread.isMainThread {
                    reloadConfigIfChanged()
                } else {
                    DispatchQueue.main.sync {
                        reloadConfigIfChanged()
                    }
                }
                log("\(sourceLabel) applied approved config mutation (\(summary))")
                return nil
            } catch {
                log("\(sourceLabel) failed to apply approved config mutation (\(summary)): \(error.localizedDescription)")
                return "failed to apply approved config mutation: \(error.localizedDescription)"
            }

        case .executeMacroAction(let slot, let action):
            log("\(sourceLabel) executing approved macro action for \(slot.rawValue)")
            DispatchQueue.main.async {
                executeApprovedMacroAction(slot: slot, action: action)
            }
            return nil
        }
    }

    private func processFrame(_ lineData: Data, fd: Int32, peer: VerifiedRpcPeer) -> Bool {
        let includeConfig: Bool
        let includeAutomation: Bool
        let serializeMutation: Bool
        switch parseRpcRequestFrame(lineData) {
        case .failure:
            includeConfig = false
            includeAutomation = false
            serializeMutation = false
        case .success(let req):
            switch req.method {
            case "ping", "service/describe":
                includeConfig = false
                includeAutomation = false
                serializeMutation = false
            case "tools/call":
                includeConfig = true
                if let name = req.params["name"] as? String, let tool = MacrosTool.resolve(name) {
                    includeAutomation = (tool == .permissionStatus || tool == .requestPermission)
                    serializeMutation = tool.isDestructive || tool == .reloadConfig
                } else {
                    includeAutomation = false
                    serializeMutation = false
                }
            default:
                includeConfig = true
                includeAutomation = false
                serializeMutation = false
            }
        }
        let execute: () -> Data = {
            let snapshot = self.captureSnapshot(includeConfig: includeConfig, includeAutomation: includeAutomation)
            let outcome = dispatchRpcFrame(
                lineData,
                snapshot: snapshot,
                nextApprovalId: generateApprovalCardId,
                consumeApprovalToken: consumeOnDiskApprovalToken,
                hooks: self.runtimeHooks
            )
            let peerLabel = "control.sock (peer pid=\(peer.pid))"
            if let errMsg = self.executeSideEffect(outcome.sideEffect, nowEpochSecs: snapshot.nowEpochSecs, sourceLabel: peerLabel) {
                return encodeRpcError(id: outcome.id, code: -32000, message: errMsg)
            }
            return outcome.responseData
        }
        let responseData = serializeMutation ? withConfigMutationLock(execute) : execute()
        return writeAllBytes(fd: fd, data: responseData)
    }
}
