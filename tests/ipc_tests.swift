// Loopback AF_UNIX integration tests for ControlSocketServer, OwoCtlClient, isSafeLocalSocket, and verifyLocalUnixPeer.
// Compiled and executed via `./install.sh test`.
import Darwin
import Foundation

// MARK: - Minimal Host Hooks Required by src/rpc_server.swift

let owoFolder = NSString(string: "~/.config/owo").expandingTildeInPath
var macrosFile = owoFolder + "/macros.toml"
var owoCtlClient: OwoCtlClient?
var testMacrosConfig = MacrosConfig.default
var testUseDiskConfig = false
var testConfigWarning: String? = nil
var testRegisteredHotkeyCount = 0
var testReloadCallCount = 0
var testHopHandler: (() -> MacrosHopOutcome)? = nil

enum ConfigFileRead: Equatable {
    case missing
    case loaded(String)
    case unusable(String)
}

func loadConfigFromDisk(prefetchedToml: ConfigFileRead? = nil) -> (config: MacrosConfig, warning: String?, fileState: ConfigFileRead) {
    if !testUseDiskConfig {
        return (testMacrosConfig, testConfigWarning, .missing)
    }
    var st = stat()
    if lstat(macrosFile, &st) == 0 {
        if (st.st_mode & S_IFMT) == S_IFLNK {
            return (testMacrosConfig, "refusing symlink at \(macrosDisplayPath)", .unusable("symlink"))
        }
    } else if errno == ENOENT {
        return (.default, nil, .missing)
    }
    guard let raw = try? String(contentsOfFile: macrosFile, encoding: .utf8) else {
        return (testMacrosConfig, "couldn't read \(macrosDisplayPath)", .unusable("unreadable"))
    }
    switch parseMacrosToml(raw) {
    case .success(let cfg):
        return (cfg, nil, .loaded(raw))
    case .failure(let err):
        return (testMacrosConfig, err.description, .loaded(raw))
    }
}

func currentRegisteredHotkeyCount() -> Int { testRegisteredHotkeyCount }
func openApprovalUI() {}
func reloadConfigIfChanged(prefetchedToml: ConfigFileRead? = nil) {
    testReloadCallCount += 1
    if testUseDiskConfig {
        let loaded = loadConfigFromDisk(prefetchedToml: prefetchedToml)
        testConfigWarning = loaded.warning
        if loaded.warning == nil {
            testMacrosConfig = loaded.config
            testRegisteredHotkeyCount = resolveCarbonHotkeys(loaded.config)?.count ?? 0
        }
    }
}
func executeApprovedMacroAction(slot: MacroSlot, action: MacroAction) {}
func performHopFromRpc() -> MacrosHopOutcome {
    if let handler = testHopHandler {
        return handler()
    }
    let loaded = loadConfigFromDisk()
    if let warn = loaded.warning {
        return MacrosHopOutcome(status: "noop", route: "none", action: "nothing", targetApp: nil, sessionId: nil, reason: warn)
    }
    if !loaded.config.enabled {
        return MacrosHopOutcome(status: "noop", route: "none", action: "nothing", targetApp: nil, sessionId: nil, reason: "macros are disabled in macros.toml")
    }
    if let first = loaded.config.fallbackTerminals.first {
        return MacrosHopOutcome(status: "ok", route: "fallback_terminal", action: "activate", targetApp: first.bundleID, sessionId: nil, reason: nil)
    }
    return MacrosHopOutcome(status: "noop", route: "none", action: "nothing", targetApp: nil, sessionId: nil, reason: "no fallback terminals")
}
func reloadConfigFromRpc() -> MacrosReloadOutcome {
    reloadConfigIfChanged()
    let loaded = loadConfigFromDisk()
    return MacrosReloadOutcome(config: loaded.config, configWarning: loaded.warning, registeredHotkeyCount: currentRegisteredHotkeyCount())
}

// MARK: - Test Harness

var passed = 0
var failed = 0

func check(_ cond: @autoclosure () -> Bool, _ msg: String, file: StaticString = #file, line: UInt = #line) {
    if cond() {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [\(file):\(line)]: \(msg)\n", stderr)
    }
}

func waitUntil(timeoutSecs: Double = 2.0, _ predicate: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSecs)
    while Date() < deadline {
        if predicate() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return predicate()
}

func makePrivateTempDir(base: String, prefix: String) -> String? {
    var template = Array((base + "/\(prefix).XXXXXX").utf8CString)
    let created: String? = template.withUnsafeMutableBufferPointer { buf in
        guard let ptr = buf.baseAddress, mkdtemp(ptr) != nil else { return nil }
        return String(cString: ptr)
    }
    guard let dir = created else { return nil }
    guard chmod(dir, 0o700) == 0 else {
        try? FileManager.default.removeItem(atPath: dir)
        return nil
    }
    return dir
}

func bindUnixListener(at path: String, mode: mode_t = 0o600) -> Int32? {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8CString)
    let cap = MemoryLayout.size(ofValue: addr.sun_path)
    guard pathBytes.count <= cap else {
        _ = Darwin.close(fd)
        return nil
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { dst in
        pathBytes.withUnsafeBytes { src in dst.copyMemory(from: src) }
    }
    let prevUmask = (mode == 0o600) ? Darwin.umask(0o077) : nil
    let bindRc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if let prevUmask { _ = Darwin.umask(prevUmask) }
    guard bindRc == 0, chmod(path, mode) == 0, Darwin.listen(fd, 8) == 0 else {
        _ = Darwin.close(fd)
        _ = unlink(path)
        return nil
    }
    return fd
}

func connectUnixSocket(at path: String) -> Int32? {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    _ = withUnsafePointer(to: &timeout) { ptr in
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
    }
    _ = withUnsafePointer(to: &timeout) { ptr in
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
    }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8CString)
    let cap = MemoryLayout.size(ofValue: addr.sun_path)
    guard pathBytes.count <= cap else {
        _ = Darwin.close(fd)
        return nil
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { dst in
        pathBytes.withUnsafeBytes { src in dst.copyMemory(from: src) }
    }
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard rc == 0 else {
        _ = Darwin.close(fd)
        return nil
    }
    return fd
}

func writeAll(fd: Int32, data: Data) -> Bool {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return true }
        var sent = 0
        while sent < data.count {
            let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
            if n > 0 { sent += n; continue }
            if n < 0 && errno == EINTR { continue }
            return false
        }
        return true
    }
}

func readLine(fd: Int32, maxBytes: Int = 65_536) -> Data? {
    var out = Data()
    var byte: UInt8 = 0
    while out.count < maxBytes {
        let n = Darwin.read(fd, &byte, 1)
        if n == 1 {
            if byte == 0x0A { return out }
            out.append(byte)
            continue
        }
        if n == 0 { return out.isEmpty ? nil : out }
        if errno == EINTR { continue }
        return nil
    }
    return nil
}

func readExact(fd: Int32, count: Int) -> Data? {
    guard count > 0 else { return Data() }
    var data = Data(count: count)
    var offset = 0
    while offset < count {
        let n: ssize_t = data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.read(fd, base.advanced(by: offset), count - offset)
        }
        if n > 0 { offset += n; continue }
        if n == 0 { return nil }
        if errno == EINTR { continue }
        return nil
    }
    return data
}

func readCtlFrame(fd: Int32) -> [String: Any]? {
    guard let header = readExact(fd: fd, count: 4) else { return nil }
    guard case .success(let len) = decodeOwoCtlFrameHeader(header, maxFrameBytes: owoCtlMaxFrameBytes) else {
        return nil
    }
    guard let payload = readExact(fd: fd, count: len) else { return nil }
    guard case .success(let env) = decodeOwoCtlPayload(payload) else { return nil }
    return env
}

func sendCtlFrame(fd: Int32, envelope: [String: Any]) -> Bool {
    guard case .success(let frame) = encodeOwoCtlFrame(envelope) else { return false }
    return writeAll(fd: fd, data: frame)
}

@main
enum IpcTests {
    static func main() {
        _ = signal(SIGPIPE, SIG_IGN)

        let rawBase = CommandLine.arguments.count > 1
            ? CommandLine.arguments[1]
            : (ProcessInfo.processInfo.environment["TMPDIR"] ?? "")
        let baseDir = rawBase.hasSuffix("/") ? String(rawBase.dropLast()) : rawBase
        guard !baseDir.isEmpty else {
            fputs("FAIL: temp directory argument or TMPDIR is required\n", stderr)
            exit(1)
        }
        guard baseDir.utf8.count <= 80 else {
            fputs("FAIL: temp dir '\(baseDir)' is too long for 104-byte macOS sun_path (\(baseDir.utf8.count) bytes)\n", stderr)
            exit(1)
        }

        // Redirect shared JSONL logger into the test temp dir so IPC tests never write to ~/Library/Logs/OwO/macros.jsonl.
        let ipcLogDir = baseDir + "/logs"
        OwoLogger.shared = OwoLogger(service: "macros", logDir: ipcLogDir, config: .default, envRaw: nil)

        // 1. isSafeLocalSocket
        do {
            guard let dir = makePrivateTempDir(base: baseDir, prefix: "is") else {
                fputs("FAIL: failed to create temp dir for isSafeLocalSocket tests\n", stderr)
                exit(1)
            }
            defer { try? FileManager.default.removeItem(atPath: dir) }

            let missingSock = dir + "/m.sock"
            check(!isSafeLocalSocket(missingSock, requirePrivateParent: true), "missing socket rejected")

            let regularFile = dir + "/reg"
            FileManager.default.createFile(atPath: regularFile, contents: Data(), attributes: [.posixPermissions: 0o600])
            check(!isSafeLocalSocket(regularFile, requirePrivateParent: true), "regular file rejected")

            let sockPath = dir + "/s.sock"
            guard let listenFd = bindUnixListener(at: sockPath, mode: 0o600) else {
                fputs("FAIL: failed to bind listener at \(sockPath)\n", stderr)
                exit(1)
            }
            defer { _ = Darwin.close(listenFd) }

            check(isSafeLocalSocket(sockPath, requirePrivateParent: true), "0600 socket in 0700 parent accepted")

            let linkPath = dir + "/l.sock"
            check(symlink(sockPath, linkPath) == 0, "created symlink for test")
            check(!isSafeLocalSocket(linkPath, requirePrivateParent: true), "symlink socket rejected")

            check(chmod(sockPath, 0o644) == 0, "chmod 0644 succeeded")
            check(!isSafeLocalSocket(sockPath, requirePrivateParent: true), "0644 socket rejected")
            check(chmod(sockPath, 0o600) == 0, "restored 0600")

            check(chmod(dir, 0o755) == 0, "chmod parent 0755 succeeded")
            check(!isSafeLocalSocket(sockPath, requirePrivateParent: true), "0755 parent rejected when requirePrivateParent=true")
            check(isSafeLocalSocket(sockPath, requirePrivateParent: false), "0755 parent accepted when requirePrivateParent=false")
            check(chmod(dir, 0o700) == 0, "restored parent 0700")
        }

        // 2. verifyLocalUnixPeer
        do {
            var fds: [Int32] = [-1, -1]
            check(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0, "socketpair(AF_UNIX) succeeded")
            defer {
                if fds[0] >= 0 { _ = Darwin.close(fds[0]) }
                if fds[1] >= 0 { _ = Darwin.close(fds[1]) }
            }
            switch verifyLocalUnixPeer(fds[0]) {
            case .success(let peer):
                check(peer.pid == getpid(), "verifyLocalUnixPeer returned current pid")
            case .failure(let err):
                check(false, "verifyLocalUnixPeer unexpectedly failed on socketpair: \(err.message)")
            }

            let unconnected = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            check(unconnected >= 0, "created unconnected AF_UNIX socket")
            defer { if unconnected >= 0 { _ = Darwin.close(unconnected) } }
            if case .failure = verifyLocalUnixPeer(unconnected) {
                check(true, "verifyLocalUnixPeer rejected unconnected socket")
            } else {
                check(false, "verifyLocalUnixPeer should reject unconnected socket")
            }

            if case .failure = verifyLocalUnixPeer(-1) {
                check(true, "verifyLocalUnixPeer rejected invalid fd -1")
            } else {
                check(false, "verifyLocalUnixPeer should reject invalid fd -1")
            }

            switch verifyOwodPeer(fds[0]) {
            case .success(let peer):
                check(peer.pid == getpid(), "verifyOwodPeer returned current pid on same-euid socketpair")
            case .failure(let err):
                check(false, "verifyOwodPeer unexpectedly failed on socketpair: \(err.message)")
            }

            if case .failure = verifyOwodPeer(unconnected) {
                check(true, "verifyOwodPeer rejected unconnected socket")
            } else {
                check(false, "verifyOwodPeer should reject unconnected socket")
            }

            if case .failure = verifyOwodPeer(-1) {
                check(true, "verifyOwodPeer rejected invalid fd -1")
            } else {
                check(false, "verifyOwodPeer should reject invalid fd -1")
            }
        }

        // 3. ControlSocketServer loopback AF_UNIX integration
        do {
            guard let dir = makePrivateTempDir(base: baseDir, prefix: "cs") else {
                fputs("FAIL: failed to create temp dir for ControlSocketServer tests\n", stderr)
                exit(1)
            }
            defer { try? FileManager.default.removeItem(atPath: dir) }

            // Error path: refuse symlink parent directory
            let symParent = dir + "/sp"
            check(symlink(dir, symParent) == 0, "created symlink parent for ControlSocketServer test")
            let badParentServer = ControlSocketServer(socketPath: symParent + "/c.sock", version: "0.1.0-test")
            check(!badParentServer.start(), "ControlSocketServer refuses symlink parent directory")

            // Error path: refuse regular file at socket path
            let regPath = dir + "/r.sock"
            FileManager.default.createFile(atPath: regPath, contents: Data())
            let badRegServer = ControlSocketServer(socketPath: regPath, version: "0.1.0-test")
            check(!badRegServer.start(), "ControlSocketServer refuses non-socket file")

            // Error path: refuse symlink at socket path
            let symPath = dir + "/sym.sock"
            check(symlink(regPath, symPath) == 0, "created symlink for ControlSocketServer test")
            let badSymServer = ControlSocketServer(socketPath: symPath, version: "0.1.0-test")
            check(!badSymServer.start(), "ControlSocketServer refuses symlink socket path")

            // Happy path: start server, verify peer, run JSON-RPC round-trips and error paths
            let sockPath = dir + "/c.sock"
            let server = ControlSocketServer(socketPath: sockPath, version: "0.1.0-test")
            check(server.start(), "ControlSocketServer started on private temp socket")
            defer { server.stop() }

            check(isSafeLocalSocket(sockPath, requirePrivateParent: true), "ControlSocketServer bound 0600 socket in 0700 dir")

            guard let clientFd = connectUnixSocket(at: sockPath) else {
                fputs("FAIL: failed to connect to ControlSocketServer at \(sockPath)\n", stderr)
                exit(1)
            }
            defer { _ = Darwin.close(clientFd) }

            if case .success(let peer) = verifyLocalUnixPeer(clientFd) {
                check(peer.pid == getpid(), "client verified ControlSocketServer peer pid")
            } else {
                check(false, "client failed verifyLocalUnixPeer against ControlSocketServer")
            }

            // 3a. ping round-trip
            let pingReq = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n".utf8)
            check(writeAll(fd: clientFd, data: pingReq), "wrote ping request")
            if let replyData = readLine(fd: clientFd),
               let replyObj = (try? JSONSerialization.jsonObject(with: replyData)) as? [String: Any],
               let result = replyObj["result"] as? [String: Any] {
                check(jsonStrictInt64(replyObj["id"]) == 1, "ping response id == 1")
                check(jsonStrictBool(result["ok"]) == true, "ping response ok == true")
                check((result["version"] as? String) == "0.1.0-test", "ping response version matches")
            } else {
                check(false, "failed to parse ping response")
            }

            // 3b. service/describe round-trip
            let descReq = Data("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"service/describe\"}\n".utf8)
            check(writeAll(fd: clientFd, data: descReq), "wrote service/describe request")
            if let replyData = readLine(fd: clientFd),
               let replyObj = (try? JSONSerialization.jsonObject(with: replyData)) as? [String: Any],
               let result = replyObj["result"] as? [String: Any] {
                check(jsonStrictInt64(replyObj["id"]) == 2, "service/describe response id == 2")
                check((result["service"] as? String) == "macros", "service/describe reports service=macros")
            } else {
                check(false, "failed to parse service/describe response")
            }

            // 3c. Malformed JSON error path (-32700)
            check(writeAll(fd: clientFd, data: Data("not-json\n".utf8)), "wrote malformed JSON")
            if let replyData = readLine(fd: clientFd),
               let replyObj = (try? JSONSerialization.jsonObject(with: replyData)) as? [String: Any],
               let errObj = replyObj["error"] as? [String: Any] {
                check(jsonStrictInt64(errObj["code"]) == -32700, "malformed JSON returns -32700")
            } else {
                check(false, "failed to parse malformed JSON error response")
            }

            // 3d. Unknown method error path (-32601)
            let badMethodReq = Data("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"unknown/method\"}\n".utf8)
            check(writeAll(fd: clientFd, data: badMethodReq), "wrote unknown method request")
            if let replyData = readLine(fd: clientFd),
               let replyObj = (try? JSONSerialization.jsonObject(with: replyData)) as? [String: Any],
               let errObj = replyObj["error"] as? [String: Any] {
                check(jsonStrictInt64(replyObj["id"]) == 3, "unknown method error preserves id == 3")
                check(jsonStrictInt64(errObj["code"]) == -32601, "unknown method returns -32601")
            } else {
                check(false, "failed to parse unknown method error response")
            }

            // 3e. Oversized frame error path (-32700)
            guard let oversizedFd = connectUnixSocket(at: sockPath) else {
                fputs("FAIL: failed to connect second client for oversized frame test\n", stderr)
                exit(1)
            }
            defer { _ = Darwin.close(oversizedFd) }
            let oversizedPayload = Data(repeating: UInt8(ascii: "a"), count: maxRpcFrameBytes + 64)
            _ = writeAll(fd: oversizedFd, data: oversizedPayload)
            if let replyData = readLine(fd: oversizedFd),
               let replyObj = (try? JSONSerialization.jsonObject(with: replyData)) as? [String: Any],
               let errObj = replyObj["error"] as? [String: Any] {
                check(jsonStrictInt64(errObj["code"]) == -32700, "oversized RPC frame returns -32700")
            } else {
                check(false, "failed to receive -32700 for oversized RPC frame")
            }

            server.stop()
            var st = stat()
            check(lstat(sockPath, &st) != 0 && errno == ENOENT, "ControlSocketServer.stop() unlinked control.sock")
        }

        // 4. OwoCtlClient loopback AF_UNIX integration
        do {
            guard let dir = makePrivateTempDir(base: baseDir, prefix: "oc") else {
                fputs("FAIL: failed to create temp dir for OwoCtlClient tests\n", stderr)
                exit(1)
            }
            defer { try? FileManager.default.removeItem(atPath: dir) }

            let dummySnapshot: (_ includeConfig: Bool, _ includeAutomation: Bool) -> RpcRuntimeSnapshot = { _, _ in
                RpcRuntimeSnapshot(
                    version: "0.1.0-test",
                    pid: UInt32(getpid()),
                    uptimeSecs: 1,
                    nowEpochSecs: 1_700_000_000,
                    config: .default,
                    configWarning: nil,
                    registeredHotkeyCount: 0,
                    policy: MacrosMcpPolicy.defaultOpen,
                    accessibilityGranted: false,
                    automationPermissions: [:]
                )
            }

            func makeClient(socketPath: String) -> OwoCtlClient {
                OwoCtlClient(
                    version: "0.1.0-test",
                    socketPathOverride: socketPath,
                    captureSnapshot: dummySnapshot,
                    executeRpcSideEffect: { _, _ in nil },
                    isMacroExecuting: { false },
                    onConfigChanged: {},
                    onBrokeredConfig: { _ in },
                    onDrainAndExit: { _ in },
                    nextApprovalId: generateApprovalCardId
                )
            }

            // 4a. Error path: traversal socket path -> securityHalted
            let badPathClient = makeClient(socketPath: dir + "/../owod.sock")
            badPathClient.start()
            check(waitUntil {
                if case .securityHalted = badPathClient.clientState { return true }
                return false
            }, "OwoCtlClient halts fail-closed on '..' socket path")
            badPathClient.stop()

            // 4b. Error path: unsafe 0644 socket mode -> securityHalted
            let unsafeSock = dir + "/u.sock"
            guard let unsafeFd = bindUnixListener(at: unsafeSock, mode: 0o644) else {
                fputs("FAIL: failed to bind unsafe socket at \(unsafeSock)\n", stderr)
                exit(1)
            }
            defer { _ = Darwin.close(unsafeFd) }
            let unsafeClient = makeClient(socketPath: unsafeSock)
            unsafeClient.start()
            check(waitUntil {
                if case .securityHalted = unsafeClient.clientState { return true }
                return false
            }, "OwoCtlClient halts fail-closed on 0644 owod.sock")
            unsafeClient.stop()

            // 4c. Happy path: loopback mock owod.sock handshake + invokeCommand + getState round-trip
            let owodSock = dir + "/o.sock"
            guard let listenFd = bindUnixListener(at: owodSock, mode: 0o600) else {
                fputs("FAIL: failed to bind mock owod.sock at \(owodSock)\n", stderr)
                exit(1)
            }
            defer { _ = Darwin.close(listenFd) }

            let serverDone = DispatchSemaphore(value: 0)
            var serverSawHello = false
            var serverSawRegister = false
            var serverVerifiedPeer = false

            DispatchQueue.global(qos: .userInitiated).async {
                defer { serverDone.signal() }
                let connFd = Darwin.accept(listenFd, nil, nil)
                guard connFd >= 0 else { return }
                defer { _ = Darwin.close(connFd) }
                var noSigPipe: Int32 = 1
                _ = setsockopt(connFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                var timeout = timeval(tv_sec: 2, tv_usec: 0)
                _ = withUnsafePointer(to: &timeout) { ptr in
                    setsockopt(connFd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
                }
                if case .success(let peer) = verifyLocalUnixPeer(connFd), peer.pid == getpid() {
                    serverVerifiedPeer = true
                }

                while let frame = readCtlFrame(fd: connFd) {
                    let msgType = frame["type"] as? String
                    let method = frame["method"] as? String
                    guard msgType == "req", let reqId = jsonStrictInt64(frame["id"]) else { continue }

                    switch method {
                    case "hello":
                        serverSawHello = true
                        _ = sendCtlFrame(fd: connFd, envelope: [
                            "type": "res",
                            "id": reqId,
                            "ok": true,
                            "result": [
                                "protocol": "owo-ctl",
                                "negotiated_protocol_version": owoCtlProtocolSemver,
                                "server_protocol_version": owoCtlProtocolSemver,
                                "server_min_protocol_version": owoCtlMinProtocolSemver,
                                "protocol_compat": "current",
                                "daemon_version": "0.2.0",
                                "session_id": "ses_0123456789abcdef",
                                "max_frame_bytes": owoCtlMaxFrameBytes,
                                "ping_interval_ms": 15000,
                                "idle_timeout_ms": 45000,
                                "capabilities": ["registry", "state"],
                                "snapshot": ["theme_preset": "owo_brass", "config_rev": 1],
                            ],
                        ])
                    case "register":
                        if let params = frame["params"] as? [String: Any],
                           (params["service_id"] as? String) == "macros" {
                            serverSawRegister = true
                        }
                        _ = sendCtlFrame(fd: connFd, envelope: [
                            "type": "res",
                            "id": reqId,
                            "ok": true,
                            "result": ["registered": true],
                        ])
                    case "event.subscribe":
                        _ = sendCtlFrame(fd: connFd, envelope: [
                            "type": "res",
                            "id": reqId,
                            "ok": true,
                            "result": ["subscribed": true],
                        ])
                    case "config.get":
                        _ = sendCtlFrame(fd: connFd, envelope: [
                            "type": "res",
                            "id": reqId,
                            "ok": true,
                            "result": ["config": [:]],
                        ])
                    case "command.invoke":
                        let params = frame["params"] as? [String: Any]
                        let cmd = params?["command"] as? String ?? ""
                        _ = sendCtlFrame(fd: connFd, envelope: [
                            "type": "res",
                            "id": reqId,
                            "ok": true,
                            "result": [
                                "output": ["echo_cmd": cmd, "status": "ok"],
                            ],
                        ])
                    case "state.get":
                        _ = sendCtlFrame(fd: connFd, envelope: [
                            "type": "res",
                            "id": reqId,
                            "ok": true,
                            "result": ["entries": []],
                        ])
                    default:
                        _ = sendCtlFrame(fd: connFd, envelope: [
                            "type": "res",
                            "id": reqId,
                            "ok": false,
                            "error": ["code": "NOT_FOUND", "message": "unknown method", "retryable": false],
                        ])
                    }
                }
            }

            let client = makeClient(socketPath: owodSock)
            client.start()

            check(waitUntil { client.isConnected }, "OwoCtlClient connected and completed hello+register handshake")
            check(client.negotiatedProtocolVersion == owoCtlProtocolSemver, "OwoCtlClient recorded negotiatedProtocolVersion 2.0.0")

            let output = client.invokeCommand("mux.ping", arguments: ["k": "v"], timeoutMs: 1_000)
            check((output?["echo_cmd"] as? String) == "mux.ping", "OwoCtlClient invokeCommand round-trip returned echo_cmd")
            check((output?["status"] as? String) == "ok", "OwoCtlClient invokeCommand round-trip returned status=ok")

            let stateRes = client.getState(serviceId: "mux", timeoutMs: 1_000)
            check(stateRes != nil, "OwoCtlClient getState round-trip returned result")

            client.stop()
            _ = Darwin.shutdown(listenFd, SHUT_RDWR)
            let serverExited = (serverDone.wait(timeout: .now() + .seconds(2)) == .success)
            check(serverExited, "mock owod server exited cleanly")

            check(client.clientState == .stopped, "OwoCtlClient transitioned to .stopped")
            if serverExited {
                check(serverVerifiedPeer, "mock owod server verified OwoCtlClient peer credentials")
                check(serverSawHello, "mock owod server received hello")
                check(serverSawRegister, "mock owod server received register(service_id=macros)")
            }

            // 4d. Tier 2 (Integration): minor-behind negotiation (client 2.0.0 vs server 2.1.0)
            do {
                let minorDir = "\(dir)/m"
                do {
                    try FileManager.default.createDirectory(atPath: minorDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                } catch {
                    check(false, "failed to create minorDir \(minorDir): \(error)")
                }
                let minorSock = "\(minorDir)/o.sock"
                let listenFd = bindUnixListener(at: minorSock, mode: 0o600) ?? -1
                check(listenFd >= 0, "mock minor-2.1.0 owod socket bound")
                defer { if listenFd >= 0 { _ = Darwin.close(listenFd) } }

                let minorDone = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { minorDone.signal() }
                    let connFd = Darwin.accept(listenFd, nil, nil)
                    guard connFd >= 0 else { return }
                    defer { _ = Darwin.close(connFd) }
                    var noSigPipe: Int32 = 1
                    _ = setsockopt(connFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                    while let frame = readCtlFrame(fd: connFd) {
                        guard (frame["type"] as? String) == "req", let reqId = jsonStrictInt64(frame["id"]) else { continue }
                        switch frame["method"] as? String {
                        case "hello":
                            _ = sendCtlFrame(fd: connFd, envelope: [
                                "type": "res", "id": reqId, "ok": true,
                                "result": [
                                    "protocol": "owo-ctl",
                                    "negotiated_protocol_version": "2.0.0",
                                    "server_protocol_version": "2.1.0",
                                    "server_min_protocol_version": "2.0.0",
                                    "protocol_compat": "minor_behind",
                                    "daemon_version": "0.3.0",
                                    "session_id": "ses_abcdef0123456789",
                                    "max_frame_bytes": owoCtlMaxFrameBytes,
                                    "ping_interval_ms": 15000,
                                    "idle_timeout_ms": 45000,
                                    "capabilities": ["registry"],
                                    "snapshot": ["theme_preset": "owo_brass", "config_rev": 1],
                                ],
                            ])
                        case "register":
                            _ = sendCtlFrame(fd: connFd, envelope: ["type": "res", "id": reqId, "ok": true, "result": ["registered": true]])
                        case "event.subscribe":
                            _ = sendCtlFrame(fd: connFd, envelope: ["type": "res", "id": reqId, "ok": true, "result": ["subscribed": true]])
                        case "config.get":
                            _ = sendCtlFrame(fd: connFd, envelope: ["type": "res", "id": reqId, "ok": true, "result": ["config": [:]]])
                        default:
                            _ = sendCtlFrame(fd: connFd, envelope: ["type": "res", "id": reqId, "ok": true, "result": [:]])
                        }
                    }
                }
                let minorClient = makeClient(socketPath: minorSock)
                minorClient.start()
                check(waitUntil { minorClient.isConnected }, "OwoCtlClient negotiated minor-behind 2.0.0 against 2.1.0 hub")
                check(minorClient.negotiatedProtocolVersion == "2.0.0", "OwoCtlClient recorded negotiatedProtocolVersion 2.0.0 on minor-behind hub")
                minorClient.stop()
                _ = Darwin.shutdown(listenFd, SHUT_RDWR)
                _ = minorDone.wait(timeout: .now() + .seconds(2))
            }

            // 4e. Tier 2 (Integration): major mismatch in helloResult -> fail closed to .versionMismatch without spinning
            do {
                let majDir = "\(dir)/x"
                do {
                    try FileManager.default.createDirectory(atPath: majDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                } catch {
                    check(false, "failed to create majDir \(majDir): \(error)")
                }
                let majSock = "\(majDir)/o.sock"
                let listenFd = bindUnixListener(at: majSock, mode: 0o600) ?? -1
                check(listenFd >= 0, "mock major-mismatch owod socket bound")
                defer { if listenFd >= 0 { _ = Darwin.close(listenFd) } }

                let countLock = NSLock()
                var acceptCount = 0
                let majDone = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { majDone.signal() }
                    while true {
                        let connFd = Darwin.accept(listenFd, nil, nil)
                        guard connFd >= 0 else { break }
                        countLock.lock(); acceptCount += 1; countLock.unlock()
                        if let frame = readCtlFrame(fd: connFd), let reqId = jsonStrictInt64(frame["id"]) {
                            _ = sendCtlFrame(fd: connFd, envelope: [
                                "type": "res", "id": reqId, "ok": true,
                                "result": [
                                    "protocol": "owo-ctl",
                                    "negotiated_protocol_version": "3.0.0",
                                    "server_protocol_version": "3.0.0",
                                    "server_min_protocol_version": "3.0.0",
                                    "daemon_version": "3.0.0",
                                    "session_id": "ses_fedcba9876543210",
                                    "max_frame_bytes": owoCtlMaxFrameBytes,
                                    "ping_interval_ms": 15000,
                                    "idle_timeout_ms": 45000,
                                    "capabilities": [],
                                    "snapshot": ["theme_preset": "owo_brass", "config_rev": 1],
                                ],
                            ])
                        }
                        _ = Darwin.close(connFd)
                    }
                }
                let majClient = makeClient(socketPath: majSock)
                majClient.start()
                let enteredMismatch = waitUntil {
                    if case .versionMismatch = majClient.clientState { return true }
                    return false
                }
                check(enteredMismatch, "OwoCtlClient entered .versionMismatch on major 3.0.0 mismatch")
                Thread.sleep(forTimeInterval: 0.35)
                countLock.lock(); let totalAccepts = acceptCount; countLock.unlock()
                check(totalAccepts == 1, "OwoCtlClient did not reconnect-spin on major mismatch (accepts=\(totalAccepts))")
                check(majClient.negotiatedProtocolVersion == nil, "negotiatedProtocolVersion remains nil on major mismatch")
                majClient.stop()
                _ = Darwin.shutdown(listenFd, SHUT_RDWR)
                _ = majDone.wait(timeout: .now() + .seconds(2))
            }

            // 4f. Tier 3 (Sim): owod UNSUPPORTED_VERSION -> zero spin -> EVFILT_VNODE socket replacement -> v2.0.0 recovery
            do {
                let simDir = "\(dir)/s"
                do {
                    try FileManager.default.createDirectory(atPath: simDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                } catch {
                    check(false, "failed to create simDir \(simDir): \(error)")
                }
                let simSock = "\(simDir)/o.sock"

                let v1ListenFd = bindUnixListener(at: simSock, mode: 0o600) ?? -1
                check(v1ListenFd >= 0, "sim v1 owod socket bound")

                let countLock = NSLock()
                var v1Accepts = 0
                let v1Done = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { v1Done.signal() }
                    while true {
                        let connFd = Darwin.accept(v1ListenFd, nil, nil)
                        guard connFd >= 0 else { break }
                        countLock.lock(); v1Accepts += 1; countLock.unlock()
                        if let frame = readCtlFrame(fd: connFd), let reqId = jsonStrictInt64(frame["id"]) {
                            _ = sendCtlFrame(fd: connFd, envelope: [
                                "type": "res", "id": reqId, "ok": false,
                                "error": [
                                    "code": "UNSUPPORTED_VERSION",
                                    "message": "client 2.0.0 incompatible with v1 hub",
                                    "retryable": false,
                                    "data": [
                                        "server_version": "1.0.0",
                                        "server_min_version": "1.0.0",
                                        "client_version": "2.0.0",
                                        "upgrade_cmd": "owo update",
                                    ],
                                ],
                            ])
                        }
                        _ = Darwin.close(connFd)
                    }
                }

                let simClient = makeClient(socketPath: simSock)
                simClient.start()
                let enteredMismatch = waitUntil {
                    if case .versionMismatch(let reason) = simClient.clientState {
                        return reason.contains("1.0.0") && reason.contains("owo update")
                    }
                    return false
                }
                check(enteredMismatch, "sim: OwoCtlClient entered .versionMismatch with structured UNSUPPORTED_VERSION metadata")

                // Touch an unrelated file in the watched directory to prove spurious directory events do NOT trigger reconnect spin.
                check(FileManager.default.createFile(atPath: "\(simDir)/unrelated.tmp", contents: Data("x".utf8)),
                      "sim: created unrelated temp file in watched directory")
                Thread.sleep(forTimeInterval: 0.4)
                countLock.lock(); let acceptsBeforeUpgrade = v1Accepts; countLock.unlock()
                check(acceptsBeforeUpgrade == 1, "sim: zero reconnect spin on UNSUPPORTED_VERSION (accepts=\(acceptsBeforeUpgrade))")

                // Simulate owod upgrade: stop v1 hub, replace socket with v2.0.0 hub.
                _ = Darwin.shutdown(v1ListenFd, SHUT_RDWR)
                _ = Darwin.close(v1ListenFd)
                _ = v1Done.wait(timeout: .now() + .seconds(2))
                _ = Darwin.unlink(simSock)

                let v2ListenFd = bindUnixListener(at: simSock, mode: 0o600) ?? -1
                check(v2ListenFd >= 0, "sim v2.0.0 owod socket bound")
                defer { if v2ListenFd >= 0 { _ = Darwin.close(v2ListenFd) } }

                var v2SawRegister = false
                let v2Done = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { v2Done.signal() }
                    let connFd = Darwin.accept(v2ListenFd, nil, nil)
                    guard connFd >= 0 else { return }
                    defer { _ = Darwin.close(connFd) }
                    var noSigPipe: Int32 = 1
                    _ = setsockopt(connFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                    while let frame = readCtlFrame(fd: connFd) {
                        guard (frame["type"] as? String) == "req", let reqId = jsonStrictInt64(frame["id"]) else { continue }
                        switch frame["method"] as? String {
                        case "hello":
                            _ = sendCtlFrame(fd: connFd, envelope: [
                                "type": "res", "id": reqId, "ok": true,
                                "result": [
                                    "protocol": "owo-ctl",
                                    "negotiated_protocol_version": "2.0.0",
                                    "server_protocol_version": "2.0.0",
                                    "server_min_protocol_version": "2.0.0",
                                    "protocol_compat": "current",
                                    "daemon_version": "0.2.0",
                                    "session_id": "ses_1122334455667788",
                                    "max_frame_bytes": owoCtlMaxFrameBytes,
                                    "ping_interval_ms": 15000,
                                    "idle_timeout_ms": 45000,
                                    "capabilities": ["registry"],
                                    "snapshot": ["theme_preset": "owo_brass", "config_rev": 2],
                                ],
                            ])
                        case "register":
                            v2SawRegister = true
                            _ = sendCtlFrame(fd: connFd, envelope: ["type": "res", "id": reqId, "ok": true, "result": ["registered": true]])
                        case "event.subscribe":
                            _ = sendCtlFrame(fd: connFd, envelope: ["type": "res", "id": reqId, "ok": true, "result": ["subscribed": true]])
                        case "config.get":
                            _ = sendCtlFrame(fd: connFd, envelope: ["type": "res", "id": reqId, "ok": true, "result": ["config": [:]]])
                        default:
                            _ = sendCtlFrame(fd: connFd, envelope: ["type": "res", "id": reqId, "ok": true, "result": [:]])
                        }
                    }
                }

                check(waitUntil { simClient.isConnected }, "sim: OwoCtlClient recovered automatically via EVFILT_VNODE on v2.0.0 socket replacement")
                check(simClient.negotiatedProtocolVersion == "2.0.0", "sim: OwoCtlClient negotiated 2.0.0 after upgrade")
                simClient.stop()
                _ = Darwin.shutdown(v2ListenFd, SHUT_RDWR)
                let v2Exited = (v2Done.wait(timeout: .now() + .seconds(2)) == .success)
                check(v2Exited && v2SawRegister, "sim: upgraded v2.0.0 hub received clean register")
            }
        }

        // 5. Tier 2 (Integration): Default-open allow, opt-in approval/deny gates, and fail-closed policy files over live AF_UNIX
        do {
            guard let dir = makePrivateTempDir(base: baseDir, prefix: "pol") else {
                fputs("FAIL: failed to create temp dir for live policy AF_UNIX tests\n", stderr)
                exit(1)
            }
            defer { try? FileManager.default.removeItem(atPath: dir) }

            let savedMacrosFile = macrosFile
            let savedConfig = testMacrosConfig
            let savedAppSupport = owoAppSupportFolder
            macrosFile = dir + "/macros.toml"
            owoAppSupportFolder = dir + "/app-support"
            var cfgWithAction = MacrosConfig.default
            cfgWithAction.actions[.f17] = MacroAction(label: "Test", kind: .type("hello"))
            testMacrosConfig = cfgWithAction
            defer {
                macrosFile = savedMacrosFile
                testMacrosConfig = savedConfig
                owoAppSupportFolder = savedAppSupport
            }

            func writeTestFile(_ content: String, to path: String, label: String) -> Bool {
                do {
                    try writePrivateFile(content, to: path)
                    return true
                } catch {
                    check(false, "\(label): failed to write \(path): \(error)")
                    return false
                }
            }

            let sockPath = dir + "/p.sock"
            let policyPath = dir + "/mcp-policy.toml"
            let server = ControlSocketServer(socketPath: sockPath, policyFilePath: policyPath, version: "0.1.0-test")
            check(server.start(), "policy ControlSocketServer started")
            defer { server.stop() }

            func sendRpcOverUnix(_ jsonLine: String) -> [String: Any]? {
                let done = DispatchSemaphore(value: 0)
                var replyObj: [String: Any]? = nil
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { done.signal() }
                    guard let fd = connectUnixSocket(at: sockPath) else { return }
                    defer { _ = Darwin.close(fd) }
                    guard writeAll(fd: fd, data: Data((jsonLine + "\n").utf8)),
                          let replyData = readLine(fd: fd),
                          let obj = (try? JSONSerialization.jsonObject(with: replyData)) as? [String: Any] else {
                        return
                    }
                    replyObj = obj
                }
                let deadline = Date().addingTimeInterval(3.0)
                while done.wait(timeout: .now()) != .success && Date() < deadline {
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                }
                return replyObj
            }

            func toolPayload(_ resp: [String: Any]?) -> [String: Any]? {
                guard let result = resp?["result"] as? [String: Any],
                      let content = result["content"] as? [[String: Any]],
                      let text = content.first?["text"] as? String,
                      let data = text.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }

            func rpcErrCode(_ resp: [String: Any]?) -> Int64? {
                guard let err = resp?["error"] as? [String: Any] else { return nil }
                return jsonStrictInt64(err["code"])
            }

            // 5a. Missing mcp-policy.toml -> default-open allow executes set_profile and run_action directly
            let directProfile = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"owo_macros_set_profile","arguments":{"keypad_profile":"wooting-uwu"}}}"#)
            check(toolPayload(directProfile)?["status"] as? String == "applied",
                  "live AF_UNIX: missing mcp-policy.toml allows direct set_profile")
            let directRun = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"owo_macros_run_action","arguments":{"slot":"f17"}}}"#)
            check(toolPayload(directRun)?["status"] as? String == "executed",
                  "live AF_UNIX: missing mcp-policy.toml allows direct run_action")

            // 5b. Opt-in prompt-user -> stages approval card, enforces single-use approval_token, rejects replay
            let promptToml = """
            schema_version = 1
            default_action = "allow"
            [services.macros]
            mode = "prompt-user"
            """
            if writeTestFile(promptToml, to: policyPath, label: "5b prompt-user policy") {
                let stagedResp = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"owo_macros_run_action","arguments":{"slot":"f17"}}}"#)
                let stagedPayload = toolPayload(stagedResp)
                check(stagedPayload?["status"] as? String == "approval_required",
                      "live AF_UNIX: opt-in prompt-user stages approval_required for run_action")

                // Approve the staged card on disk and verify single-use approval_token consumption + replay rejection
                if let aprId = stagedPayload?["approval_id"] as? String,
                   let argsSha = canonicalArgumentsSha256(["slot": "f17"]) {
                    let tokPath = owoApprovalsFolder + "/\(aprId).json"
                    defer { _ = unlink(tokPath) }
                    do {
                        try ensurePrivateDirectory(owoApprovalsFolder)
                        let nowSecs = UInt64(max(0, Int64(Date().timeIntervalSince1970)))
                        let tokObj: [String: Any] = [
                            "id": aprId,
                            "status": "approved",
                            "service": "macros",
                            "command": "macros.run_action",
                            "tool": "owo_macros_run_action",
                            "arguments_sha256": argsSha,
                            "approved_at_secs": nowSecs,
                            "token_expires_at_secs": nowSecs + 60,
                            "expires_at_secs": nowSecs + 300,
                        ]
                        let tokData = try JSONSerialization.data(withJSONObject: tokObj, options: [])
                        guard let tokText = String(data: tokData, encoding: .utf8) else {
                            check(false, "live AF_UNIX: failed to UTF-8 encode approval token JSON")
                            throw LocalFileError.writeFailed(tokPath)
                        }
                        try writePrivateFile(tokText, to: tokPath)

                        let approvedRun = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"owo_macros_run_action","arguments":{"slot":"f17"},"approval_token":"\#(aprId)"}}"#)
                        check(toolPayload(approvedRun)?["status"] as? String == "executed",
                              "live AF_UNIX: prompt-user executes run_action with valid single-use approval_token")
                        let replayRun = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"owo_macros_run_action","arguments":{"slot":"f17"},"approval_token":"\#(aprId)"}}"#)
                        check(rpcErrCode(replayRun) == Int64(rpcErrorUnauthorized),
                              "live AF_UNIX: prompt-user rejects replayed single-use approval_token")
                    } catch {
                        check(false, "live AF_UNIX: failed to prepare approval token file: \(error)")
                    }
                } else {
                    check(false, "live AF_UNIX: staged approval_id missing for single-use token test")
                }
            }

            // 5c. Opt-in allow + allow_unapproved_writes = false -> writes gated, exec direct
            let writeGateToml = """
            schema_version = 1
            default_action = "allow"
            [services.macros]
            mode = "allow"
            allow_unapproved_writes = false
            allow_unapproved_exec = true
            """
            if writeTestFile(writeGateToml, to: policyPath, label: "5c write-gate policy") {
                let wgProfile = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"owo_macros_set_profile","arguments":{"keypad_profile":"owo-pad"}}}"#)
                let wgPayload = toolPayload(wgProfile)
                check(wgPayload?["status"] as? String == "approval_required",
                      "live AF_UNIX: allow_unapproved_writes = false gates set_profile")
                let wgRun = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"owo_macros_run_action","arguments":{"slot":"f17"}}}"#)
                check(toolPayload(wgRun)?["status"] as? String == "executed",
                      "live AF_UNIX: allow_unapproved_writes = false still runs run_action directly")
            }

            // 5d. Opt-in allow + allow_unapproved_exec = false -> exec gated, writes direct
            let execGateToml = """
            schema_version = 1
            default_action = "allow"
            [services.macros]
            mode = "allow"
            allow_unapproved_writes = true
            allow_unapproved_exec = false
            """
            if writeTestFile(execGateToml, to: policyPath, label: "5d exec-gate policy") {
                let egProfile = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"owo_macros_set_profile","arguments":{"keypad_profile":"owo-pad"}}}"#)
                check(toolPayload(egProfile)?["status"] as? String == "applied",
                      "live AF_UNIX: allow_unapproved_exec = false allows direct set_profile")
                let egRun = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"owo_macros_run_action","arguments":{"slot":"f17"}}}"#)
                let egPayload = toolPayload(egRun)
                check(egPayload?["status"] as? String == "approval_required",
                      "live AF_UNIX: allow_unapproved_exec = false gates run_action")
            }

            // 5e. Opt-in deny -> blocks all tools with POLICY_DENIED (-32003)
            let denyToml = """
            schema_version = 1
            default_action = "allow"
            [services.macros]
            mode = "deny"
            """
            if writeTestFile(denyToml, to: policyPath, label: "5e deny policy") {
                let denyStatus = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"owo_macros_get_status","arguments":{}}}"#)
                check(rpcErrCode(denyStatus) == Int64(rpcErrorPolicyDenied),
                      "live AF_UNIX: opt-in mode = deny blocks get_status with -32003")
            }

            // 5f. Fail-closed on world-readable (0644), malformed, and symlinked mcp-policy.toml
            let allowToml = """
            schema_version = 1
            default_action = "allow"
            [services.macros]
            mode = "allow"
            """
            if writeTestFile(allowToml, to: policyPath, label: "5f world-readable policy") {
                check(chmod(policyPath, 0o644) == 0, "5f setup: chmod 0644 policyPath succeeded")
                let worldReadableResp = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"owo_macros_get_status","arguments":{}}}"#)
                check(rpcErrCode(worldReadableResp) == Int64(rpcErrorPolicyDenied),
                      "live AF_UNIX: world-readable 0644 mcp-policy.toml fails closed with -32003")
            }

            if writeTestFile("schema_version = 1\n[services.macros\nmode = \"allow\"\n", to: policyPath, label: "5f malformed policy") {
                let malformedResp = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"owo_macros_get_status","arguments":{}}}"#)
                check(rpcErrCode(malformedResp) == Int64(rpcErrorPolicyDenied),
                      "live AF_UNIX: malformed mcp-policy.toml fails closed with -32003")
            }

            let realTarget = dir + "/real-policy.toml"
            if writeTestFile(allowToml, to: realTarget, label: "5f symlink target policy") {
                check(unlink(policyPath) == 0, "5f setup: unlink policyPath succeeded")
                check(symlink(realTarget, policyPath) == 0, "5f setup: symlink policyPath succeeded")
                let symlinkResp = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"owo_macros_get_status","arguments":{}}}"#)
                check(rpcErrCode(symlinkResp) == Int64(rpcErrorPolicyDenied),
                      "live AF_UNIX: symlinked mcp-policy.toml fails closed with -32003")
                check(unlink(policyPath) == 0, "5f cleanup: unlink symlink policyPath succeeded")
            }

            // 5g. Multi-service mcp-policy.toml with [services.room] + generic slug resolves [services.macros] accurately; invalid slug fails closed
            let multiServiceToml = """
            schema_version = 1
            default_action = "off"
            [services.room]
            mode = "read-only"
            [services.new-svc]
            mode = "prompt-user"
            [services.macros]
            mode = "allow"
            allow_unapproved_writes = false
            allow_unapproved_exec = true
            """
            if writeTestFile(multiServiceToml, to: policyPath, label: "5g multi-service policy with room") {
                let msStatus = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"owo_macros_get_status","arguments":{}}}"#)
                check(toolPayload(msStatus)?["service"] as? String == "macros",
                      "live AF_UNIX: multi-service policy with [services.room] allows get_status")
                let msProfile = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":15,"method":"tools/call","params":{"name":"owo_macros_set_profile","arguments":{"keypad_profile":"owo-pad"}}}"#)
                check(toolPayload(msProfile)?["status"] as? String == "approval_required",
                      "live AF_UNIX: multi-service policy with [services.room] preserves services.macros write gate")
                let msRun = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":16,"method":"tools/call","params":{"name":"owo_macros_run_action","arguments":{"slot":"f17"}}}"#)
                check(toolPayload(msRun)?["status"] as? String == "executed",
                      "live AF_UNIX: multi-service policy with [services.room] preserves services.macros direct exec")
            }

            let badSlugToml = """
            schema_version = 1
            default_action = "allow"
            [services.Bad_Slug!]
            mode = "allow"
            [services.macros]
            mode = "allow"
            """
            if writeTestFile(badSlugToml, to: policyPath, label: "5g invalid service slug policy") {
                let badSlugResp = sendRpcOverUnix(#"{"jsonrpc":"2.0","id":17,"method":"tools/call","params":{"name":"owo_macros_get_status","arguments":{}}}"#)
                check(rpcErrCode(badSlugResp) == Int64(rpcErrorPolicyDenied),
                      "live AF_UNIX: invalid service slug [services.Bad_Slug!] fails closed with -32003")
            }
        }

        // 6. Tier 2 & 3 (#40): Live AF_UNIX parity & E2E simulation over BOTH control.sock and owod.sock
        //    (corrupt macros.toml -> detect config_warning -> repair_config 0600 backup -> reload -> set_enabled -> set_hop_settings -> hop)
        if let dir = makePrivateTempDir(base: baseDir, prefix: "par") {
            defer {
                testUseDiskConfig = false
                testConfigWarning = nil
                testRegisteredHotkeyCount = 0
                testHopHandler = nil
                macrosFile = owoFolder + "/macros.toml"
                try? FileManager.default.removeItem(atPath: dir)
            }

            let configDir = dir + "/cfg"
            let diskMacrosPath = configDir + "/macros.toml"
            let sockPath = dir + "/control.sock"
            let missingPolicyPath = dir + "/missing-policy.toml"
            do {
                try ensurePrivateDirectory(configDir)
                try writePrivateFile("schema_version = 1\n[macros\nenabled = true\n", to: diskMacrosPath)
            } catch {
                check(false, "parity E2E setup failed: \(error)")
            }
            macrosFile = diskMacrosPath
            testUseDiskConfig = true
            testMacrosConfig = .default
            testConfigWarning = nil
            testRegisteredHotkeyCount = 4

            // Synchronous repair hook (avoiding DispatchQueue.main.sync since ipc_tests has no main runloop).
            let testHooks = RpcRuntimeHooks(
                performHop: { _ in performHopFromRpc() },
                performReloadConfig: { _ in reloadConfigFromRpc() },
                performRepairConfig: { replacementToml, nowEpochSecs in
                    repairMacrosConfigAtPath(
                        macrosFilePath: macrosFile,
                        replacementToml: replacementToml,
                        nowEpochSecs: nowEpochSecs,
                        reload: { reloadConfigIfChanged() }
                    )
                }
            )
            let server = ControlSocketServer(
                socketPath: sockPath,
                policyFilePath: missingPolicyPath,
                version: "0.1.0",
                runtimeHooks: testHooks
            )
            check(server.start(), "parity E2E: ControlSocketServer started")
            defer { server.stop() }

            func sendParityRpc(_ jsonLine: String) -> [String: Any]? {
                let done = DispatchSemaphore(value: 0)
                var replyObj: [String: Any]? = nil
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { done.signal() }
                    guard let fd = connectUnixSocket(at: sockPath) else { return }
                    defer { _ = Darwin.close(fd) }
                    guard writeAll(fd: fd, data: Data((jsonLine + "\n").utf8)),
                          let respData = readLine(fd: fd),
                          let obj = try? JSONSerialization.jsonObject(with: respData, options: []) as? [String: Any] else {
                        return
                    }
                    replyObj = obj
                }
                let deadline = Date().addingTimeInterval(3.0)
                while done.wait(timeout: .now()) != .success && Date() < deadline {
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                }
                return replyObj
            }
            func parityToolPayload(_ resp: [String: Any]?) -> [String: Any]? {
                guard let result = resp?["result"] as? [String: Any],
                      let content = result["content"] as? [[String: Any]],
                      let text = content.first?["text"] as? String,
                      let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: []) as? [String: Any] else {
                    return nil
                }
                return parsed
            }
            func parityErrCode(_ resp: [String: Any]?) -> Int64? {
                guard let err = resp?["error"] as? [String: Any] else { return nil }
                return jsonStrictInt64(err["code"])
            }

            // Step 1: service/describe advertises all 18 tools including version and health
            let descResp = sendParityRpc(#"{"jsonrpc":"2.0","id":1,"method":"service/describe","params":{}}"#)
            let descTools = ((descResp?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
            check(descTools.count == 18, "parity E2E: control.sock service/describe exposes 18 tools")

            // Step 2: get_status detects config_warning on corrupt macros.toml; set_enabled fails closed
            let status1 = parityToolPayload(sendParityRpc(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"owo_macros_get_status","arguments":{}}}"#))
            check(status1?["config_warning"] as? String != nil, "parity E2E: get_status detects config_warning on corrupt macros.toml")
            let blockedEnable = sendParityRpc(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"owo_macros_set_enabled","arguments":{"enabled":false}}}"#)
            check(parityErrCode(blockedEnable) == -32000, "parity E2E: set_enabled fails closed while macros.toml is broken")

            // Step 3: repair_config backs up corrupt file at mode 0600, writes valid default, and reloads
            let repairPayload = parityToolPayload(sendParityRpc(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"owo_macros_repair_config","arguments":{}}}"#))
            check(repairPayload?["status"] as? String == "repaired", "parity E2E: repair_config returns status = repaired")
            check(repairPayload?["mode"] as? String == "reset", "parity E2E: repair_config defaults to mode = reset")
            check(repairPayload?["had_config_warning"] as? Bool == true, "parity E2E: repair_config records had_config_warning = true")
            if let backupPath = repairPayload?["backup_path"] as? String {
                var bakSt = stat()
                check(lstat(backupPath, &bakSt) == 0, "parity E2E: backup file exists on disk")
                check((bakSt.st_mode & 0o777) == 0o600, "parity E2E: backup file has strict 0600 permissions")
                let bakContents = (try? String(contentsOfFile: backupPath, encoding: .utf8)) ?? ""
                check(bakContents.contains("[macros\n"), "parity E2E: backup preserves original corrupt TOML bytes")
            } else {
                check(false, "parity E2E: repair_config returned backup_path")
            }

            // Step 4: reload_config confirms healthy config with zero warning
            let reloadPayload = parityToolPayload(sendParityRpc(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"owo_macros_reload_config","arguments":{}}}"#))
            check(reloadPayload?["status"] as? String == "reloaded", "parity E2E: reload_config confirms healthy status = reloaded")
            check(reloadPayload?["config_warning"] == nil, "parity E2E: reload_config clears config_warning")

            // Step 5: set_enabled(false) -> hop returns noop; set_enabled(true) -> set_hop_settings -> hop uses fallback terminal order
            let setDisabled = parityToolPayload(sendParityRpc(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"owo_macros_set_enabled","arguments":{"enabled":false}}}"#))
            check(setDisabled?["enabled"] as? Bool == false, "parity E2E: set_enabled(false) applied")
            let hopWhileDisabled = parityToolPayload(sendParityRpc(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"owo_macros_hop","arguments":{}}}"#))
            check(hopWhileDisabled?["status"] as? String == "noop", "parity E2E: hop returns noop when macros disabled")

            let setEnabled = parityToolPayload(sendParityRpc(#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"owo_macros_set_enabled","arguments":{"enabled":true}}}"#))
            check(setEnabled?["enabled"] as? Bool == true, "parity E2E: set_enabled(true) applied")

            let setHopSettings = parityToolPayload(sendParityRpc(#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"owo_macros_set_hop_settings","arguments":{"mux_probe_timeout_ms":150,"fallback_terminals":["iterm2","terminal"]}}}"#))
            check(setHopSettings?["mux_probe_timeout_ms"] as? Int == 150, "parity E2E: set_hop_settings updates mux_probe_timeout_ms = 150")
            check(setHopSettings?["fallback_terminals"] as? [String] == ["iterm2", "terminal"], "parity E2E: set_hop_settings updates fallback_terminals order")

            let hopEnabled = parityToolPayload(sendParityRpc(#"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"owo_macros_hop","arguments":{}}}"#))
            check(hopEnabled?["status"] as? String == "ok", "parity E2E: hop succeeds when enabled")
            check(hopEnabled?["route"] as? String == "fallback_terminal", "parity E2E: hop falls back to fallback_terminal with Mux down")
            check(hopEnabled?["target_app"] as? String == FallbackTerminal.iterm2.bundleID, "parity E2E: hop picks first configured fallback terminal (iterm2)")

            // Step 6: control.sock tools/call version & health
            let verPayload = parityToolPayload(sendParityRpc(#"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"owo_macros_version","arguments":{}}}"#))
            check(verPayload?["protocol_semver"] as? String == "2.0.0", "parity E2E: control.sock owo_macros_version returns 2.0.0")
            let healthPayload = parityToolPayload(sendParityRpc(#"{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"owo_macros_health","arguments":{}}}"#))
            check(healthPayload?["service_id"] as? String == "macros", "parity E2E: control.sock owo_macros_health returns service_id = macros")

            // Step 7: Tier 2 over owod.sock (re-entrant macros.hop + state.get, set_enabled, set_hop_settings, reload_config, repair_config)
            let ctlSockPath = dir + "/owod.sock"
            if let listenFd = bindUnixListener(at: ctlSockPath) {
                defer {
                    _ = Darwin.close(listenFd)
                    _ = unlink(ctlSockPath)
                }
                let hubDone = DispatchSemaphore(value: 0)
                var ctlHopOk = false
                var ctlHopRoute: String? = nil
                var ctlHopTarget: String? = nil
                var ctlSetEnabledOk = false
                var ctlSetHopSettingsOk = false
                var ctlReloadOk = false
                var ctlRepairOk = false
                var ctlManifestCount = 0
                var ctlSawReentrantStateGet = false

                var ctlClientRef: OwoCtlClient? = nil
                let ctlHooks = RpcRuntimeHooks(
                    performHop: { _ in
                        // Exercise re-entrant outbound state.get on the SAME owod.sock while handling inbound macros.hop!
                        if let st = ctlClientRef?.getState(serviceId: "mux", timeoutMs: 1000),
                           let parsed = parseOwoCtlMuxStateGetResult(st),
                           parsed.live {
                            return MacrosHopOutcome(
                                status: "ok",
                                route: "owod_mux",
                                action: "cycle_sessions",
                                targetApp: "dev.constdecimalserrno.owo-mux",
                                sessionId: nil,
                                reason: nil
                            )
                        }
                        return performHopFromRpc()
                    },
                    performReloadConfig: { _ in reloadConfigFromRpc() },
                    performRepairConfig: { replacementToml, nowEpochSecs in
                        repairMacrosConfigAtPath(
                            macrosFilePath: macrosFile,
                            replacementToml: replacementToml,
                            nowEpochSecs: nowEpochSecs,
                            reload: { reloadConfigIfChanged() }
                        )
                    }
                )

                DispatchQueue.global(qos: .userInitiated).async {
                    defer { hubDone.signal() }
                    let clientFd = Darwin.accept(listenFd, nil, nil)
                    guard clientFd >= 0 else { return }
                    defer { _ = Darwin.close(clientFd) }
                    guard let helloReq = readCtlFrame(fd: clientFd),
                          let helloId = jsonStrictInt64(helloReq["id"]) else { return }
                    _ = sendCtlFrame(fd: clientFd, envelope: [
                        "type": "res", "id": helloId, "ok": true,
                        "result": [
                            "protocol": "owo-ctl",
                            "negotiated_protocol_version": "2.0.0",
                            "server_protocol_version": "2.0.0",
                            "server_min_protocol_version": "2.0.0",
                            "protocol_compat": "current",
                            "daemon_version": "0.1.0",
                            "session_id": "ses_0123456789abcdef",
                            "max_frame_bytes": 262_144,
                            "ping_interval_ms": 15_000,
                            "idle_timeout_ms": 60_000,
                            "capabilities": ["command-broker"],
                            "snapshot": ["theme_preset": "owo_brass", "config_rev": 1],
                        ],
                    ])
                    guard let regReq = readCtlFrame(fd: clientFd),
                          let regId = jsonStrictInt64(regReq["id"]),
                          let regParams = regReq["params"] as? [String: Any],
                          let abilities = regParams["abilities"] as? [String: Any],
                          let cmds = abilities["commands"] as? [[String: Any]] else { return }
                    ctlManifestCount = cmds.count
                    _ = sendCtlFrame(fd: clientFd, envelope: [
                        "type": "res", "id": regId, "ok": true,
                        "result": ["registered": true, "service_id": "macros"],
                    ])

                    func awaitRes(for reqId: Int64) -> [String: Any]? {
                        while let frame = readCtlFrame(fd: clientFd) {
                            let fType = frame["type"] as? String
                            if fType == "res", jsonStrictInt64(frame["id"]) == reqId {
                                return frame
                            }
                            // Concurrently answer inbound state.get from re-entrant macros.hop!
                            if fType == "req",
                               let method = frame["method"] as? String,
                               let cid = jsonStrictInt64(frame["id"]),
                               method == "state.get" {
                                ctlSawReentrantStateGet = true
                                _ = sendCtlFrame(fd: clientFd, envelope: [
                                    "type": "res", "id": cid, "ok": true,
                                    "result": [
                                        "entries": [[
                                            "service_id": "mux",
                                            "key": "live",
                                            "summary_state": "idle",
                                            "payload": ["live": true, "has_attention": false],
                                        ]],
                                    ],
                                ])
                            }
                        }
                        return nil
                    }

                    // 7a. Re-entrant macros.hop over owod.sock (must not self-deadlock on runReadLoop)
                    _ = sendCtlFrame(fd: clientFd, envelope: [
                        "type": "req", "id": 100, "method": "command.invoke",
                        "params": ["command": "macros.hop", "arguments": [:]],
                    ])
                    if let res = awaitRes(for: 100) {
                        ctlHopOk = (res["ok"] as? Bool) == true
                        let out = ((res["result"] as? [String: Any])?["output"] as? [String: Any]) ?? [:]
                        ctlHopRoute = out["route"] as? String
                        ctlHopTarget = out["target_app"] as? String
                    }

                    // 7b. macros.set_enabled over owod.sock
                    _ = sendCtlFrame(fd: clientFd, envelope: [
                        "type": "req", "id": 102, "method": "command.invoke",
                        "params": ["command": "macros.set_enabled", "arguments": ["enabled": false]],
                    ])
                    if let res = awaitRes(for: 102) {
                        ctlSetEnabledOk = (res["ok"] as? Bool) == true
                    }

                    // 7c. macros.set_hop_settings over owod.sock
                    _ = sendCtlFrame(fd: clientFd, envelope: [
                        "type": "req", "id": 104, "method": "command.invoke",
                        "params": ["command": "macros.set_hop_settings", "arguments": ["mux_probe_timeout_ms": 200, "fallback_terminals": ["ghostty", "terminal"]]],
                    ])
                    if let res = awaitRes(for: 104) {
                        ctlSetHopSettingsOk = (res["ok"] as? Bool) == true
                    }

                    // 7d. macros.reload_config over owod.sock
                    _ = sendCtlFrame(fd: clientFd, envelope: [
                        "type": "req", "id": 106, "method": "command.invoke",
                        "params": ["command": "macros.reload_config", "arguments": [:]],
                    ])
                    if let res = awaitRes(for: 106) {
                        ctlReloadOk = (res["ok"] as? Bool) == true
                    }

                    // 7e. macros.repair_config over owod.sock
                    _ = sendCtlFrame(fd: clientFd, envelope: [
                        "type": "req", "id": 108, "method": "command.invoke",
                        "params": ["command": "macros.repair_config", "arguments": ["force": true]],
                    ])
                    if let res = awaitRes(for: 108) {
                        ctlRepairOk = (res["ok"] as? Bool) == true
                    }
                }

                let ctlClient = OwoCtlClient(
                    version: "0.1.0",
                    socketPathOverride: ctlSockPath,
                    captureSnapshot: { includeConfig, includeAutomation in
                        server.captureSnapshot(includeConfig: includeConfig, includeAutomation: includeAutomation)
                    },
                    executeRpcSideEffect: { effect, nowSecs in
                        server.executeSideEffect(effect, nowEpochSecs: nowSecs, sourceLabel: "owod-parity-test")
                    },
                    isMacroExecuting: { false },
                    onConfigChanged: {},
                    onBrokeredConfig: { _ in },
                    onDrainAndExit: { _ in },
                    nextApprovalId: { "apr_ctlparity000000000000000000" },
                    runtimeHooks: ctlHooks
                )
                ctlClientRef = ctlClient
                ctlClient.start()
                defer {
                    ctlClient.stop()
                    ctlClientRef = nil
                }
                let ctlDeadline = Date().addingTimeInterval(4.0)
                var hubCompleted = false
                while Date() < ctlDeadline {
                    if hubDone.wait(timeout: .now()) == .success {
                        hubCompleted = true
                        break
                    }
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                }
                check(hubCompleted, "parity E2E: owod.sock hub exchange completed without deadlock")
                check(ctlManifestCount == 18, "parity E2E: owod.sock register advertises 18 commands")
                check(ctlSawReentrantStateGet, "parity E2E: owod.sock macros.hop completed re-entrant state.get without deadlock")
                check(ctlHopOk && ctlHopRoute == "owod_mux" && ctlHopTarget == "dev.constdecimalserrno.owo-mux",
                      "parity E2E: owod.sock command.invoke macros.hop routes via owod_mux")
                check(ctlSetEnabledOk, "parity E2E: owod.sock command.invoke macros.set_enabled succeeds")
                check(ctlSetHopSettingsOk, "parity E2E: owod.sock command.invoke macros.set_hop_settings succeeds")
                check(ctlReloadOk, "parity E2E: owod.sock command.invoke macros.reload_config succeeds")
                check(ctlRepairOk, "parity E2E: owod.sock command.invoke macros.repair_config succeeds")
            }

            // Step 8: Tier 4 (Agent Fuzzing): symlinked macros.toml and symlinked backup target must fail closed
            let evilTarget = dir + "/evil-target.toml"
            try? "sentinel".write(toFile: evilTarget, atomically: true, encoding: .utf8)
            _ = unlink(diskMacrosPath)
            check(symlink(evilTarget, diskMacrosPath) == 0, "fuzz symlink setup: symlinked macros.toml")
            let symSrcRes = repairMacrosConfigAtPath(
                macrosFilePath: diskMacrosPath,
                replacementToml: formatMacrosToml(.default),
                nowEpochSecs: 1_700_000_123,
                reload: {}
            )
            if case .failure(let err) = symSrcRes {
                check(err.message.contains("symlink"), "fuzz symlink: repair refuses symlinked macros.toml")
            } else {
                check(false, "fuzz symlink: repair must refuse symlinked macros.toml")
            }
            check((try? String(contentsOfFile: evilTarget, encoding: .utf8)) == "sentinel",
                  "fuzz symlink: symlink target file untouched")

            _ = unlink(diskMacrosPath)
            try? writePrivateFile("schema_version = 1\n[macros\n", to: diskMacrosPath)
            let symBackupPath = configDir + "/macros.toml.broken.1700000999.bak"
            check(symlink(evilTarget, symBackupPath) == 0, "fuzz symlink setup: symlinked backup target")
            let symBakRes = repairMacrosConfigAtPath(
                macrosFilePath: diskMacrosPath,
                replacementToml: formatMacrosToml(.default),
                nowEpochSecs: 1_700_000_999,
                reload: {}
            )
            if case .failure(let err) = symBakRes {
                check(err.message.contains("symlink"), "fuzz symlink: repair refuses symlinked backup target")
            } else {
                check(false, "fuzz symlink: repair must refuse symlinked backup target")
            }
            check((try? String(contentsOfFile: evilTarget, encoding: .utf8)) == "sentinel",
                  "fuzz symlink: symlinked backup target file untouched")
        }

        // Issue #57 ([LOG-03]): verify ControlSocketServer & OwoCtlClient emitted structured JSONL to 0700/0600 sink
        // and owod config.changed (owo.toml) routes to .reloadLoggingConfig.
        do {
            let logFile = ipcLogDir + "/macros.jsonl"
            var dirSt = stat()
            check(lstat(ipcLogDir, &dirSt) == 0 && (dirSt.st_mode & 0o777) == 0o700,
                  "IPC JSONL log dir created with mode 0700")
            var fileSt = stat()
            check(lstat(logFile, &fileSt) == 0 && (fileSt.st_mode & 0o777) == 0o600,
                  "IPC JSONL log file created with mode 0600")
            let raw = (try? String(contentsOfFile: logFile, encoding: .utf8)) ?? ""
            let lines = raw.split(separator: "\n").map(String.init)
            check(!lines.isEmpty, "IPC JSONL log file contains structured records")
            var sawRpcListening = false
            var allValidJson = true
            for line in lines {
                guard let data = line.data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      obj["service"] as? String == "macros",
                      obj["ts"] is String,
                      obj["level"] is String,
                      obj["target"] is String,
                      obj["fields"] is [String: Any] else {
                    allValidJson = false
                    break
                }
                if obj["event"] as? String == "rpc.listening" { sawRpcListening = true }
            }
            check(allValidJson, "every IPC JSONL record conforms to canonical schema")
            check(sawRpcListening, "ControlSocketServer emitted structured rpc.listening JSONL event")

            let snap = RpcRuntimeSnapshot(
                version: "0.2.0",
                pid: 1,
                uptimeSecs: 1,
                nowEpochSecs: 1_700_000_000,
                config: .default,
                configWarning: nil,
                registeredHotkeyCount: 0,
                policy: .defaultOpen,
                accessibilityGranted: false,
                automationPermissions: [:]
            )
            let cfgChanged = dispatchOwoCtlInbound(
                envelope: [
                    "type": "notify",
                    "method": "config.changed",
                    "params": ["file": "owo.toml", "generation": 2],
                ],
                snapshot: snap,
                isMacroExecuting: false,
                lastConfigBlake3: nil,
                nextApprovalId: { "apr_test" }
            )
            check(cfgChanged.sideEffect == .reloadLoggingConfig,
                  "owod config.changed for owo.toml routes to .reloadLoggingConfig")
            let evtChanged = dispatchOwoCtlInbound(
                envelope: [
                    "type": "notify",
                    "method": "event.emit",
                    "params": ["topic": "config.owo.changed", "payload": [:]],
                ],
                snapshot: snap,
                isMacroExecuting: false,
                lastConfigBlake3: nil,
                nextApprovalId: { "apr_test" }
            )
            check(evtChanged.sideEffect == .reloadLoggingConfig,
                  "owod event.emit config.owo.changed routes to .reloadLoggingConfig")
        }

        // Issue #60 ([LIFE-03]): live AF_UNIX ACK-before-exit test for lifecycle.close_windows & lifecycle.quit
        do {
            guard let lifeDir = makePrivateTempDir(base: baseDir, prefix: "lf") else {
                fputs("FAIL: failed to create temp dir for lifecycle test\n", stderr)
                exit(1)
            }
            defer { try? FileManager.default.removeItem(atPath: lifeDir) }
            let lifeSock = lifeDir + "/life.sock"
            guard let listenFd = bindUnixListener(at: lifeSock, mode: 0o600) else {
                fputs("FAIL: failed to bind mock owod.sock for lifecycle test at \(lifeSock)\n", stderr)
                exit(1)
            }
            defer { _ = Darwin.close(listenFd) }

            let orderLock = NSLock()
            var eventOrder: [String] = []

            let serverDone = DispatchSemaphore(value: 0)
            let quitHookDone = DispatchSemaphore(value: 0)
            var helloHadLifecycle = false
            var registerHadLifecycle = false
            var closeWindowsOk = false
            var closeWindowsCount: Int? = nil
            var quitAckOk = false
            var quitAckAccepted = false
            var quitAckExiting = false
            var sawCleanEofAfterAck = false
            var hookReason: String? = nil
            var hookDeadlineMs: Int? = nil
            var hookRanOnMainThread = false

            DispatchQueue.global(qos: .userInitiated).async {
                defer { serverDone.signal() }
                let connFd = Darwin.accept(listenFd, nil, nil)
                guard connFd >= 0 else { return }
                defer { _ = Darwin.close(connFd) }
                var noSigPipe: Int32 = 1
                _ = setsockopt(connFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                var timeout = timeval(tv_sec: 2, tv_usec: 0)
                _ = withUnsafePointer(to: &timeout) { ptr in
                    setsockopt(connFd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
                }

                func readFrame() -> [String: Any]? {
                    var hdr = [UInt8](repeating: 0, count: 4)
                    var got = 0
                    while got < 4 {
                        let n = Darwin.read(connFd, &hdr[got], 4 - got)
                        if n <= 0 { return nil }
                        got += n
                    }
                    let len = Int((UInt32(hdr[0]) << 24) | (UInt32(hdr[1]) << 16) | (UInt32(hdr[2]) << 8) | UInt32(hdr[3]))
                    guard len > 0 && len <= owoCtlMaxFrameBytes else { return nil }
                    var payload = [UInt8](repeating: 0, count: len)
                    var pgot = 0
                    while pgot < len {
                        let n = Darwin.read(connFd, &payload[pgot], len - pgot)
                        if n <= 0 { return nil }
                        pgot += n
                    }
                    guard case .success(let env) = decodeOwoCtlPayload(Data(payload)) else { return nil }
                    return env
                }

                func writeFrame(_ env: [String: Any]) -> Bool {
                    guard case .success(let frame) = encodeOwoCtlFrame(env) else { return false }
                    return frame.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return false }
                        var sent = 0
                        while sent < frame.count {
                            let n = Darwin.write(connFd, base.advanced(by: sent), frame.count - sent)
                            if n <= 0 { return false }
                            sent += n
                        }
                        return true
                    }
                }

                // 1. Handshake: hello + register
                guard let hello = readFrame(),
                      let helloId = jsonStrictInt64(hello["id"]),
                      (hello["method"] as? String) == "hello" else { return }
                let helloCaps = (hello["params"] as? [String: Any])?["capabilities"] as? [String] ?? []
                helloHadLifecycle = helloCaps.contains("lifecycle")
                _ = writeFrame([
                    "type": "res",
                    "id": helloId,
                    "ok": true,
                    "result": [
                        "protocol": "owo-ctl",
                        "negotiated_protocol_version": "2.0.0",
                        "server_protocol_version": "2.0.0",
                        "server_min_protocol_version": "2.0.0",
                        "daemon_version": "0.2.0-test",
                        "session_id": "ses_0123456789abcdef",
                        "max_frame_bytes": 262_144,
                        "ping_interval_ms": 15_000,
                        "idle_timeout_ms": 45_000,
                        "capabilities": ["registry", "state", "events", "components"],
                        "snapshot": ["theme_preset": "owo_brass", "config_rev": 1],
                    ],
                ])

                guard let reg = readFrame(),
                      let regId = jsonStrictInt64(reg["id"]),
                      (reg["method"] as? String) == "register" else { return }
                let regCaps = (reg["params"] as? [String: Any])?["capabilities"] as? [String] ?? []
                registerHadLifecycle = regCaps.contains("lifecycle")
                _ = writeFrame([
                    "type": "res",
                    "id": regId,
                    "ok": true,
                    "result": ["registered": true, "service_id": "macros", "registry_rev": 1],
                ])

                func awaitRes(for reqId: Int64) -> [String: Any]? {
                    for _ in 0..<24 {
                        guard let frame = readFrame() else { return nil }
                        let ftype = frame["type"] as? String
                        if ftype == "res", jsonStrictInt64(frame["id"]) == reqId {
                            return frame
                        }
                        if ftype == "req", let cid = jsonStrictInt64(frame["id"]) {
                            let m = frame["method"] as? String ?? ""
                            if m == "event.subscribe" {
                                _ = writeFrame(["type": "res", "id": cid, "ok": true, "result": ["subscribed": []]])
                            } else if m == "config.get" {
                                _ = writeFrame(["type": "res", "id": cid, "ok": true, "result": ["file": "macros.toml", "generation": 1, "blake3": String(repeating: "0", count: 64), "config": [:]]])
                            }
                        }
                    }
                    return nil
                }

                // 2. Send lifecycle.close_windows -> expect { closed_count: 0 }, connection stays open
                guard writeFrame([
                    "type": "req",
                    "id": 200,
                    "method": "lifecycle.close_windows",
                    "params": ["all": true],
                ]) else { return }
                if let closeRes = awaitRes(for: 200) {
                    closeWindowsOk = (closeRes["ok"] as? Bool) == true
                    closeWindowsCount = (closeRes["result"] as? [String: Any])?["closed_count"] as? Int
                }

                // 3. Send lifecycle.quit -> expect complete ACK frame BEFORE peer closes socket
                guard writeFrame([
                    "type": "req",
                    "id": 202,
                    "method": "lifecycle.quit",
                    "params": ["reason": "component_restart", "deadline_ms": 5000],
                ]) else { return }
                if let quitRes = awaitRes(for: 202) {
                    quitAckOk = (quitRes["ok"] as? Bool) == true
                    let resultObj = quitRes["result"] as? [String: Any]
                    quitAckAccepted = (resultObj?["accepted"] as? Bool) == true
                    quitAckExiting = (resultObj?["exiting"] as? Bool) == true
                    orderLock.lock()
                    eventOrder.append("ack_received")
                    orderLock.unlock()
                }

                // 4. Verify peer closes the socket cleanly after sending ACK (EOF)
                var eofByte: UInt8 = 0
                let eofRead = Darwin.read(connFd, &eofByte, 1)
                sawCleanEofAfterAck = (eofRead == 0)
                orderLock.lock()
                eventOrder.append("peer_eof")
                orderLock.unlock()
            }

            let lifeSnap = RpcRuntimeSnapshot(
                version: "0.2.0-test",
                pid: UInt32(getpid()),
                uptimeSecs: 1,
                nowEpochSecs: 1_700_000_000,
                config: .default,
                configWarning: nil,
                registeredHotkeyCount: 4,
                policy: .defaultOpen,
                accessibilityGranted: true,
                automationPermissions: [:]
            )
            let lifeClient = OwoCtlClient(
                version: "0.2.0-test",
                socketPathOverride: lifeSock,
                captureSnapshot: { _, _ in lifeSnap },
                executeRpcSideEffect: { _, _ in nil },
                isMacroExecuting: { false },
                onConfigChanged: {},
                onBrokeredConfig: { _ in },
                onDrainAndExit: { _ in },
                onLifecycleQuit: { reason, deadlineMs in
                    hookRanOnMainThread = Thread.isMainThread
                    hookReason = reason
                    hookDeadlineMs = deadlineMs
                    orderLock.lock()
                    eventOrder.append("quit_hook")
                    orderLock.unlock()
                    quitHookDone.signal()
                },
                nextApprovalId: generateApprovalCardId
            )
            lifeClient.start()
            defer { lifeClient.stop() }

            let deadline = Date().addingTimeInterval(4.0)
            var srvFinished = false
            var hookFinished = false
            while Date() < deadline {
                if !srvFinished && serverDone.wait(timeout: .now()) == .success { srvFinished = true }
                if !hookFinished && quitHookDone.wait(timeout: .now()) == .success { hookFinished = true }
                if srvFinished && hookFinished { break }
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }

            check(srvFinished && hookFinished, "LIFE-03 IPC: mock owod exchange and quit hook both completed")
            check(helloHadLifecycle, "LIFE-03 IPC: hello advertises 'lifecycle' capability")
            check(registerHadLifecycle, "LIFE-03 IPC: register advertises 'lifecycle' capability")
            check(closeWindowsOk && closeWindowsCount == 0, "LIFE-03 IPC: lifecycle.close_windows returns { closed_count: 0 }")
            check(quitAckOk && quitAckAccepted && quitAckExiting, "LIFE-03 IPC: lifecycle.quit returns { accepted: true, exiting: true }")
            check(sawCleanEofAfterAck, "LIFE-03 IPC: peer closes socket cleanly AFTER flushing ACK frame")
            check(hookRanOnMainThread, "LIFE-03 IPC: onLifecycleQuit executes on main queue")
            check(hookReason == "component_restart" && hookDeadlineMs == 5000,
                  "LIFE-03 IPC: onLifecycleQuit receives reason and deadline_ms")
            check(lifeClient.clientState == OwoCtlClientState.stopped, "LIFE-03 IPC: client transitions to .stopped without reconnecting")
            orderLock.lock()
            let recordedOrder = eventOrder
            orderLock.unlock()
            let ackIdx = recordedOrder.firstIndex(of: "ack_received")
            let eofIdx = recordedOrder.firstIndex(of: "peer_eof")
            check(ackIdx != nil && eofIdx != nil && (ackIdx ?? 1) < (eofIdx ?? 0),
                  "LIFE-03 IPC: caller receives complete ACK frame before peer EOF (order=\(recordedOrder))")
        }

        print("owo-macros AF_UNIX integration tests: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
