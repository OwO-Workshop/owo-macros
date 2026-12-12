import Darwin
import Foundation

/// Maximum `sockaddr_un.sun_path` length minus trailing NUL byte (`SPEC.md` §2.1).
public let MAX_SUN_PATH_BYTES = 103

/// Canonical `owod` Unix socket filename.
public let DEFAULT_SOCKET_NAME = "owod.sock"

private let DARWIN_CS_DARWIN_USER_TEMP_DIR: Int32 = 65537

/// Abstract byte-stream transport seam (`PROG-043`: seam at the transport, real client runs in every sim).
public protocol OwoCtlTransport: AnyObject {
    func readExact(count: Int) throws -> Data
    func writeAll(_ data: Data) throws
    func close()
}

/// Validates an `AF_UNIX` socket path against empty input, `SUN_LEN > 103`, NUL/control bytes,
/// and `..` path traversal components.
public func validateSocketPath(_ path: String) throws {
    let bytes = Array(path.utf8)
    if bytes.isEmpty {
        throw OwoCtlError.invalidPath(path: "", reason: "socket path is empty")
    }
    if bytes.count > MAX_SUN_PATH_BYTES {
        throw OwoCtlError.invalidPath(
            path: path,
            reason: "socket path is \(bytes.count) bytes, exceeding \(MAX_SUN_PATH_BYTES)-byte sun_path limit"
        )
    }
    if bytes.contains(where: { $0 == 0 || $0 < 0x20 }) {
        throw OwoCtlError.invalidPath(path: path, reason: "socket path contains NUL or control bytes")
    }
    for component in path.split(separator: "/") where component == ".." {
        throw OwoCtlError.invalidPath(path: path, reason: "socket path contains disallowed '..' traversal")
    }
}

/// Queries macOS `confstr(_CS_DARWIN_USER_TEMP_DIR)` without trusting `$TMPDIR` or `/tmp`.
public func darwinUserTempDir() -> String? {
    let needed = Darwin.confstr(DARWIN_CS_DARWIN_USER_TEMP_DIR, nil, 0)
    guard needed > 0 && needed <= 4096 else { return nil }
    var buf = [CChar](repeating: 0, count: needed)
    let written = Darwin.confstr(DARWIN_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
    guard written > 1 && written <= buf.count else { return nil }
    let utf8Bytes = buf.prefix(written - 1).map { UInt8(bitPattern: $0) }
    let trimmed = String(decoding: utf8Bytes, as: UTF8.self)
        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard !trimmed.isEmpty else { return nil }
    return "/" + trimmed
}

/// Pure, deterministic `owod.sock` path resolver matching `crates/owo-ctl/src/transport.rs`:
/// 1. `$OWO_CTL_SOCK` (validated, `<= 103` B)
/// 2. `$OWO_RUNTIME_DIR/owod.sock`
/// 3. `$OWO_HOME/global/run/owod.sock` (default `$HOME/.owo/global/run/owod.sock`)
/// 4. `<confstr(_CS_DARWIN_USER_TEMP_DIR)>/owo/owod.sock` fallback if primary exceeds `103` B.
public func resolveSocketPath(
    envCtlSock: String?,
    envRuntimeDir: String?,
    envOwoHome: String?,
    homeDir: String?,
    darwinTempDir: String?
) throws -> String {
    if let explicit = envCtlSock, !explicit.isEmpty {
        try validateSocketPath(explicit)
        return explicit
    }

    let primary: String?
    if let runtime = envRuntimeDir, !runtime.isEmpty {
        primary = joinPath(runtime, DEFAULT_SOCKET_NAME)
    } else if let owoHome = envOwoHome, !owoHome.isEmpty {
        primary = joinPath(joinPath(joinPath(owoHome, "global"), "run"), DEFAULT_SOCKET_NAME)
    } else if let home = homeDir, !home.isEmpty {
        primary = joinPath(joinPath(joinPath(joinPath(home, ".owo"), "global"), "run"), DEFAULT_SOCKET_NAME)
    } else {
        primary = nil
    }

    if let candidate = primary, candidate.utf8.count <= MAX_SUN_PATH_BYTES {
        try validateSocketPath(candidate)
        return candidate
    }

    if let tmpDir = darwinTempDir, !tmpDir.isEmpty {
        let fallback = joinPath(joinPath(tmpDir, "owo"), DEFAULT_SOCKET_NAME)
        try validateSocketPath(fallback)
        return fallback
    }

    throw OwoCtlError.invalidPath(
        path: primary ?? "",
        reason: "cannot resolve socket path within \(MAX_SUN_PATH_BYTES) bytes (no valid _CS_DARWIN_USER_TEMP_DIR fallback)"
    )
}

/// Resolves the live `owod.sock` path from process environment and macOS `confstr`.
public func resolveSocketPath() throws -> String {
    let env = ProcessInfo.processInfo.environment
    return try resolveSocketPath(
        envCtlSock: env["OWO_CTL_SOCK"],
        envRuntimeDir: env["OWO_RUNTIME_DIR"],
        envOwoHome: env["OWO_HOME"],
        homeDir: env["HOME"],
        darwinTempDir: darwinUserTempDir()
    )
}

/// Verifies a socket parent directory via `lstat`: non-symlink, directory, owned by `geteuid()`, `0700`.
public func verifySocketDir(_ dir: String) throws {
    var st = stat()
    if Darwin.lstat(dir, &st) != 0 {
        let code = errno
        throw OwoCtlError.ioError(
            context: "lstat \(dir)",
            code: code,
            message: String(cString: Darwin.strerror(code))
        )
    }
    let fileType = st.st_mode & S_IFMT
    if fileType == S_IFLNK {
        throw OwoCtlError.symlinkRefused(dir)
    }
    if fileType != S_IFDIR {
        throw OwoCtlError.invalidPath(path: dir, reason: "socket parent is not a directory")
    }
    let expectedUid = Darwin.geteuid()
    let mode = UInt32(st.st_mode) & 0o7777
    if st.st_uid != expectedUid {
        throw OwoCtlError.insecurePermissions(
            path: dir,
            mode: mode,
            uid: st.st_uid,
            expectedUid: expectedUid,
            reason: "socket directory is not owned by the current effective user"
        )
    }
    if (mode & 0o077) != 0 {
        throw OwoCtlError.insecurePermissions(
            path: dir,
            mode: mode,
            uid: st.st_uid,
            expectedUid: expectedUid,
            reason: "socket directory exposes group or world permission bits (must be 0700)"
        )
    }
}

/// Verifies an existing socket file via `lstat`: non-symlink, `S_IFSOCK`, owned by `geteuid()`, `0600`.
public func verifySocketFile(_ path: String) throws {
    try validateSocketPath(path)
    let parent = parentDirectory(of: path)
    if !parent.isEmpty {
        try verifySocketDir(parent)
    }

    var st = stat()
    if Darwin.lstat(path, &st) != 0 {
        let code = errno
        throw OwoCtlError.ioError(
            context: "lstat \(path)",
            code: code,
            message: String(cString: Darwin.strerror(code))
        )
    }
    let fileType = st.st_mode & S_IFMT
    if fileType == S_IFLNK {
        throw OwoCtlError.symlinkRefused(path)
    }
    if fileType != S_IFSOCK {
        throw OwoCtlError.invalidPath(path: path, reason: "path exists and is not a Unix domain socket")
    }
    let expectedUid = Darwin.geteuid()
    let mode = UInt32(st.st_mode) & 0o7777
    if st.st_uid != expectedUid {
        throw OwoCtlError.insecurePermissions(
            path: path,
            mode: mode,
            uid: st.st_uid,
            expectedUid: expectedUid,
            reason: "socket is not owned by the current effective user"
        )
    }
    if (mode & 0o077) != 0 {
        throw OwoCtlError.insecurePermissions(
            path: path,
            mode: mode,
            uid: st.st_uid,
            expectedUid: expectedUid,
            reason: "socket exposes group or world permission bits (must be 0600)"
        )
    }
}

/// Ensures `dir` exists as a non-symlink `0700` directory owned by `geteuid()`.
public func ensureSocketDir(_ dir: String) throws {
    var st = stat()
    if Darwin.lstat(dir, &st) != 0 {
        if errno == ENOENT {
            try FileManager.default.createDirectory(
                atPath: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } else {
            let code = errno
            throw OwoCtlError.ioError(
                context: "lstat \(dir)",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }
    } else if (st.st_mode & S_IFMT) == S_IFLNK {
        throw OwoCtlError.symlinkRefused(dir)
    }

    let fd = Darwin.open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0 {
        let code = errno
        if code == ELOOP {
            throw OwoCtlError.symlinkRefused(dir)
        }
        throw OwoCtlError.ioError(
            context: "open dir \(dir)",
            code: code,
            message: String(cString: Darwin.strerror(code))
        )
    }
    defer { Darwin.close(fd) }

    var fst = stat()
    if Darwin.fstat(fd, &fst) != 0 {
        let code = errno
        throw OwoCtlError.ioError(
            context: "fstat \(dir)",
            code: code,
            message: String(cString: Darwin.strerror(code))
        )
    }
    let expectedUid = Darwin.geteuid()
    let mode = UInt32(fst.st_mode) & 0o7777
    if fst.st_uid != expectedUid {
        throw OwoCtlError.insecurePermissions(
            path: dir,
            mode: mode,
            uid: fst.st_uid,
            expectedUid: expectedUid,
            reason: "socket directory is not owned by the current effective user"
        )
    }
    if (mode & 0o077) != 0 {
        if Darwin.fchmod(fd, 0o700) != 0 {
            let code = errno
            throw OwoCtlError.ioError(
                context: "fchmod 0700 \(dir)",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }
    }
}

/// Hardened Darwin `AF_UNIX` stream transport with `FD_CLOEXEC`, `SO_NOSIGPIPE`, and `LOCAL_PEERTOKEN`.
public final class UnixSocketStream: OwoCtlTransport {
    public private(set) var fd: Int32
    public let peer: VerifiedPeer

    init(fd: Int32, peer: VerifiedPeer) {
        self.fd = fd
        self.peer = peer
    }

    deinit {
        close()
    }

    /// Connects to a verified `0600` `AF_UNIX` socket, configures timeouts + `SO_NOSIGPIPE`,
    /// and runs mutual `LOCAL_PEERTOKEN` verification before reading byte 0.
    public static func connect(
        path: String,
        timeoutMs: UInt64 = HANDSHAKE_TIMEOUT_MS,
        policy: PeerAuthPolicy = .clientDefault
    ) throws -> UnixSocketStream {
        try verifySocketFile(path)

        let sockFd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        if sockFd < 0 {
            let code = errno
            throw OwoCtlError.ioError(
                context: "socket(AF_UNIX)",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }

        do {
            try setCloexec(sockFd)
            try setNoSigPipe(sockFd)
            try setSocketTimeouts(sockFd, timeoutMs: timeoutMs)

            var addr = try makeUnixSockAddr(path: path)
            let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(sockFd, sockPtr, addrLen)
                }
            }
            if rc != 0 {
                let code = errno
                throw OwoCtlError.ioError(
                    context: "connect \(path)",
                    code: code,
                    message: String(cString: Darwin.strerror(code))
                )
            }

            let peer = try PeerAuthenticator.verifyClientPeer(fd: sockFd, policy: policy)
            return UnixSocketStream(fd: sockFd, peer: peer)
        } catch {
            Darwin.close(sockFd)
            throw error
        }
    }

    /// Re-verifies `LOCAL_PEERTOKEN` on the connected socket (used after cold `launchd` handoff).
    public func reverifyPeer(policy: PeerAuthPolicy = .clientDefault) throws -> VerifiedPeer {
        guard fd >= 0 else {
            throw OwoCtlError.ioError(context: "reverifyPeer", code: EBADF, message: "socket is closed")
        }
        return try PeerAuthenticator.verifyClientPeer(fd: fd, policy: policy)
    }

    public func readExact(count: Int) throws -> Data {
        if count == 0 { return Data() }
        guard fd >= 0 else {
            throw OwoCtlError.ioError(context: "readExact", code: EBADF, message: "socket is closed")
        }
        var buffer = Data(count: count)
        var filled = 0
        while filled < count {
            let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: filled), count - filled)
            }
            if n > 0 {
                filled += n
            } else if n == 0 {
                throw OwoCtlError.invalidFrame(
                    "unexpected EOF while reading socket (\(filled)/\(count) bytes)"
                )
            } else {
                let code = errno
                if code == EINTR { continue }
                if code == EAGAIN || code == EWOULDBLOCK {
                    throw OwoCtlError.timeout("timed out reading from Unix socket")
                }
                throw OwoCtlError.ioError(
                    context: "read",
                    code: code,
                    message: String(cString: Darwin.strerror(code))
                )
            }
        }
        return buffer
    }

    public func writeAll(_ data: Data) throws {
        if data.isEmpty { return }
        guard fd >= 0 else {
            throw OwoCtlError.ioError(context: "writeAll", code: EBADF, message: "socket is closed")
        }
        var written = 0
        let total = data.count
        while written < total {
            let n = data.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.write(fd, base.advanced(by: written), total - written)
            }
            if n > 0 {
                written += n
            } else if n < 0 {
                let code = errno
                if code == EINTR { continue }
                if code == EAGAIN || code == EWOULDBLOCK {
                    throw OwoCtlError.timeout("timed out writing to Unix socket")
                }
                throw OwoCtlError.ioError(
                    context: "write",
                    code: code,
                    message: String(cString: Darwin.strerror(code))
                )
            }
        }
    }

    public func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }
}

/// Hardened `0700`/`0600` `AF_UNIX` server listener verifying incoming peers via `LOCAL_PEERTOKEN`.
/// Primarily used by local integration tests and mock `owod` fixtures.
public final class UnixSocketListener: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    public let path: String

    private init(fd: Int32, path: String) {
        self.fd = fd
        self.path = path
    }

    deinit {
        close()
    }

    public static func bind(path: String) throws -> UnixSocketListener {
        try validateSocketPath(path)
        let parent = parentDirectory(of: path)
        if !parent.isEmpty {
            try ensureSocketDir(parent)
        }

        // Refuse overwriting a symlink or non-socket file; unlink stale socket if present.
        var existing = stat()
        if Darwin.lstat(path, &existing) == 0 {
            let fileType = existing.st_mode & S_IFMT
            if fileType == S_IFLNK {
                throw OwoCtlError.symlinkRefused(path)
            }
            if fileType != S_IFSOCK {
                throw OwoCtlError.invalidPath(path: path, reason: "refusing to overwrite non-socket file")
            }
            if Darwin.unlink(path) != 0 {
                let code = errno
                throw OwoCtlError.ioError(
                    context: "unlink stale socket \(path)",
                    code: code,
                    message: String(cString: Darwin.strerror(code))
                )
            }
        }

        let listenFd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        if listenFd < 0 {
            let code = errno
            throw OwoCtlError.ioError(
                context: "socket(AF_UNIX)",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }

        do {
            try setCloexec(listenFd)
            var addr = try makeUnixSockAddr(path: path)
            let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(listenFd, sockPtr, addrLen)
                }
            }
            if rc != 0 {
                let code = errno
                throw OwoCtlError.ioError(
                    context: "bind \(path)",
                    code: code,
                    message: String(cString: Darwin.strerror(code))
                )
            }
            if Darwin.chmod(path, 0o600) != 0 {
                let code = errno
                throw OwoCtlError.ioError(
                    context: "chmod 0600 \(path)",
                    code: code,
                    message: String(cString: Darwin.strerror(code))
                )
            }
            if Darwin.listen(listenFd, 16) != 0 {
                let code = errno
                throw OwoCtlError.ioError(
                    context: "listen \(path)",
                    code: code,
                    message: String(cString: Darwin.strerror(code))
                )
            }
            try verifySocketFile(path)
            return UnixSocketListener(fd: listenFd, path: path)
        } catch {
            Darwin.close(listenFd)
            _ = Darwin.unlink(path)
            throw error
        }
    }

    public func acceptVerified(timeoutMs: UInt64 = HANDSHAKE_TIMEOUT_MS) throws -> UnixSocketStream {
        lock.lock()
        let currentFd = fd
        lock.unlock()
        guard currentFd >= 0 else {
            throw OwoCtlError.ioError(context: "accept", code: EBADF, message: "listener is closed")
        }
        var clientFd: Int32 = -1
        while true {
            clientFd = Darwin.accept(currentFd, nil, nil)
            if clientFd >= 0 { break }
            let code = errno
            if code == EINTR { continue }
            throw OwoCtlError.ioError(
                context: "accept \(path)",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }
        do {
            try setCloexec(clientFd)
            try setNoSigPipe(clientFd)
            try setSocketTimeouts(clientFd, timeoutMs: timeoutMs)
            let peer = try PeerAuthenticator.verifyServerPeer(fd: clientFd)
            return UnixSocketStream(fd: clientFd, peer: peer)
        } catch {
            Darwin.close(clientFd)
            throw error
        }
    }

    public func close() {
        lock.lock()
        let currentFd = fd
        fd = -1
        lock.unlock()
        if currentFd >= 0 {
            Darwin.close(currentFd)
            var st = stat()
            if Darwin.lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK {
                _ = Darwin.unlink(path)
            }
        }
    }
}

// MARK: - Low-level Darwin Helpers

private func joinPath(_ base: String, _ child: String) -> String {
    if base.hasSuffix("/") {
        return base + child
    }
    return base + "/" + child
}

private func parentDirectory(of path: String) -> String {
    guard let idx = path.lastIndex(of: "/") else { return "" }
    if idx == path.startIndex { return "/" }
    return String(path[..<idx])
}

private func makeUnixSockAddr(path: String) throws -> sockaddr_un {
    try validateSocketPath(path)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8)
    let maxCapacity = MemoryLayout.size(ofValue: addr.sun_path)
    guard pathBytes.count < maxCapacity else {
        throw OwoCtlError.invalidPath(path: path, reason: "path exceeds sockaddr_un.sun_path buffer")
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
        rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
        for (idx, byte) in pathBytes.enumerated() {
            rawBuf[idx] = byte
        }
    }
    return addr
}

private func setCloexec(_ fd: Int32) throws {
    let flags = Darwin.fcntl(fd, F_GETFD)
    if flags < 0 {
        let code = errno
        throw OwoCtlError.ioError(
            context: "fcntl(F_GETFD)",
            code: code,
            message: String(cString: Darwin.strerror(code))
        )
    }
    if Darwin.fcntl(fd, F_SETFD, flags | FD_CLOEXEC) < 0 {
        let code = errno
        throw OwoCtlError.ioError(
            context: "fcntl(F_SETFD, FD_CLOEXEC)",
            code: code,
            message: String(cString: Darwin.strerror(code))
        )
    }
}

private func setNoSigPipe(_ fd: Int32) throws {
    var on: Int32 = 1
    let rc = withUnsafePointer(to: &on) { ptr in
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, ptr, socklen_t(MemoryLayout<Int32>.size))
    }
    if rc != 0 {
        let code = errno
        throw OwoCtlError.ioError(
            context: "setsockopt(SO_NOSIGPIPE)",
            code: code,
            message: String(cString: Darwin.strerror(code))
        )
    }
}

private func setSocketTimeouts(_ fd: Int32, timeoutMs: UInt64) throws {
    var tv = timeval(
        tv_sec: Int(timeoutMs / 1_000),
        tv_usec: __darwin_suseconds_t((timeoutMs % 1_000) * 1_000)
    )
    let len = socklen_t(MemoryLayout<timeval>.size)
    let rcvRc = withUnsafePointer(to: &tv) { ptr in
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, len)
    }
    if rcvRc != 0 {
        let code = errno
        throw OwoCtlError.ioError(
            context: "setsockopt(SO_RCVTIMEO)",
            code: code,
            message: String(cString: Darwin.strerror(code))
        )
    }
    let sndRc = withUnsafePointer(to: &tv) { ptr in
        Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, len)
    }
    if sndRc != 0 {
        let code = errno
        throw OwoCtlError.ioError(
            context: "setsockopt(SO_SNDTIMEO)",
            code: code,
            message: String(cString: Darwin.strerror(code))
        )
    }
}
