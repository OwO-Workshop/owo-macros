import ApplicationServices
import CoreGraphics
import Foundation
import OwoCtlSwift

/// Origin of a unified macro input event.
public enum InputSource: String, Codable, Sendable, Equatable {
    /// Physical or virtual hardware key arriving over `owod` as `hw.input.key`.
    case hardwareKey = "hw.input.key"
    /// Host global hotkey intercepted via macOS `CGEventTap`.
    case globalHotkey = "cg_event_tap"
    /// In-process synthetic input delivered via `macros.inject` (`OwO-Workshop/owo-core-v2#2`).
    case injected = "macros.inject"
}

/// Edge transition for a key press or release.
public enum KeyEventPhase: String, Codable, Sendable, Equatable {
    case down
    case up
}

/// Normalized input event converged across `hw.input.key`, `CGEventTap`, and `macros.inject`.
public struct UnifiedInputEvent: Sendable, Equatable {
    public let source: InputSource
    public let key: String
    public let modifiers: Set<String>
    public let phase: KeyEventPhase
    public let timestampMs: UInt64

    public init(
        source: InputSource,
        key: String,
        modifiers: Set<String> = [],
        phase: KeyEventPhase,
        timestampMs: UInt64
    ) {
        self.source = source
        self.key = key
        self.modifiers = modifiers
        self.phase = phase
        self.timestampMs = timestampMs
    }
}

/// Per-key capability bitmask governing which gestures a key is permitted to trigger.
public struct KeyCapabilityMask: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let none = KeyCapabilityMask([])
    public static let singleTap = KeyCapabilityMask(rawValue: 1 << 0)
    public static let doubleTap = KeyCapabilityMask(rawValue: 1 << 1)
    public static let hold = KeyCapabilityMask(rawValue: 1 << 2)
    public static let chord = KeyCapabilityMask(rawValue: 1 << 3)
    /// Emits immediately on key-down (`0 ms` lag) without waiting for chord/double-tap/hold windows.
    public static let immediateDown = KeyCapabilityMask(rawValue: 1 << 4)

    /// Standard full gesture set (`singleTap`, `doubleTap`, `hold`, `chord`).
    public static let allGestures: KeyCapabilityMask = [.singleTap, .doubleTap, .hold, .chord]
}

/// Resolved gesture emitted by `GestureEngine`.
public enum GestureKind: Sendable, Equatable, Hashable {
    case keyDown
    case singleTap
    case doubleTap
    case hold
    case chord(keys: [String])

    public var wireName: String {
        switch self {
        case .keyDown: return "key_down"
        case .singleTap: return "single_tap"
        case .doubleTap: return "double_tap"
        case .hold: return "hold"
        case .chord: return "chord"
        }
    }
}

/// Deterministic output from the gesture state machine.
public struct ResolvedGesture: Sendable, Equatable {
    public let key: String
    public let keys: [String]
    public let modifiers: Set<String>
    public let kind: GestureKind
    public let source: InputSource
    public let resolvedAtMs: UInt64
    /// Elapsed milliseconds between initiating key-down and gesture emission (`0` for `keyDown` layers).
    public let latencyMs: UInt64

    public init(
        key: String,
        keys: [String],
        modifiers: Set<String>,
        kind: GestureKind,
        source: InputSource,
        resolvedAtMs: UInt64,
        latencyMs: UInt64
    ) {
        self.key = key
        self.keys = keys
        self.modifiers = modifiers
        self.kind = kind
        self.source = source
        self.resolvedAtMs = resolvedAtMs
        self.latencyMs = latencyMs
    }
}

/// Parser converting `owod` `event.emit` frames on topic `hw.input.key` into `UnifiedInputEvent`.
/// Always stamps `timestampMs` from the local monotonic `MacroClock` (`nowMs`) so external
/// Unix-epoch timestamps never corrupt monotonic TTL leases or hold timers.
public enum HwInputKeyParser {
    public static let topicName = "hw.input.key"

    public static func parse(
        _ event: EventEmitParams,
        nowMs: UInt64
    ) throws -> UnifiedInputEvent {
        guard event.topic == topicName else {
            throw OwoCtlError.invalidParams("expected topic '\(topicName)', got '\(event.topic)'")
        }
        let rawKey = event.payload["key_id"]?.stringValue ?? event.payload["key"]?.stringValue
        guard let key = rawKey, !key.isEmpty else {
            throw OwoCtlError.invalidParams("hw.input.key payload missing non-empty 'key_id'")
        }
        guard let pressed = event.payload["pressed"]?.boolValue else {
            throw OwoCtlError.invalidParams("hw.input.key payload missing boolean 'pressed'")
        }
        var modifiers = Set<String>()
        if let modArray = event.payload["modifiers"]?.arrayValue {
            for item in modArray {
                if let modStr = item.stringValue, !modStr.isEmpty {
                    modifiers.insert(modStr)
                }
            }
        }
        return UnifiedInputEvent(
            source: .hardwareKey,
            key: key,
            modifiers: modifiers,
            phase: pressed ? .down : .up,
            timestampMs: nowMs
        )
    }
}

/// Errors raised when initializing the macOS `CGEventTap` global hotkey adapter.
public enum GlobalHotkeyError: Error, Sendable, Equatable, CustomStringConvertible {
    case accessibilityPermissionDenied
    case eventTapCreationFailed

    public var description: String {
        switch self {
        case .accessibilityPermissionDenied:
            return "ACCESSIBILITY_DENIED: macOS Accessibility permission is required for CGEventTap (fail-closed)"
        case .eventTapCreationFailed:
            return "EVENT_TAP_FAILED: failed to create passive CGEventTap"
        }
    }
}

/// Injectable seam for macOS `CGEventTap` global hotkeys so headless tests require zero TCC permissions.
public protocol GlobalHotkeySource: AnyObject {
    func isAccessibilityTrusted() -> Bool
    func start(handler: @escaping @Sendable (UnifiedInputEvent) -> Void) throws
    func stop()
}

/// Production macOS `CGEventTap` passive listener (listen-only; NEVER synthesizes OS-global `CGEvent` clicks).
public final class CGEventTapHotkeySource: GlobalHotkeySource {
    public typealias TrustChecker = @Sendable () -> Bool

    private let trustChecker: TrustChecker
    private let clock: MacroClock
    private let lock = NSLock()
    private var tapPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var activeRunLoop: CFRunLoop?
    private var retainedBox: Unmanaged<CallbackBox>?

    private final class CallbackBox: @unchecked Sendable {
        let clock: MacroClock
        let handler: @Sendable (UnifiedInputEvent) -> Void
        var tapPort: CFMachPort?

        init(clock: MacroClock, handler: @escaping @Sendable (UnifiedInputEvent) -> Void) {
            self.clock = clock
            self.handler = handler
        }
    }

    public init(
        clock: MacroClock = UptimeClock(),
        trustChecker: @escaping TrustChecker = { AXIsProcessTrusted() }
    ) {
        self.clock = clock
        self.trustChecker = trustChecker
    }

    deinit {
        stop()
    }

    public func isAccessibilityTrusted() -> Bool {
        trustChecker()
    }

    public func start(handler: @escaping @Sendable (UnifiedInputEvent) -> Void) throws {
        // Tear down any existing tap first so repeated start() never leaks ports or frees an active box.
        stop()

        // Fail closed when macOS Accessibility permissions are missing (AGENTS.md §2).
        guard isAccessibilityTrusted() else {
            throw GlobalHotkeyError.accessibilityPermissionDenied
        }

        let box = CallbackBox(clock: clock, handler: handler)
        let retained = Unmanaged.passRetained(box)
        let userInfo = retained.toOpaque()
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let box = Unmanaged<CallbackBox>.fromOpaque(refcon).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let port = box.tapPort {
                    CGEvent.tapEnable(tap: port, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }
            if type == .keyDown || type == .keyUp {
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                let mods = CGEventTapHotkeySource.extractModifiers(event.flags)
                let unified = UnifiedInputEvent(
                    source: .globalHotkey,
                    key: "vk_\(keyCode)",
                    modifiers: mods,
                    phase: (type == .keyDown) ? .down : .up,
                    timestampMs: box.clock.nowMs()
                )
                box.handler(unified)
            }
            return Unmanaged.passUnretained(event)
        }

        // Strictly `.listenOnly`: never mutates or posts OS-global events.
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        ) else {
            retained.release()
            throw GlobalHotkeyError.eventTapCreationFailed
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            retained.release()
            throw GlobalHotkeyError.eventTapCreationFailed
        }

        box.tapPort = port
        let currentRunLoop = CFRunLoopGetCurrent()

        lock.lock()
        self.retainedBox = retained
        self.tapPort = port
        self.runLoopSource = source
        self.activeRunLoop = currentRunLoop
        lock.unlock()

        CFRunLoopAddSource(currentRunLoop, source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    public func stop() {
        lock.lock()
        let port = tapPort
        let source = runLoopSource
        let runLoop = activeRunLoop
        let boxRef = retainedBox
        tapPort = nil
        runLoopSource = nil
        activeRunLoop = nil
        retainedBox = nil
        lock.unlock()

        // Disable, invalidate, and detach from RunLoop BEFORE releasing retained CallbackBox.
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let source, let runLoop {
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
        }
        if let boxRef {
            boxRef.takeUnretainedValue().tapPort = nil
            boxRef.release()
        }
    }

    static func extractModifiers(_ flags: CGEventFlags) -> Set<String> {
        var result = Set<String>()
        if flags.contains(.maskCommand) { result.insert("cmd") }
        if flags.contains(.maskShift) { result.insert("shift") }
        if flags.contains(.maskAlternate) { result.insert("alt") }
        if flags.contains(.maskControl) { result.insert("ctrl") }
        return result
    }
}
