// Loopback AF_UNIX integration tests for ControlSocketServer, OwoCtlClient, isSafeLocalSocket, and verifyLocalUnixPeer.
// Compiled and executed via `./install.sh test`.
import Darwin
import Foundation

// MARK: - Minimal Host Hooks Required by src/rpc_server.swift

let owoFolder = NSString(string: "~/.config/owo").expandingTildeInPath
let macrosFile = owoFolder + "/macros.toml"
var owoCtlClient: OwoCtlClient?

enum ConfigFileRead: Equatable {
    case missing
    case loaded(String)
    case unusable(String)
}

enum LocalFileError: Error, LocalizedError {
    case symlinkNotAllowed(String)
    case permissionFailed(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .symlinkNotAllowed(let path): return "refusing symlink at \(path)"
        case .permissionFailed(let path): return "failed to set required permissions on \(path)"
        case .writeFailed(let path): return "failed to write \(path)"
        }
    }
}

func log(_ line: String) {}

func ensurePrivateDirectory(_ path: String) throws {
    var st = stat()
    if lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
        throw LocalFileError.symlinkNotAllowed(path)
    }
    try FileManager.default.createDirectory(
        atPath: path,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
    guard chmod(path, 0o700) == 0 else {
        throw LocalFileError.permissionFailed(path)
    }
}

func writePrivateFile(_ content: String, to path: String) throws {
    try content.write(toFile: path, atomically: true, encoding: .utf8)
    guard chmod(path, 0o600) == 0 else {
        throw LocalFileError.permissionFailed(path)
    }
}

func loadConfigFromDisk(prefetchedToml: ConfigFileRead? = nil) -> (config: MacrosConfig, warning: String?, fileState: ConfigFileRead) {
    (.default, nil, .missing)
}

func currentRegisteredHotkeyCount() -> Int { 0 }
func openApprovalUI() {}
func reloadConfigIfChanged(prefetchedToml: ConfigFileRead? = nil) {}
func executeApprovedMacroAction(slot: MacroSlot, action: MacroAction) {}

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
    let bindRc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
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
                    policy: MacrosMcpPolicy(tier: .readOnly, reason: nil),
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
                    nextApprovalId: generateApprovalCardId,
                    logMessage: { _ in }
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
                                "negotiated_version": owoCtlProtocolVersion,
                                "max_frame_bytes": owoCtlMaxFrameBytes,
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
        }

        print("owo-macros AF_UNIX integration tests: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
