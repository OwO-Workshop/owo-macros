import Foundation

/// Bidirectional `owo-ctl` v2 Swift client using odd request IDs (`1, 3, 5, ...`),
/// mandatory frame #1 `hello` handshake, cold `launchd` post-handshake `LOCAL_PEERTOKEN`
/// re-verification, and fail-closed `u32 BE` JSON framing.
public final class OwoCtlClient<Transport: OwoCtlTransport> {
    public typealias PeerReverifyHandler = (Transport, PeerAuthPolicy) throws -> VerifiedPeer

    private let transport: Transport
    public private(set) var peer: VerifiedPeer
    private let authPolicy: PeerAuthPolicy
    private let reverifyPeer: PeerReverifyHandler?
    private var nextRequestId: UInt64 = 1
    public private(set) var maxFrameBytes: Int = MAX_FRAME_BYTES
    public private(set) var isHandshaken: Bool = false
    public private(set) var negotiatedFeatures: [String] = []
    public private(set) var hubEpoch: UInt64?
    public private(set) var clientId: String?
    public private(set) var lastSeenSeq: UInt64?

    public init(
        transport: Transport,
        peer: VerifiedPeer,
        authPolicy: PeerAuthPolicy = .clientDefault,
        reverifyPeer: PeerReverifyHandler? = nil
    ) {
        self.transport = transport
        self.peer = peer
        self.authPolicy = authPolicy
        self.reverifyPeer = reverifyPeer
    }

    /// Allocates the next odd client request ID (`1, 3, 5, ...`).
    public func allocateRequestId() -> UInt64 {
        let id = nextRequestId
        nextRequestId = nextRequestId &+ 2
        return id
    }

    /// Executes the mandatory frame #1 `hello` handshake and enforces cold `launchd`
    /// (`euid == 0 && pid == 1`) post-handshake `LOCAL_PEERTOKEN` re-verification.
    public func handshake(_ hello: HelloParams) throws -> HelloResult {
        try hello.validate()
        let paramsObj = try encodeToJSONObject(hello)
        let resultObj = try callRawUnchecked(method: "hello", params: paramsObj)
        let res = try decodeFromJSONObject(HelloResult.self, from: resultObj)
        try res.validate()

        if res.negotiatedProtocolVersion.major != hello.protocolVersion.major
            || res.negotiatedProtocolVersion < hello.minProtocolVersion
            || res.negotiatedProtocolVersion > hello.protocolVersion
        {
            throw OwoCtlError.unsupportedVersion(
                "negotiated version \(res.negotiatedProtocolVersion) incompatible with client"
            )
        }
        if res.maxFrameBytes > hello.maxFrameBytes {
            throw OwoCtlError.invalidFrame(
                "server raised max_frame_bytes (\(res.maxFrameBytes)) above client cap (\(hello.maxFrameBytes))"
            )
        }

        let requested = Set(hello.features).union(hello.requiredFeatures)
        for feat in res.features where !requested.contains(feat) {
            throw OwoCtlError.invalidFrame("server negotiated unrequested feature '\(feat)'")
        }
        let negotiatedSet = Set(res.features)
        for req in hello.requiredFeatures where !negotiatedSet.contains(req) {
            throw OwoCtlError.invalidParams("server omitted required feature '\(req)'")
        }

        if isLaunchdSocketActivationPeer(peerUid: peer.euid, peerPid: peer.pid) {
            guard let reverifyPeer else {
                throw OwoCtlError.peerAuth(
                    "cold launchd peer requires post-handshake LOCAL_PEERTOKEN re-verification"
                )
            }
            let refreshed = try reverifyPeer(transport, authPolicy)
            if isLaunchdSocketActivationPeer(peerUid: refreshed.euid, peerPid: refreshed.pid) {
                throw OwoCtlError.peerAuth(
                    "cold launchd peer did not transition to user-UID daemon after hello handshake"
                )
            }
            self.peer = refreshed
        }

        self.maxFrameBytes = min(Int(res.maxFrameBytes), MAX_FRAME_BYTES)
        self.negotiatedFeatures = res.features
        self.hubEpoch = res.hubEpoch
        self.clientId = res.clientId
        self.lastSeenSeq = nil
        self.isHandshaken = true
        return res
    }

    /// Registers a product daemon's `AbilityManifest` with `owod` via `register`.
    public func register(_ params: RegisterParams) throws -> RegisterResult {
        try requireHandshaken()
        try params.validate()
        let resultObj = try callRaw(method: "register", params: try encodeToJSONObject(params))
        return try decodeFromJSONObject(RegisterResult.self, from: resultObj)
    }

    /// Invokes a target service action via `service.call` (with `call_stack` cycle validation).
    public func callService(_ params: ServiceCallParams) throws -> [String: JSONValue] {
        try requireHandshaken()
        try params.validate()
        return try callRaw(method: "service.call", params: try encodeToJSONObject(params))
    }

    /// Emits a non-blocking observation log frame via `notify` `"log.emit"`.
    public func emitLog(_ params: LogEmitParams) throws {
        try requireHandshaken()
        try params.validate()
        try sendNotify(method: "log.emit", seq: nil, tsMs: params.tsMs, params: try encodeToJSONObject(params))
    }

    /// Watches retained `StateTable` entries via `state.watch`.
    public func watchState(_ params: StateWatchParams) throws -> StateWatchResult {
        try requireHandshaken()
        let resultObj = try callRaw(method: "state.watch", params: try encodeToJSONObject(params))
        return try decodeFromJSONObject(StateWatchResult.self, from: resultObj)
    }

    /// Subscribes to `EventBus` topics (e.g. `["hw.input.key"]`) via `event.subscribe`.
    public func subscribeEvents(_ params: EventSubscribeParams) throws -> EventSubscribeResult {
        try requireHandshaken()
        try params.validate()
        let resultObj = try callRaw(method: "event.subscribe", params: try encodeToJSONObject(params))
        return try decodeFromJSONObject(EventSubscribeResult.self, from: resultObj)
    }

    /// Sends a one-way `notify` envelope.
    public func sendNotify(
        method: String,
        seq: UInt64? = nil,
        tsMs: UInt64? = nil,
        params: [String: JSONValue]
    ) throws {
        let env = WireEnvelope.notify(method: method, seq: seq, tsMs: tsMs, params: params)
        let bytes = try WireCodec.encodeEnvelope(env, maxFrameBytes: maxFrameBytes)
        try transport.writeAll(bytes)
    }

    /// Sends a raw `req` envelope and waits synchronously for its correlated `res`.
    public func callRaw(method: String, params: [String: JSONValue]) throws -> [String: JSONValue] {
        try requireHandshaken()
        return try callRawUnchecked(method: method, params: params)
    }

    /// Reads one `WireEnvelope` frame from the underlying transport, validating its `u32 BE`
    /// header before allocating payload storage.
    public func readEnvelope() throws -> WireEnvelope {
        let headerBytes = try transport.readExact(count: FRAME_HEADER_LEN)
        let word = try WireCodec.readHeaderWord(headerBytes)
        let payloadLen = try WireCodec.validateJsonFrameHeader(word, maxFrameBytes: maxFrameBytes)
        let payloadBytes = try transport.readExact(count: payloadLen)
        return try WireCodec.decodePayload(payloadBytes)
    }

    /// Reads one multiplexed `WireFrame` (`control` JSON or `bit 31` `inband` binary).
    public func readWireFrame() throws -> WireFrame {
        let headerBytes = try transport.readExact(count: FRAME_HEADER_LEN)
        let word = try WireCodec.readHeaderWord(headerBytes)
        let kind = try WireCodec.parseWireHeader(word, maxFrameBytes: maxFrameBytes)
        switch kind {
        case .json(let payloadLen):
            let payloadBytes = try transport.readExact(count: payloadLen)
            return .control(try WireCodec.decodePayload(payloadBytes))
        case .inband(let payloadLen):
            let bodyBytes = try transport.readExact(count: payloadLen)
            let streamId = WireCodec.readBigEndianUInt32(bodyBytes, offset: 0)
            let payload = Data(bodyBytes.dropFirst(INBAND_STREAM_ID_LEN))
            return .inband(InbandFrame(streamId: streamId, payload: payload))
        }
    }

    /// Returns `true` iff `originClientId` matches this session's ephemeral `client_id`.
    public func isSelfEcho(originClientId: String?) -> Bool {
        guard let mine = clientId, let origin = originClientId else { return false }
        return mine == origin
    }

    /// Validates an incoming `(hub_epoch, seq)` stamp against the session cursor.
    public func observeNotifySeq(hubEpoch incomingEpoch: UInt64, seq: UInt64) -> Bool {
        guard incomingEpoch > 0 && seq > 0 else { return false }
        if let expectedEpoch = hubEpoch {
            if expectedEpoch != incomingEpoch { return false }
        } else {
            hubEpoch = incomingEpoch
        }
        if let last = lastSeenSeq, seq <= last {
            return false
        }
        lastSeenSeq = seq
        return true
    }

    public func close() {
        transport.close()
    }

    private func requireHandshaken() throws {
        guard isHandshaken else {
            throw OwoCtlError.handshakeRequired
        }
    }

    private func callRawUnchecked(method: String, params: [String: JSONValue]) throws -> [String: JSONValue] {
        let reqId = allocateRequestId()
        let env = WireEnvelope.req(id: reqId, method: method, params: params)
        let frame = try WireCodec.encodeEnvelope(env, maxFrameBytes: maxFrameBytes)
        try transport.writeAll(frame)

        let response = try readEnvelope()
        switch response {
        case .resOk(let id, let result):
            guard id == reqId else {
                throw OwoCtlError.invalidFrame("mismatched response id \(id) (expected \(reqId))")
            }
            return result
        case .resErr(let id, let errorObj):
            guard id == reqId else {
                throw OwoCtlError.invalidFrame("mismatched error response id \(id) (expected \(reqId))")
            }
            throw OwoCtlError.remoteError(errorObj)
        default:
            throw OwoCtlError.invalidFrame("expected res envelope for request \(reqId), got \(response)")
        }
    }
}

extension OwoCtlClient where Transport == UnixSocketStream {
    /// Connects to a verified `0600` `AF_UNIX` `owod.sock` with automatic post-handshake
    /// `LOCAL_PEERTOKEN` re-verification on cold `launchd` activation.
    public static func connect(
        path: String? = nil,
        timeoutMs: UInt64 = HANDSHAKE_TIMEOUT_MS,
        policy: PeerAuthPolicy = .clientDefault
    ) throws -> OwoCtlClient<UnixSocketStream> {
        let resolvedPath = try path ?? resolveSocketPath()
        let stream = try UnixSocketStream.connect(path: resolvedPath, timeoutMs: timeoutMs, policy: policy)
        return OwoCtlClient(
            transport: stream,
            peer: stream.peer,
            authPolicy: policy,
            reverifyPeer: { transport, authPolicy in
                try transport.reverifyPeer(policy: authPolicy)
            }
        )
    }
}
