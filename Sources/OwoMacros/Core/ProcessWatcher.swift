import Darwin
import Foundation
import OwoCtlSwift

/// Seam for observing target process exit (`EVFILT_PROC` / `NOTE_EXIT`) so `macro_layers[]`
/// auto-pop immediately when an owning daemon exits (`CHARTER.md` §6, §10.5).
public protocol ProcessExitWatcher: AnyObject {
    func watch(pid: Int32, onExit: @escaping @Sendable (Int32) -> Void) throws
    func unwatch(pid: Int32)
    func stop()
}

/// Real Darwin `kqueue` + `EVFILT_PROC` (`NOTE_EXIT`) watcher with zero polling and clean shutdown.
public final class KqueueProcessWatcher: ProcessExitWatcher, @unchecked Sendable {
    private let kqFd: Int32
    private let wakeReadFd: Int32
    private let wakeWriteFd: Int32
    private let lock = NSLock()
    private var callbacks: [Int32: @Sendable (Int32) -> Void] = [:]
    private var stopped = false
    private var workerThread: Thread?

    public init() throws {
        let kq = Darwin.kqueue()
        if kq < 0 {
            let code = errno
            throw OwoCtlError.ioError(
                context: "kqueue()",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }
        _ = Darwin.fcntl(kq, F_SETFD, FD_CLOEXEC)

        var pipeFds: [Int32] = [-1, -1]
        if Darwin.pipe(&pipeFds) != 0 {
            let code = errno
            Darwin.close(kq)
            throw OwoCtlError.ioError(
                context: "pipe() for kqueue wakeup",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }
        _ = Darwin.fcntl(pipeFds[0], F_SETFD, FD_CLOEXEC)
        _ = Darwin.fcntl(pipeFds[1], F_SETFD, FD_CLOEXEC)

        var wakeEvent = kevent64_s(
            ident: UInt64(pipeFds[0]),
            filter: Int16(EVFILT_READ),
            flags: UInt16(EV_ADD | EV_ENABLE),
            fflags: 0,
            data: 0,
            udata: 0,
            ext: (0, 0)
        )
        let rc = Darwin.kevent64(kq, &wakeEvent, 1, nil, 0, 0, nil)
        if rc < 0 {
            let code = errno
            Darwin.close(pipeFds[0])
            Darwin.close(pipeFds[1])
            Darwin.close(kq)
            throw OwoCtlError.ioError(
                context: "kevent(EVFILT_READ wakeup)",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }

        self.kqFd = kq
        self.wakeReadFd = pipeFds[0]
        self.wakeWriteFd = pipeFds[1]

        let thread = Thread { [weak self] in
            self?.runLoop()
        }
        thread.name = "owo-macros.kqueue-proc-watcher"
        self.workerThread = thread
        thread.start()
    }

    deinit {
        stop()
    }

    public func watch(pid: Int32, onExit: @escaping @Sendable (Int32) -> Void) throws {
        guard pid > 0 else {
            throw OwoCtlError.invalidParams("EVFILT_PROC pid must be > 0, got \(pid)")
        }

        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        callbacks[pid] = onExit
        lock.unlock()

        var procEvent = kevent64_s(
            ident: UInt64(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: 0,
            ext: (0, 0)
        )
        let rc = Darwin.kevent64(kqFd, &procEvent, 1, nil, 0, 0, nil)
        if rc < 0 {
            let code = errno
            if code == ESRCH {
                // Target process already exited before kevent registration: fire immediately.
                lock.lock()
                let cb = callbacks.removeValue(forKey: pid)
                lock.unlock()
                cb?(pid)
                return
            }
            lock.lock()
            callbacks.removeValue(forKey: pid)
            lock.unlock()
            throw OwoCtlError.ioError(
                context: "kevent(EVFILT_PROC pid=\(pid))",
                code: code,
                message: String(cString: Darwin.strerror(code))
            )
        }
    }

    public func unwatch(pid: Int32) {
        lock.lock()
        let existed = callbacks.removeValue(forKey: pid) != nil
        let isStopped = stopped
        lock.unlock()

        guard existed && !isStopped else { return }
        var delEvent = kevent64_s(
            ident: UInt64(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_DELETE),
            fflags: 0,
            data: 0,
            udata: 0,
            ext: (0, 0)
        )
        _ = Darwin.kevent64(kqFd, &delEvent, 1, nil, 0, 0, nil)
    }

    public func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        callbacks.removeAll()
        lock.unlock()

        var byte: UInt8 = 1
        _ = Darwin.write(wakeWriteFd, &byte, 1)

        // Wait briefly for the worker thread to exit cleanly before closing descriptors.
        let deadline = Date().addingTimeInterval(1.0)
        while let thread = workerThread, !thread.isFinished, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        workerThread = nil

        Darwin.close(wakeWriteFd)
        Darwin.close(wakeReadFd)
        Darwin.close(kqFd)
    }

    private func runLoop() {
        var events = [kevent64_s](repeating: kevent64_s(), count: 16)
        while true {
            let count = Darwin.kevent64(kqFd, nil, 0, &events, Int32(events.count), 0, nil)
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            for idx in 0..<Int(count) {
                let ev = events[idx]
                if ev.filter == Int16(EVFILT_READ) && Int32(ev.ident) == wakeReadFd {
                    return
                }
                if ev.filter == Int16(EVFILT_PROC) && (ev.fflags & UInt32(NOTE_EXIT)) != 0 {
                    let exitedPid = Int32(ev.ident)
                    lock.lock()
                    let cb = callbacks.removeValue(forKey: exitedPid)
                    lock.unlock()
                    cb?(exitedPid)
                }
            }
        }
    }
}
