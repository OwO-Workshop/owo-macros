import Darwin
import Foundation

// MARK: - Shared POSIX File & AF_UNIX Socket I/O (ADR-0001)

enum LocalFileError: Error, LocalizedError {
    case symlinkNotAllowed(String)
    case permissionFailed(String)
    case tempFileCreationFailed(String)
    case writeFailed(String)
    case renameFailed(String)

    var errorDescription: String? {
        switch self {
        case .symlinkNotAllowed(let path): return "refusing symlink at \(path)"
        case .permissionFailed(let path): return "failed to set 0700 permissions on \(path)"
        case .tempFileCreationFailed(let path): return "failed to create temp file in \(path)"
        case .writeFailed(let path): return "failed to write \(path)"
        case .renameFailed(let path): return "failed to atomically replace \(path)"
        }
    }
}

/// Returns true if `path` exists as a symbolic link (without following it).
func isSymlink(_ path: String) -> Bool {
    var st = stat()
    guard lstat(path, &st) == 0 else { return false }
    return (st.st_mode & S_IFMT) == S_IFLNK
}

/// Ensures `path` exists as a real non-symlink directory with strict `0700` permissions.
func ensurePrivateDirectory(_ path: String) throws {
    if isSymlink(path) { throw LocalFileError.symlinkNotAllowed(path) }
    try FileManager.default.createDirectory(
        atPath: path,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
    guard chmod(path, 0o700) == 0 else { throw LocalFileError.permissionFailed(path) }
}

/// Atomically writes `data` to `path` at mode `0600` via `mkstemp` + `fsync` + `rename`, refusing symlinks.
func writePrivateAtomicBytes(_ data: Data, to path: String, tempPrefix: String = ".owo-tmp") throws {
    let parent = (path as NSString).deletingLastPathComponent
    try ensurePrivateDirectory(parent)
    if isSymlink(path) { throw LocalFileError.symlinkNotAllowed(path) }

    var template = Array((parent + "/\(tempPrefix).XXXXXX").utf8CString)
    let fd = template.withUnsafeMutableBufferPointer { buf -> Int32 in
        guard let base = buf.baseAddress else { return -1 }
        return mkstemp(base)
    }
    guard fd >= 0 else { throw LocalFileError.tempFileCreationFailed(parent) }

    let tempPath = String(cString: template)
    var closed = false
    var renamed = false
    defer {
        if !closed { _ = Darwin.close(fd) }
        if !renamed, !tempPath.isEmpty { _ = unlink(tempPath) }
    }

    guard fchmod(fd, 0o600) == 0 else { throw LocalFileError.writeFailed(path) }
    guard writeAllBytesBlocking(fd: fd, data: data) else { throw LocalFileError.writeFailed(path) }
    _ = fsync(fd)
    _ = Darwin.close(fd)
    closed = true

    guard rename(tempPath, path) == 0 else { throw LocalFileError.renameFailed(path) }
    renamed = true
}

/// Atomically writes UTF-8 `content` to `path` at mode `0600`, refusing symlinks.
func writePrivateFile(_ content: String, to path: String) throws {
    try writePrivateAtomicBytes(Data(content.utf8), to: path, tempPrefix: ".owo-tmp")
}

/// Result of reading a bounded regular non-symlink file via `O_NOFOLLOW`.
enum NoFollowFileRead {
    case missing
    case loaded(Data)
    case unusable(String)
}

/// Reads a bounded regular non-symlink file directly from an `O_NOFOLLOW | O_CLOEXEC` descriptor.
/// When `requirePrivateFile` is `true`, verifies `st_uid == geteuid()` and mode `0600` (no group/other bits).
func readBoundedNoFollowData(
    at path: String,
    displayPath: String,
    maxBytes: Int,
    requirePrivateFile: Bool = false
) -> NoFollowFileRead {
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
    if requirePrivateFile {
        guard st.st_uid == geteuid(), (st.st_mode & 0o077) == 0 else {
            return .unusable("\(displayPath) must be owned by current user with mode 0600")
        }
    }
    guard st.st_size >= 0, Int(st.st_size) <= maxBytes else {
        return .unusable("\(displayPath) exceeds the \(maxBytes) byte safety limit")
    }

    var data = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let remaining = (maxBytes + 1) - data.count
        if remaining <= 0 {
            return .unusable("\(displayPath) exceeds the \(maxBytes) byte safety limit")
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
    guard data.count <= maxBytes else {
        return .unusable("\(displayPath) exceeds the \(maxBytes) byte safety limit")
    }
    return .loaded(data)
}

/// Builds a `sockaddr_un` for `path` and invokes `body` with a rebound `sockaddr` pointer and length.
/// Returns `nil` if `path` exceeds `sun_path` capacity.
func withUnixSocketAddress(
    path: String,
    _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32
) -> Int32? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8CString)
    let cap = MemoryLayout.size(ofValue: addr.sun_path)
    guard pathBytes.count <= cap else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { dst in
        for (idx, b) in pathBytes.enumerated() {
            dst[idx] = UInt8(bitPattern: b)
        }
    }
    let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
    return withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            body(sockPtr, addrLen)
        }
    }
}

/// Sets a `SOL_SOCKET` `timeval` timeout option (`SO_RCVTIMEO` or `SO_SNDTIMEO`) in whole seconds.
@discardableResult
func setSocketTimeout(_ fd: Int32, option: Int32, seconds: Int) -> Bool {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    return withUnsafePointer(to: &tv) { ptr in
        setsockopt(fd, SOL_SOCKET, option, ptr, socklen_t(MemoryLayout<timeval>.size)) == 0
    }
}

/// Returns remaining whole milliseconds until `deadline` (clamped to `0...Int32.max`).
func remainingMs(until deadline: DispatchTime) -> Int32 {
    let now = DispatchTime.now().uptimeNanoseconds
    let end = deadline.uptimeNanoseconds
    if now >= end { return 0 }
    let diffMs = (end - now) / 1_000_000
    return Int32(min(diffMs, UInt64(Int32.max)))
}

/// Polls `fd` for `events` until `deadline`, retrying on `EINTR`.
func waitSocket(_ fd: Int32, events: Int16, until deadline: DispatchTime) -> Bool {
    var pfd = pollfd(fd: fd, events: events, revents: 0)
    while true {
        let timeout = remainingMs(until: deadline)
        guard timeout > 0 else { return false }
        let rc = Darwin.poll(&pfd, 1, timeout)
        if rc > 0 {
            return (pfd.revents & (events | Int16(POLLHUP))) != 0 && (pfd.revents & Int16(POLLERR | POLLNVAL)) == 0
        }
        if rc < 0 && errno == EINTR { continue }
        return false
    }
}

/// Writes all bytes of `data` to blocking descriptor `fd`, retrying on `EINTR`.
func writeAllBytesBlocking(fd: Int32, data: Data) -> Bool {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return true }
        var sent = 0
        while sent < data.count {
            let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
            if n > 0 {
                sent += n
                continue
            }
            if n < 0 && errno == EINTR { continue }
            return false
        }
        return true
    }
}

/// Writes all bytes of `data` to non-blocking descriptor `fd` before `deadline`.
func writeAllBytesNonBlocking(fd: Int32, data: Data, until deadline: DispatchTime) -> Bool {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return true }
        var sent = 0
        while sent < data.count {
            let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
            if n > 0 {
                sent += n
                continue
            }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                guard waitSocket(fd, events: Int16(POLLOUT), until: deadline) else { return false }
                continue
            }
            return false
        }
        return true
    }
}
