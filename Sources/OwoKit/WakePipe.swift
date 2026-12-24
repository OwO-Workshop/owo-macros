import Darwin
import Foundation
import OwoCtlSwift

/// Non-blocking POSIX self-pipe (`FD_CLOEXEC`, `O_NONBLOCK`, `F_SETNOSIGPIPE`) used to wake
/// `0 Hz` `Darwin.poll(2)` daemon loops immediately from background input, watcher, or UI threads.
public final class WakePipe: @unchecked Sendable {
    private let lock = NSLock()
    private var readFD: Int32
    private var writeFD: Int32

    public init() throws {
        var fds: [Int32] = [-1, -1]
        if Darwin.pipe(&fds) != 0 {
            let code = errno
            throw OwoCtlError.ioError(
                context: "pipe(WakePipe)",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }
        do {
            try Self.configure(fd: fds[0], noSigPipe: false)
            try Self.configure(fd: fds[1], noSigPipe: true)
        } catch {
            _ = Darwin.close(fds[0])
            _ = Darwin.close(fds[1])
            throw error
        }
        self.readFD = fds[0]
        self.writeFD = fds[1]
    }

    deinit {
        close()
    }

    /// Underlying read-end descriptor for external `poll(2)` sets (`-1` when closed).
    public var readFileDescriptor: Int32 {
        lock.withLock { readFD }
    }

    internal var writeFileDescriptor: Int32 {
        lock.withLock { writeFD }
    }

    /// Writes a single non-blocking wake byte; full-pipe `EAGAIN` coalesces naturally.
    public func signal() {
        lock.lock()
        defer { lock.unlock() }
        guard writeFD >= 0 else { return }
        var byte: UInt8 = 1
        while true {
            let n = Darwin.write(writeFD, &byte, 1)
            if n < 0 && errno == EINTR { continue }
            break
        }
    }

    /// Drains all coalesced wake bytes without blocking.
    public func drain() {
        lock.lock()
        defer { lock.unlock() }
        guard readFD >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 64)
        while true {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(readFD, base, raw.count)
            }
            if n > 0 { continue }
            if n < 0 && errno == EINTR { continue }
            break
        }
    }

    /// Closes both ends of the self-pipe. Idempotent and thread-safe.
    public func close() {
        let (w, r): (Int32, Int32) = lock.withLock {
            let pair = (writeFD, readFD)
            writeFD = -1
            readFD = -1
            return pair
        }
        if w >= 0 { _ = Darwin.close(w) }
        if r >= 0 { _ = Darwin.close(r) }
    }

    private static func configure(fd: Int32, noSigPipe: Bool) throws {
        let fdFlags = Darwin.fcntl(fd, F_GETFD)
        if fdFlags < 0 || Darwin.fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC) < 0 {
            let code = errno
            throw OwoCtlError.ioError(
                context: "fcntl(WakePipe, FD_CLOEXEC)",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }
        let statusFlags = Darwin.fcntl(fd, F_GETFL)
        if statusFlags < 0 || Darwin.fcntl(fd, F_SETFL, statusFlags | O_NONBLOCK) < 0 {
            let code = errno
            throw OwoCtlError.ioError(
                context: "fcntl(WakePipe, O_NONBLOCK)",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }
        if noSigPipe && Darwin.fcntl(fd, F_SETNOSIGPIPE, 1) < 0 {
            let code = errno
            throw OwoCtlError.ioError(
                context: "fcntl(WakePipe, F_SETNOSIGPIPE)",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }
    }
}

/// Outcome of a `0 Hz` `Darwin.poll(2)` wait across an optional socket descriptor and a `WakePipe`.
public enum WakePollOutcome: Sendable, Equatable {
    /// The monitored socket descriptor has incoming data, EOF, or an error condition ready.
    case socketReadable
    /// The `WakePipe` received a wake signal.
    case woken
    /// Both the monitored socket descriptor and the `WakePipe` became ready together.
    case socketReadableAndWoken
    /// The bounded poll timeout elapsed with no events.
    case timedOut
}

/// Blocks inside a single `Darwin.poll(2)` call (`timeoutMs < 0` sleeps indefinitely at `0 Hz`)
/// across an optional `socketFD`, a required `wakePipe`, and an optional `closeFD` shutdown pipe.
public func pollSocketOrWake(
    socketFD: Int32?,
    wakePipe: WakePipe,
    closeFD: Int32? = nil,
    timeoutMs: Int32 = -1,
    drainWakePipe: Bool = true
) throws -> WakePollOutcome {
    let wakeFD = wakePipe.readFileDescriptor
    guard wakeFD >= 0 else {
        throw OwoCtlError.ioError(context: "poll(wakePipe)", code: EBADF, message: "wake pipe is closed")
    }
    if let socketFD, socketFD < 0 {
        throw OwoCtlError.ioError(context: "poll", code: EBADF, message: "socket is closed")
    }

    var pfds: [pollfd] = []
    pfds.reserveCapacity(3)

    let socketIdx: Int?
    if let socketFD {
        socketIdx = pfds.count
        pfds.append(pollfd(fd: socketFD, events: Int16(POLLIN), revents: 0))
    } else {
        socketIdx = nil
    }

    let wakeIdx = pfds.count
    pfds.append(pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0))

    let closeIdx: Int?
    if let closeFD, closeFD >= 0 {
        closeIdx = pfds.count
        pfds.append(pollfd(fd: closeFD, events: Int16(POLLIN), revents: 0))
    } else {
        closeIdx = nil
    }

    let deadlineNs: UInt64?
    if timeoutMs > 0 {
        let nowNs = Darwin.clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let deltaNs = UInt64(timeoutMs) &* 1_000_000
        let (sum, overflow) = nowNs.addingReportingOverflow(deltaNs)
        deadlineNs = overflow ? UInt64.max : sum
    } else {
        deadlineNs = nil
    }
    var remainingMs: Int32 = timeoutMs < 0 ? -1 : timeoutMs

    while true {
        for i in pfds.indices {
            pfds[i].revents = 0
        }
        let rc = pfds.withUnsafeMutableBufferPointer { buf in
            Darwin.poll(buf.baseAddress, nfds_t(buf.count), remainingMs)
        }
        if rc < 0 {
            let code = errno
            if code == EINTR {
                if let deadlineNs {
                    let nowNs = Darwin.clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    if nowNs >= deadlineNs {
                        return .timedOut
                    }
                    let remMs = (deadlineNs - nowNs + 999_999) / 1_000_000
                    remainingMs = Int32(min(remMs, UInt64(Int32.max)))
                }
                continue
            }
            throw OwoCtlError.ioError(
                context: "poll",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }
        if rc == 0 {
            return .timedOut
        }

        if let closeIdx, (pfds[closeIdx].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
            throw OwoCtlError.ioError(context: "poll", code: EBADF, message: "socket is closed")
        }

        let wakeRevents = pfds[wakeIdx].revents
        let wakeReady = (wakeRevents & Int16(POLLIN)) != 0
        if wakeReady && drainWakePipe {
            wakePipe.drain()
        }
        if (wakeRevents & Int16(POLLNVAL | POLLERR | POLLHUP)) != 0 {
            throw OwoCtlError.ioError(context: "poll(wakePipe)", code: EBADF, message: "wake pipe closed")
        }

        let sockReady: Bool
        if let socketIdx {
            let sockRevents = pfds[socketIdx].revents
            if (sockRevents & Int16(POLLNVAL)) != 0 {
                throw OwoCtlError.ioError(context: "poll", code: EBADF, message: "invalid socket descriptor")
            }
            sockReady = (sockRevents & Int16(POLLIN | POLLHUP | POLLERR)) != 0
        } else {
            sockReady = false
        }

        switch (sockReady, wakeReady) {
        case (true, true): return .socketReadableAndWoken
        case (true, false): return .socketReadable
        case (false, true): return .woken
        case (false, false): return .timedOut
        }
    }
}

/// Waits at `0 Hz` (`timeoutMs < 0` sleeps indefinitely) for either the next `owo-ctl` `WireFrame`
/// on `client` or a wakeup signal on `wakePipe`.
///
/// Returns the next decoded `WireFrame` when the client has buffered frames or the socket is readable,
/// or `nil` if woken by `wakePipe` or if `timeoutMs >= 0` elapsed without incoming socket data.
public func waitForFrameOrWake(
    client: OwoCtlClient<UnixSocketStream>,
    wakePipe: WakePipe,
    closeFD: Int32? = nil,
    timeoutMs: Int32 = -1,
    drainWakePipe: Bool = true
) throws -> WireFrame? {
    if client.hasBufferedIncoming {
        return try client.nextWireFrame()
    }
    let outcome = try pollSocketOrWake(
        socketFD: client.socketFileDescriptor,
        wakePipe: wakePipe,
        closeFD: closeFD,
        timeoutMs: timeoutMs,
        drainWakePipe: drainWakePipe
    )
    switch outcome {
    case .socketReadable, .socketReadableAndWoken:
        return try client.nextWireFrame()
    case .woken, .timedOut:
        return nil
    }
}
