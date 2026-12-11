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
    switch readBoundedNoFollowData(at: path, displayPath: displayPath, maxBytes: maxPolicyFileBytes, requirePrivateFile: true) {
    case .missing:
        return .missing
    case .loaded(let data):
        return .loaded(data)
    case .unusable(let reason):
        return .unusable(reason)
    }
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
    guard path.utf8.count <= maxUnixSocketPathBytes else { return false }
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

/// Raw macOS `AF_UNIX` kernel peer credentials queried from a connected fd.
struct RawLocalUnixPeerCredentials {
    let peerUid: uid_t
    let peerPid: pid_t
    let auditToken: audit_token_t
    let auditTokenWords: [UInt32]
}

/// Queries `getpeereid()`, `LOCAL_PEERPID`, and `LOCAL_PEERTOKEN` on a connected `AF_UNIX` fd.
func queryLocalUnixPeerCredentials(_ fd: Int32) -> Result<RawLocalUnixPeerCredentials, LocalUnixPeerAuthError> {
    var peerUid: uid_t = 0
    var peerGid: gid_t = 0
    guard getpeereid(fd, &peerUid, &peerGid) == 0 else {
        return .failure(LocalUnixPeerAuthError(message: "getpeereid() failed (errno \(errno))"))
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
    return .success(RawLocalUnixPeerCredentials(
        peerUid: peerUid,
        peerPid: peerPid,
        auditToken: token,
        auditTokenWords: words
    ))
}

/// Fail-closed kernel peer verification (`getpeereid()` + `LOCAL_PEERPID` + `LOCAL_PEERTOKEN`) on a connected `AF_UNIX` fd.
func verifyLocalUnixPeer(_ fd: Int32) -> Result<VerifiedRpcPeer, LocalUnixPeerAuthError> {
    let raw: RawLocalUnixPeerCredentials
    switch queryLocalUnixPeerCredentials(fd) {
    case .success(let creds):
        raw = creds
    case .failure(let err):
        return .failure(err)
    }
    let expectedUid = geteuid()
    guard raw.peerUid == expectedUid else {
        return .failure(LocalUnixPeerAuthError(message: "peer uid \(raw.peerUid) != expected \(expectedUid)"))
    }
    guard let identity = validateAuditTokenWords(raw.auditTokenWords, expectedUid: expectedUid, expectedPid: raw.peerPid) else {
        return .failure(LocalUnixPeerAuthError(message: "LOCAL_PEERTOKEN audit_token validation failed (all-zero, invalid, or uid/pid mismatch)"))
    }
    return .success(VerifiedRpcPeer(pid: identity.pid, pidVersion: identity.pidVersion, auditToken: raw.auditToken))
}

/// Checks if an existing socket path is actively listened on (non-blocking so a wedged listener never stalls startup).
private func isSocketActivelyListening(_ path: String) -> Bool {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { _ = Darwin.close(fd) }
    let flags = fcntl(fd, F_GETFL, 0)
    if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

    guard let rc = withUnixSocketAddress(path: path, { sockPtr, addrLen in
        Darwin.connect(fd, sockPtr, addrLen)
    }) else {
        return false
    }
    return rc == 0 || errno == EINPROGRESS
}

/// Writes all bytes of `data` to `fd`, retrying on `EINTR`.
private func writeAllBytes(fd: Int32, data: Data) -> Bool {
    writeAllBytesBlocking(fd: fd, data: data)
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
    guard let data = FileManager.default.contents(atPath: path) else {
        return false
    }
    let rawObj: Any
    do {
        rawObj = try JSONSerialization.jsonObject(with: data)
    } catch {
        owoLog(.warn, target: "macros::rpc", event: "approval.unreadable", fields: ["path": path, "error": error.localizedDescription])
        return false
    }
    guard let obj = rawObj as? [String: Any],
          let rawExp = obj["expires_at_secs"],
          let expSecs = parseStrictNonNegativeUInt64(rawExp) else {
        return false
    }
    return expSecs <= nowEpochSecs
}

/// Safely prunes expired `apr_*.json` cards from the retired legacy `macros/approvals/` folder if present.
func pruneExpiredLegacyApprovalCards(nowEpochSecs: UInt64) {
    guard verifyPrivateDirectory(legacyMacrosApprovalsFolder) else {
        return
    }
    let legacyFiles: [String]
    do {
        legacyFiles = try FileManager.default.contentsOfDirectory(atPath: legacyMacrosApprovalsFolder)
    } catch {
        owoLog(.warn, target: "macros::rpc", event: "approval.legacy_list_failed", fields: ["error": error.localizedDescription])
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
    guard JSONSerialization.isValidJSONObject(jsonDict) else {
        throw LocalFileError.writeFailed("failed to encode Micro-Approval Card")
    }
    let data = try JSONSerialization.data(withJSONObject: jsonDict, options: [.prettyPrinted, .sortedKeys])
    guard let text = String(data: data, encoding: .utf8) else {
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
    try writePrivateAtomicBytes(data, to: path, tempPrefix: ".owo-bak")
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
        let maxBackupBytes = 1_048_576
        let existingData: Data
        switch readBoundedNoFollowData(at: macrosFilePath, displayPath: macrosDisplayPath, maxBytes: maxBackupBytes) {
        case .loaded(let data):
            existingData = data
        case .missing:
            return .failure(MacrosRepairError(message: "couldn't open \(macrosDisplayPath) for backup"))
        case .unusable(let reason):
            return .failure(MacrosRepairError(message: reason))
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
            owoLog(.error, target: "macros::rpc", event: "rpc.invalid_socket_path", fields: ["reason": "\(pathErr)"])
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
            owoLog(.error, target: "macros::rpc", event: "rpc.runtime_dir_failed", fields: ["error": error.localizedDescription])
            return false
        }

        // Refuse symlinks or non-socket files; unlink only genuinely stale sockets.
        var existingStat = stat()
        if lstat(socketPath, &existingStat) == 0 {
            let fileType = existingStat.st_mode & S_IFMT
            if fileType == S_IFLNK {
                owoLog(.error, target: "macros::rpc", event: "rpc.symlink_refused", fields: ["path": socketPath])
                return false
            }
            if fileType != S_IFSOCK {
                owoLog(.error, target: "macros::rpc", event: "rpc.non_socket_refused", fields: ["path": socketPath])
                return false
            }
            if isSocketActivelyListening(socketPath) {
                owoLog(.warn, target: "macros::rpc", event: "rpc.socket_in_use", fields: ["path": socketPath])
                return false
            }
            if unlink(socketPath) != 0 {
                owoLog(.error, target: "macros::rpc", event: "rpc.unlink_failed", fields: ["errno": Int(errno)])
                return false
            }
        } else if errno != ENOENT {
            owoLog(.error, target: "macros::rpc", event: "rpc.lstat_failed", fields: ["errno": Int(errno)])
            return false
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            owoLog(.error, target: "macros::rpc", event: "rpc.socket_create_failed", fields: ["errno": Int(errno)])
            return false
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        umaskBindLock.lock()
        let prevMask = umask(0o077)
        let bindRc = withUnixSocketAddress(path: socketPath) { sockPtr, addrLen in
            Darwin.bind(fd, sockPtr, addrLen)
        }
        _ = umask(prevMask)
        umaskBindLock.unlock()

        guard let bindRc else {
            _ = Darwin.close(fd)
            return false
        }

        guard bindRc == 0 else {
            owoLog(.error, target: "macros::rpc", event: "rpc.bind_failed", fields: ["errno": Int(errno)])
            _ = Darwin.close(fd)
            return false
        }
        guard chmod(socketPath, 0o600) == 0,
              isSafeLocalSocket(socketPath, requirePrivateParent: true) else {
            owoLog(.error, target: "macros::rpc", event: "rpc.permission_check_failed", fields: ["path": socketPath])
            _ = Darwin.close(fd)
            _ = unlink(socketPath)
            return false
        }
        guard Darwin.listen(fd, 16) == 0 else {
            owoLog(.error, target: "macros::rpc", event: "rpc.listen_failed", fields: ["errno": Int(errno)])
            _ = Darwin.close(fd)
            _ = unlink(socketPath)
            return false
        }

        stateLock.lock()
        listenFd = fd
        stopped = false
        stateLock.unlock()

        owoLog(.info, target: "macros::rpc", event: "rpc.listening", fields: ["socket": macrosSocketDisplayPath])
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
                owoLog(.warn, target: "macros::rpc", event: "rpc.concurrency_cap", fields: ["cap": maxConcurrentRpcClients])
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
        setSocketTimeout(fd, option: SO_RCVTIMEO, seconds: rpcClientTimeoutSecs)
        setSocketTimeout(fd, option: SO_SNDTIMEO, seconds: rpcClientTimeoutSecs)

        // Authenticate peer via getpeereid() + LOCAL_PEERPID + LOCAL_PEERTOKEN BEFORE reading any bytes.
        let peer: VerifiedRpcPeer
        switch verifyLocalUnixPeer(fd) {
        case .success(let verified):
            peer = verified
        case .failure(let err):
            owoLog(.warn, target: "macros::rpc", event: "rpc.peer_rejected", fields: ["reason": err.message])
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
                owoLog(.info, target: "macros::rpc", event: "rpc.approval_staged", fields: [
                    "source": sourceLabel,
                    "approval_id": card.id,
                    "tool": card.tool,
                ])
                DispatchQueue.main.async {
                    openApprovalUI()
                }
                return nil
            } catch {
                owoLog(.error, target: "macros::rpc", event: "rpc.approval_stage_failed", fields: [
                    "source": sourceLabel,
                    "tool": card.tool,
                    "error": error.localizedDescription,
                ])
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
                owoLog(.info, target: "macros::rpc", event: "rpc.config_applied", fields: [
                    "source": sourceLabel,
                    "summary": summary,
                ])
                return nil
            } catch {
                owoLog(.error, target: "macros::rpc", event: "rpc.config_apply_failed", fields: [
                    "source": sourceLabel,
                    "summary": summary,
                    "error": error.localizedDescription,
                ])
                return "failed to apply approved config mutation: \(error.localizedDescription)"
            }

        case .executeMacroAction(let slot, let action):
            owoLog(.info, target: "macros::rpc", event: "rpc.macro_execute", fields: [
                "source": sourceLabel,
                "slot": slot.rawValue,
            ])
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
