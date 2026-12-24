import Foundation
import OwoCtlSwift

/// Input descriptor for a single permission entry considered for `owo-authd` `auth.perm_report`.
public struct AuthPermReportEntry: Sendable, Equatable, Hashable {
    public let permission: String
    public let status: PermissionStatusV1
    public let required: Bool

    public init(permission: String, status: PermissionStatusV1, required: Bool) {
        self.permission = permission
        self.status = status
        self.required = required
    }
}

/// Canonical `(permission, status)` pair serialized into `owo-authd`'s `PermReportRequest`.
public struct AuthPermReportPair: Sendable, Equatable, Hashable {
    public let permission: String
    public let status: PermissionStatusV1

    public init(permission: String, status: PermissionStatusV1) {
        self.permission = permission
        self.status = status
    }
}

/// Stateless builder for `owo-authd` `auth.perm_report` (`PermReportRequest`) payloads.
///
/// Strictly non-focus-stealing and pure: never invokes TCC prompts or activates GUI windows.
/// Always omits reserved `code_signing` entries and optional (`!required`) `.notDetermined` entries so
/// healthy Macs without unused optional capabilities do not pin `auth:permissions.local` to `.alert`.
public enum AuthPermReport {
    public static let reservedCodeSigningId = "code_signing"
    public static let serviceId = "auth"
    public static let action = "perm_report"

    /// Filters raw entries to the exact `(permission, status)` pairs reported to `owo-authd`.
    public static func filteredPairs(from entries: [AuthPermReportEntry]) -> [AuthPermReportPair] {
        entries.compactMap { entry in
            guard !entry.permission.isEmpty, entry.permission != reservedCodeSigningId else {
                return nil
            }
            if !entry.required && entry.status == .notDetermined {
                return nil
            }
            return AuthPermReportPair(permission: entry.permission, status: entry.status)
        }
    }

    /// Filters a `PermissionsSnapshotV1` to `(permission, status)` pairs, allowing callers to map
    /// local item IDs to canonical `owo-authd` permission slugs (returning `nil` for non-TCC items).
    public static func filteredPairs(
        from snapshot: PermissionsSnapshotV1,
        permissionId: (PermissionItemV1) -> String? = { $0.id }
    ) -> [AuthPermReportPair] {
        let entries: [AuthPermReportEntry] = snapshot.items.compactMap { item in
            guard let slug = permissionId(item) else { return nil }
            return AuthPermReportEntry(permission: slug, status: item.status, required: item.required)
        }
        return filteredPairs(from: entries)
    }

    /// Returns `true` when two snapshots produce identical `auth.perm_report` payloads.
    public static func isEquivalent(
        _ lhs: PermissionsSnapshotV1,
        _ rhs: PermissionsSnapshotV1,
        permissionId: (PermissionItemV1) -> String? = { $0.id }
    ) -> Bool {
        filteredPairs(from: lhs, permissionId: permissionId) == filteredPairs(from: rhs, permissionId: permissionId)
    }

    /// Encodes the exact `owo-authd` `PermReportRequest` payload (`#[serde(deny_unknown_fields)]`):
    /// `{"bundle_id": "<bundleId>", "permissions": [{"permission": "...", "status": "..."}]}`.
    public static func arguments(
        bundleId: String,
        pairs: [AuthPermReportPair]
    ) -> [String: JSONValue] {
        let wireEntries: [JSONValue] = pairs.map { pair in
            .object([
                "permission": .string(pair.permission),
                "status": .string(pair.status.rawValue),
            ])
        }
        return [
            "bundle_id": .string(bundleId),
            "permissions": .array(wireEntries),
        ]
    }

    public static func arguments(
        bundleId: String,
        entries: [AuthPermReportEntry]
    ) -> [String: JSONValue] {
        arguments(bundleId: bundleId, pairs: filteredPairs(from: entries))
    }

    public static func arguments(
        bundleId: String,
        snapshot: PermissionsSnapshotV1,
        permissionId: (PermissionItemV1) -> String? = { $0.id }
    ) -> [String: JSONValue] {
        arguments(bundleId: bundleId, pairs: filteredPairs(from: snapshot, permissionId: permissionId))
    }

    /// Builds a ready-to-send `ServiceCallParams` targeting `auth.perm_report`.
    public static func serviceCallParams(
        bundleId: String,
        callerServiceId: String,
        snapshot: PermissionsSnapshotV1,
        permissionId: (PermissionItemV1) -> String? = { $0.id }
    ) -> ServiceCallParams {
        ServiceCallParams(
            serviceId: serviceId,
            action: action,
            arguments: arguments(bundleId: bundleId, snapshot: snapshot, permissionId: permissionId),
            callStack: [callerServiceId]
        )
    }
}

/// Thread-safe generation-tracked deduplication latch for `auth.perm_report`.
///
/// Prevents redundant RPCs when filtered permission pairs have not changed, leaves the latch
/// uncommitted when a send fails so callers can retry, and invalidates in-flight tokens across `reset()`
/// (e.g. on `owod` disconnect/reconnect).
public final class AuthPermReportLatch: @unchecked Sendable {
    public struct Token: Sendable, Equatable {
        public let generation: UInt64
        public let pairs: [AuthPermReportPair]
    }

    public struct PreparedReport: Sendable, Equatable {
        public let arguments: [String: JSONValue]
        public let token: Token
    }

    private let lock = NSLock()
    private var lastReported: [AuthPermReportPair]?
    private var generation: UInt64 = 0

    public init() {}

    public var currentGeneration: UInt64 {
        lock.withLock { generation }
    }

    public var lastReportedPairs: [AuthPermReportPair]? {
        lock.withLock { lastReported }
    }

    /// Returns a `PreparedReport` if the filtered pairs differ from the last committed report, or `nil` if unchanged.
    /// Does not commit until `markReported(_:)` is called after a successful send.
    public func prepareIfChanged(
        bundleId: String,
        entries: [AuthPermReportEntry]
    ) -> PreparedReport? {
        let pairs = AuthPermReport.filteredPairs(from: entries)
        let token: Token? = lock.withLock {
            if lastReported == pairs {
                return nil
            }
            return Token(generation: generation, pairs: pairs)
        }
        guard let token else { return nil }
        return PreparedReport(
            arguments: AuthPermReport.arguments(bundleId: bundleId, pairs: pairs),
            token: token
        )
    }

    public func prepareIfChanged(
        bundleId: String,
        snapshot: PermissionsSnapshotV1,
        permissionId: (PermissionItemV1) -> String? = { $0.id }
    ) -> PreparedReport? {
        let entries: [AuthPermReportEntry] = snapshot.items.compactMap { item in
            guard let slug = permissionId(item) else { return nil }
            return AuthPermReportEntry(permission: slug, status: item.status, required: item.required)
        }
        return prepareIfChanged(bundleId: bundleId, entries: entries)
    }

    /// Commits a previously prepared report if no `reset()` occurred since preparation.
    @discardableResult
    public func markReported(_ token: Token) -> Bool {
        lock.withLock {
            guard token.generation == generation else { return false }
            lastReported = token.pairs
            return true
        }
    }

    /// Clears the dedupe state and bumps the generation (invalidating stale in-flight tokens).
    public func reset() {
        lock.withLock {
            lastReported = nil
            generation &+= 1
        }
    }

    /// Convenience helper: builds arguments if changed, calls `send`, and commits only if `send` succeeds.
    @discardableResult
    public func reportIfChanged(
        bundleId: String,
        entries: [AuthPermReportEntry],
        send: ([String: JSONValue]) throws -> Void
    ) rethrows -> Bool {
        guard let prepared = prepareIfChanged(bundleId: bundleId, entries: entries) else {
            return false
        }
        try send(prepared.arguments)
        _ = markReported(prepared.token)
        return true
    }

    @discardableResult
    public func reportIfChanged(
        bundleId: String,
        snapshot: PermissionsSnapshotV1,
        permissionId: (PermissionItemV1) -> String? = { $0.id },
        send: ([String: JSONValue]) throws -> Void
    ) rethrows -> Bool {
        guard let prepared = prepareIfChanged(bundleId: bundleId, snapshot: snapshot, permissionId: permissionId) else {
            return false
        }
        try send(prepared.arguments)
        _ = markReported(prepared.token)
        return true
    }
}
