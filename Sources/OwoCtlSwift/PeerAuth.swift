import Darwin
import Foundation

/// Darwin `SOL_LOCAL` socket option level for `AF_UNIX` peer credentials (`<sys/un.h>`).
public let DARWIN_SOL_LOCAL: Int32 = 0

/// Darwin `LOCAL_PEERPID` (`0x002`) socket option.
public let DARWIN_LOCAL_PEERPID: Int32 = 0x002

/// Darwin `LOCAL_PEERTOKEN` (`0x006`) socket option returning 32-byte `audit_token_t`.
public let DARWIN_LOCAL_PEERTOKEN: Int32 = 0x006

/// Indices inside Darwin `audit_token_t.val[8]` matching `crates/owo-ctl/src/peer.rs`.
public let AUDIT_TOKEN_EUID_INDEX = 1
public let AUDIT_TOKEN_EGID_INDEX = 2
public let AUDIT_TOKEN_PID_INDEX = 5
public let AUDIT_TOKEN_PIDVERSION_INDEX = 7

/// 32-byte Darwin Mach `audit_token_t` (`unsigned int val[8]`).
public struct AuditToken: Sendable, Equatable, Hashable {
    public let words: [UInt32]

    /// Sentinel invalid Mach `audit_token_t` (`[UInt32.max; 8]`) that MUST always be rejected.
    public static let invalidSentinel = AuditToken(unchecked: Array(repeating: UInt32.max, count: 8))

    /// All-zero sentinel that MUST always be rejected.
    public static let zero = AuditToken(unchecked: Array(repeating: 0, count: 8))

    public init(words: [UInt32]) throws {
        guard words.count == 8 else {
            throw OwoCtlError.peerAuth("audit_token_t requires exactly 8 UInt32 words, got \(words.count)")
        }
        self.words = words
    }

    private init(unchecked words: [UInt32]) {
        self.words = words
    }

    public var isAllZero: Bool { words.allSatisfy { $0 == 0 } }
    public var isInvalidSentinel: Bool { self == Self.invalidSentinel }

    public var euid: UInt32 { words[AUDIT_TOKEN_EUID_INDEX] }
    public var egid: UInt32 { words[AUDIT_TOKEN_EGID_INDEX] }
    public var pid: Int32 { Int32(bitPattern: words[AUDIT_TOKEN_PID_INDEX]) }
    public var pidversion: Int32 { Int32(bitPattern: words[AUDIT_TOKEN_PIDVERSION_INDEX]) }
}

/// Verified kernel credentials bound to an `AF_UNIX` connection.
public struct VerifiedPeer: Sendable, Equatable {
    public let euid: UInt32
    public let egid: UInt32
    public let pid: Int32
    public let pidversion: Int32
    public let auditToken: AuditToken

    public init(euid: UInt32, egid: UInt32, pid: Int32, pidversion: Int32, auditToken: AuditToken) {
        self.euid = euid
        self.egid = egid
        self.pid = pid
        self.pidversion = pidversion
        self.auditToken = auditToken
    }
}

/// Policy knobs controlling peer authentication checks.
public struct PeerAuthPolicy: Sendable, Equatable {
    public let allowLaunchdActivation: Bool

    public init(allowLaunchdActivation: Bool = true) {
        self.allowLaunchdActivation = allowLaunchdActivation
    }

    public static let clientDefault = PeerAuthPolicy(allowLaunchdActivation: true)
    public static let serverStrict = PeerAuthPolicy(allowLaunchdActivation: false)
}

/// Verified outcome of a macOS `launchd` socket-activation peer policy check.
public enum LaunchdActivationOutcome: Sendable, Equatable {
    case directSameUid
    case coldLaunchd
    case warmHandoff
}

/// Returns `true` iff `(peerUid, peerPid)` identifies macOS `launchd` (UID 0, PID 1).
public func isLaunchdSocketActivationPeer(peerUid: UInt32, peerPid: Int32) -> Bool {
    peerUid == 0 && peerPid == 1
}

/// Validates a 32-byte `AuditToken` against all-zero / `INVALID_AUDIT_TOKEN` sentinels
/// and cross-checks its decoded `euid`, optional `egid`, and optional `pid`.
public func validateAuditTokenFields(
    _ token: AuditToken,
    expectedEuid: UInt32,
    expectedEgid: UInt32? = nil,
    expectedPid: Int32? = nil
) throws {
    if token.isAllZero {
        throw OwoCtlError.peerAuth("rejected all-zero LOCAL_PEERTOKEN audit token")
    }
    if token.isInvalidSentinel {
        throw OwoCtlError.peerAuth("rejected INVALID_AUDIT_TOKEN ([UInt32.max; 8])")
    }
    if token.euid != expectedEuid {
        throw OwoCtlError.peerUidMismatch(peerUid: token.euid, expectedUid: expectedEuid)
    }
    if let egid = expectedEgid, token.egid != egid {
        throw OwoCtlError.peerAuth(
            "LOCAL_PEERTOKEN egid \(token.egid) does not match getpeereid egid \(egid)"
        )
    }
    let tokenPidRaw = token.words[AUDIT_TOKEN_PID_INDEX]
    if tokenPidRaw == 0 {
        throw OwoCtlError.peerAuth("LOCAL_PEERTOKEN contains zero pid")
    }
    if let expectedPid {
        if expectedPid <= 0 || tokenPidRaw != UInt32(expectedPid) {
            throw OwoCtlError.peerAuth(
                "LOCAL_PEERTOKEN pid \(tokenPidRaw) does not match LOCAL_PEERPID \(expectedPid)"
            )
        }
    }
}

/// Pure validation helper matching `crates/owo-ctl/src/peer.rs::validate_launchd_activation_peer`.
public func validateLaunchdActivationPeer(
    peerUid: UInt32,
    peerGid: UInt32,
    peerPid: Int32,
    expectedUid: UInt32,
    auditToken: AuditToken,
    allowLaunchdActivation: Bool
) throws -> LaunchdActivationOutcome {
    if peerUid == expectedUid {
        try validateAuditTokenFields(
            auditToken,
            expectedEuid: expectedUid,
            expectedEgid: peerGid,
            expectedPid: peerPid
        )
        return .directSameUid
    }
    if allowLaunchdActivation && peerUid == 0 {
        if isLaunchdSocketActivationPeer(peerUid: peerUid, peerPid: peerPid) {
            try validateAuditTokenFields(
                auditToken,
                expectedEuid: 0,
                expectedEgid: peerGid,
                expectedPid: peerPid
            )
            return .coldLaunchd
        } else if peerPid > 1 {
            try validateAuditTokenFields(
                auditToken,
                expectedEuid: expectedUid,
                expectedEgid: nil,
                expectedPid: peerPid
            )
            return .warmHandoff
        }
    }
    throw OwoCtlError.peerUidMismatch(peerUid: peerUid, expectedUid: expectedUid)
}

/// Queries Darwin kernel peer credentials (`getpeereid` + `LOCAL_PEERPID` + `LOCAL_PEERTOKEN`)
/// and enforces fail-closed validation.
public enum PeerAuthenticator {
    /// Strict server-side verification (`peer_euid == geteuid()`; never accepts `launchd` UID 0).
    public static func verifyServerPeer(fd: Int32) throws -> VerifiedPeer {
        try verifyPeerInternal(fd: fd, allowLaunchdActivation: false)
    }

    /// Client-side verification on a pre-verified `0600` user-owned socket, supporting cold
    /// `launchd` (`uid == 0, pid == 1`) and warm handoff (`uid == 0, pid > 1`, `token.euid == geteuid()`).
    public static func verifyClientPeer(
        fd: Int32,
        policy: PeerAuthPolicy = .clientDefault
    ) throws -> VerifiedPeer {
        try verifyPeerInternal(fd: fd, allowLaunchdActivation: policy.allowLaunchdActivation)
    }

    private static func verifyPeerInternal(
        fd: Int32,
        allowLaunchdActivation: Bool
    ) throws -> VerifiedPeer {
        var peerUid: uid_t = 0
        var peerGid: gid_t = 0
        if Darwin.getpeereid(fd, &peerUid, &peerGid) != 0 {
            throw peerSyscallError(context: "getpeereid()", code: errno)
        }

        let expectedUid = Darwin.geteuid()

        var peerPid: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        let pidRc = withUnsafeMutablePointer(to: &peerPid) { ptr in
            Darwin.getsockopt(fd, DARWIN_SOL_LOCAL, DARWIN_LOCAL_PEERPID, ptr, &pidLen)
        }
        if pidRc != 0 {
            throw peerSyscallError(context: "LOCAL_PEERPID", code: errno)
        }
        if Int(pidLen) != MemoryLayout<pid_t>.size || peerPid <= 0 {
            throw OwoCtlError.peerAuth("LOCAL_PEERPID returned invalid pid \(peerPid)")
        }

        var rawToken = Array<UInt32>(repeating: 0, count: 8)
        var tokenLen = socklen_t(8 * MemoryLayout<UInt32>.size)
        let tokenRc = rawToken.withUnsafeMutableBytes { buf in
            Darwin.getsockopt(
                fd,
                DARWIN_SOL_LOCAL,
                DARWIN_LOCAL_PEERTOKEN,
                buf.baseAddress,
                &tokenLen
            )
        }
        if tokenRc != 0 {
            throw peerSyscallError(context: "mandatory LOCAL_PEERTOKEN", code: errno)
        }
        if Int(tokenLen) != 8 * MemoryLayout<UInt32>.size {
            throw OwoCtlError.peerAuth(
                "mandatory LOCAL_PEERTOKEN returned unexpected length \(tokenLen)"
            )
        }

        let auditToken = try AuditToken(words: rawToken)
        let outcome = try validateLaunchdActivationPeer(
            peerUid: peerUid,
            peerGid: peerGid,
            peerPid: peerPid,
            expectedUid: expectedUid,
            auditToken: auditToken,
            allowLaunchdActivation: allowLaunchdActivation
        )

        switch outcome {
        case .directSameUid, .coldLaunchd:
            return VerifiedPeer(
                euid: peerUid,
                egid: peerGid,
                pid: peerPid,
                pidversion: auditToken.pidversion,
                auditToken: auditToken
            )
        case .warmHandoff:
            return VerifiedPeer(
                euid: expectedUid,
                egid: auditToken.egid,
                pid: peerPid,
                pidversion: auditToken.pidversion,
                auditToken: auditToken
            )
        }
    }

    private static func peerSyscallError(context: String, code: Int32) -> OwoCtlError {
        let message = String(cString: Darwin.strerror(code))
        if code == ENOTCONN || code == ECONNRESET || code == EPIPE {
            return .ioError(context: context, code: code, message: message)
        }
        return .peerAuth("\(context) failed (errno=\(code)): \(message)")
    }
}
