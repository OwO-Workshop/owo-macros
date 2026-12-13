import Darwin
import Foundation
import XCTest
@testable import OwoCtlSwift

/// In-memory transport for deterministic protocol, interleaved push, and cold `launchd` tests.
private final class InMemoryTransport: OwoCtlTransport {
    private var readBuffer: Data
    private(set) var writtenBytes = Data()
    private(set) var isClosed = false

    init(incomingFrames: [Data] = []) {
        var combined = Data()
        for f in incomingFrames { combined.append(f) }
        self.readBuffer = combined
    }

    func enqueue(_ data: Data) {
        readBuffer.append(data)
    }

    func readExact(count: Int) throws -> Data {
        guard count >= 0 else {
            throw OwoCtlError.invalidParams("readExact count must be >= 0")
        }
        guard readBuffer.count >= count else {
            throw OwoCtlError.invalidFrame("in-memory EOF (\(readBuffer.count)/\(count))")
        }
        let chunk = readBuffer.prefix(count)
        readBuffer.removeFirst(count)
        return Data(chunk)
    }

    func writeAll(_ data: Data) throws {
        writtenBytes.append(data)
    }

    func pollReadable(timeoutMs: Int32) throws -> Bool {
        guard timeoutMs >= 0 else {
            throw OwoCtlError.invalidParams("pollReadable timeoutMs must be >= 0")
        }
        return !readBuffer.isEmpty
    }

    func close() {
        isClosed = true
    }
}

final class OwoCtlSwiftTests: XCTestCase {
    // MARK: - Wire Framing & Fail-Closed Negative Tests

    func testEnvelopeRoundTripAllVariantsAndUInt64Precision() throws {
        let bigUInt: UInt64 = UInt64(Int64.max) + 123_456
        let envelopes: [WireEnvelope] = [
            .req(id: 1, method: "hello", params: ["protocol": .string("owo-ctl"), "big": .uint(bigUInt)]),
            .resOk(id: 1, result: ["registered": .bool(true), "registry_rev": .uint(bigUInt)]),
            .resErr(id: 3, error: ErrorObject(code: .cycleDetected, message: "loop blocked", retryable: false)),
            .notify(method: "log.emit", seq: bigUInt, tsMs: 1_700_000_000, params: ["message": .string("macro.fired")]),
            .ping(tsMs: bigUInt),
            .pong(tsMs: bigUInt),
        ]

        for env in envelopes {
            let encoded = try WireCodec.encodeEnvelope(env)
            let declaredLen = WireCodec.readBigEndianUInt32(encoded, offset: 0)
            XCTAssertEqual(Int(declaredLen), encoded.count - FRAME_HEADER_LEN)
            let decoded = try WireCodec.decodeEnvelopeFrame(encoded)
            XCTAssertEqual(decoded, env)
        }
    }

    func testInbandBit31AndReservedBit30FailClosed() throws {
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let inbandBytes = try WireCodec.encodeInbandFrame(streamId: 7, payload: payload)
        let headerWord = WireCodec.readBigEndianUInt32(inbandBytes, offset: 0)
        XCTAssertNotEqual(headerWord & INBAND_FRAME_BIT, 0)
        XCTAssertEqual(headerWord & CBOR_RESERVED_BIT, 0)

        let decoded = try WireCodec.decodeWireFrame(inbandBytes)
        XCTAssertEqual(decoded, .inband(InbandFrame(streamId: 7, payload: payload)))

        XCTAssertThrowsError(try WireCodec.decodeEnvelopeFrame(inbandBytes)) { err in
            guard case OwoCtlError.invalidFrame = err else {
                return XCTFail("Expected invalidFrame, got \(err)")
            }
        }

        // Bit 30 (reserved CBOR), zero-length, short inband (< 4 B), and legacy NDJSON crosstalk.
        XCTAssertThrowsError(try WireCodec.parseWireHeader(CBOR_RESERVED_BIT | 16)) { err in
            guard case OwoCtlError.invalidFrame = err else { return XCTFail("Expected invalidFrame, got \(err)") }
        }
        XCTAssertThrowsError(try WireCodec.parseWireHeader(0)) { err in
            guard case OwoCtlError.invalidFrame = err else { return XCTFail("Expected invalidFrame, got \(err)") }
        }
        XCTAssertThrowsError(try WireCodec.parseWireHeader(INBAND_FRAME_BIT | 3)) { err in
            guard case OwoCtlError.invalidFrame = err else { return XCTFail("Expected invalidFrame, got \(err)") }
        }
        XCTAssertThrowsError(try WireCodec.parseWireHeader(0x7B22_7479)) { err in
            guard case OwoCtlError.frameTooLarge = err else { return XCTFail("Expected frameTooLarge, got \(err)") }
        }

        // Strict envelope negative checks: unknown field, id=0, ok=true with error.
        let unknownField = Data(#"{"type":"ping","ts_ms":1,"extra":true}"#.utf8)
        XCTAssertThrowsError(try WireCodec.decodePayload(unknownField))
        let zeroId = Data(#"{"type":"req","id":0,"method":"hello","params":{}}"#.utf8)
        XCTAssertThrowsError(try WireCodec.decodePayload(zeroId))
        let okWithError = Data(#"{"type":"res","id":1,"ok":true,"result":{},"error":{"code":"INTERNAL_ERROR","message":"x"}}"#.utf8)
        XCTAssertThrowsError(try WireCodec.decodePayload(okWithError))
    }

    func testMinimalRustWireDefaultsOpenRiskTierAndSemverLeadingZeroRejection() throws {
        // Minimal Rust-serialized JSON omitting `#[serde(default, skip_serializing_if = ...)]` fields.
        let minHello = Data(#"{"protocol":"owo-ctl","protocol_version":"2.0.0","min_protocol_version":"2.0.0","role":"product","client":{"version":"2.0.0","pid":12,"instance_id":"i1"}}"#.utf8)
        let hello = try JSONDecoder().decode(HelloParams.self, from: minHello)
        XCTAssertEqual(hello.maxFrameBytes, UInt32(MAX_FRAME_BYTES))
        XCTAssertTrue(hello.features.isEmpty)

        let minCall = Data(#"{"service_id":"buddy","action":"animate"}"#.utf8)
        let call = try JSONDecoder().decode(ServiceCallParams.self, from: minCall)
        XCTAssertTrue(call.arguments.isEmpty)
        XCTAssertTrue(call.callStack.isEmpty)

        let minCmd = Data(#"{"name":"buddy.ping","description":"Ping","input_schema":{},"output_schema":{},"risk_tier":"future_tier","requires_approval":false}"#.utf8)
        let cmd = try JSONDecoder().decode(CommandSpec.self, from: minCmd)
        XCTAssertEqual(cmd.riskTier, .unknown("future_tier"))
        XCTAssertFalse(cmd.idempotent)

        let minSurf = Data(#"{"surface":"mux","title":"Mux","description":"Terminal"}"#.utf8)
        let surf = try JSONDecoder().decode(SurfaceSpec.self, from: minSurf)
        XCTAssertFalse(surf.supportsCapture)
        XCTAssertFalse(surf.supportsInject)

        // LogLevel.off decodes cleanly.
        let offLevel = try JSONDecoder().decode(LogLevel.self, from: Data(#""off""#.utf8))
        XCTAssertEqual(offLevel, .off)

        // Leading zeros in SemVer fail closed.
        XCTAssertThrowsError(try ProtocolVersion(parsing: "01.0.0"))
        XCTAssertNoThrow(try ProtocolVersion(parsing: "2.0.0"))
    }

    func testJsonDepthLimit64PassesAnd65FailsClosed() throws {
        let okNested = Data((String(repeating: "[", count: 64) + String(repeating: "]", count: 64)).utf8)
        XCTAssertNoThrow(try WireCodec.checkJsonDepth(okNested, maxDepth: 64))

        let tooDeep = Data((String(repeating: "[", count: 65) + String(repeating: "]", count: 65)).utf8)
        XCTAssertThrowsError(try WireCodec.checkJsonDepth(tooDeep, maxDepth: 64)) { err in
            XCTAssertEqual(err as? OwoCtlError, .jsonDepthExceeded(maxDepth: 64))
        }

        let inString = Data(#"{"text":"{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{"}"#.utf8)
        XCTAssertNoThrow(try WireCodec.checkJsonDepth(inString, maxDepth: 64))
    }

    func testTrailingNewlineAndInvalidUtf8FailClosed() {
        let trailingLF = Data("{\"type\":\"ping\",\"ts_ms\":1}\n".utf8)
        XCTAssertThrowsError(try WireCodec.decodePayload(trailingLF)) { err in
            guard case OwoCtlError.invalidFrame = err else { return XCTFail("Expected invalidFrame, got \(err)") }
        }

        let badUtf8 = Data([0xFF, 0xFE, 0x80])
        XCTAssertThrowsError(try WireCodec.decodePayload(badUtf8)) { err in
            guard case OwoCtlError.invalidUtf8 = err else { return XCTFail("Expected invalidUtf8, got \(err)") }
        }
    }

    // MARK: - Peer Auth & Cold launchd Re-Verification

    func testAuditTokenAndLaunchdActivationValidation() throws {
        XCTAssertThrowsError(try validateAuditTokenFields(.zero, expectedEuid: 501)) { err in
            guard case OwoCtlError.peerAuth = err else { return XCTFail("Expected peerAuth, got \(err)") }
        }
        XCTAssertThrowsError(try validateAuditTokenFields(.invalidSentinel, expectedEuid: 501)) { err in
            guard case OwoCtlError.peerAuth = err else { return XCTFail("Expected peerAuth, got \(err)") }
        }

        // Negative-cast PID (> Int32.max) and egid/pid mismatches MUST fail closed.
        let overflowPidToken = try AuditToken(words: [0, 501, 20, 501, 20, UInt32(Int32.max) + 1, 0, 1])
        XCTAssertThrowsError(try validateAuditTokenFields(overflowPidToken, expectedEuid: 501))

        let sameUidToken = try AuditToken(words: [0, 501, 20, 501, 20, 4242, 0, 99])
        XCTAssertThrowsError(try validateAuditTokenFields(sameUidToken, expectedEuid: 501, expectedEgid: 21, expectedPid: 4242))
        XCTAssertThrowsError(try validateAuditTokenFields(sameUidToken, expectedEuid: 501, expectedEgid: 20, expectedPid: 4243))

        let direct = try validateLaunchdActivationPeer(
            peerUid: 501, peerGid: 20, peerPid: 4242, expectedUid: 501,
            auditToken: sameUidToken, allowLaunchdActivation: false
        )
        XCTAssertEqual(direct, .directSameUid)

        let launchdToken = try AuditToken(words: [0, 0, 0, 0, 0, 1, 0, 1])
        let cold = try validateLaunchdActivationPeer(
            peerUid: 0, peerGid: 0, peerPid: 1, expectedUid: 501,
            auditToken: launchdToken, allowLaunchdActivation: true
        )
        XCTAssertEqual(cold, .coldLaunchd)

        XCTAssertThrowsError(try validateLaunchdActivationPeer(
            peerUid: 0, peerGid: 0, peerPid: 1, expectedUid: 501,
            auditToken: launchdToken, allowLaunchdActivation: false
        )) { err in
            XCTAssertEqual(err as? OwoCtlError, .peerUidMismatch(peerUid: 0, expectedUid: 501))
        }

        // Warm handoff succeeds when token.euid == expectedUid and fails closed when token.euid mismatches.
        let warmToken = try AuditToken(words: [0, 501, 20, 501, 20, 8888, 0, 7])
        XCTAssertEqual(try validateLaunchdActivationPeer(
            peerUid: 0, peerGid: 0, peerPid: 8888, expectedUid: 501,
            auditToken: warmToken, allowLaunchdActivation: true
        ), .warmHandoff)

        let wrongWarmToken = try AuditToken(words: [0, 502, 20, 502, 20, 8888, 0, 7])
        XCTAssertThrowsError(try validateLaunchdActivationPeer(
            peerUid: 0, peerGid: 0, peerPid: 8888, expectedUid: 501,
            auditToken: wrongWarmToken, allowLaunchdActivation: true
        )) { err in
            XCTAssertEqual(err as? OwoCtlError, .peerUidMismatch(peerUid: 502, expectedUid: 501))
        }
    }

    func testColdLaunchdPostHandshakeReverificationAndInterleavedFrames() throws {
        let helloResult = HelloResult(
            daemonVersion: "2.0.0",
            sessionId: "ses_0123456789abcdef",
            maxFrameBytes: UInt32(MAX_FRAME_BYTES),
            pingIntervalMs: 0,
            idleTimeoutMs: 45_000,
            capabilities: ["registry", "state"],
            snapshot: HelloSnapshot(themePreset: "owo_brass", configRev: 1),
            features: [FEATURE_INBAND_STREAMS],
            clientId: "cli_test_1",
            hubEpoch: 3
        )
        let resFrame = try WireCodec.encodeEnvelope(.resOk(id: 1, result: try encodeToJSONObject(helloResult)))
        let pingFrame = try WireCodec.encodeEnvelope(.ping(tsMs: 777))
        let notifyFrame = try WireCodec.encodeEnvelope(.notify(
            method: "state.delta",
            seq: 9,
            tsMs: 1_700_000_000,
            params: ["service_id": .string("buddy"), "key": .string("minigame"), "removed": .bool(false), "updated_at_unix_ms": .int(100)]
        ))
        let callResFrame = try WireCodec.encodeEnvelope(.resOk(id: 3, result: ["ok": .bool(true)]))

        let launchdToken = try AuditToken(words: [0, 0, 0, 0, 0, 1, 0, 1])
        let launchdPeer = VerifiedPeer(euid: 0, egid: 0, pid: 1, pidversion: 1, auditToken: launchdToken)

        let daemonToken = try AuditToken(words: [0, 501, 20, 501, 20, 5150, 0, 12])
        let daemonPeer = VerifiedPeer(euid: 501, egid: 20, pid: 5150, pidversion: 12, auditToken: daemonToken)

        let helloParams = HelloParams(
            role: .product,
            client: ClientIdentity(serviceId: "macros", version: "2.0.0", pid: 999, instanceId: "inst-1"),
            features: [FEATURE_INBAND_STREAMS]
        )

        // 1. Transitions cleanly from cold launchd to user-UID daemon AND survives interleaved ping + notify during RPC.
        let okTransport = InMemoryTransport(incomingFrames: [resFrame, pingFrame, notifyFrame, callResFrame])
        let okClient = OwoCtlClient(
            transport: okTransport,
            peer: launchdPeer,
            reverifyPeer: { _, _ in daemonPeer }
        )
        let negotiated = try okClient.handshake(helloParams)
        XCTAssertEqual(negotiated.hubEpoch, 3)
        XCTAssertEqual(okClient.peer.pid, 5150)

        let callResult = try okClient.callService(ServiceCallParams(
            serviceId: "buddy", action: "animate", arguments: [:], callStack: ["macros"]
        ))
        XCTAssertEqual(callResult["ok"]?.boolValue, true)

        // Verify interleaved notify was preserved (not dropped!) and surfaced immediately via waitForNextFrame(0).
        XCTAssertTrue(okClient.hasBufferedIncoming)
        let bufferedFrame = try okClient.waitForNextFrame(timeoutMs: 0)
        XCTAssertFalse(okClient.hasBufferedIncoming)
        guard case .some(.control(.notify("state.delta", 9, _, _))) = bufferedFrame else {
            return XCTFail("Expected buffered state.delta notify, got \(String(describing: bufferedFrame))")
        }

        // 2. Fails closed if peer stays at launchd or reverifyPeer is nil.
        let stuckClient = OwoCtlClient(
            transport: InMemoryTransport(incomingFrames: [resFrame]),
            peer: launchdPeer,
            reverifyPeer: { _, _ in launchdPeer }
        )
        XCTAssertThrowsError(try stuckClient.handshake(helloParams))
        XCTAssertFalse(stuckClient.isHandshaken)

        let noReverifyClient = OwoCtlClient(
            transport: InMemoryTransport(incomingFrames: [resFrame]),
            peer: launchdPeer,
            reverifyPeer: nil
        )
        XCTAssertThrowsError(try noReverifyClient.handshake(helloParams))
    }

    // MARK: - Socket Path Resolution, Permissions & Listener Safety

    func testSocketPathResolutionAndFallback() throws {
        let viaOwoHome = try resolveSocketPath(
            envCtlSock: nil, envRuntimeDir: nil, envOwoHome: "/tmp/owo-root",
            homeDir: "/tmp/ignored", darwinTempDir: "/var/folders/xx"
        )
        XCTAssertEqual(viaOwoHome, "/tmp/owo-root/global/run/owod.sock")

        let viaHome = try resolveSocketPath(
            envCtlSock: nil, envRuntimeDir: nil, envOwoHome: nil,
            homeDir: "/tmp/home-a", darwinTempDir: "/var/folders/xx"
        )
        XCTAssertEqual(viaHome, "/tmp/home-a/.owo/global/run/owod.sock")

        let longHome = "/tmp/" + String(repeating: "a", count: 95)
        let viaFallback = try resolveSocketPath(
            envCtlSock: nil, envRuntimeDir: nil, envOwoHome: longHome,
            homeDir: nil, darwinTempDir: "/tmp/dtmp"
        )
        XCTAssertEqual(viaFallback, "/tmp/dtmp/owo/owod.sock")

        XCTAssertThrowsError(try validateSocketPath("/tmp/../etc/owod.sock"))
    }

    func testListenerProtectsActiveSocketAndEnsuresIntermediateDirModes() throws {
        let baseDir = "/tmp/owo-safe-\(UUID().uuidString.prefix(8))"
        let nestedDir = "\(baseDir)/global/run"
        let sockPath = "\(nestedDir)/owod.sock"
        defer { try? FileManager.default.removeItem(atPath: baseDir) }

        let listener1 = try UnixSocketListener.bind(path: sockPath)
        defer { listener1.close() }

        // Every newly created intermediate directory must have mode 0700 (zero group/world bits).
        for dir in [baseDir, "\(baseDir)/global", nestedDir] {
            var st = stat()
            XCTAssertEqual(Darwin.lstat(dir, &st), 0)
            XCTAssertEqual(UInt32(st.st_mode) & 0o077, 0, "Intermediate dir \(dir) exposed group/world bits")
        }

        // Second bind on the same live socket MUST fail closed WITHOUT unlinking the live socket.
        XCTAssertThrowsError(try UnixSocketListener.bind(path: sockPath))
        var sockStat = stat()
        XCTAssertEqual(Darwin.lstat(sockPath, &sockStat), 0, "Failed second bind must not unlink live socket")
        XCTAssertEqual(sockStat.st_mode & S_IFMT, S_IFSOCK)
    }

    func testRealUnixSocketRoundTripWithLocalPeerToken() throws {
        let baseDir = "/tmp/owo-ctl-swift-\(UUID().uuidString.prefix(8))"
        let runDir = "\(baseDir)/run"
        let sockPath = "\(runDir)/owod.sock"
        defer { try? FileManager.default.removeItem(atPath: baseDir) }

        let listener = try UnixSocketListener.bind(path: sockPath)
        defer { listener.close() }

        final class ServerResultBox: @unchecked Sendable {
            private let lock = NSLock()
            var error: Error?
            var logMessage: String?

            func setLog(_ msg: String?) { lock.lock(); logMessage = msg; lock.unlock() }
            func setError(_ err: Error) { lock.lock(); error = err; lock.unlock() }
            func snapshot() -> (Error?, String?) { lock.lock(); defer { lock.unlock() }; return (error, logMessage) }
        }

        let serverReady = expectation(description: "server handled hello + register + service.call + log.emit")
        let resultBox = ServerResultBox()

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let conn = try listener.acceptVerified(timeoutMs: 3_000)
                defer { conn.close() }

                XCTAssertEqual(conn.peer.euid, Darwin.geteuid())
                XCTAssertEqual(conn.peer.pid, Darwin.getpid())
                XCTAssertFalse(conn.peer.auditToken.isAllZero)
                XCTAssertFalse(conn.peer.auditToken.isInvalidSentinel)

                func readFrame() throws -> WireEnvelope {
                    let hdr = try conn.readExact(count: FRAME_HEADER_LEN)
                    let word = try WireCodec.readHeaderWord(hdr)
                    let len = try WireCodec.validateJsonFrameHeader(word)
                    return try WireCodec.decodePayload(try conn.readExact(count: len))
                }

                guard case .req(let helloId, "hello", _) = try readFrame() else {
                    throw OwoCtlError.invalidFrame("expected hello request")
                }
                let helloRes = HelloResult(
                    daemonVersion: "2.0.0",
                    sessionId: "ses_abcdef0123456789",
                    pingIntervalMs: 0,
                    idleTimeoutMs: 45_000,
                    capabilities: ["registry", "state", "events", "log"],
                    features: [FEATURE_INBAND_STREAMS, FEATURE_RPC_CANCEL],
                    clientId: "cli_unix_rt",
                    hubEpoch: 7
                )
                try conn.writeAll(
                    try WireCodec.encodeEnvelope(.resOk(id: helloId, result: try encodeToJSONObject(helloRes)))
                )

                guard case .req(let regId, "register", let regParams) = try readFrame() else {
                    throw OwoCtlError.invalidFrame("expected register request")
                }
                XCTAssertEqual(regParams["service_id"]?.stringValue, "macros")
                let regRes = RegisterResult(registered: true, serviceId: "macros", registryRev: 1)
                try conn.writeAll(
                    try WireCodec.encodeEnvelope(.resOk(id: regId, result: try encodeToJSONObject(regRes)))
                )

                guard case .req(let callId, "service.call", let callParams) = try readFrame() else {
                    throw OwoCtlError.invalidFrame("expected service.call request")
                }
                XCTAssertEqual(callParams["service_id"]?.stringValue, "buddy")
                XCTAssertEqual(callParams["action"]?.stringValue, "minigame_input")
                try conn.writeAll(
                    try WireCodec.encodeEnvelope(.resOk(id: callId, result: ["accepted": .bool(true)]))
                )

                guard case .notify("log.emit", _, _, let logParams) = try readFrame() else {
                    throw OwoCtlError.invalidFrame("expected log.emit notify")
                }
                resultBox.setLog(logParams["message"]?.stringValue)
            } catch {
                resultBox.setError(error)
            }
            serverReady.fulfill()
        }

        let client = try OwoCtlClient.connect(path: sockPath, timeoutMs: 3_000)
        defer { client.close() }
        XCTAssertEqual(client.peer.euid, Darwin.geteuid())
        XCTAssertEqual(client.peer.pid, Darwin.getpid())

        let helloRes = try client.handshake(HelloParams(
            role: .product,
            client: ClientIdentity(
                serviceId: "macros",
                version: "2.0.0",
                pid: UInt32(Darwin.getpid()),
                instanceId: "test-rt"
            ),
            features: [FEATURE_INBAND_STREAMS, FEATURE_RPC_CANCEL]
        ))
        XCTAssertEqual(helloRes.clientId, "cli_unix_rt")
        XCTAssertEqual(client.hubEpoch, 7)

        let regRes = try client.register(RegisterParams(
            serviceId: "macros",
            version: "2.0.0",
            pid: UInt32(Darwin.getpid()),
            capabilities: ["commands", "events", "state"],
            abilities: AbilityManifest()
        ))
        XCTAssertTrue(regRes.registered)
        XCTAssertEqual(regRes.serviceId, "macros")

        let callResult = try client.callService(ServiceCallParams(
            serviceId: "buddy",
            action: "minigame_input",
            arguments: ["key": .string("k1")],
            callStack: ["macros"]
        ))
        XCTAssertEqual(callResult["accepted"]?.boolValue, true)

        try client.emitLog(LogEmitParams(
            service: "macros",
            kind: .event,
            message: "macro.fired",
            payload: .object(["key": .string("k1")])
        ))

        wait(for: [serverReady], timeout: 5.0)
        let (finalServerError, finalLogMsg) = resultBox.snapshot()

        XCTAssertNil(finalServerError)
        XCTAssertEqual(finalLogMsg, "macro.fired")
    }

    func testInsecureSocketPermissionsAndSymlinkFailClosed() throws {
        let baseDir = "/tmp/owo-perm-\(UUID().uuidString.prefix(8))"
        let sockPath = "\(baseDir)/owod.sock"
        defer { try? FileManager.default.removeItem(atPath: baseDir) }

        let listener = try UnixSocketListener.bind(path: sockPath)
        defer { listener.close() }

        XCTAssertEqual(Darwin.chmod(sockPath, 0o644), 0)
        XCTAssertThrowsError(try verifySocketFile(sockPath)) { err in
            guard case OwoCtlError.insecurePermissions = err else {
                return XCTFail("Expected insecurePermissions, got \(err)")
            }
        }

        let linkPath = "\(baseDir)/link.sock"
        XCTAssertEqual(Darwin.chmod(sockPath, 0o600), 0)
        XCTAssertEqual(Darwin.symlink(sockPath, linkPath), 0)
        XCTAssertThrowsError(try verifySocketFile(linkPath)) { err in
            guard case OwoCtlError.symlinkRefused = err else {
                return XCTFail("Expected symlinkRefused, got \(err)")
            }
        }

        // Insecure parent dir 0755 fails closed.
        XCTAssertEqual(Darwin.chmod(baseDir, 0o755), 0)
        XCTAssertThrowsError(try verifySocketDir(baseDir)) { err in
            guard case OwoCtlError.insecurePermissions = err else {
                return XCTFail("Expected insecurePermissions on dir, got \(err)")
            }
        }
    }

    func testCallStackMaxDepthAndCycleDetection() throws {
        let depth7 = ["s1", "s2", "s3", "s4", "s5", "s6", "s7"]
        let depth8 = try validateCallStack(depth7, targetService: "s8")
        XCTAssertEqual(depth8.count, MAX_CALL_STACK_DEPTH)

        XCTAssertThrowsError(try validateCallStack(depth8, targetService: "s9")) { err in
            guard case OwoCtlError.cycleDetected = err else {
                return XCTFail("Expected cycleDetected at max depth, got \(err)")
            }
        }

        XCTAssertThrowsError(try validateCallStack(["macros", "buddy"], targetService: "macros")) { err in
            guard case OwoCtlError.cycleDetected = err else {
                return XCTFail("Expected cycleDetected on re-entrant cycle, got \(err)")
            }
        }

        XCTAssertFalse(isValidServiceId("my_service"))
        XCTAssertTrue(isValidServiceId("my-service"))
    }

    // MARK: - Component Manifest (`owo-component.json`) Validation

    func testRepositoryOwoComponentJsonIsValidAndRejectsViolations() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let manifestURL = packageRoot.appendingPathComponent("owo-component.json")
        let data = try Data(contentsOf: manifestURL)
        let manifest = try ComponentManifest.loadAndValidate(data: data)
        XCTAssertEqual(manifest.schemaVersion, 2)
        XCTAssertEqual(manifest.serviceId, "macros")
        XCTAssertEqual(manifest.launch.bundleName, "OwO Macros.app")
        XCTAssertEqual(manifest.launch.executableRel, "Contents/MacOS/owo-macrosd")
        XCTAssertNil(manifest.launch.binRel)

        let badPath = "/" + "Users/example/bin/owo-macrosd"
        let adrViolation = Data("""
        {
          "schema_version": 2,
          "service_id": "macros",
          "version": "2.0.0",
          "launch": { "bin_rel": "\(badPath)" }
        }
        """.utf8)
        XCTAssertThrowsError(try ComponentManifest.loadAndValidate(data: adrViolation))

        let sideSock = Data("""
        {
          "schema_version": 2,
          "service_id": "macros",
          "version": "2.0.0",
          "direct_socket_path": "run/side.sock",
          "launch": { "bin_rel": "bin/owo-macrosd" }
        }
        """.utf8)
        XCTAssertThrowsError(try ComponentManifest.loadAndValidate(data: sideSock))

        let badBundle = Data("""
        {
          "schema_version": 2,
          "service_id": "macros",
          "version": "2.0.0",
          "launch": { "bundle_name": "../Bad.app" }
        }
        """.utf8)
        XCTAssertThrowsError(try ComponentManifest.loadAndValidate(data: badBundle))
    }

    // MARK: - Non-Blocking pollReadable & waitForNextFrame

    func testPollReadableNonBlockingTimeoutAndWaitForNextFrame() throws {
        let baseDir = "/tmp/owo-poll-\(UUID().uuidString.prefix(8))"
        let sockPath = "\(baseDir)/owod.sock"
        defer { try? FileManager.default.removeItem(atPath: baseDir) }

        let listener = try UnixSocketListener.bind(path: sockPath)
        defer { listener.close() }

        let sendPing = DispatchSemaphore(value: 0)
        let serverDone = expectation(description: "server sent delayed ping after idle poll")
        final class ErrBox: @unchecked Sendable {
            private let lock = NSLock()
            var err: Error?
            func set(_ e: Error) { lock.lock(); err = e; lock.unlock() }
            func get() -> Error? { lock.lock(); defer { lock.unlock() }; return err }
        }
        let errBox = ErrBox()

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let conn = try listener.acceptVerified(timeoutMs: 3_000)
                defer { conn.close() }
                _ = sendPing.wait(timeout: .now() + .seconds(3))
                try conn.writeAll(try WireCodec.encodeEnvelope(.ping(tsMs: 42)))
                // Keep socket open briefly while client reads the frame.
                Thread.sleep(forTimeInterval: 0.05)
            } catch {
                errBox.set(error)
            }
            serverDone.fulfill()
        }

        // Connect with full 2,000 ms SO_RCVTIMEO; waitForNextFrame(15) must return nil well below 500 ms.
        let client = try OwoCtlClient.connect(path: sockPath, timeoutMs: 2_000)
        defer { client.close() }

        XCTAssertFalse(client.hasBufferedIncoming)
        XCTAssertThrowsError(try client.waitForNextFrame(timeoutMs: -1)) { err in
            guard case OwoCtlError.invalidParams = err else {
                return XCTFail("Expected invalidParams for negative poll timeout, got \(err)")
            }
        }

        let start = Date()
        let idleFrame = try client.waitForNextFrame(timeoutMs: 15)
        let elapsedMs = Date().timeIntervalSince(start) * 1_000
        XCTAssertNil(idleFrame)
        XCTAssertLessThan(elapsedMs, 500, "waitForNextFrame(15) must not block on 2,000 ms SO_RCVTIMEO (took \(elapsedMs) ms)")

        sendPing.signal()
        let received = try client.waitForNextFrame(timeoutMs: 1_000)
        XCTAssertEqual(received, .control(.ping(tsMs: 42)))

        wait(for: [serverDone], timeout: 5.0)
        XCTAssertNil(errBox.get())

        // After close, waitForNextFrame fails closed with EBADF ioError.
        client.close()
        XCTAssertThrowsError(try client.waitForNextFrame(timeoutMs: 15)) { err in
            guard case OwoCtlError.ioError(_, let code, _) = err else {
                return XCTFail("Expected ioError on closed socket, got \(err)")
            }
            XCTAssertEqual(code, EBADF)
        }
    }

    // MARK: - service.discover DTOs & Client RPC

    func testServiceDiscoverEncodesRequestAndDecodesMacroLayersAndPid() throws {
        let helloResult = HelloResult(
            daemonVersion: "2.0.0",
            sessionId: "ses_1234567890abcdef",
            pingIntervalMs: 0,
            idleTimeoutMs: 45_000,
            clientId: "cli_discover_1",
            hubEpoch: 2
        )
        let helloResFrame = try WireCodec.encodeEnvelope(.resOk(id: 1, result: try encodeToJSONObject(helloResult)))

        let djLayer = MacroLayerSpec(
            layerId: "dj_deck",
            whenState: MacroLayerTrigger(serviceId: "dj", key: "dj.deck", summaryState: .working),
            ttlMs: 120_000,
            priority: 4
        )
        let discoverResult = ServiceDiscoverResult(products: [
            ProductAbilitiesRecord(
                serviceId: "dj",
                version: "1.2.3",
                online: true,
                pid: 4242,
                capabilities: ["commands", "state"],
                abilities: AbilityManifest(macroLayers: [djLayer])
            )
        ])
        let discoverResFrame = try WireCodec.encodeEnvelope(.resOk(id: 3, result: try encodeToJSONObject(discoverResult)))

        let token = try AuditToken(words: [0, 501, 20, 501, 20, 999, 0, 1])
        let peer = VerifiedPeer(euid: 501, egid: 20, pid: 999, pidversion: 1, auditToken: token)
        let transport = InMemoryTransport(incomingFrames: [helloResFrame, discoverResFrame])
        let client = OwoCtlClient(transport: transport, peer: peer)

        _ = try client.handshake(HelloParams(
            role: .product,
            client: ClientIdentity(serviceId: "macros", version: "2.0.0", pid: 100, instanceId: "macros-100")
        ))

        let res = try client.discoverServices(ServiceDiscoverParams(serviceId: "dj", includeOffline: true))
        XCTAssertEqual(res.products.count, 1)
        XCTAssertEqual(res.products[0].serviceId, "dj")
        XCTAssertEqual(res.products[0].pid, 4242)
        XCTAssertEqual(res.products[0].abilities.macroLayers, [djLayer])

        // Decode the second written frame from transport to verify exact wire method & params.
        let written = transport.writtenBytes
        let firstLen = Int(WireCodec.readBigEndianUInt32(written, offset: 0))
        let secondOffset = FRAME_HEADER_LEN + firstLen
        let secondLen = Int(WireCodec.readBigEndianUInt32(written, offset: secondOffset))
        let secondPayload = written.subdata(in: (secondOffset + FRAME_HEADER_LEN)..<(secondOffset + FRAME_HEADER_LEN + secondLen))
        let secondEnv = try WireCodec.decodePayload(secondPayload)
        guard case .req(3, "service.discover", let reqParams) = secondEnv else {
            return XCTFail("Expected req(3, service.discover), got \(secondEnv)")
        }
        XCTAssertEqual(reqParams["service_id"]?.stringValue, "dj")
        XCTAssertEqual(reqParams["include_offline"]?.boolValue, true)

        // Validation rejects invalid service_id and pid == 0.
        XCTAssertThrowsError(try ServiceDiscoverParams(serviceId: "Bad_Service").validate())
        XCTAssertThrowsError(try ProductAbilitiesRecord(
            serviceId: "dj",
            version: "1.0.0",
            online: true,
            pid: 0,
            abilities: AbilityManifest()
        ).validate())
    }
}
