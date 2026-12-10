// Opt-in generic AXUIElement Stage-Docker (`OwOMacros dock-window` internal bundle helper) for Docked External App Sessions.
// Subscribes to OwO Mux's zero-polling `ctl/watch_stage` NDJSON stream over `control.sock` and positions
// any target macOS app window into the active center-stage rect. Zero synthetic input, zero Screen Recording, zero network.
import AppKit
import ApplicationServices
import Darwin

/// Total connect + initial write timeout when establishing the local `ctl/watch_stage` stream.
private let stageConnectTimeoutMs: Int32 = 2_000

/// Prints concise usage for the internal `dock-window` bundle helper to stdout (zero `$PATH` CLI binary).
private func printDockWindowUsage() {
    let usage = """
    Usage (internal bundle helper; zero $PATH CLI binary):
      "/Applications/OwO Macros.app/Contents/MacOS/OwOMacros" dock-window --pid <pid> --session-id <id> [--mux-socket <path>]

    Subscribes to OwO Mux's zero-polling watch-stage stream over control.sock and
    positions the target process's window into the active center-stage rect via AXUIElement.
    Requires macOS Accessibility permission; issues zero synthetic input and zero network calls.
    """
    FileHandle.standardOutput.write(Data((usage + "\n").utf8))
}

/// Emits a structured JSONL error event for `dock-window`.
private func writeStageError(_ message: String, sessionId: String? = nil) {
    owoLog(.error, target: "macros::stage_docker", event: "dock_window.error", sessionId: sessionId, fields: ["reason": message])
}

/// Checks whether `pid` is currently alive (or owned by another UID with `EPERM`).
private func isProcessAlive(_ pid: Int32) -> Bool {
    kill(pid, 0) == 0 || errno == EPERM
}

/// Connects to `socketPath` (`AF_UNIX`), verifies `getpeereid()` + `LOCAL_PEERPID` + `LOCAL_PEERTOKEN`, and writes the `ctl/watch_stage` line.
private func openWatchStageSocket(socketPath: String, sessionId: String) -> Int32? {
    guard isSafeLocalSocket(socketPath, requirePrivateParent: true) else {
        writeStageError("refusing unsafe or missing control socket at \(socketPath) (expected 0600 AF_UNIX in 0700 owner-only dir)")
        return nil
    }

    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
        writeStageError("failed to create AF_UNIX socket (errno \(errno))")
        return nil
    }

    var closeOnError = true
    defer {
        if closeOnError { _ = Darwin.close(fd) }
    }

    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    let flags = fcntl(fd, F_GETFL, 0)
    guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
        writeStageError("failed to configure non-blocking socket (errno \(errno))")
        return nil
    }

    let deadline = DispatchTime.now() + .milliseconds(Int(stageConnectTimeoutMs))
    guard let connectRC = withUnixSocketAddress(path: socketPath, { sockPtr, addrLen in
        Darwin.connect(fd, sockPtr, addrLen)
    }) else {
        writeStageError("socket path exceeds macOS sun_path limit")
        return nil
    }
    if connectRC != 0 {
        guard errno == EINPROGRESS else {
            writeStageError("couldn't connect to \(socketPath) (errno \(errno))")
            return nil
        }
        guard waitSocket(fd, events: Int16(POLLOUT), until: deadline) else {
            writeStageError("timed out connecting to \(socketPath)")
            return nil
        }
        var soError: Int32 = 0
        var soLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen) == 0, soError == 0 else {
            writeStageError("connect failed for \(socketPath) (so_error \(soError))")
            return nil
        }
    }

    if case .failure(let err) = verifyLocalUnixPeer(fd) {
        writeStageError("refusing control socket: \(err.message)")
        return nil
    }

    let requestLine = encodeWatchStageRequest(sessionId: sessionId) + "\n"
    guard writeAllBytesNonBlocking(fd: fd, data: Data(requestLine.utf8), until: deadline) else {
        writeStageError("failed writing ctl/watch_stage request")
        return nil
    }

    closeOnError = false
    return fd
}

/// Safely casts a `CFTypeRef` to `AXUIElement` only after verifying its runtime `CFTypeID`.
private func asAXUIElement(_ ref: CFTypeRef?) -> AXUIElement? {
    guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
    // SAFETY: CFGetTypeID(ref) == AXUIElementGetTypeID() proves the CoreFoundation object is an AXUIElement.
    return unsafeBitCast(ref, to: AXUIElement.self)
}

/// Thin `AXUIElement` adapter applying strictly geometry, raise, and hide operations to one macOS process.
private final class StageAXAdapter {
    private let pid: Int32
    private let appElement: AXUIElement

    init(pid: Int32) {
        self.pid = pid
        self.appElement = AXUIElementCreateApplication(pid)
    }

    /// Resolves the best target window (`AXFocusedWindow` -> `AXMainWindow` -> first standard window).
    private func resolveTargetWindow() -> AXUIElement? {
        for attribute in [kAXFocusedWindowAttribute as CFString, kAXMainWindowAttribute as CFString] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, attribute, &ref) == .success,
               let element = asAXUIElement(ref) {
                return element
            }
        }

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement],
              !windows.isEmpty else {
            return nil
        }

        for window in windows {
            var subroleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subroleRef) == .success,
               let subrole = subroleRef as? String,
               subrole == (kAXStandardWindowSubrole as String) {
                return window
            }
        }
        return windows.first
    }

    /// Returns `true` when the target window currently reports macOS native `AXFullScreen == true`.
    func isTargetWindowFullScreen() -> Bool {
        guard let window = resolveTargetWindow() else { return false }
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &ref) == .success,
              let flag = ref as? Bool else {
            return false
        }
        return flag
    }

    /// Applies one planned `StageCommand` without posting synthetic input events.
    /// Returns `false` if no target window was available or a required AX mutation failed so the caller can retry on the next event.
    @discardableResult
    func apply(_ command: StageCommand) -> Bool {
        switch command {
        case .noop:
            return true
        case .fallbackNativeFullscreen:
            owoLog(.debug, target: "macros::stage_docker", event: "dock_window.fullscreen_suppress", fields: ["pid": Int(pid)])
            return true
        case .hide:
            if let app = NSRunningApplication(processIdentifier: pid), !app.isHidden {
                if app.hide() { return true }
            }
            guard let window = resolveTargetWindow() else { return false }
            let minErr = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            if minErr != .success {
                owoLog(.warn, target: "macros::stage_docker", event: "dock_window.ax_failed", fields: ["pid": Int(pid), "op": "AXMinimized=true", "ax_error": Int(minErr.rawValue)])
                return false
            }
            return true
        case .raise:
            unhideIfNeeded()
            guard let window = resolveTargetWindow() else { return false }
            guard unminimizeIfNeeded(window) else { return false }
            let raiseErr = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            if raiseErr != .success {
                owoLog(.warn, target: "macros::stage_docker", event: "dock_window.ax_failed", fields: ["pid": Int(pid), "op": "AXRaise", "ax_error": Int(raiseErr.rawValue)])
                return false
            }
            if let app = NSRunningApplication(processIdentifier: pid), !app.activate() {
                owoLog(.warn, target: "macros::stage_docker", event: "dock_window.activate_failed", fields: ["pid": Int(pid), "op": "raise"])
            }
            return true
        case .applyFrame(let rect, let raise):
            unhideIfNeeded()
            guard let window = resolveTargetWindow() else { return false }
            guard unminimizeIfNeeded(window) else { return false }

            var origin = CGPoint(x: rect.x, y: rect.y)
            var size = CGSize(width: rect.width, height: rect.height)
            guard let posValue = AXValueCreate(.cgPoint, &origin) else {
                owoLog(.warn, target: "macros::stage_docker", event: "dock_window.ax_failed", fields: ["pid": Int(pid), "op": "AXValueCreate(.cgPoint)"])
                return false
            }
            let posErr = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posValue)
            if posErr != .success {
                owoLog(.warn, target: "macros::stage_docker", event: "dock_window.ax_failed", fields: ["pid": Int(pid), "op": "AXPosition", "ax_error": Int(posErr.rawValue)])
                return false
            }
            guard let sizeValue = AXValueCreate(.cgSize, &size) else {
                owoLog(.warn, target: "macros::stage_docker", event: "dock_window.ax_failed", fields: ["pid": Int(pid), "op": "AXValueCreate(.cgSize)"])
                return false
            }
            let sizeErr = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
            if sizeErr != .success {
                owoLog(.warn, target: "macros::stage_docker", event: "dock_window.ax_failed", fields: ["pid": Int(pid), "op": "AXSize", "ax_error": Int(sizeErr.rawValue)])
                return false
            }
            if raise {
                let raiseErr = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                if raiseErr != .success {
                    owoLog(.warn, target: "macros::stage_docker", event: "dock_window.ax_failed", fields: ["pid": Int(pid), "op": "AXRaise", "ax_error": Int(raiseErr.rawValue)])
                    return false
                }
                if let app = NSRunningApplication(processIdentifier: pid), !app.activate() {
                    owoLog(.warn, target: "macros::stage_docker", event: "dock_window.activate_failed", fields: ["pid": Int(pid), "op": "applyFrame"])
                }
            }
            return true
        }
    }

    private func unhideIfNeeded() {
        if let app = NSRunningApplication(processIdentifier: pid), app.isHidden {
            if !app.unhide() {
                owoLog(.warn, target: "macros::stage_docker", event: "dock_window.unhide_failed", fields: ["pid": Int(pid)])
            }
        }
    }

    private func unminimizeIfNeeded(_ window: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        let copyErr = AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &ref)
        if copyErr == .success, let minimized = ref as? Bool, minimized {
            let setErr = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            if setErr != .success {
                owoLog(.warn, target: "macros::stage_docker", event: "dock_window.ax_failed", fields: ["pid": Int(pid), "op": "AXMinimized=false", "ax_error": Int(setErr.rawValue)])
                return false
            }
        }
        return true
    }
}

/// Runs the internal `OwOMacros dock-window` bundle helper headlessly and returns its POSIX exit status (`0` on clean exit, non-zero on error).
func runDockWindowCLI(_ rawArgs: [String]) -> Int32 {
    if rawArgs.contains("--help") || rawArgs.contains("-h") {
        printDockWindowUsage()
        return 0
    }

    let args: DockWindowArgs
    switch parseDockWindowArgs(rawArgs) {
    case .success(let parsed):
        args = parsed
    case .failure(let error):
        writeStageError(error.description)
        return 2
    }

    guard AXIsProcessTrusted() else {
        writeStageError("Accessibility permission required; enable OwO Macros in System Settings > Privacy & Security > Accessibility")
        return 1
    }

    guard isProcessAlive(args.pid) else {
        writeStageError("target process \(args.pid) is not running")
        return 1
    }

    let socketPath = args.muxSocket.map { ($0 as NSString).expandingTildeInPath } ?? owoMuxSocketPath
    guard let sockFd = openWatchStageSocket(socketPath: socketPath, sessionId: args.sessionId) else {
        return 1
    }
    defer { _ = Darwin.close(sockFd) }

    // Ignore SIGTERM/SIGINT so kqueue EVFILT_SIGNAL delivers them synchronously for clean shutdown.
    _ = signal(SIGTERM, SIG_IGN)
    _ = signal(SIGINT, SIG_IGN)

    let kq = kqueue()
    guard kq >= 0 else {
        writeStageError("failed to initialize kqueue (errno \(errno))")
        return 1
    }
    defer { _ = Darwin.close(kq) }

    var registrations = [
        kevent(
            ident: UInt(sockFd),
            filter: Int16(EVFILT_READ),
            flags: UInt16(EV_ADD | EV_ENABLE),
            fflags: 0,
            data: 0,
            udata: nil
        ),
        kevent(
            ident: UInt(args.pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        ),
        kevent(
            ident: UInt(SIGTERM),
            filter: Int16(EVFILT_SIGNAL),
            flags: UInt16(EV_ADD | EV_ENABLE),
            fflags: 0,
            data: 0,
            udata: nil
        ),
        kevent(
            ident: UInt(SIGINT),
            filter: Int16(EVFILT_SIGNAL),
            flags: UInt16(EV_ADD | EV_ENABLE),
            fflags: 0,
            data: 0,
            udata: nil
        ),
    ]

    let regRC = kevent(kq, &registrations, Int32(registrations.count), nil, 0, nil)
    if regRC < 0 {
        if errno == ESRCH {
            return 0
        }
        writeStageError("failed to register kqueue watchers (errno \(errno))")
        return 1
    }

    let adapter = StageAXAdapter(pid: args.pid)
    var planner = StageDockerPlanner()
    var lineBuffer = Data()
    var readChunk = [UInt8](repeating: 0, count: 4096)
    var events = Array<Darwin.kevent>(repeating: Darwin.kevent(), count: 4)

    while true {
        let count = kevent(kq, nil, 0, &events, Int32(events.count), nil)
        if count < 0 {
            if errno == EINTR { continue }
            writeStageError("kqueue wait failed (errno \(errno))")
            return 1
        }

        for index in 0..<Int(count) {
            let ev = events[index]
            if ev.filter == Int16(EVFILT_SIGNAL) || ev.filter == Int16(EVFILT_PROC) {
                return 0
            }
            if ev.filter == Int16(EVFILT_READ) {
                while true {
                    let n = Darwin.read(sockFd, &readChunk, readChunk.count)
                    if n > 0 {
                        if lineBuffer.count + n > maxOwoMuxResponseBytes {
                            writeStageError("watch-stage frame exceeded \(maxOwoMuxResponseBytes) byte safety limit")
                            return 1
                        }
                        lineBuffer.append(contentsOf: readChunk[0..<n])
                        while let nl = lineBuffer.firstIndex(of: 0x0A) {
                            let lineData = lineBuffer.subdata(in: lineBuffer.startIndex..<nl)
                            lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
                            guard let line = String(data: lineData, encoding: .utf8) else {
                                owoLog(.warn, target: "macros::stage_docker", event: "dock_window.non_utf8_frame", sessionId: args.sessionId)
                                continue
                            }
                            if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                continue
                            }
                            switch parseStageEvent(line) {
                            case .success(let stageEvent):
                                let previousPlanner = planner
                                let command = planner.plan(
                                    next: stageEvent,
                                    targetWindowFullScreen: adapter.isTargetWindowFullScreen()
                                )
                                if !adapter.apply(command) {
                                    planner = previousPlanner
                                }
                            case .failure(.rpcError(let message)):
                                writeStageError("owo-mux rejected watch-stage: \(message)")
                                return 1
                            case .failure(let error):
                                owoLog(.warn, target: "macros::stage_docker", event: "dock_window.invalid_frame", sessionId: args.sessionId, fields: ["reason": error.description])
                            }
                        }
                        continue
                    }
                    if n == 0 {
                        return 0
                    }
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    writeStageError("socket read error (errno \(errno))")
                    return 1
                }
                if (ev.flags & UInt16(EV_EOF)) != 0 {
                    return 0
                }
            }
        }
    }
}
