// Outbound owo-ctl/v1 AF_UNIX client for owod.sock (Darwin + Foundation only, zero network APIs).
// Connects opportunistically to owod.sock with fail-closed peer authentication (getpeereid +
// LOCAL_PEERTOKEN + LOCAL_PEERPID), EVFILT_VNODE idle watching (0% idle CPU), jittered backoff,
// AbilityManifest registration, 15s health.report heartbeat, and bidirectional command/event routing.
import Darwin
import Foundation

private let ctlHandshakeTimeoutSecs = 2
private let ctlWriteTimeoutSecs = 2
private let ctlInitialBackoffMs: UInt64 = 250
private let ctlMaxBackoffMs: UInt64 = 10_000
private let ctlDrainingMinBackoffMs: UInt64 = 100
private let ctlDrainingMaxBackoffMs: UInt64 = 250

/// Lifecycle state of `OwoCtlClient`.
enum OwoCtlClientState: Equatable {
    case idle
    case watching
    case connecting
    case connected
    case versionMismatch(String)
    case securityHalted(String)
    case stopped
}

/// Snapshot of a socket node's identity so `EVFILT_VNODE` only re-probes after `owod.sock` is replaced.
private struct SocketNodeIdentity: Equatable {
    let dev: dev_t
    let ino: UInt64
    let ctimeSec: Int
    let ctimeNsec: Int
    let mtimeSec: Int
    let mtimeNsec: Int
}

private func socketNodeIdentity(at path: String) -> SocketNodeIdentity? {
    var st = stat()
    guard lstat(path, &st) == 0 else { return nil }
    return SocketNodeIdentity(
        dev: st.st_dev,
        ino: st.st_ino,
        ctimeSec: st.st_ctimespec.tv_sec,
        ctimeNsec: st.st_ctimespec.tv_nsec,
        mtimeSec: st.st_mtimespec.tv_sec,
        mtimeNsec: st.st_mtimespec.tv_nsec
    )
}

/// Strips ASCII control characters and clamps length before interpolating peer-supplied error metadata into logs/state.
private func sanitizeCtlLogField(_ raw: Any?, fallback: String, maxLen: Int = 64) -> String {
    guard let s = raw as? String, !s.isEmpty else { return fallback }
    let cleaned = String(s.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
    guard !cleaned.isEmpty else { return fallback }
    return cleaned.count > maxLen ? String(cleaned.prefix(maxLen)) : cleaned
}

/// Reads macOS `_CS_DARWIN_USER_TEMP_DIR` via `confstr(3)` (never falls back to `/tmp` or `$TMPDIR`).
func darwinUserTempDirectory() -> String? {
    let needed = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
    guard needed > 1, needed <= 4096 else { return nil }
    var buf = [CChar](repeating: 0, count: needed)
    let written = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, needed)
    guard written > 1, written <= needed else { return nil }
    return String(cString: buf)
}

/// Fail-closed peer authentication on a connected `owod.sock` descriptor before reading byte 0.
/// Accepts same-euid peers as well as verified cold (`pid == 1`) and warm (`pid > 1`, same-euid
/// `LOCAL_PEERTOKEN`) macOS `launchd` socket-activation handoffs on a pre-verified `0600` user socket.
func verifyOwodPeer(_ fd: Int32) -> Result<VerifiedRpcPeer, LocalUnixPeerAuthError> {
    let raw: RawLocalUnixPeerCredentials
    switch queryLocalUnixPeerCredentials(fd) {
    case .success(let creds):
        raw = creds
    case .failure(let err):
        return .failure(err)
    }
    switch validateOwodPeerCredentials(
        peerUid: raw.peerUid,
        expectedUid: geteuid(),
        peerPid: raw.peerPid,
        auditTokenWords: raw.auditTokenWords
    ) {
    case .success(let identity):
        return .success(VerifiedRpcPeer(pid: identity.pid, pidVersion: identity.pidVersion, auditToken: raw.auditToken))
    case .failure(let err):
        return .failure(err)
    }
}

/// Checks socket parent directory and socket node permissions without following symlinks.
/// Returns `.securityError(reason)` on symlink/ownership/mode violation, `.absent` on ENOENT, or `.ready`.
private enum SocketPathCheck {
    case ready
    case absent
    case securityError(String)
}

private func inspectOwodSocketPath(_ path: String) -> SocketPathCheck {
    let expectedUid = geteuid()
    let parent = (path as NSString).deletingLastPathComponent
    var parentSt = stat()
    if lstat(parent, &parentSt) != 0 {
        if errno == ENOENT { return .absent }
        return .securityError("couldn't inspect owod.sock parent directory (errno \(errno))")
    }
    if (parentSt.st_mode & S_IFMT) == S_IFLNK {
        return .securityError("refusing symlink parent directory for owod.sock")
    }
    guard (parentSt.st_mode & S_IFMT) == S_IFDIR,
          parentSt.st_uid == expectedUid,
          (parentSt.st_mode & 0o077) == 0 else {
        return .securityError("unsafe parent directory ownership or mode for owod.sock")
    }

    var sockSt = stat()
    if lstat(path, &sockSt) != 0 {
        if errno == ENOENT { return .absent }
        return .securityError("couldn't inspect owod.sock (errno \(errno))")
    }
    if (sockSt.st_mode & S_IFMT) == S_IFLNK {
        return .securityError("refusing symlink at owod.sock")
    }
    guard (sockSt.st_mode & S_IFMT) == S_IFSOCK,
          sockSt.st_uid == expectedUid,
          (sockSt.st_mode & 0o077) == 0 else {
        return .securityError("unsafe owod.sock type, ownership, or mode (expected 0600 user-owned socket)")
    }
    return .ready
}

private func readExactBytes(fd: Int32, count: Int) -> Data? {
    guard count > 0 else { return Data() }
    var data = Data(count: count)
    var offset = 0
    while offset < count {
        let n: ssize_t = data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.read(fd, base.advanced(by: offset), count - offset)
        }
        if n > 0 {
            offset += n
            continue
        }
        if n == 0 { return nil }
        if errno == EINTR { continue }
        return nil
    }
    return data
}

private func writeExactBytes(fd: Int32, data: Data) -> Bool {
    writeAllBytesBlocking(fd: fd, data: data)
}

private func nowUnixMs() -> UInt64 {
    UInt64(max(0, Int64(Date().timeIntervalSince1970 * 1000.0)))
}

/// Opportunistic outbound `owod.sock` client implementing `owo-ctl/v1`.
final class OwoCtlClient {
    private let version: String
    private let instanceId: String
    private let socketPath: String?
    private let socketPathError: String?
    private let captureSnapshot: (_ includeConfig: Bool, _ includeAutomation: Bool) -> RpcRuntimeSnapshot
    private let executeRpcSideEffect: (_ effect: RpcSideEffect, _ nowEpochSecs: UInt64) -> String?
    private let isMacroExecuting: () -> Bool
    private let onConfigChanged: () -> Void
    private let onBrokeredConfig: (_ config: BrokeredMacrosConfig) -> Void
    private let onDrainAndExit: (_ deadlineMs: Int) -> Void
    private let onLifecycleQuit: (_ reason: String?, _ deadlineMs: Int?) -> Void
    private let nextApprovalId: () -> String
    private let runtimeHooks: RpcRuntimeHooks

    private let lifecycleQueue = DispatchQueue(label: "dev.constdecimalserrno.owo-macros.ctl-lifecycle", qos: .utility)
    private let writeQueue = DispatchQueue(label: "dev.constdecimalserrno.owo-macros.ctl-write", qos: .utility)
    private let inboundQueue = DispatchQueue(label: "dev.constdecimalserrno.owo-macros.ctl-inbound", qos: .userInitiated, attributes: .concurrent)
    private let readQueue = DispatchQueue(label: "dev.constdecimalserrno.owo-macros.ctl-read", qos: .utility)
    private let stateLock = NSLock()

    private var state: OwoCtlClientState = .idle
    private var activeFd: Int32 = -1
    private var negotiatedMaxFrameBytes: Int = owoCtlMaxFrameBytes
    private var negotiatedProtocolSemver: String?
    private var mismatchSocketIdentity: SocketNodeIdentity?
    private var idGenerator = OwoCtlClientIdGenerator()
    private var backoffMs: UInt64 = ctlInitialBackoffMs
    private var fastReconnectMs: UInt64?
    private var lastConfigBlake3: String?

    private var dirWatcher: DispatchSourceFileSystemObject?
    private var reconnectWorkItem: DispatchWorkItem?
    private var heartbeatTimer: DispatchSourceTimer?

    private final class PendingRequest {
        let semaphore = DispatchSemaphore(value: 0)
        var response: [String: Any]?
    }
    private var pendingRequests: [UInt64: PendingRequest] = [:]

    init(
        version: String,
        socketPathOverride: String? = nil,
        captureSnapshot: @escaping (_ includeConfig: Bool, _ includeAutomation: Bool) -> RpcRuntimeSnapshot,
        executeRpcSideEffect: @escaping (_ effect: RpcSideEffect, _ nowEpochSecs: UInt64) -> String?,
        isMacroExecuting: @escaping () -> Bool,
        onConfigChanged: @escaping () -> Void,
        onBrokeredConfig: @escaping (_ config: BrokeredMacrosConfig) -> Void,
        onDrainAndExit: @escaping (_ deadlineMs: Int) -> Void,
        onLifecycleQuit: @escaping (_ reason: String?, _ deadlineMs: Int?) -> Void = { _, _ in },
        nextApprovalId: @escaping () -> String,
        runtimeHooks: RpcRuntimeHooks = makeLiveRpcRuntimeHooks()
    ) {
        self.version = version
        self.instanceId = "macros-\(getpid())-\(UInt32(arc4random()))"
        self.captureSnapshot = captureSnapshot
        self.executeRpcSideEffect = executeRpcSideEffect
        self.isMacroExecuting = isMacroExecuting
        self.onConfigChanged = onConfigChanged
        self.onBrokeredConfig = onBrokeredConfig
        self.onDrainAndExit = onDrainAndExit
        self.onLifecycleQuit = onLifecycleQuit
        self.nextApprovalId = nextApprovalId
        self.runtimeHooks = runtimeHooks

        let env = ProcessInfo.processInfo.environment
        switch resolveOwoCtlSocketPath(
            envCtlSock: socketPathOverride ?? env["OWO_CTL_SOCK"],
            envRuntimeDir: env["OWO_RUNTIME_DIR"],
            homeDir: NSHomeDirectory(),
            darwinUserTempDir: darwinUserTempDirectory()
        ) {
        case .success(let path):
            self.socketPath = path
            self.socketPathError = nil
        case .failure(let err):
            self.socketPath = nil
            self.socketPathError = err.message
        }
    }

    var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state == .connected && activeFd >= 0
    }

    var clientState: OwoCtlClientState {
        currentState()
    }

    var negotiatedProtocolVersion: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return negotiatedProtocolSemver
    }

    func start() {
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            if let err = self.socketPathError {
                self.enterSecurityHalted("invalid owod.sock path: \(err)")
                return
            }
            self.attemptConnectOrWatch()
        }
    }

    func stop() {
        stateLock.lock()
        state = .stopped
        negotiatedProtocolSemver = nil
        mismatchSocketIdentity = nil
        let fd = activeFd
        let waiters = pendingRequests
        pendingRequests.removeAll()
        stateLock.unlock()

        for waiter in waiters.values {
            waiter.semaphore.signal()
        }
        if fd >= 0 {
            // Wake the read loop; `handleDisconnect(fd:)` owns `Darwin.close(fd)` after draining writes.
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        lifecycleQueue.sync {
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.heartbeatTimer?.cancel()
            self.heartbeatTimer = nil
            self.dirWatcher?.cancel()
            self.dirWatcher = nil
        }
    }

    /// Emits a metadata-only `macros.trigger` event over `owod.sock` when connected (no-op standalone).
    func emitMacrosTrigger(slot: MacroSlot, action: MacroAction) {
        guard isConnected,
              let envelope = buildMacrosTriggerEventEnvelope(slot: slot, action: action, nowMs: nowUnixMs()) else {
            return
        }
        sendAsyncEnvelope(envelope)
    }

    /// Clears cached brokered config hash after a local disk reload so reverts back to a prior hash aren't dropped.
    func clearLastConfigBlake3() {
        stateLock.lock()
        lastConfigBlake3 = nil
        stateLock.unlock()
    }

    /// Publishes live `macros` state (`summary_state` + structured metadata) to `owod`'s `StateTable` (no-op standalone).
    func publishLiveState() {
        guard isConnected else { return }
        let snapshot = captureSnapshot(true, false)
        guard let envelope = buildOwoCtlStatePublishEnvelope(
            snapshot: snapshot,
            isMacroExecuting: isMacroExecuting(),
            nowMs: nowUnixMs()
        ) else {
            return
        }
        sendAsyncEnvelope(envelope)
    }

    /// Sends a synchronous `owo-ctl/v1` request and returns its `result` dictionary on `ok: true`, or `nil` on disconnect/error.
    private func sendRequest(timeoutMs: Int, buildEnvelope: (UInt64) -> [String: Any]) -> [String: Any]? {
        stateLock.lock()
        guard state == .connected, activeFd >= 0 else {
            stateLock.unlock()
            return nil
        }
        let reqId = idGenerator.next()
        let waiter = PendingRequest()
        pendingRequests[reqId] = waiter
        let fd = activeFd
        let maxBytes = negotiatedMaxFrameBytes
        stateLock.unlock()

        let envelope = buildEnvelope(reqId)
        guard case .success(let frame) = encodeOwoCtlFrame(envelope, maxFrameBytes: maxBytes) else {
            removePendingRequest(reqId)
            return nil
        }

        let wrote: Bool = writeQueue.sync {
            self.stateLock.lock()
            let valid = (self.state == .connected && self.activeFd == fd)
            self.stateLock.unlock()
            guard valid else { return false }
            return writeExactBytes(fd: fd, data: frame)
        }
        guard wrote else {
            removePendingRequest(reqId)
            return nil
        }

        let waitResult = waiter.semaphore.wait(timeout: .now() + .milliseconds(max(100, timeoutMs)))
        removePendingRequest(reqId)
        guard waitResult == .success,
              let res = waiter.response,
              jsonStrictBool(res["ok"]) == true,
              let resultObj = res["result"] as? [String: Any] else {
            return nil
        }
        return resultObj
    }

    /// Queries `owod`'s `StateTable` via `state.get`; returns `nil` when disconnected or failed.
    func getState(serviceId: String? = nil, key: String? = nil, timeoutMs: Int = 500) -> [String: Any]? {
        sendRequest(timeoutMs: timeoutMs) { reqId in
            buildOwoCtlStateGetEnvelope(id: reqId, serviceId: serviceId, key: key)
        }
    }

    /// Fetches and validates `macros.toml` from `owod` via `config.get`; returns `nil` when disconnected or invalid.
    func fetchBrokeredConfig(timeoutMs: Int = 500) -> BrokeredMacrosConfig? {
        guard let result = sendRequest(timeoutMs: timeoutMs, buildEnvelope: { reqId in
            buildOwoCtlConfigGetEnvelope(id: reqId, file: "macros.toml")
        }) else {
            return nil
        }
        guard let configObj = result["config"] as? [String: Any], !configObj.isEmpty else {
            return nil
        }
        switch parseOwoCtlConfigGetResult(result) {
        case .success(let brokered):
            stateLock.lock()
            lastConfigBlake3 = brokered.blake3
            stateLock.unlock()
            return brokered
        case .failure(let err):
            owoLog(.warn, target: "macros::ctl", event: "config.brokered_invalid", fields: ["reason": err.description])
            return nil
        }
    }

    /// Fetches `[logging]` from `owo.toml` via `owod` `config.get`; returns `nil` when disconnected or absent.
    func fetchBrokeredLoggingConfig(timeoutMs: Int = 500) -> OwoLoggingConfig? {
        guard let result = sendRequest(timeoutMs: timeoutMs, buildEnvelope: { reqId in
            buildOwoCtlConfigGetEnvelope(id: reqId, file: "owo.toml")
        }) else {
            return nil
        }
        guard let configObj = result["config"] as? [String: Any], !configObj.isEmpty else {
            return nil
        }
        return parseOwoCtlLoggingConfig(configObj)
    }

    /// Invokes a remote command (such as `mux.next_attention` or `mux.cycle_sessions`) over `owod.sock`.
    /// Returns the `result["output"]` object on `ok: true`, or `nil` when disconnected/failed so callers fall back cleanly.
    func invokeCommand(_ command: String, arguments: [String: Any] = [:], timeoutMs: Int = 500) -> [String: Any]? {
        guard let resultObj = sendRequest(timeoutMs: timeoutMs, buildEnvelope: { reqId in
            buildOwoCtlCommandInvokeEnvelope(
                id: reqId,
                command: command,
                arguments: arguments,
                timeoutMs: timeoutMs
            )
        }) else {
            return nil
        }
        return resultObj["output"] as? [String: Any]
    }

    private func removePendingRequest(_ id: UInt64) {
        stateLock.lock()
        pendingRequests.removeValue(forKey: id)
        stateLock.unlock()
    }

    private func currentState() -> OwoCtlClientState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state
    }

    private func setState(_ newState: OwoCtlClientState) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard state != .stopped else { return }
        state = newState
    }

    private func enterSecurityHalted(_ reason: String) {
        stateLock.lock()
        let wasStopped = (state == .stopped)
        if !wasStopped {
            state = .securityHalted(reason)
            negotiatedProtocolSemver = nil
            mismatchSocketIdentity = nil
        }
        stateLock.unlock()
        guard !wasStopped else { return }
        dirWatcher?.cancel()
        dirWatcher = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        owoLog(.error, target: "macros::ctl", event: "ctl.security_halted", fields: ["reason": reason])
    }

    /// Transitions to a non-spamming `versionMismatch` state that waits via `EVFILT_VNODE` until `owod.sock` is replaced.
    private func enterVersionMismatch(_ reason: String, socketPath: String, socketIdentity: SocketNodeIdentity?) {
        stateLock.lock()
        let wasStopped = (state == .stopped)
        if !wasStopped {
            state = .versionMismatch(reason)
            negotiatedProtocolSemver = nil
            mismatchSocketIdentity = socketIdentity
        }
        stateLock.unlock()
        guard !wasStopped else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        owoLog(.warn, target: "macros::ctl", event: "ctl.version_mismatch", fields: ["reason": reason])
        attachDirectoryWatcher(for: socketPath)
    }

    private func attemptConnectOrWatch() {
        guard case .stopped = currentState() else {
            if case .securityHalted = currentState() { return }
            guard let path = socketPath else { return }

            switch inspectOwodSocketPath(path) {
            case .securityError(let reason):
                enterSecurityHalted(reason)
                return
            case .absent:
                setState(.watching)
                attachDirectoryWatcher(for: path)
                return
            case .ready:
                dirWatcher?.cancel()
                dirWatcher = nil
                connectAndHandshake(path: path)
            }
            return
        }
    }

    /// Watches the `owod.sock` parent directory via `EVFILT_VNODE` (0% idle CPU, zero polling) until `owod.sock` appears.
    private func attachDirectoryWatcher(for sockPath: String) {
        dirWatcher?.cancel()
        dirWatcher = nil
        let parent = (sockPath as NSString).deletingLastPathComponent
        var watchDir = parent
        var fd = Darwin.open(watchDir, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT {
            // Parent `~/Library/Application Support/owo` does not exist yet; watch its parent until created.
            watchDir = (parent as NSString).deletingLastPathComponent
            fd = Darwin.open(watchDir, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            if case .versionMismatch = currentState() {
                // Retry attaching the watcher on a slow cap instead of wedging permanently or spinning connect().
                reconnectWorkItem?.cancel()
                let item = DispatchWorkItem { [weak self] in
                    guard let self, case .versionMismatch = self.currentState() else { return }
                    self.attachDirectoryWatcher(for: sockPath)
                }
                reconnectWorkItem = item
                lifecycleQueue.asyncAfter(deadline: .now() + .milliseconds(Int(ctlMaxBackoffMs)), execute: item)
            } else {
                scheduleReconnect()
            }
            return
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .attrib, .delete, .revoke],
            queue: lifecycleQueue
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let st = self.currentState()
            if case .stopped = st { return }
            if case .securityHalted = st { return }
            if case .versionMismatch = st {
                // Only re-probe when `owod.sock` disappears or is replaced with a new socket node.
                let currentNode = socketNodeIdentity(at: sockPath)
                self.stateLock.lock()
                let prevNode = self.mismatchSocketIdentity
                let unchanged = (currentNode != nil && prevNode != nil && currentNode == prevNode)
                if !unchanged {
                    self.mismatchSocketIdentity = nil
                }
                self.stateLock.unlock()
                if unchanged { return }
            }
            self.attemptConnectOrWatch()
        }
        source.setCancelHandler {
            _ = Darwin.close(fd)
        }
        dirWatcher = source
        source.resume()
        // Close TOCTOU windows where `owod.sock` appeared or was replaced before `EVFILT_VNODE` armed.
        switch currentState() {
        case .watching:
            if case .ready = inspectOwodSocketPath(sockPath) {
                lifecycleQueue.async { [weak self] in
                    self?.attemptConnectOrWatch()
                }
            }
        case .versionMismatch:
            let currentNode = socketNodeIdentity(at: sockPath)
            stateLock.lock()
            let prevNode = mismatchSocketIdentity
            let changed = (currentNode == nil || prevNode == nil || currentNode != prevNode)
            if changed { mismatchSocketIdentity = nil }
            stateLock.unlock()
            if changed {
                lifecycleQueue.async { [weak self] in
                    self?.attemptConnectOrWatch()
                }
            }
        default:
            break
        }
    }

    private func connectAndHandshake(path: String) {
        setState(.connecting)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            scheduleReconnect()
            return
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        guard setSocketTimeout(fd, option: SO_RCVTIMEO, seconds: ctlHandshakeTimeoutSecs) else {
            _ = Darwin.close(fd)
            scheduleReconnect()
            return
        }
        guard setSocketTimeout(fd, option: SO_SNDTIMEO, seconds: ctlWriteTimeoutSecs) else {
            _ = Darwin.close(fd)
            scheduleReconnect()
            return
        }

        // Capture socket node identity before connect() so a concurrent socket replacement isn't mistaken for the old incompatible socket.
        let connectedNodeId = socketNodeIdentity(at: path)
        guard let rc = withUnixSocketAddress(path: path, { sa, addrLen in
            Darwin.connect(fd, sa, addrLen)
        }) else {
            _ = Darwin.close(fd)
            enterSecurityHalted("owod.sock path exceeds sun_path capacity")
            return
        }
        guard rc == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            if err == ENOENT {
                setState(.watching)
                attachDirectoryWatcher(for: path)
            } else {
                scheduleReconnect()
            }
            return
        }

        // Fail-closed kernel peer auth BEFORE reading or writing byte 0.
        if case .failure(let err) = verifyOwodPeer(fd) {
            _ = Darwin.close(fd)
            enterSecurityHalted(err.message)
            return
        }

        stateLock.lock()
        idGenerator = OwoCtlClientIdGenerator()
        let helloId = idGenerator.next()
        let regId = idGenerator.next()
        stateLock.unlock()

        // Step 1: mandatory `hello` handshake with strict SemVer 2.0.0 negotiation.
        let helloEnv = buildOwoCtlHelloEnvelope(
            id: helloId,
            version: version,
            pid: UInt32(getpid()),
            instanceId: instanceId
        )
        guard case .success(let helloFrame) = encodeOwoCtlFrame(helloEnv),
              writeExactBytes(fd: fd, data: helloFrame),
              let helloRes = readSingleFrame(fd: fd, maxFrameBytes: owoCtlMaxFrameBytes),
              (helloRes["type"] as? String) == "res",
              jsonStrictInt64(helloRes["id"]) == Int64(helloId),
              let helloOk = jsonStrictBool(helloRes["ok"]) else {
            _ = Darwin.close(fd)
            scheduleReconnect()
            return
        }
        if !helloOk {
            let errObj = helloRes["error"] as? [String: Any]
            let code = errObj?["code"] as? String
            _ = Darwin.close(fd)
            if code == "UNSUPPORTED_VERSION" {
                let errMsg = sanitizeCtlLogField(errObj?["message"], fallback: "unsupported owo-ctl protocol version", maxLen: 256)
                if let data = errObj?["data"] as? [String: Any] {
                    let srv = sanitizeCtlLogField(data["server_version"], fallback: "unknown")
                    let srvMin = sanitizeCtlLogField(data["server_min_version"], fallback: "unknown")
                    let cli = sanitizeCtlLogField(data["client_version"], fallback: owoCtlProtocolSemver)
                    let cmd = sanitizeCtlLogField(data["upgrade_cmd"], fallback: "owo update")
                    enterVersionMismatch("\(errMsg) (server=\(srv), server_min=\(srvMin), client=\(cli), upgrade_cmd=\(cmd))", socketPath: path, socketIdentity: connectedNodeId)
                } else {
                    enterVersionMismatch("\(errMsg) (client=\(owoCtlProtocolSemver))", socketPath: path, socketIdentity: connectedNodeId)
                }
            } else {
                scheduleReconnect()
            }
            return
        }
        guard let helloResult = helloRes["result"] as? [String: Any] else {
            _ = Darwin.close(fd)
            scheduleReconnect()
            return
        }
        let negotiated: NegotiatedOwoCtlVersion
        switch negotiateOwoCtlHelloResult(helloResult) {
        case .success(let ok):
            negotiated = ok
        case .failure(.unsupportedVersion(let reason)):
            _ = Darwin.close(fd)
            enterVersionMismatch(reason, socketPath: path, socketIdentity: connectedNodeId)
            return
        case .failure(.invalidFormat(let reason)):
            _ = Darwin.close(fd)
            owoLog(.warn, target: "macros::ctl", event: "ctl.hello_invalid", fields: ["reason": reason])
            scheduleReconnect()
            return
        }

        let rawMaxBytes = jsonStrictInt64(helloResult["max_frame_bytes"]) ?? Int64(owoCtlMaxFrameBytes)
        let negotiatedMax = min(owoCtlMaxFrameBytes, max(4096, Int(rawMaxBytes)))

        // Step 2: `register` with live policy-driven AbilityManifest.
        let activePolicy = captureSnapshot(true, false).policy
        let regEnv = buildOwoCtlRegisterEnvelope(
            id: regId,
            version: version,
            pid: UInt32(getpid()),
            policy: activePolicy
        )
        guard case .success(let regFrame) = encodeOwoCtlFrame(regEnv, maxFrameBytes: negotiatedMax),
              writeExactBytes(fd: fd, data: regFrame),
              let regRes = readSingleFrame(fd: fd, maxFrameBytes: negotiatedMax),
              (regRes["type"] as? String) == "res",
              jsonStrictInt64(regRes["id"]) == Int64(regId),
              jsonStrictBool(regRes["ok"]) == true else {
            _ = Darwin.close(fd)
            scheduleReconnect()
            return
        }

        // Clear SO_RCVTIMEO for long-lived bidirectional read loop.
        setSocketTimeout(fd, option: SO_RCVTIMEO, seconds: 0)

        stateLock.lock()
        if state == .stopped {
            stateLock.unlock()
            _ = Darwin.close(fd)
            return
        }
        activeFd = fd
        negotiatedMaxFrameBytes = negotiatedMax
        negotiatedProtocolSemver = negotiated.negotiatedSemver.description
        mismatchSocketIdentity = nil
        state = .connected
        backoffMs = ctlInitialBackoffMs
        fastReconnectMs = nil
        stateLock.unlock()

        owoLog(.info, target: "macros::ctl", event: "ctl.connected", fields: [
            "negotiated_semver": "\(negotiated.negotiatedSemver)",
            "max_frame_bytes": negotiatedMax,
        ])
        sendHealthReport()
        startHeartbeatTimer()
        readQueue.async { [weak self] in
            self?.runReadLoop(fd: fd, maxFrameBytes: negotiatedMax)
        }
        lifecycleQueue.async { [weak self] in
            self?.subscribeAndSyncBrokeredConfig()
        }
    }

    private func readSingleFrame(fd: Int32, maxFrameBytes: Int) -> [String: Any]? {
        guard let header = readExactBytes(fd: fd, count: 4) else { return nil }
        let payloadLen: Int
        switch decodeOwoCtlFrameHeader(header, maxFrameBytes: maxFrameBytes) {
        case .success(let n): payloadLen = n
        case .failure: return nil
        }
        guard let payload = readExactBytes(fd: fd, count: payloadLen) else { return nil }
        switch decodeOwoCtlPayload(payload) {
        case .success(let env): return env
        case .failure: return nil
        }
    }

    private func runReadLoop(fd: Int32, maxFrameBytes: Int) {
        var pendingLifecycleQuit: (reason: String?, deadlineMs: Int?)? = nil
        readLoop: while let envelope = readSingleFrame(fd: fd, maxFrameBytes: maxFrameBytes) {
            if (envelope["type"] as? String) == "res",
               let rawId = jsonStrictInt64(envelope["id"]), rawId >= 1 {
                stateLock.lock()
                let waiter = pendingRequests.removeValue(forKey: UInt64(rawId))
                stateLock.unlock()
                if let waiter {
                    waiter.response = envelope
                    waiter.semaphore.signal()
                }
                continue
            }

            let method = envelope["method"] as? String
            let needsConfig = (method == "command.invoke" || method == "abilities.get")
            let needsAutomation: Bool
            let serializeMutation: Bool
            if method == "command.invoke",
               let params = envelope["params"] as? [String: Any],
               let cmd = params["command"] as? String {
                needsAutomation = (cmd == "macros.permission_status" || cmd == "macros.request_permission")
                if cmd.hasPrefix("macros."),
                   let tool = MacrosTool.resolve(String(cmd.dropFirst("macros.".count))) {
                    serializeMutation = tool.isDestructive || tool == .reloadConfig
                } else {
                    serializeMutation = false
                }
            } else {
                needsAutomation = false
                serializeMutation = false
            }

            let dispatchAndRun: () -> (OwoCtlInboundOutcome, String?) = {
                var snapshot = self.captureSnapshot(needsConfig, needsAutomation)
                snapshot.negotiatedProtocolSemver = self.negotiatedProtocolVersion
                let lastBlake3: String? = {
                    self.stateLock.lock()
                    defer { self.stateLock.unlock() }
                    return self.lastConfigBlake3
                }()
                let outcome = dispatchOwoCtlInbound(
                    envelope: envelope,
                    snapshot: snapshot,
                    isMacroExecuting: self.isMacroExecuting(),
                    lastConfigBlake3: lastBlake3,
                    nextApprovalId: self.nextApprovalId,
                    consumeApprovalToken: consumeOnDiskApprovalToken,
                    hooks: self.runtimeHooks
                )
                if case .rpcSideEffect(let rpcEffect) = outcome.sideEffect {
                    let errMsg = self.executeRpcSideEffect(rpcEffect, snapshot.nowEpochSecs)
                    return (outcome, errMsg)
                }
                return (outcome, nil)
            }
            // Dispatch inbound `command.invoke` concurrently so `runReadLoop` remains free to read `res` frames
            // for re-entrant outbound requests (e.g., `macros.hop` calling `state.get` / `mux.cycle_sessions`).
            if method == "command.invoke" {
                inboundQueue.async { [weak self] in
                    guard let self else { return }
                    let (outcome, rpcSideEffectErr) = serializeMutation ? withConfigMutationLock(dispatchAndRun) : dispatchAndRun()
                    if let errMsg = rpcSideEffectErr {
                        if let reqId = jsonStrictInt64(envelope["id"]) {
                            self.sendAsyncEnvelope([
                                "type": "res",
                                "id": reqId,
                                "ok": false,
                                "error": [
                                    "code": "INTERNAL_ERROR",
                                    "message": errMsg,
                                    "retryable": false,
                                ],
                            ])
                        }
                    } else if let reply = outcome.replyEnvelope {
                        self.sendAsyncEnvelope(reply)
                    }
                }
                continue
            }

            let (outcome, rpcSideEffectErr) = serializeMutation ? withConfigMutationLock(dispatchAndRun) : dispatchAndRun()

            switch outcome.sideEffect {
            case .none:
                if let reply = outcome.replyEnvelope {
                    sendAsyncEnvelope(reply)
                }

            case .rpcSideEffect:
                if let errMsg = rpcSideEffectErr {
                    if let reqId = jsonStrictInt64(envelope["id"]) {
                        sendAsyncEnvelope([
                            "type": "res",
                            "id": reqId,
                            "ok": false,
                            "error": [
                                "code": "INTERNAL_ERROR",
                                "message": errMsg,
                                "retryable": false,
                            ],
                        ])
                    }
                } else if let reply = outcome.replyEnvelope {
                    sendAsyncEnvelope(reply)
                }

            case .reloadConfig:
                lifecycleQueue.async { [weak self] in
                    guard let self else { return }
                    if let brokered = self.fetchBrokeredConfig(timeoutMs: 500) {
                        DispatchQueue.main.async { [onBrokeredConfig = self.onBrokeredConfig] in
                            onBrokeredConfig(brokered)
                        }
                    } else {
                        DispatchQueue.main.async { [onConfigChanged = self.onConfigChanged] in
                            onConfigChanged()
                        }
                    }
                }

            case .reloadLoggingConfig:
                lifecycleQueue.async { [weak self] in
                    guard let self else { return }
                    if let loggingCfg = self.fetchBrokeredLoggingConfig(timeoutMs: 500) {
                        OwoLogger.shared.applyConfig(loggingCfg)
                        owoLog(.info, target: "macros::ctl", event: "logging.reloaded", fields: [
                            "source": "owod",
                            "level": OwoLogger.shared.effectiveLevel.rawName,
                        ])
                    } else {
                        OwoLogger.shared.loadDiskOwoTomlConfig()
                    }
                }

            case .drainAndExit(let deadlineMs):
                if let reply = outcome.replyEnvelope {
                    sendSyncEnvelope(reply, fd: fd, maxFrameBytes: maxFrameBytes)
                }
                DispatchQueue.main.async { [onDrainAndExit] in
                    onDrainAndExit(deadlineMs)
                }
                break readLoop

            case .lifecycleQuit(let reason, let deadlineMs):
                // ACK-before-exit: flush the response frame synchronously before closing socket and scheduling teardown.
                if let reply = outcome.replyEnvelope {
                    sendSyncEnvelope(reply, fd: fd, maxFrameBytes: maxFrameBytes)
                }
                stateLock.lock()
                state = .stopped
                stateLock.unlock()
                pendingLifecycleQuit = (reason, deadlineMs)
                break readLoop

            case .hubDraining(let reconnectAfterMs):
                stateLock.lock()
                fastReconnectMs = UInt64(max(Int(ctlDrainingMinBackoffMs), min(Int(ctlDrainingMaxBackoffMs), reconnectAfterMs)))
                stateLock.unlock()
                break readLoop

            case .evicted:
                stateLock.lock()
                let span = ctlDrainingMaxBackoffMs - ctlDrainingMinBackoffMs + 1
                fastReconnectMs = ctlDrainingMinBackoffMs + UInt64(arc4random_uniform(UInt32(span)))
                stateLock.unlock()
                break readLoop
            }
        }

        handleDisconnect(fd: fd)
        if let quit = pendingLifecycleQuit {
            DispatchQueue.main.async { [onLifecycleQuit] in
                onLifecycleQuit(quit.reason, quit.deadlineMs)
            }
        }
    }

    private func handleDisconnect(fd: Int32) {
        stateLock.lock()
        let wasStopped = (state == .stopped)
        if activeFd == fd {
            activeFd = -1
            negotiatedProtocolSemver = nil
            if !wasStopped { state = .idle }
        }
        let waiters = pendingRequests
        pendingRequests.removeAll()
        stateLock.unlock()

        for waiter in waiters.values {
            waiter.semaphore.signal()
        }
        // Drain any in-flight writes before closing fd so recycled descriptors are never written to.
        writeQueue.sync {}
        _ = Darwin.close(fd)

        guard !wasStopped else { return }
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.heartbeatTimer?.cancel()
            self.heartbeatTimer = nil
            self.scheduleReconnect()
        }
    }

    private func startHeartbeatTimer() {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: lifecycleQueue)
        timer.schedule(
            deadline: .now() + .seconds(owoCtlDefaultHeartbeatSecs),
            repeating: .seconds(owoCtlDefaultHeartbeatSecs)
        )
        timer.setEventHandler { [weak self] in
            self?.sendHealthReport()
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func subscribeAndSyncBrokeredConfig() {
        guard isConnected else { return }
        if sendRequest(timeoutMs: 1_000, buildEnvelope: { reqId in
            buildOwoCtlEventSubscribeEnvelope(id: reqId, topics: ["config.macros.changed", "config.owo.changed"])
        }) == nil {
            owoLog(.warn, target: "macros::ctl", event: "ctl.subscribe_failed", fields: ["topics": ["config.macros.changed", "config.owo.changed"]])
        }
        if let loggingCfg = fetchBrokeredLoggingConfig(timeoutMs: 1_000) {
            OwoLogger.shared.applyConfig(loggingCfg)
        }
        if let brokered = fetchBrokeredConfig(timeoutMs: 1_000) {
            DispatchQueue.main.async { [onBrokeredConfig] in
                onBrokeredConfig(brokered)
            }
        }
    }

    private func sendHealthReport() {
        guard isConnected else { return }
        let snapshot = captureSnapshot(true, false)
        let envelope = buildOwoCtlHealthReportEnvelope(snapshot: snapshot, nowMs: nowUnixMs())
        sendAsyncEnvelope(envelope)
        if let stateEnv = buildOwoCtlStatePublishEnvelope(
            snapshot: snapshot,
            isMacroExecuting: isMacroExecuting(),
            nowMs: nowUnixMs()
        ) {
            sendAsyncEnvelope(stateEnv)
        }
    }

    private func sendAsyncEnvelope(_ envelope: [String: Any]) {
        stateLock.lock()
        guard state == .connected, activeFd >= 0 else {
            stateLock.unlock()
            return
        }
        let fd = activeFd
        let maxBytes = negotiatedMaxFrameBytes
        stateLock.unlock()

        guard case .success(let frame) = encodeOwoCtlFrame(envelope, maxFrameBytes: maxBytes) else { return }
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let valid = (self.state == .connected && self.activeFd == fd)
            self.stateLock.unlock()
            guard valid else { return }
            if !writeExactBytes(fd: fd, data: frame) {
                owoLog(.warn, target: "macros::ctl", event: "ctl.write_failed", fields: ["mode": "async"])
                _ = Darwin.shutdown(fd, SHUT_RDWR)
            }
        }
    }

    private func sendSyncEnvelope(_ envelope: [String: Any], fd: Int32, maxFrameBytes: Int) {
        guard case .success(let frame) = encodeOwoCtlFrame(envelope, maxFrameBytes: maxFrameBytes) else { return }
        writeQueue.sync {
            if !writeExactBytes(fd: fd, data: frame) {
                owoLog(.warn, target: "macros::ctl", event: "ctl.write_failed", fields: ["mode": "sync"])
            }
        }
    }

    private func scheduleReconnect() {
        let st = currentState()
        if case .stopped = st { return }
        if case .securityHalted = st { return }
        if case .versionMismatch = st { return }

        stateLock.lock()
        let delayMs: UInt64
        if let fastMs = fastReconnectMs {
            fastReconnectMs = nil
            delayMs = fastMs
        } else {
            let jitter = UInt64(arc4random_uniform(UInt32(max(1, backoffMs / 4))))
            delayMs = min(ctlMaxBackoffMs, backoffMs + jitter)
            backoffMs = min(ctlMaxBackoffMs, backoffMs * 2)
        }
        stateLock.unlock()

        reconnectWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.attemptConnectOrWatch()
        }
        reconnectWorkItem = item
        lifecycleQueue.asyncAfter(deadline: .now() + .milliseconds(Int(delayMs)), execute: item)
    }
}
