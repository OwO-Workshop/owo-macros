import AppKit
import Foundation
import OwoCtlSwift
import OwoMacros

/// Navigation tabs for the minimal Variant C Pinnable Studio Window (strictly 3 tabs).
public enum MacrosPanelTab: String, CaseIterable, Sendable, Equatable, Hashable {
    case macros
    case keypad
    case settings

    public var title: String {
        switch self {
        case .macros: return "Macros"
        case .keypad: return "Keypad"
        case .settings: return "Settings"
        }
    }

    public static func parse(_ raw: String?) -> MacrosPanelTab? {
        guard let raw else { return nil }
        return MacrosPanelTab(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

/// Action kinds available in the inline Add Macro row.
public enum MacroDraftActionKind: Int, CaseIterable, Sendable, Equatable {
    case owoAction = 0
    case keystroke = 1
    case shell = 2
    case text = 3

    public var title: String {
        switch self {
        case .owoAction: return "OwO Action"
        case .keystroke: return "Keystroke"
        case .shell: return "Shell"
        case .text: return "Text"
        }
    }

    public var placeholder: String {
        switch self {
        case .owoAction: return "speak.dictation_toggle"
        case .keystroke: return "return or cmd+tab"
        case .shell: return "/bin/echo hello"
        case .text: return "Snippet text"
        }
    }
}

/// System Settings privacy panes linked from the Keypad tab.
public enum MacrosSystemSettingsPane: String, Sendable, Equatable {
    case accessibility
    case inputMonitoring

    public var urlString: String {
        switch self {
        case .accessibility:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .inputMonitoring:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        }
    }
}

/// Exact Variant C Pinnable Studio Window layout matching `OwO Speak` (`660x462`, `172px` left rail).
public struct MacrosStudioLayout: Sendable, Equatable {
    public let width: CGFloat = 660
    public let height: CGFloat = 462
    public let leftRailWidth: CGFloat = 172
    public let topHeaderHeight: CGFloat = 42

    public init() {}

    public var leftRail: CGRect { CGRect(x: 0, y: 0, width: leftRailWidth, height: height) }
    public var topHeader: CGRect { CGRect(x: leftRailWidth, y: 0, width: width - leftRailWidth, height: topHeaderHeight) }
    public var contentPane: CGRect {
        CGRect(x: leftRailWidth, y: topHeaderHeight, width: width - leftRailWidth, height: height - topHeaderHeight)
    }
    public var brandHeader: CGRect { CGRect(x: 14, y: 14, width: leftRailWidth - 28, height: 38) }

    public var navItems: [CGRect] {
        (0..<MacrosPanelTab.allCases.count).map { idx in
            CGRect(x: 10, y: 68 + CGFloat(idx) * 34, width: leftRailWidth - 20, height: 30)
        }
    }

    public var dockRecordButton: CGRect { CGRect(x: 12, y: height - 76, width: leftRailWidth - 24, height: 30) }
    public var dockPauseButton: CGRect { CGRect(x: 12, y: height - 40, width: leftRailWidth - 24, height: 30) }

    public var pinButton: CGRect { CGRect(x: width - 92, y: 8, width: 54, height: 26) }
    public var closeButton: CGRect { CGRect(x: width - 32, y: 8, width: 24, height: 26) }
}

private struct StudioPalette {
    static let bg = NSColor(srgbRed: 0.075, green: 0.082, blue: 0.106, alpha: 0.98)
    static let panel = NSColor(srgbRed: 0.102, green: 0.114, blue: 0.145, alpha: 1.0)
    static let panel2 = NSColor(srgbRed: 0.137, green: 0.153, blue: 0.200, alpha: 1.0)
    static let border = NSColor(srgbRed: 0.180, green: 0.200, blue: 0.259, alpha: 1.0)
    static let borderHi = NSColor(srgbRed: 0.275, green: 0.306, blue: 0.396, alpha: 1.0)
    static let text = NSColor(srgbRed: 0.933, green: 0.945, blue: 0.969, alpha: 1.0)
    static let muted = NSColor(srgbRed: 0.553, green: 0.584, blue: 0.659, alpha: 1.0)
    static let accent = NSColor(srgbRed: 0.961, green: 0.651, blue: 0.137, alpha: 1.0)
    static let ok = NSColor(srgbRed: 0.325, green: 0.835, blue: 0.612, alpha: 1.0)
    static let err = NSColor(srgbRed: 0.949, green: 0.373, blue: 0.361, alpha: 1.0)
    static let darkInk = NSColor(srgbRed: 0.059, green: 0.067, blue: 0.090, alpha: 1.0)
}

/// Pure, testable `@MainActor` view-model backing Variant C — Minimal Pinnable Studio Window.
@MainActor
public final class MacrosStudioViewModel {
    public static let navigationOrder: [MacrosPanelTab] = [.macros, .keypad, .settings]

    public let dispatcher: MacroDispatcher
    public let vault: MacroVault

    public private(set) var selectedTab: MacrosPanelTab = .macros
    public private(set) var isPinned: Bool = false
    public private(set) var isVisible: Bool = false
    public private(set) var isPaused: Bool
    public private(set) var isRecording: Bool = false
    public private(set) var recordingTargetBindingId: String?
    public private(set) var draftTrigger: KeybindTrigger?
    public private(set) var bindings: [MacroBinding] = []
    public private(set) var connectedDevices: [HidDeviceInfo] = []
    public private(set) var config: MacroLKGConfig
    public private(set) var isSyncedToOwod: Bool
    public private(set) var accessibilityTrusted: Bool = false
    public private(set) var inputMonitoringTrusted: Bool = false
    public private(set) var lastKeyEventText: String = "Press any keypad or keyboard key…"
    public private(set) var lastFeedbackMessage: String?
    public private(set) var lastErrorMessage: String?

    private let copyToClipboard: @MainActor (String) -> Bool
    private let onUpdateSettingAction: @MainActor (String, JSONValue) throws -> MacroLKGConfig
    private let onOpenSystemSettingsAction: @MainActor (MacrosSystemSettingsPane) -> Void
    private let onRevealVaultAction: @MainActor (URL) -> Void

    public var onDidChange: (@MainActor () -> Void)?
    public var onStatusSummaryChanged: (@MainActor (_ isPaused: Bool, _ isRecording: Bool, _ wootingConnected: Bool) -> Void)?

    public init(
        dispatcher: MacroDispatcher,
        vault: MacroVault = MacroVault(),
        initialConfig: MacroLKGConfig = .default,
        isSyncedToOwod: Bool = false,
        copyToClipboard: @escaping @MainActor (String) -> Bool = MacrosStudioViewModel.defaultCopyToClipboard,
        onUpdateSetting: @escaping @MainActor (String, JSONValue) throws -> MacroLKGConfig = { key, val in
            try MacroLKGConfig.default.updating(key: key, value: val, markStandaloneDirty: true)
        },
        onOpenSystemSettings: @escaping @MainActor (MacrosSystemSettingsPane) -> Void = MacrosStudioViewModel.defaultOpenSystemSettings,
        onRevealVault: @escaping @MainActor (URL) -> Void = MacrosStudioViewModel.defaultRevealVault
    ) {
        self.dispatcher = dispatcher
        self.vault = vault
        self.config = initialConfig
        self.isSyncedToOwod = isSyncedToOwod
        self.isPaused = dispatcher.isPaused
        self.copyToClipboard = copyToClipboard
        self.onUpdateSettingAction = onUpdateSetting
        self.onOpenSystemSettingsAction = onOpenSystemSettings
        self.onRevealVaultAction = onRevealVault
        refreshFromDispatcher()
    }

    public var windowLevel: NSWindow.Level {
        isPinned ? .floating : .normal
    }

    public var wootingDevice: HidDeviceInfo? {
        connectedDevices.first(where: \.isWootingUwU)
    }

    public var isWootingConnected: Bool {
        wootingDevice != nil
    }

    public var syncBadgeText: String {
        if isPaused {
            return "Paused"
        }
        return isSyncedToOwod ? "Synced · owod" : "Standalone"
    }

    public var dockRecordTitle: String {
        isRecording ? "Listening… (Cancel)" : "Record Keybind"
    }

    public var dockPauseTitle: String {
        isPaused ? "Resume Macros" : "Pause Macros"
    }

    public var vaultDisplayPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = vault.directoryURL.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + String(path.dropFirst(home.count)) }
        return path
    }

    public func setVisible(_ visible: Bool) {
        isVisible = visible
        if visible {
            refreshFromDispatcher()
        }
        onDidChange?()
    }

    public func selectTab(_ tab: MacrosPanelTab) {
        selectedTab = tab
        lastErrorMessage = nil
        refreshFromDispatcher()
        onDidChange?()
    }

    @discardableResult
    public func togglePin() -> NSWindow.Level {
        isPinned.toggle()
        onDidChange?()
        return windowLevel
    }

    public func refreshFromDispatcher() {
        bindings = dispatcher.currentBindings()
        isPaused = dispatcher.isPaused
        if let devices = dispatcher.devicesProvider?() {
            connectedDevices = devices
        }
        if let trust = dispatcher.trustStatusProvider?() {
            accessibilityTrusted = trust.accessibility
            inputMonitoringTrusted = trust.inputMonitoring
        }
        syncCaptureCompletionIfNeeded(notify: false)
    }

    public func applyBindings(_ updated: [MacroBinding]) {
        bindings = updated
        onDidChange?()
    }

    public func applyDevices(_ devices: [HidDeviceInfo]) {
        connectedDevices = devices
        notifyStatusSummary()
        onDidChange?()
    }

    public func applyConfig(_ updated: MacroLKGConfig) {
        config = updated
        onDidChange?()
    }

    public func applyConnection(isSynced: Bool) {
        isSyncedToOwod = isSynced
        onDidChange?()
    }

    public func recordObservedInput(_ event: UnifiedInputEvent) {
        let badge = KeyCodeMap.displayLabel(
            key: event.key,
            modifiers: event.modifiers,
            deviceName: event.deviceName,
            isDeviceScoped: event.source == .hidKeypad || event.deviceVid != nil
        )
        let phaseLabel = event.phase == .down ? "down" : "up"
        lastKeyEventText = "\(badge) (\(phaseLabel))"
        syncCaptureCompletionIfNeeded(notify: false)
        onDidChange?()
    }

    public func beginRecording(forBindingId bindingId: String?) {
        recordingTargetBindingId = bindingId
        isRecording = true
        lastErrorMessage = nil
        lastFeedbackMessage = bindingId == nil ? "Press keybind…" : "Press new key…"
        _ = dispatcher.captureController.startCapture(nowMs: dispatcher.clock.nowMs()) { [weak self] _ in
            Task { @MainActor in
                self?.syncCaptureCompletionIfNeeded()
            }
        }
        notifyStatusSummary()
        onDidChange?()
    }

    public func stopRecording() {
        _ = dispatcher.captureController.stopCapture()
        isRecording = false
        recordingTargetBindingId = nil
        lastFeedbackMessage = nil
        notifyStatusSummary()
        onDidChange?()
    }

    public func toggleDockRecording() {
        if isRecording {
            stopRecording()
        } else {
            selectedTab = .macros
            beginRecording(forBindingId: nil)
        }
    }

    /// Consumes a completed press-to-record trigger from `dispatcher.captureController`.
    public func syncCaptureCompletionIfNeeded(notify: Bool = true) {
        let status = dispatcher.captureController.status()
        guard isRecording else { return }

        if let captured = status.captured {
            let targetId = recordingTargetBindingId
            isRecording = false
            recordingTargetBindingId = nil

            if let targetId, let existing = bindings.first(where: { $0.id == targetId }) {
                let updatedTrigger = KeybindTrigger(
                    scope: captured.scope,
                    deviceVid: captured.deviceVid,
                    devicePid: captured.devicePid,
                    deviceName: captured.deviceName,
                    key: captured.key,
                    modifiers: captured.modifiers,
                    gesture: existing.gesture
                )
                let updatedBinding = MacroBinding(
                    id: existing.id,
                    name: existing.name,
                    enabled: existing.enabled,
                    trigger: updatedTrigger,
                    action: existing.action
                )
                do {
                    bindings = try dispatcher.upsertBinding(updatedBinding)
                    lastFeedbackMessage = "Bound \(updatedTrigger.displayLabel)"
                    lastErrorMessage = nil
                } catch {
                    lastErrorMessage = "Rebind failed: \(error)"
                }
            } else {
                draftTrigger = captured
                lastFeedbackMessage = "Captured \(captured.displayLabel)"
                lastErrorMessage = nil
            }
            notifyStatusSummary()
            if notify { onDidChange?() }
        } else if !status.active {
            isRecording = false
            recordingTargetBindingId = nil
            notifyStatusSummary()
            if notify { onDidChange?() }
        }
    }

    @discardableResult
    public func toggleEnabled(id: String) -> Bool {
        guard let existing = bindings.first(where: { $0.id == id }) else { return false }
        let updated = MacroBinding(
            id: existing.id,
            name: existing.name,
            enabled: !existing.enabled,
            key: existing.key,
            modifiers: existing.modifiers,
            gesture: existing.gesture,
            trigger: existing.trigger,
            action: existing.action
        )
        do {
            bindings = try dispatcher.upsertBinding(updated)
            lastErrorMessage = nil
            onDidChange?()
            return true
        } catch {
            lastErrorMessage = "Toggle failed: \(error)"
            onDidChange?()
            return false
        }
    }

    @discardableResult
    public func runMacro(id: String) -> Bool {
        do {
            _ = try dispatcher.triggerBinding(id: id)
            let name = bindings.first(where: { $0.id == id })?.name ?? id
            lastFeedbackMessage = "Ran \(name)"
            lastErrorMessage = nil
            onDidChange?()
            return true
        } catch {
            lastErrorMessage = "Run failed: \(error)"
            onDidChange?()
            return false
        }
    }

    @discardableResult
    public func copyMacro(id: String) -> Bool {
        guard let binding = bindings.first(where: { $0.id == id }) else { return false }
        let badge = Self.triggerDisplayLabel(for: binding)
        let summary = "\(binding.name) [\(badge) · \(Self.gestureShortLabel(for: binding.gesture))] -> \(Self.actionSummary(for: binding.action))"
        let ok = copyToClipboard(summary)
        if ok {
            lastFeedbackMessage = "Copied"
            lastErrorMessage = nil
        } else {
            lastErrorMessage = "Copy failed"
        }
        onDidChange?()
        return ok
    }

    @discardableResult
    public func deleteMacro(id: String) -> Bool {
        do {
            let deleted = try dispatcher.deleteBinding(id: id)
            bindings = dispatcher.currentBindings()
            if deleted {
                lastFeedbackMessage = "Deleted"
            }
            lastErrorMessage = nil
            onDidChange?()
            return deleted
        } catch {
            lastErrorMessage = "Delete failed: \(error)"
            onDidChange?()
            return false
        }
    }

    @discardableResult
    public func addMacro(
        name: String,
        trigger: KeybindTrigger?,
        gesture: GestureKind,
        actionKind: MacroDraftActionKind,
        actionTarget: String
    ) -> MacroBinding? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            lastErrorMessage = "Enter a macro name."
            onDidChange?()
            return nil
        }
        guard let baseTrigger = trigger ?? draftTrigger else {
            lastErrorMessage = "Click Record Key first."
            onDidChange?()
            return nil
        }
        let finalTrigger = KeybindTrigger(
            scope: baseTrigger.scope,
            deviceVid: baseTrigger.deviceVid,
            devicePid: baseTrigger.devicePid,
            deviceName: baseTrigger.deviceName,
            key: baseTrigger.key,
            modifiers: baseTrigger.modifiers,
            gesture: gesture
        )

        let action: MacroAction
        let target = actionTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        switch actionKind {
        case .owoAction:
            let parts = target.split(separator: ".", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                lastErrorMessage = "Use service.action (e.g. speak.dictation_toggle)."
                onDidChange?()
                return nil
            }
            action = .serviceCall(serviceId: parts[0], action: parts[1], arguments: [:])
        case .keystroke:
            let parsed = Self.parseKeystrokeSpec(target)
            guard !parsed.key.isEmpty else {
                lastErrorMessage = "Enter a key (e.g. return or cmd+tab)."
                onDidChange?()
                return nil
            }
            action = .sendKeystroke(key: parsed.key, modifiers: parsed.modifiers)
        case .shell:
            let tokens = target.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let cmd = tokens.first else {
                lastErrorMessage = "Enter a command path or binary."
                onDidChange?()
                return nil
            }
            action = .shellCommand(command: cmd, args: Array(tokens.dropFirst()), cwd: nil)
        case .text:
            guard !target.isEmpty else {
                lastErrorMessage = "Enter text to paste or copy."
                onDidChange?()
                return nil
            }
            action = .clipboardText(text: target, autoPaste: true)
        }

        let slug = trimmedName
            .lowercased()
            .map { $0.isLetter || $0.isNumber ? $0 : "_" }
        let cleanSlug = String(slug).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let id = "macro_\(cleanSlug.isEmpty ? "item" : cleanSlug)_\(UUID().uuidString.prefix(6).lowercased())"
        let binding = MacroBinding(
            id: id,
            name: trimmedName,
            enabled: true,
            trigger: finalTrigger,
            action: action
        )

        do {
            bindings = try dispatcher.upsertBinding(binding)
            draftTrigger = nil
            lastFeedbackMessage = "Added \(trimmedName)"
            lastErrorMessage = nil
            onDidChange?()
            return binding
        } catch {
            lastErrorMessage = "Add failed: \(error)"
            onDidChange?()
            return nil
        }
    }

    public func togglePaused() {
        let next = !isPaused
        isPaused = next
        dispatcher.setPaused(next)
        lastFeedbackMessage = next ? "Macros Paused" : "Macros Active"
        notifyStatusSummary()
        onDidChange?()
    }

    @discardableResult
    public func resetWootingUwUDefaults() -> Bool {
        do {
            bindings = try dispatcher.resetBindings(MacroDispatcher.defaultWootingUwUBindings())
            lastFeedbackMessage = "Reset Wooting UwU defaults"
            lastErrorMessage = nil
            onDidChange?()
            return true
        } catch {
            lastErrorMessage = "Reset failed: \(error)"
            onDidChange?()
            return false
        }
    }

    @discardableResult
    public func updateSetting(key: String, value: JSONValue) -> Bool {
        do {
            config = try onUpdateSettingAction(key, value)
            lastErrorMessage = nil
            onDidChange?()
            return true
        } catch {
            lastErrorMessage = "Setting update failed: \(error)"
            onDidChange?()
            return false
        }
    }

    public func openSystemSettings(pane: MacrosSystemSettingsPane) {
        onOpenSystemSettingsAction(pane)
    }

    public func revealVault() {
        onRevealVaultAction(vault.directoryURL)
    }

    private func notifyStatusSummary() {
        onStatusSummaryChanged?(isPaused, isRecording, isWootingConnected)
    }

    public static func triggerDisplayLabel(for binding: MacroBinding) -> String {
        if let trigger = binding.trigger {
            return trigger.displayLabel
        }
        return KeyCodeMap.displayLabel(key: binding.key, modifiers: binding.modifiers)
    }

    public static func gestureShortLabel(for gesture: GestureKind) -> String {
        switch gesture {
        case .singleTap: return "Tap"
        case .doubleTap: return "Double"
        case .hold: return "Hold"
        case .keyDown: return "Down"
        case .chord: return "Chord"
        }
    }

    public static func actionSummary(for action: MacroAction) -> String {
        switch action {
        case .serviceCall(let serviceId, let action, _):
            return "\(serviceId).\(action)"
        case .sendKeystroke(let key, let modifiers):
            let badge = KeyCodeMap.displayLabel(key: key, modifiers: Set(modifiers))
            return "Key \(badge)"
        case .shellCommand(let command, let args, _):
            let tail = args.isEmpty ? "" : " " + args.joined(separator: " ")
            return "Shell: \(command)\(tail)"
        case .clipboardText(let text, let autoPaste):
            let preview = text.count > 24 ? String(text.prefix(24)) + "…" : text
            return autoPaste ? "Paste: \(preview)" : "Copy: \(preview)"
        case .observeOnly(let label):
            return "Placeholder: \(label)"
        }
    }

    public static func parseKeystrokeSpec(_ spec: String) -> (key: String, modifiers: [String]) {
        let parts = spec
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard let last = parts.last else { return ("", []) }
        let mods = parts.dropLast().filter { KeyCodeMap.isModifierKey($0) }
        return (KeyCodeMap.normalizeKey(last), mods)
    }

    public static func defaultCopyToClipboard(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setString(text, forType: .string)
    }

    public static func defaultOpenSystemSettings(_ pane: MacrosSystemSettingsPane) {
        if let url = URL(string: pane.urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    public static func defaultRevealVault(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

@MainActor
private final class MacrosStudioPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
private final class FlippedMacrosView: NSView {
    override var isFlipped: Bool { true }
}

/// Native AppKit Variant C — Minimal Pinnable Studio Window (`660x462`, `172px` left rail).
///
/// Pure AppKit, zero SwiftUI, zero WebViews, zero network calls.
@MainActor
public final class MacrosStudioWindowController: NSObject {
    public let layout: MacrosStudioLayout
    public let viewModel: MacrosStudioViewModel

    private let panel: MacrosStudioPanel
    private let rootView: FlippedMacrosView
    private let leftRailView: FlippedMacrosView
    private let dividerView: NSView
    private let topHeaderView: FlippedMacrosView
    private let headerDividerView: NSView
    private let contentHostView: FlippedMacrosView

    private let brandTitleLabel: NSTextField
    private let syncBadgeLabel: NSTextField
    private var navButtons: [MacrosPanelTab: NSButton] = [:]
    private let dockRecordButton: NSButton
    private let dockPauseButton: NSButton

    private let headerTitleLabel: NSTextField
    private let headerFeedbackLabel: NSTextField
    private let pinButton: NSButton
    private let closeButton: NSButton

    // Inline Add Macro controls preserved across lightweight header/feedback updates.
    private var addNameField: NSTextField?
    private var addRecordButton: NSButton?
    private var addGesturePopup: NSPopUpButton?
    private var addActionKindPopup: NSPopUpButton?
    private var addActionTargetField: NSTextField?
    private var lastKeyReadoutLabel: NSTextField?

    private var lastRenderedTab: MacrosPanelTab?
    private var lastContentSignature: Int = 0

    public var windowFrame: NSRect { panel.frame }
    public var windowLevel: NSWindow.Level { panel.level }
    public var isVisible: Bool { viewModel.isVisible }

    public init(
        viewModel: MacrosStudioViewModel,
        layout: MacrosStudioLayout = MacrosStudioLayout()
    ) {
        self.viewModel = viewModel
        self.layout = layout

        let contentRect = NSRect(x: 0, y: 0, width: layout.width, height: layout.height)
        let panel = MacrosStudioPanel(
            contentRect: contentRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        panel.level = viewModel.windowLevel
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        let rootView = FlippedMacrosView(frame: contentRect)
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = StudioPalette.bg.cgColor
        rootView.layer?.cornerRadius = 10
        rootView.layer?.borderWidth = 1
        rootView.layer?.borderColor = StudioPalette.border.cgColor
        rootView.layer?.masksToBounds = true

        let leftRailView = FlippedMacrosView(frame: layout.leftRail)
        leftRailView.wantsLayer = true
        leftRailView.layer?.backgroundColor = StudioPalette.panel.cgColor

        let dividerView = NSView(frame: NSRect(x: layout.leftRailWidth, y: 0, width: 1, height: layout.height))
        dividerView.wantsLayer = true
        dividerView.layer?.backgroundColor = StudioPalette.border.cgColor

        let topHeaderView = FlippedMacrosView(frame: layout.topHeader)
        topHeaderView.wantsLayer = true
        topHeaderView.layer?.backgroundColor = StudioPalette.panel.cgColor

        let headerDividerView = NSView(
            frame: NSRect(x: layout.topHeader.minX, y: layout.topHeaderHeight - 1, width: layout.topHeader.width, height: 1)
        )
        headerDividerView.wantsLayer = true
        headerDividerView.layer?.backgroundColor = StudioPalette.border.cgColor

        let contentHostView = FlippedMacrosView(frame: layout.contentPane)
        contentHostView.wantsLayer = true
        contentHostView.layer?.backgroundColor = StudioPalette.bg.cgColor

        let brandTitleLabel = Self.makeLabel(frame: NSRect(x: 14, y: 14, width: layout.leftRailWidth - 28, height: 19))
        brandTitleLabel.stringValue = "OwO Macros"
        brandTitleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        brandTitleLabel.textColor = StudioPalette.text

        let syncBadgeLabel = Self.makeLabel(frame: NSRect(x: 14, y: 35, width: layout.leftRailWidth - 28, height: 15))
        syncBadgeLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)

        let dockRecordButton = Self.makeButton(title: viewModel.dockRecordTitle, frame: layout.dockRecordButton)
        let dockPauseButton = Self.makeButton(title: viewModel.dockPauseTitle, frame: layout.dockPauseButton)

        let headerTitleLabel = Self.makeLabel(frame: NSRect(x: 16, y: 11, width: 150, height: 20))
        headerTitleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        headerTitleLabel.textColor = StudioPalette.text

        let headerFeedbackLabel = Self.makeLabel(
            frame: NSRect(x: 170, y: 12, width: max(40, layout.pinButton.minX - layout.topHeader.minX - 178), height: 18)
        )
        headerFeedbackLabel.alignment = .right
        headerFeedbackLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)

        let pinButton = Self.makeButton(
            title: "Pin",
            frame: NSRect(
                x: layout.pinButton.minX - layout.topHeader.minX,
                y: layout.pinButton.minY,
                width: layout.pinButton.width,
                height: layout.pinButton.height
            )
        )
        let closeButton = Self.makeButton(
            title: "×",
            frame: NSRect(
                x: layout.closeButton.minX - layout.topHeader.minX,
                y: layout.closeButton.minY,
                width: layout.closeButton.width,
                height: layout.closeButton.height
            )
        )

        self.panel = panel
        self.rootView = rootView
        self.leftRailView = leftRailView
        self.dividerView = dividerView
        self.topHeaderView = topHeaderView
        self.headerDividerView = headerDividerView
        self.contentHostView = contentHostView
        self.brandTitleLabel = brandTitleLabel
        self.syncBadgeLabel = syncBadgeLabel
        self.dockRecordButton = dockRecordButton
        self.dockPauseButton = dockPauseButton
        self.headerTitleLabel = headerTitleLabel
        self.headerFeedbackLabel = headerFeedbackLabel
        self.pinButton = pinButton
        self.closeButton = closeButton

        super.init()

        leftRailView.addSubview(brandTitleLabel)
        leftRailView.addSubview(syncBadgeLabel)

        for (idx, tab) in MacrosStudioViewModel.navigationOrder.enumerated() {
            let btn = Self.makeButton(title: "  \(tab.title)", frame: layout.navItems[idx])
            btn.alignment = .left
            btn.tag = idx
            btn.target = self
            btn.action = #selector(handleNavTap(_:))
            leftRailView.addSubview(btn)
            navButtons[tab] = btn
        }

        dockRecordButton.target = self
        dockRecordButton.action = #selector(handleDockRecordTap(_:))
        dockPauseButton.target = self
        dockPauseButton.action = #selector(handleDockPauseTap(_:))
        leftRailView.addSubview(dockRecordButton)
        leftRailView.addSubview(dockPauseButton)

        pinButton.target = self
        pinButton.action = #selector(handlePinTap(_:))
        closeButton.target = self
        closeButton.action = #selector(handleCloseTap(_:))
        topHeaderView.addSubview(headerTitleLabel)
        topHeaderView.addSubview(headerFeedbackLabel)
        topHeaderView.addSubview(pinButton)
        topHeaderView.addSubview(closeButton)

        rootView.addSubview(leftRailView)
        rootView.addSubview(topHeaderView)
        rootView.addSubview(contentHostView)
        rootView.addSubview(dividerView)
        rootView.addSubview(headerDividerView)
        panel.contentView = rootView

        if let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            let x = (visible.midX - layout.width / 2.0).rounded()
            let y = (visible.midY - layout.height / 2.0).rounded()
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }

        viewModel.onDidChange = { [weak self] in
            self?.renderAll()
        }
        renderAll(forceRebuild: true)
    }

    public func open(tab: MacrosPanelTab? = nil, activateApp: Bool = true) {
        if let tab {
            viewModel.selectTab(tab)
        }
        viewModel.setVisible(true)
        panel.level = viewModel.windowLevel
        if activateApp {
            NSApp.activate(ignoringOtherApps: true)
        }
        panel.makeKeyAndOrderFront(nil)
        renderAll(forceRebuild: true)
    }

    public func close() {
        viewModel.setVisible(false)
        panel.orderOut(nil)
    }

    public func toggle(activateApp: Bool = true) {
        if viewModel.isVisible {
            close()
        } else {
            open(tab: nil, activateApp: activateApp)
        }
    }

    @discardableResult
    public func togglePin() -> NSWindow.Level {
        let level = viewModel.togglePin()
        panel.level = level
        return level
    }

    // MARK: - Rendering

    private func renderAll(forceRebuild: Bool = false) {
        panel.level = viewModel.windowLevel

        syncBadgeLabel.stringValue = viewModel.syncBadgeText
        syncBadgeLabel.textColor = viewModel.isPaused
            ? StudioPalette.accent
            : (viewModel.isSyncedToOwod ? StudioPalette.ok : StudioPalette.muted)

        for tab in MacrosStudioViewModel.navigationOrder {
            guard let btn = navButtons[tab] else { continue }
            let active = (tab == viewModel.selectedTab)
            Self.styleButton(
                btn,
                fill: active ? StudioPalette.panel2 : .clear,
                border: active ? StudioPalette.borderHi : .clear,
                textColor: active ? StudioPalette.text : StudioPalette.muted,
                font: NSFont.systemFont(ofSize: 12.5, weight: active ? .semibold : .regular)
            )
        }

        dockRecordButton.title = viewModel.dockRecordTitle
        Self.styleButton(
            dockRecordButton,
            fill: viewModel.isRecording ? StudioPalette.accent : StudioPalette.panel2,
            border: viewModel.isRecording ? StudioPalette.accent : StudioPalette.border,
            textColor: viewModel.isRecording ? StudioPalette.darkInk : StudioPalette.text,
            font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        )

        dockPauseButton.title = viewModel.dockPauseTitle
        Self.styleButton(
            dockPauseButton,
            fill: viewModel.isPaused ? StudioPalette.err : StudioPalette.panel2,
            border: viewModel.isPaused ? StudioPalette.err : StudioPalette.border,
            textColor: StudioPalette.text,
            font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        )

        headerTitleLabel.stringValue = viewModel.selectedTab.title
        if let err = viewModel.lastErrorMessage {
            headerFeedbackLabel.stringValue = err
            headerFeedbackLabel.textColor = StudioPalette.err
        } else if let msg = viewModel.lastFeedbackMessage {
            headerFeedbackLabel.stringValue = msg
            headerFeedbackLabel.textColor = StudioPalette.ok
        } else {
            headerFeedbackLabel.stringValue = ""
        }

        pinButton.title = viewModel.isPinned ? "Pinned" : "Pin"
        Self.styleButton(
            pinButton,
            fill: viewModel.isPinned ? StudioPalette.accent : StudioPalette.panel2,
            border: viewModel.isPinned ? StudioPalette.accent : StudioPalette.border,
            textColor: viewModel.isPinned ? StudioPalette.darkInk : StudioPalette.text,
            font: NSFont.systemFont(ofSize: 11, weight: viewModel.isPinned ? .semibold : .regular)
        )
        Self.styleButton(
            closeButton,
            fill: StudioPalette.panel2,
            border: StudioPalette.border,
            textColor: StudioPalette.muted,
            font: NSFont.systemFont(ofSize: 13, weight: .semibold)
        )

        // Live updates that don't require rebuilding text fields or scroll views.
        lastKeyReadoutLabel?.stringValue = viewModel.lastKeyEventText
        if let addRecBtn = addRecordButton {
            if viewModel.isRecording && viewModel.recordingTargetBindingId == nil {
                addRecBtn.title = "Press Key…"
            } else if let draft = viewModel.draftTrigger {
                addRecBtn.title = draft.displayLabel
            } else {
                addRecBtn.title = "Record Key"
            }
        }

        let sig = computeContentSignature()
        if forceRebuild || lastRenderedTab != viewModel.selectedTab || lastContentSignature != sig {
            lastRenderedTab = viewModel.selectedTab
            lastContentSignature = sig
            rebuildContentPane()
        }
    }

    private func computeContentSignature() -> Int {
        var h = Hasher()
        h.combine(viewModel.selectedTab)
        h.combine(viewModel.isRecording)
        h.combine(viewModel.recordingTargetBindingId)
        h.combine(viewModel.draftTrigger)
        h.combine(viewModel.bindings.count)
        for b in viewModel.bindings {
            h.combine(b.id)
            h.combine(b.name)
            h.combine(b.enabled)
            h.combine(b.key)
            h.combine(b.gesture)
            h.combine(b.trigger)
            h.combine(MacrosStudioViewModel.actionSummary(for: b.action))
        }
        h.combine(viewModel.connectedDevices)
        h.combine(viewModel.config.chordWindowMs)
        h.combine(viewModel.config.doubleTapWindowMs)
        h.combine(viewModel.config.holdThresholdMs)
        h.combine(viewModel.config.seizeWootingUwU)
        h.combine(viewModel.accessibilityTrusted)
        h.combine(viewModel.inputMonitoringTrusted)
        h.combine(viewModel.isSyncedToOwod)
        return h.finalize()
    }

    private func rebuildContentPane() {
        let savedName = addNameField?.stringValue ?? ""
        let savedTarget = addActionTargetField?.stringValue ?? ""
        let savedGestureIdx = addGesturePopup?.indexOfSelectedItem ?? 0
        let savedActionIdx = addActionKindPopup?.indexOfSelectedItem ?? 0

        for subview in contentHostView.subviews {
            subview.removeFromSuperview()
        }
        addNameField = nil
        addRecordButton = nil
        addGesturePopup = nil
        addActionKindPopup = nil
        addActionTargetField = nil
        lastKeyReadoutLabel = nil

        switch viewModel.selectedTab {
        case .macros:
            buildMacrosTab(
                savedName: savedName,
                savedTarget: savedTarget,
                savedGestureIdx: savedGestureIdx,
                savedActionIdx: savedActionIdx
            )
        case .keypad:
            buildKeypadTab()
        case .settings:
            buildSettingsTab()
        }
    }

    // MARK: - Tab 1: Macros

    private func buildMacrosTab(
        savedName: String,
        savedTarget: String,
        savedGestureIdx: Int,
        savedActionIdx: Int
    ) {
        let paneW = contentHostView.bounds.width
        let paneH = contentHostView.bounds.height
        let addBarHeight: CGFloat = 78
        let listHeight = max(80, paneH - addBarHeight - 16)

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 10, width: paneW, height: listHeight))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        let docView = FlippedMacrosView(frame: NSRect(x: 0, y: 0, width: paneW, height: 10))
        let rowW = paneW - 28
        var y: CGFloat = 0

        if viewModel.bindings.isEmpty {
            let empty = Self.makeLabel(frame: NSRect(x: 16, y: 14, width: rowW, height: 34))
            empty.stringValue = "No macros configured. Add one below or reset Wooting UwU defaults in Keypad."
            empty.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            empty.textColor = StudioPalette.muted
            empty.maximumNumberOfLines = 2
            docView.addSubview(empty)
            y = 54
        } else {
            for binding in viewModel.bindings {
                let rowH: CGFloat = 54
                let row = FlippedMacrosView(frame: NSRect(x: 14, y: y, width: rowW, height: rowH))
                row.wantsLayer = true
                row.layer?.backgroundColor = StudioPalette.panel.cgColor
                row.layer?.cornerRadius = 6
                row.layer?.borderWidth = 1
                let isTargetRecording = viewModel.isRecording && viewModel.recordingTargetBindingId == binding.id
                row.layer?.borderColor = (isTargetRecording ? StudioPalette.accent : StudioPalette.border).cgColor

                let check = NSButton(checkboxWithTitle: "", target: self, action: #selector(handleToggleMacroEnabled(_:)))
                check.frame = NSRect(x: 8, y: 18, width: 18, height: 18)
                check.state = binding.enabled ? .on : .off
                check.identifier = NSUserInterfaceItemIdentifier(binding.id)
                row.addSubview(check)

                let nameLabel = Self.makeLabel(frame: NSRect(x: 30, y: 7, width: 145, height: 18))
                nameLabel.stringValue = binding.name
                nameLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
                nameLabel.textColor = binding.enabled ? StudioPalette.text : StudioPalette.muted
                nameLabel.lineBreakMode = .byTruncatingTail
                row.addSubview(nameLabel)

                let badgeText = "\(MacrosStudioViewModel.triggerDisplayLabel(for: binding)) · \(MacrosStudioViewModel.gestureShortLabel(for: binding.gesture))"
                let badgeLabel = Self.makeLabel(frame: NSRect(x: 180, y: 8, width: 102, height: 17))
                badgeLabel.stringValue = badgeText
                badgeLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
                badgeLabel.textColor = StudioPalette.accent
                badgeLabel.lineBreakMode = .byTruncatingTail
                row.addSubview(badgeLabel)

                let actionLabel = Self.makeLabel(frame: NSRect(x: 30, y: 28, width: 252, height: 16))
                actionLabel.stringValue = MacrosStudioViewModel.actionSummary(for: binding.action)
                actionLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
                actionLabel.textColor = StudioPalette.muted
                actionLabel.lineBreakMode = .byTruncatingTail
                row.addSubview(actionLabel)

                let recBtn = Self.makeButton(
                    title: isTargetRecording ? "…" : "Record Key",
                    frame: NSRect(x: rowW - 178, y: 14, width: 68, height: 24)
                )
                recBtn.identifier = NSUserInterfaceItemIdentifier(binding.id)
                recBtn.target = self
                recBtn.action = #selector(handleRecordForMacroTap(_:))
                Self.styleButton(
                    recBtn,
                    fill: isTargetRecording ? StudioPalette.accent : StudioPalette.panel2,
                    border: isTargetRecording ? StudioPalette.accent : StudioPalette.border,
                    textColor: isTargetRecording ? StudioPalette.darkInk : StudioPalette.text,
                    font: NSFont.systemFont(ofSize: 10.5, weight: .medium)
                )
                row.addSubview(recBtn)

                let runBtn = Self.makeButton(title: "Run", frame: NSRect(x: rowW - 106, y: 14, width: 34, height: 24))
                runBtn.identifier = NSUserInterfaceItemIdentifier(binding.id)
                runBtn.target = self
                runBtn.action = #selector(handleRunMacroTap(_:))
                Self.styleButton(
                    runBtn,
                    fill: StudioPalette.panel2,
                    border: StudioPalette.border,
                    textColor: StudioPalette.text,
                    font: NSFont.systemFont(ofSize: 10.5, weight: .medium)
                )
                row.addSubview(runBtn)

                let copyBtn = Self.makeButton(title: "Copy", frame: NSRect(x: rowW - 68, y: 14, width: 38, height: 24))
                copyBtn.identifier = NSUserInterfaceItemIdentifier(binding.id)
                copyBtn.target = self
                copyBtn.action = #selector(handleCopyMacroTap(_:))
                Self.styleButton(
                    copyBtn,
                    fill: StudioPalette.panel2,
                    border: StudioPalette.border,
                    textColor: StudioPalette.text,
                    font: NSFont.systemFont(ofSize: 10.5, weight: .medium)
                )
                row.addSubview(copyBtn)

                let delBtn = Self.makeButton(title: "×", frame: NSRect(x: rowW - 26, y: 14, width: 20, height: 24))
                delBtn.identifier = NSUserInterfaceItemIdentifier(binding.id)
                delBtn.target = self
                delBtn.action = #selector(handleDeleteMacroTap(_:))
                Self.styleButton(
                    delBtn,
                    fill: StudioPalette.panel2,
                    border: StudioPalette.border,
                    textColor: StudioPalette.err,
                    font: NSFont.systemFont(ofSize: 12, weight: .bold)
                )
                row.addSubview(delBtn)

                docView.addSubview(row)
                y += rowH + 6
            }
        }

        docView.frame = NSRect(x: 0, y: 0, width: paneW, height: max(listHeight, y + 6))
        scroll.documentView = docView
        contentHostView.addSubview(scroll)

        // Compact inline Add Macro row pinned at bottom.
        let addBox = FlippedMacrosView(frame: NSRect(x: 14, y: paneH - addBarHeight - 8, width: rowW, height: addBarHeight))
        addBox.wantsLayer = true
        addBox.layer?.backgroundColor = StudioPalette.panel.cgColor
        addBox.layer?.cornerRadius = 6
        addBox.layer?.borderWidth = 1
        addBox.layer?.borderColor = StudioPalette.border.cgColor

        let nameField = Self.makeTextField(
            placeholder: "Macro name",
            value: savedName,
            frame: NSRect(x: 8, y: 8, width: 156, height: 24)
        )
        let recTitle: String
        if viewModel.isRecording && viewModel.recordingTargetBindingId == nil {
            recTitle = "Press Key…"
        } else if let draft = viewModel.draftTrigger {
            recTitle = draft.displayLabel
        } else {
            recTitle = "Record Key"
        }
        let recKeyBtn = Self.makeButton(title: recTitle, frame: NSRect(x: 170, y: 8, width: 112, height: 24))
        recKeyBtn.target = self
        recKeyBtn.action = #selector(handleAddRowRecordTap(_:))
        Self.styleButton(
            recKeyBtn,
            fill: (viewModel.isRecording && viewModel.recordingTargetBindingId == nil) ? StudioPalette.accent : StudioPalette.panel2,
            border: (viewModel.draftTrigger != nil) ? StudioPalette.ok : StudioPalette.border,
            textColor: (viewModel.isRecording && viewModel.recordingTargetBindingId == nil) ? StudioPalette.darkInk : StudioPalette.text,
            font: NSFont.systemFont(ofSize: 11, weight: .medium)
        )

        let gesturePopup = NSPopUpButton(frame: NSRect(x: 288, y: 7, width: 86, height: 26), pullsDown: false)
        gesturePopup.addItems(withTitles: ["Tap", "Double", "Hold"])
        gesturePopup.selectItem(at: min(max(0, savedGestureIdx), 2))
        gesturePopup.font = NSFont.systemFont(ofSize: 11)

        let addBtn = Self.makeButton(title: "Add", frame: NSRect(x: rowW - 76, y: 8, width: 68, height: 24))
        addBtn.target = self
        addBtn.action = #selector(handleAddMacroTap(_:))
        Self.styleButton(
            addBtn,
            fill: StudioPalette.accent,
            border: StudioPalette.accent,
            textColor: StudioPalette.darkInk,
            font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        )

        let actionPopup = NSPopUpButton(frame: NSRect(x: 8, y: 42, width: 116, height: 26), pullsDown: false)
        actionPopup.addItems(withTitles: MacroDraftActionKind.allCases.map(\.title))
        actionPopup.selectItem(at: min(max(0, savedActionIdx), MacroDraftActionKind.allCases.count - 1))
        actionPopup.font = NSFont.systemFont(ofSize: 11)
        actionPopup.target = self
        actionPopup.action = #selector(handleActionKindChanged(_:))

        let selectedKind = MacroDraftActionKind(rawValue: actionPopup.indexOfSelectedItem) ?? .owoAction
        let targetField = Self.makeTextField(
            placeholder: selectedKind.placeholder,
            value: savedTarget,
            frame: NSRect(x: 130, y: 43, width: rowW - 138, height: 24)
        )

        addBox.addSubview(nameField)
        addBox.addSubview(recKeyBtn)
        addBox.addSubview(gesturePopup)
        addBox.addSubview(addBtn)
        addBox.addSubview(actionPopup)
        addBox.addSubview(targetField)
        contentHostView.addSubview(addBox)

        self.addNameField = nameField
        self.addRecordButton = recKeyBtn
        self.addGesturePopup = gesturePopup
        self.addActionKindPopup = actionPopup
        self.addActionTargetField = targetField
    }

    // MARK: - Tab 2: Keypad

    private func buildKeypadTab() {
        let paneW = contentHostView.bounds.width
        let cardW = paneW - 28
        var y: CGFloat = 14

        // Wooting UwU card
        let deviceCard = Self.makeCard(frame: NSRect(x: 14, y: y, width: cardW, height: 92))
        let statusDot = NSView(frame: NSRect(x: 12, y: 16, width: 10, height: 10))
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 5
        statusDot.layer?.backgroundColor = (viewModel.isWootingConnected ? StudioPalette.ok : StudioPalette.muted).cgColor
        deviceCard.addSubview(statusDot)

        let title = Self.makeLabel(frame: NSRect(x: 28, y: 12, width: 240, height: 18))
        title.stringValue = "Wooting UwU (VID 0x31E3)"
        title.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        title.textColor = StudioPalette.text
        deviceCard.addSubview(title)

        let statusBadge = Self.makeLabel(frame: NSRect(x: cardW - 120, y: 12, width: 108, height: 18))
        statusBadge.alignment = .right
        statusBadge.stringValue = viewModel.isWootingConnected ? "Connected" : "Disconnected"
        statusBadge.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        statusBadge.textColor = viewModel.isWootingConnected ? StudioPalette.ok : StudioPalette.muted
        deviceCard.addSubview(statusBadge)

        let detail = Self.makeLabel(frame: NSRect(x: 12, y: 36, width: cardW - 24, height: 16))
        if let uwu = viewModel.wootingDevice {
            let pidHex = String(format: "0x%04X", uwu.productId)
            detail.stringValue = "\(uwu.productName) (PID \(pidHex)) · \(uwu.seized ? "Exclusively seized" : "Shared HID input")"
        } else {
            detail.stringValue = "Plug in a Wooting UwU keypad via USB to trigger device-scoped bindings."
        }
        detail.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        detail.textColor = StudioPalette.muted
        deviceCard.addSubview(detail)

        let seizeCheck = NSButton(
            checkboxWithTitle: "Exclusive Seize (prevent UwU keys typing into apps)",
            target: self,
            action: #selector(handleSeizeToggle(_:))
        )
        seizeCheck.frame = NSRect(x: 12, y: 60, width: cardW - 24, height: 20)
        seizeCheck.state = viewModel.config.seizeWootingUwU ? .on : .off
        seizeCheck.font = NSFont.systemFont(ofSize: 11.5)
        deviceCard.addSubview(seizeCheck)

        contentHostView.addSubview(deviceCard)
        y += 104

        // Reset Wooting UwU Defaults card
        let presetCard = Self.makeCard(frame: NSRect(x: 14, y: y, width: cardW, height: 52))
        let presetLabel = Self.makeLabel(frame: NSRect(x: 12, y: 17, width: cardW - 210, height: 18))
        presetLabel.stringValue = "5-key preset (Speak, Next Session, Enter, ticket)"
        presetLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        presetLabel.textColor = StudioPalette.text
        presetCard.addSubview(presetLabel)

        let resetBtn = Self.makeButton(
            title: "Reset Wooting UwU Defaults",
            frame: NSRect(x: cardW - 192, y: 12, width: 180, height: 28)
        )
        resetBtn.target = self
        resetBtn.action = #selector(handleResetWootingDefaultsTap(_:))
        Self.styleButton(
            resetBtn,
            fill: StudioPalette.panel2,
            border: StudioPalette.borderHi,
            textColor: StudioPalette.text,
            font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        )
        presetCard.addSubview(resetBtn)
        contentHostView.addSubview(presetCard)
        y += 64

        // TCC Permissions card
        let tccCard = Self.makeCard(frame: NSRect(x: 14, y: y, width: cardW, height: 92))
        addPermissionRow(
            in: tccCard,
            y: 12,
            width: cardW,
            title: "Accessibility (Global Hotkeys & Enter Keystroke)",
            granted: viewModel.accessibilityTrusted,
            action: #selector(handleOpenAccessibilitySettings(_:))
        )
        addPermissionRow(
            in: tccCard,
            y: 50,
            width: cardW,
            title: "Input Monitoring (USB HID / Wooting UwU)",
            granted: viewModel.inputMonitoringTrusted,
            action: #selector(handleOpenInputMonitoringSettings(_:))
        )
        contentHostView.addSubview(tccCard)
        y += 104

        // Compact live last-key readout
        let liveCard = Self.makeCard(frame: NSRect(x: 14, y: y, width: cardW, height: 54))
        let liveTitle = Self.makeLabel(frame: NSRect(x: 12, y: 8, width: 160, height: 15))
        liveTitle.stringValue = "LAST KEY EVENT"
        liveTitle.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        liveTitle.textColor = StudioPalette.muted
        liveCard.addSubview(liveTitle)

        let readout = Self.makeLabel(frame: NSRect(x: 12, y: 26, width: cardW - 24, height: 20))
        readout.stringValue = viewModel.lastKeyEventText
        readout.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .medium)
        readout.textColor = StudioPalette.text
        liveCard.addSubview(readout)
        self.lastKeyReadoutLabel = readout
        contentHostView.addSubview(liveCard)
    }

    private func addPermissionRow(
        in card: NSView,
        y: CGFloat,
        width: CGFloat,
        title: String,
        granted: Bool,
        action: Selector
    ) {
        let dot = NSView(frame: NSRect(x: 12, y: y + 9, width: 9, height: 9))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4.5
        dot.layer?.backgroundColor = (granted ? StudioPalette.ok : StudioPalette.accent).cgColor
        card.addSubview(dot)

        let label = Self.makeLabel(frame: NSRect(x: 28, y: y + 5, width: width - 166, height: 18))
        label.stringValue = title
        label.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = StudioPalette.text
        card.addSubview(label)

        let btn = Self.makeButton(title: granted ? "Granted" : "System Settings", frame: NSRect(x: width - 128, y: y + 1, width: 116, height: 26))
        btn.target = self
        btn.action = action
        Self.styleButton(
            btn,
            fill: StudioPalette.panel2,
            border: granted ? StudioPalette.ok : StudioPalette.borderHi,
            textColor: granted ? StudioPalette.ok : StudioPalette.text,
            font: NSFont.systemFont(ofSize: 11, weight: .medium)
        )
        card.addSubview(btn)
    }

    // MARK: - Tab 3: Settings

    private func buildSettingsTab() {
        let paneW = contentHostView.bounds.width
        let cardW = paneW - 28
        var y: CGFloat = 14

        let timingCard = Self.makeCard(frame: NSRect(x: 14, y: y, width: cardW, height: 176))
        addTimingSliderRow(
            in: timingCard,
            y: 14,
            width: cardW,
            title: "Chord Window",
            valueMs: viewModel.config.chordWindowMs,
            minMs: 10,
            maxMs: 200,
            tag: 1
        )
        addTimingSliderRow(
            in: timingCard,
            y: 68,
            width: cardW,
            title: "Double-Tap Window",
            valueMs: viewModel.config.doubleTapWindowMs,
            minMs: 100,
            maxMs: 600,
            tag: 2
        )
        addTimingSliderRow(
            in: timingCard,
            y: 122,
            width: cardW,
            title: "Hold Threshold",
            valueMs: viewModel.config.holdThresholdMs,
            minMs: 200,
            maxMs: 2_000,
            tag: 3
        )
        contentHostView.addSubview(timingCard)
        y += 190

        let vaultCard = Self.makeCard(frame: NSRect(x: 14, y: y, width: cardW, height: 92))
        let syncTitle = Self.makeLabel(frame: NSRect(x: 12, y: 12, width: cardW - 24, height: 18))
        syncTitle.stringValue = "Config Sync: \(viewModel.isSyncedToOwod ? "Connected to owod (live sync)" : "Standalone LKG mode")"
        syncTitle.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        syncTitle.textColor = viewModel.isSyncedToOwod ? StudioPalette.ok : StudioPalette.text
        vaultCard.addSubview(syncTitle)

        let pathLabel = Self.makeLabel(frame: NSRect(x: 12, y: 42, width: cardW - 140, height: 18))
        pathLabel.stringValue = viewModel.vaultDisplayPath
        pathLabel.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        pathLabel.textColor = StudioPalette.muted
        pathLabel.lineBreakMode = .byTruncatingMiddle
        vaultCard.addSubview(pathLabel)

        let revealBtn = Self.makeButton(title: "Reveal Folder", frame: NSRect(x: cardW - 118, y: 38, width: 106, height: 26))
        revealBtn.target = self
        revealBtn.action = #selector(handleRevealVaultTap(_:))
        Self.styleButton(
            revealBtn,
            fill: StudioPalette.panel2,
            border: StudioPalette.borderHi,
            textColor: StudioPalette.text,
            font: NSFont.systemFont(ofSize: 11, weight: .medium)
        )
        vaultCard.addSubview(revealBtn)
        contentHostView.addSubview(vaultCard)
    }

    private func addTimingSliderRow(
        in card: NSView,
        y: CGFloat,
        width: CGFloat,
        title: String,
        valueMs: UInt64,
        minMs: Double,
        maxMs: Double,
        tag: Int
    ) {
        let label = Self.makeLabel(frame: NSRect(x: 12, y: y, width: 200, height: 18))
        label.stringValue = title
        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        label.textColor = StudioPalette.text
        card.addSubview(label)

        let valueLabel = Self.makeLabel(frame: NSRect(x: width - 90, y: y, width: 78, height: 18))
        valueLabel.alignment = .right
        valueLabel.stringValue = "\(valueMs) ms"
        valueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        valueLabel.textColor = StudioPalette.accent
        card.addSubview(valueLabel)

        let slider = NSSlider(
            value: Double(valueMs),
            minValue: minMs,
            maxValue: maxMs,
            target: self,
            action: #selector(handleTimingSliderChanged(_:))
        )
        slider.frame = NSRect(x: 12, y: y + 22, width: width - 24, height: 20)
        slider.isContinuous = false
        slider.tag = tag
        card.addSubview(slider)
    }

    // MARK: - Actions

    @objc private func handleNavTap(_ sender: NSButton) {
        let order = MacrosStudioViewModel.navigationOrder
        guard sender.tag >= 0, sender.tag < order.count else { return }
        viewModel.selectTab(order[sender.tag])
    }

    @objc private func handlePinTap(_ sender: Any?) {
        _ = togglePin()
    }

    @objc private func handleCloseTap(_ sender: Any?) {
        close()
    }

    @objc private func handleDockRecordTap(_ sender: Any?) {
        viewModel.toggleDockRecording()
    }

    @objc private func handleDockPauseTap(_ sender: Any?) {
        viewModel.togglePaused()
    }

    @objc private func handleToggleMacroEnabled(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        _ = viewModel.toggleEnabled(id: id)
    }

    @objc private func handleRecordForMacroTap(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if viewModel.isRecording && viewModel.recordingTargetBindingId == id {
            viewModel.stopRecording()
        } else {
            viewModel.beginRecording(forBindingId: id)
        }
    }

    @objc private func handleRunMacroTap(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        _ = viewModel.runMacro(id: id)
    }

    @objc private func handleCopyMacroTap(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        _ = viewModel.copyMacro(id: id)
    }

    @objc private func handleDeleteMacroTap(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        _ = viewModel.deleteMacro(id: id)
    }

    @objc private func handleAddRowRecordTap(_ sender: Any?) {
        if viewModel.isRecording && viewModel.recordingTargetBindingId == nil {
            viewModel.stopRecording()
        } else {
            viewModel.beginRecording(forBindingId: nil)
        }
    }

    @objc private func handleActionKindChanged(_ sender: NSPopUpButton) {
        let kind = MacroDraftActionKind(rawValue: sender.indexOfSelectedItem) ?? .owoAction
        addActionTargetField?.placeholderString = kind.placeholder
    }

    @objc private func handleAddMacroTap(_ sender: Any?) {
        let name = addNameField?.stringValue ?? ""
        let target = addActionTargetField?.stringValue ?? ""
        let gesture: GestureKind
        switch addGesturePopup?.indexOfSelectedItem ?? 0 {
        case 1: gesture = .doubleTap
        case 2: gesture = .hold
        default: gesture = .singleTap
        }
        let actionKind = MacroDraftActionKind(rawValue: addActionKindPopup?.indexOfSelectedItem ?? 0) ?? .owoAction
        if viewModel.addMacro(name: name, trigger: viewModel.draftTrigger, gesture: gesture, actionKind: actionKind, actionTarget: target) != nil {
            addNameField?.stringValue = ""
            addActionTargetField?.stringValue = ""
        }
    }

    @objc private func handleSeizeToggle(_ sender: NSButton) {
        _ = viewModel.updateSetting(key: MacroLKGConfig.seizeWootingUwUKey, value: .bool(sender.state == .on))
    }

    @objc private func handleResetWootingDefaultsTap(_ sender: Any?) {
        _ = viewModel.resetWootingUwUDefaults()
    }

    @objc private func handleOpenAccessibilitySettings(_ sender: Any?) {
        viewModel.openSystemSettings(pane: .accessibility)
    }

    @objc private func handleOpenInputMonitoringSettings(_ sender: Any?) {
        viewModel.openSystemSettings(pane: .inputMonitoring)
    }

    @objc private func handleTimingSliderChanged(_ sender: NSSlider) {
        let value = Int64(sender.doubleValue.rounded())
        let key: String
        switch sender.tag {
        case 1: key = MacroLKGConfig.chordWindowKey
        case 2: key = MacroLKGConfig.doubleTapWindowKey
        case 3: key = MacroLKGConfig.holdThresholdKey
        default: return
        }
        _ = viewModel.updateSetting(key: key, value: .int(value))
    }

    @objc private func handleRevealVaultTap(_ sender: Any?) {
        viewModel.revealVault()
    }

    // MARK: - AppKit Helpers

    private static func makeCard(frame: NSRect) -> FlippedMacrosView {
        let view = FlippedMacrosView(frame: frame)
        view.wantsLayer = true
        view.layer?.backgroundColor = StudioPalette.panel.cgColor
        view.layer?.cornerRadius = 6
        view.layer?.borderWidth = 1
        view.layer?.borderColor = StudioPalette.border.cgColor
        return view
    }

    private static func makeLabel(frame: NSRect) -> NSTextField {
        let field = NSTextField(frame: frame)
        field.isEditable = false
        field.isSelectable = false
        field.isBezeled = false
        field.drawsBackground = false
        field.usesSingleLineMode = false
        field.cell?.wraps = false
        field.cell?.isScrollable = false
        return field
    }

    private static func makeTextField(placeholder: String, value: String, frame: NSRect) -> NSTextField {
        let field = NSTextField(frame: frame)
        field.placeholderString = placeholder
        field.stringValue = value
        field.font = NSFont.systemFont(ofSize: 11.5)
        field.textColor = StudioPalette.text
        field.backgroundColor = StudioPalette.panel2
        field.drawsBackground = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.focusRingType = .none
        return field
    }

    private static func makeButton(title: String, frame: NSRect) -> NSButton {
        let btn = NSButton(frame: frame)
        btn.title = title
        btn.isBordered = false
        btn.wantsLayer = true
        btn.setButtonType(.momentaryPushIn)
        return btn
    }

    private static func styleButton(
        _ button: NSButton,
        fill: NSColor,
        border: NSColor,
        textColor: NSColor,
        font: NSFont
    ) {
        button.wantsLayer = true
        button.layer?.backgroundColor = fill.cgColor
        button.layer?.cornerRadius = 6
        button.layer?.borderWidth = (border == .clear) ? 0 : 1
        button.layer?.borderColor = border.cgColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = button.alignment
        button.attributedTitle = NSAttributedString(
            string: button.title,
            attributes: [
                .font: font,
                .foregroundColor: textColor,
                .paragraphStyle: paragraph,
            ]
        )
    }
}
