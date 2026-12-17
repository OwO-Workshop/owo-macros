import Foundation
import OwoCtlSwift

/// Canonical macOS TCC permission identifiers managed by `OwO Macros`.
public enum MacroPermissionId: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case accessibility
    case inputMonitoring = "input_monitoring"

    public var label: String {
        switch self {
        case .accessibility: return "Accessibility"
        case .inputMonitoring: return "Input Monitoring"
        }
    }

    public var settingsURL: String {
        switch self {
        case .accessibility:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .inputMonitoring:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        }
    }

    public var affects: [String] {
        switch self {
        case .accessibility:
            return ["macros.hotkeys", "macros.send_keystroke", "macros.auto_paste", "macros.capture"]
        case .inputMonitoring:
            return ["macros.hid_keypad", "macros.capture"]
        }
    }
}

/// Normalized TCC access status matching OwO v2 `StateTable` `permissions` schema v1.
public enum MacroPermissionStatus: String, Codable, Sendable, Equatable, Hashable {
    case granted
    case denied
    case notDetermined = "not_determined"
}

/// Supported request modes for `macros.request_permission`.
public enum MacroPermissionRequestMode: String, Codable, Sendable, Equatable, Hashable {
    case auto
    case prompt
    case openSettings = "open_settings"
    case recheck
}

/// Single permission entry inside `StateTable` key `"permissions"` (`schema_version: 1`).
public struct MacroPermissionItem: Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let label: String
    public let required: Bool
    public let status: MacroPermissionStatus
    public let canPrompt: Bool
    public let settingsUrl: String
    public let requiresRestart: Bool
    public let watching: Bool
    public let affects: [String]
    public let checkedAtUnixMs: UInt64

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case required
        case status
        case canPrompt = "can_prompt"
        case settingsUrl = "settings_url"
        case requiresRestart = "requires_restart"
        case watching
        case affects
        case checkedAtUnixMs = "checked_at_unix_ms"
    }

    public init(
        id: String,
        label: String,
        required: Bool,
        status: MacroPermissionStatus,
        canPrompt: Bool,
        settingsUrl: String,
        requiresRestart: Bool,
        watching: Bool,
        affects: [String],
        checkedAtUnixMs: UInt64
    ) {
        self.id = id
        self.label = label
        self.required = required
        self.status = status
        self.canPrompt = canPrompt
        self.settingsUrl = settingsUrl
        self.requiresRestart = requiresRestart
        self.watching = watching
        self.affects = affects
        self.checkedAtUnixMs = checkedAtUnixMs
    }

    /// Structural equality ignoring volatile `checkedAtUnixMs` so unchanged snapshots do not spam `state.publish`.
    public func isEquivalentIgnoringTimestamp(to other: MacroPermissionItem) -> Bool {
        id == other.id
            && label == other.label
            && required == other.required
            && status == other.status
            && canPrompt == other.canPrompt
            && settingsUrl == other.settingsUrl
            && requiresRestart == other.requiresRestart
            && watching == other.watching
            && affects == other.affects
    }
}

/// Unified `StateTable` `"permissions"` payload (`schema_version: 1`) for `service_id: "macros"`.
public struct MacroPermissionsSnapshot: Codable, Sendable, Equatable {
    public static let stateKey = "permissions"
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let serviceId: String
    public let guiCapable: Bool
    public let items: [MacroPermissionItem]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case serviceId = "service_id"
        case guiCapable = "gui_capable"
        case items
    }

    public init(
        schemaVersion: Int = MacroPermissionsSnapshot.currentSchemaVersion,
        serviceId: String = MacroDispatcher.canonicalServiceId,
        guiCapable: Bool,
        items: [MacroPermissionItem]
    ) {
        self.schemaVersion = schemaVersion
        self.serviceId = serviceId
        self.guiCapable = guiCapable
        self.items = items
    }

    public func item(for id: MacroPermissionId) -> MacroPermissionItem? {
        items.first { $0.id == id.rawValue }
    }

    public var missingItems: [MacroPermissionItem] {
        items.filter { $0.requiresRestart || ($0.required && $0.status != .granted) }
    }

    public var summaryState: SummaryState {
        let needsAttention = items.contains { item in
            item.requiresRestart || (item.required && item.status != .granted)
        }
        return needsAttention ? .alert : .idle
    }

    public func isEquivalentIgnoringTimestamps(to other: MacroPermissionsSnapshot) -> Bool {
        guard schemaVersion == other.schemaVersion,
            serviceId == other.serviceId,
            guiCapable == other.guiCapable,
            items.count == other.items.count
        else {
            return false
        }
        return zip(items, other.items).allSatisfy { $0.isEquivalentIgnoringTimestamp(to: $1) }
    }

    public static func make(
        accessibilityTrusted: Bool,
        inputMonitoringStatus: MacroPermissionStatus,
        guiCapable: Bool = false,
        inputMonitoringRequired: Bool = true,
        inputMonitoringRequiresRestart: Bool = false,
        watchingAccessibility: Bool = false,
        watchingInputMonitoring: Bool = false,
        checkedAtUnixMs: UInt64 = UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
    ) -> MacroPermissionsSnapshot {
        let axStatus: MacroPermissionStatus = accessibilityTrusted ? .granted : .denied
        let axItem = MacroPermissionItem(
            id: MacroPermissionId.accessibility.rawValue,
            label: MacroPermissionId.accessibility.label,
            required: true,
            status: axStatus,
            canPrompt: guiCapable && !accessibilityTrusted,
            settingsUrl: MacroPermissionId.accessibility.settingsURL,
            requiresRestart: false,
            watching: watchingAccessibility && !accessibilityTrusted,
            affects: MacroPermissionId.accessibility.affects,
            checkedAtUnixMs: checkedAtUnixMs
        )
        let hidItem = MacroPermissionItem(
            id: MacroPermissionId.inputMonitoring.rawValue,
            label: MacroPermissionId.inputMonitoring.label,
            required: inputMonitoringRequired,
            status: inputMonitoringStatus,
            canPrompt: guiCapable && inputMonitoringStatus == .notDetermined,
            settingsUrl: MacroPermissionId.inputMonitoring.settingsURL,
            requiresRestart: inputMonitoringRequiresRestart,
            watching: watchingInputMonitoring && (inputMonitoringStatus != .granted || inputMonitoringRequiresRestart),
            affects: MacroPermissionId.inputMonitoring.affects,
            checkedAtUnixMs: checkedAtUnixMs
        )
        return MacroPermissionsSnapshot(
            schemaVersion: currentSchemaVersion,
            serviceId: MacroDispatcher.canonicalServiceId,
            guiCapable: guiCapable,
            items: [axItem, hidItem]
        )
    }
}

/// Output payload returned by `macros.request_permission`.
public struct MacroPermissionRequestResult: Codable, Sendable, Equatable {
    public let permission: String
    public let status: MacroPermissionStatus
    public let actionTaken: String
    public let watching: Bool
    public let requiresRestart: Bool
    public let settingsUrl: String

    enum CodingKeys: String, CodingKey {
        case permission
        case status
        case actionTaken = "action_taken"
        case watching
        case requiresRestart = "requires_restart"
        case settingsUrl = "settings_url"
    }

    public init(
        permission: String,
        status: MacroPermissionStatus,
        actionTaken: String,
        watching: Bool,
        requiresRestart: Bool,
        settingsUrl: String
    ) {
        self.permission = permission
        self.status = status
        self.actionTaken = actionTaken
        self.watching = watching
        self.requiresRestart = requiresRestart
        self.settingsUrl = settingsUrl
    }
}

/// Coordinates TCC status checks, `macros.request_permission`, action-time prompt debouncing,
/// `requires_restart` detection for macOS 15 Input Monitoring caching, and `StateTable` snapshots.
/// All OS side effects (`requestAccessibilityAccess`, `requestInputMonitoringAccess`, `openSettingsURL`,
/// `activateAppBeforePrompt`) are injectable so headless tests never trigger real TCC popups.
public final class MacroPermissionCoordinator: @unchecked Sendable {
    public static let defaultWatchTTLMs: UInt64 = 120_000
    public static let defaultActionPromptDebounceMs: UInt64 = 5_000

    public typealias OpenSettingsHandler = @Sendable (String) -> Bool
    public typealias ActivateAppHandler = @Sendable () -> Void
    public typealias RearmHandler = @Sendable () -> Void
    public typealias SnapshotHandler = @Sendable (MacroPermissionsSnapshot) -> Void
    public typealias UnixTimeProvider = @Sendable () -> UInt64

    private let lock = NSLock()
    private let hotkeySource: GlobalHotkeySource
    private let hidSource: HidKeypadSource?
    private let clock: MacroClock
    private let guiCapable: Bool
    private let watchTTLMs: UInt64
    private let actionPromptDebounceMs: UInt64
    private let hasDeviceBindings: @Sendable () -> Bool
    private let openSettingsURL: OpenSettingsHandler
    private let activateAppBeforePrompt: ActivateAppHandler
    private let unixTimeProvider: UnixTimeProvider

    private var onRearmRequested: RearmHandler?
    private var onSnapshotChanged: SnapshotHandler?
    private var hidRequiresRestart: Bool = false
    private var watchingUntilMs: [MacroPermissionId: UInt64] = [:]
    private var lastActionPromptAtMs: [MacroPermissionId: UInt64] = [:]
    private var lastNotifiedSnapshot: MacroPermissionsSnapshot?

    public init(
        hotkeySource: GlobalHotkeySource,
        hidSource: HidKeypadSource? = nil,
        clock: MacroClock = UptimeClock(),
        guiCapable: Bool = false,
        watchTTLMs: UInt64 = MacroPermissionCoordinator.defaultWatchTTLMs,
        actionPromptDebounceMs: UInt64 = MacroPermissionCoordinator.defaultActionPromptDebounceMs,
        hasDeviceBindings: @escaping @Sendable () -> Bool = { true },
        openSettingsURL: @escaping OpenSettingsHandler = { _ in false },
        activateAppBeforePrompt: @escaping ActivateAppHandler = {},
        unixTimeProvider: @escaping UnixTimeProvider = { UInt64(max(0, Date().timeIntervalSince1970 * 1_000)) },
        onRearmRequested: RearmHandler? = nil,
        onSnapshotChanged: SnapshotHandler? = nil
    ) {
        self.hotkeySource = hotkeySource
        self.hidSource = hidSource
        self.clock = clock
        self.guiCapable = guiCapable
        self.watchTTLMs = watchTTLMs
        self.actionPromptDebounceMs = actionPromptDebounceMs
        self.hasDeviceBindings = hasDeviceBindings
        self.openSettingsURL = openSettingsURL
        self.activateAppBeforePrompt = activateAppBeforePrompt
        self.unixTimeProvider = unixTimeProvider
        self.onRearmRequested = onRearmRequested
        self.onSnapshotChanged = onSnapshotChanged
    }

    public func setRearmHandler(_ handler: RearmHandler?) {
        lock.lock()
        onRearmRequested = handler
        lock.unlock()
    }

    public func inputMonitoringStatus() -> MacroPermissionStatus {
        if let hidSource {
            return hidSource.inputMonitoringAccessStatus()
        }
        return hotkeySource.isInputMonitoringTrusted() ? .granted : .denied
    }

    public func currentSnapshot(nowMs: UInt64? = nil) -> MacroPermissionsSnapshot {
        let monoNow = nowMs ?? clock.nowMs()
        let axTrusted = hotkeySource.isAccessibilityTrusted()
        let hidStatus = inputMonitoringStatus()
        let deviceRequired = hasDeviceBindings()
        let checkedAt = unixTimeProvider()

        lock.lock()
        if axTrusted {
            watchingUntilMs.removeValue(forKey: .accessibility)
        }
        if hidStatus == .granted && !hidRequiresRestart {
            watchingUntilMs.removeValue(forKey: .inputMonitoring)
        }
        let axWatching = isWatchingLocked(.accessibility, nowMs: monoNow)
        let hidWatching = isWatchingLocked(.inputMonitoring, nowMs: monoNow)
        let restart = hidRequiresRestart
        lock.unlock()

        return MacroPermissionsSnapshot.make(
            accessibilityTrusted: axTrusted,
            inputMonitoringStatus: hidStatus,
            guiCapable: guiCapable,
            inputMonitoringRequired: deviceRequired,
            inputMonitoringRequiresRestart: restart,
            watchingAccessibility: axWatching,
            watchingInputMonitoring: hidWatching,
            checkedAtUnixMs: checkedAt
        )
    }

    public func updateHidRequiresRestart(_ requiresRestart: Bool) {
        lock.lock()
        hidRequiresRestart = requiresRestart
        lock.unlock()
        refreshAndNotifyIfChanged()
    }

    @discardableResult
    public func refreshAndNotifyIfChanged(force: Bool = false) -> MacroPermissionsSnapshot {
        let snapshot = currentSnapshot()
        lock.lock()
        let changed = force || lastNotifiedSnapshot.map { !$0.isEquivalentIgnoringTimestamps(to: snapshot) } ?? true
        if changed {
            lastNotifiedSnapshot = snapshot
        }
        let cb = changed ? onSnapshotChanged : nil
        lock.unlock()
        cb?(snapshot)
        return snapshot
    }

    /// Debounced action-time permission request triggered when `sendKeystroke`, `autoPaste`, or `capture_start`
    /// encounters missing TCC permissions.
    @discardableResult
    public func handleActionTimeMissingPermission(_ permission: MacroPermissionId) -> MacroPermissionRequestResult? {
        let nowMs = clock.nowMs()
        lock.lock()
        if let last = lastActionPromptAtMs[permission], nowMs &- last < actionPromptDebounceMs {
            lock.unlock()
            return nil
        }
        lastActionPromptAtMs[permission] = nowMs
        lock.unlock()
        return requestPermission(permission: permission, mode: .auto)
    }

    public func requestPermission(
        permission: MacroPermissionId,
        mode: MacroPermissionRequestMode = .auto
    ) -> MacroPermissionRequestResult {
        let nowMs = clock.nowMs()
        lock.lock()
        let rearm = onRearmRequested
        lock.unlock()

        func currentStatus() -> MacroPermissionStatus {
            switch permission {
            case .accessibility:
                return hotkeySource.isAccessibilityTrusted() ? .granted : .denied
            case .inputMonitoring:
                return inputMonitoringStatus()
            }
        }

        let initialStatus = currentStatus()

        if mode == .openSettings {
            lock.lock()
            let restart = (permission == .inputMonitoring) ? hidRequiresRestart : false
            if initialStatus != .granted || restart {
                let (until, overflow) = nowMs.addingReportingOverflow(watchTTLMs)
                watchingUntilMs[permission] = overflow ? UInt64.max : until
            }
            lock.unlock()

            let actionTaken = (guiCapable && openSettingsURL(permission.settingsURL))
                ? "opened_settings"
                : "settings_url_returned"
            let snap = refreshAndNotifyIfChanged()
            let item = snap.item(for: permission)
            return MacroPermissionRequestResult(
                permission: permission.rawValue,
                status: currentStatus(),
                actionTaken: actionTaken,
                watching: item?.watching ?? false,
                requiresRestart: item?.requiresRestart ?? false,
                settingsUrl: permission.settingsURL
            )
        }

        if initialStatus == .granted {
            rearm?()
            lock.lock()
            let restart = (permission == .inputMonitoring) ? hidRequiresRestart : false
            if !restart {
                watchingUntilMs.removeValue(forKey: permission)
            }
            lock.unlock()
            let snap = refreshAndNotifyIfChanged()
            let item = snap.item(for: permission)
            return MacroPermissionRequestResult(
                permission: permission.rawValue,
                status: .granted,
                actionTaken: restart ? "rechecked" : "already_granted",
                watching: item?.watching ?? false,
                requiresRestart: restart,
                settingsUrl: permission.settingsURL
            )
        }

        if mode == .recheck {
            rearm?()
            let snap = refreshAndNotifyIfChanged()
            let item = snap.item(for: permission)
            return MacroPermissionRequestResult(
                permission: permission.rawValue,
                status: currentStatus(),
                actionTaken: "rechecked",
                watching: item?.watching ?? false,
                requiresRestart: item?.requiresRestart ?? false,
                settingsUrl: permission.settingsURL
            )
        }

        lock.lock()
        let (until, overflow) = nowMs.addingReportingOverflow(watchTTLMs)
        watchingUntilMs[permission] = overflow ? UInt64.max : until
        lock.unlock()

        var actionTaken: String
        if !guiCapable {
            // Headless daemons must never pop OS GUI TCC dialogs; return settings_url for the caller.
            actionTaken = "settings_url_returned"
        } else {
            switch permission {
            case .accessibility:
                activateAppBeforePrompt()
                let grantedNow = hotkeySource.requestAccessibilityAccess()
                if grantedNow || hotkeySource.isAccessibilityTrusted() {
                    lock.lock()
                    watchingUntilMs.removeValue(forKey: .accessibility)
                    lock.unlock()
                    actionTaken = "rearmed"
                } else {
                    actionTaken = "prompted"
                }

            case .inputMonitoring:
                if initialStatus == .notDetermined {
                    activateAppBeforePrompt()
                    let grantedNow = hidSource?.requestInputMonitoringAccess() ?? false
                    if grantedNow || inputMonitoringStatus() == .granted {
                        lock.lock()
                        if !hidRequiresRestart {
                            watchingUntilMs.removeValue(forKey: .inputMonitoring)
                        }
                        lock.unlock()
                        actionTaken = "rearmed"
                    } else {
                        actionTaken = "prompted"
                    }
                } else {
                    // Once denied on macOS, IOHIDRequestAccess does not re-show a prompt; deep-link Settings.
                    actionTaken = openSettingsURL(permission.settingsURL)
                        ? "opened_settings"
                        : "settings_url_returned"
                }
            }
        }

        let finalStatus = currentStatus()
        if finalStatus == .granted {
            rearm?()
        }
        let snap = refreshAndNotifyIfChanged()
        let item = snap.item(for: permission)
        return MacroPermissionRequestResult(
            permission: permission.rawValue,
            status: finalStatus,
            actionTaken: actionTaken,
            watching: item?.watching ?? false,
            requiresRestart: item?.requiresRestart ?? false,
            settingsUrl: permission.settingsURL
        )
    }

    private func isWatchingLocked(_ permission: MacroPermissionId, nowMs: UInt64) -> Bool {
        guard let deadline = watchingUntilMs[permission] else { return false }
        if nowMs >= deadline {
            watchingUntilMs.removeValue(forKey: permission)
            return false
        }
        return true
    }
}
