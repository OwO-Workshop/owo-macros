import Foundation
import OwoCtlSwift

/// Action dispatched when a macro binding fires.
public enum MacroAction: Sendable, Equatable {
    /// Active low-latency Control path (`service.call`, `< 150 us` p99 target).
    case serviceCall(serviceId: String, action: String, arguments: [String: JSONValue])
    /// Passive Observation-only macro (`log.emit("macro.fired")` without RPC).
    case observeOnly(label: String)
}

/// Declarative mapping from a normalized key/gesture to an action.
public struct MacroBinding: Sendable, Equatable {
    public let id: String
    public let key: String
    public let chordKeys: [String]?
    public let modifiers: Set<String>
    public let gesture: GestureKind
    public let action: MacroAction

    public init(
        id: String,
        key: String,
        chordKeys: [String]? = nil,
        modifiers: Set<String> = [],
        gesture: GestureKind,
        action: MacroAction
    ) {
        self.id = id
        self.key = key
        self.chordKeys = chordKeys?.sorted()
        self.modifiers = modifiers
        self.gesture = gesture
        self.action = action
    }

    public func matches(_ resolved: ResolvedGesture) -> Bool {
        if modifiers != resolved.modifiers {
            return false
        }
        switch (gesture, resolved.kind) {
        case (.chord(let expected), .chord(let actual)):
            let canonicalExpected = (chordKeys ?? expected).sorted()
            return canonicalExpected == actual.sorted()
        case (.keyDown, .keyDown), (.singleTap, .singleTap), (.doubleTap, .doubleTap), (.hold, .hold):
            return key == resolved.key
        default:
            return false
        }
    }
}

/// Definition of a generic `StateTable`-triggered macro layer registered from any product's
/// `AbilityManifest.macro_layers[]` (`CHARTER.md` §10.1, §10.5).
public struct RegisteredMacroLayer: Sendable, Equatable {
    public let spec: MacroLayerSpec
    public let ownerPid: Int32?
    public let bindings: [MacroBinding]
    public let zeroDownLag: Bool

    public init(
        spec: MacroLayerSpec,
        ownerPid: Int32? = nil,
        bindings: [MacroBinding] = [],
        zeroDownLag: Bool = true
    ) {
        self.spec = spec
        self.ownerPid = ownerPid
        self.bindings = bindings
        self.zeroDownLag = zeroDownLag
    }
}

/// Currently active macro layer entry on the priority stack.
public struct ActiveMacroLayer: Sendable, Equatable {
    public let layerId: String
    public let ownerServiceId: String
    public let ownerPid: Int32?
    public let priority: UInt8
    public let activatedAtMs: UInt64
    public let expiresAtMs: UInt64?
    public let zeroDownLag: Bool
    public let bindings: [MacroBinding]
}

/// Generic, display-blind `StateTable`-triggered `macro_layers[]` manager with `0 ms` down-lag
/// support, renewable `ttl_ms` leases, and `EVFILT_PROC` auto-pop on target process exit.
public final class MacroLayerManager: @unchecked Sendable {
    private let lock = NSLock()
    private let clock: MacroClock
    private let processWatcher: ProcessExitWatcher?
    private var definitions: [String: RegisteredMacroLayer] = [:]
    private var active: [String: ActiveMacroLayer] = [:]

    public init(clock: MacroClock, processWatcher: ProcessExitWatcher? = nil) {
        self.clock = clock
        self.processWatcher = processWatcher
    }

    /// Registers a declarative `MacroLayerSpec` from any product's `AbilityManifest`.
    public func registerLayer(_ definition: RegisteredMacroLayer) throws {
        try definition.spec.validate()
        lock.lock()
        definitions[definition.spec.layerId] = definition
        lock.unlock()
    }

    /// Unregisters a layer definition and pops it if currently active.
    public func unregisterLayer(layerId: String) {
        var pidToUnwatch: Int32?
        lock.lock()
        definitions.removeValue(forKey: layerId)
        if let removed = active.removeValue(forKey: layerId), let pid = removed.ownerPid {
            if !active.values.contains(where: { $0.ownerPid == pid }) {
                pidToUnwatch = pid
            }
        }
        lock.unlock()

        if let pid = pidToUnwatch {
            processWatcher?.unwatch(pid: pid)
        }
    }

    /// Evaluates a `StateEntry` snapshot (e.g. from `state.watch` initial snapshot) against all
    /// registered `macro_layers[]` triggers.
    public func applyStateEntry(_ entry: StateEntry, ownerPid: Int32? = nil) throws {
        let delta = StateDeltaParams(
            serviceId: entry.serviceId,
            key: entry.key,
            removed: false,
            summaryState: entry.summaryState,
            payload: entry.payload,
            updatedAtUnixMs: entry.updatedAtUnixMs,
            hostId: entry.hostId
        )
        try applyStateDelta(delta, ownerPid: ownerPid)
    }

    /// Evaluates an incoming `StateDeltaParams` update against all registered `macro_layers[]`.
    /// Matching state activates or renews the layer (and arms `EVFILT_PROC` on `ownerPid`);
    /// non-matching or removed state immediately pops the layer.
    public func applyStateDelta(_ delta: StateDeltaParams, ownerPid: Int32? = nil) throws {
        let nowMs = clock.nowMs()
        var pidsToWatch: [Int32] = []
        var pidsToUnwatch: [Int32] = []

        lock.lock()
        let matchingDefs = definitions.values.filter {
            $0.spec.whenState.serviceId == delta.serviceId && $0.spec.whenState.key == delta.key
        }

        for def in matchingDefs {
            let layerId = def.spec.layerId
            let shouldActivate = !delta.removed && Self.triggerMatches(def.spec.whenState, delta: delta)

            if shouldActivate {
                let effectivePid = ownerPid
                    ?? delta.payload?["owner_pid"]?.intValue.flatMap { Int32(exactly: $0) }
                    ?? def.ownerPid
                let expiresAt: UInt64?
                if let ttl = def.spec.ttlMs {
                    let (sum, overflow) = nowMs.addingReportingOverflow(ttl)
                    expiresAt = overflow ? UInt64.max : sum
                } else {
                    expiresAt = nil
                }
                let alreadyWatchingPid = effectivePid.map { pid in
                    active.values.contains { $0.ownerPid == pid }
                } ?? false

                active[layerId] = ActiveMacroLayer(
                    layerId: layerId,
                    ownerServiceId: def.spec.whenState.serviceId,
                    ownerPid: effectivePid,
                    priority: def.spec.priority ?? 1,
                    activatedAtMs: nowMs,
                    expiresAtMs: expiresAt,
                    zeroDownLag: def.zeroDownLag,
                    bindings: def.bindings
                )

                if let pid = effectivePid, pid > 0, !alreadyWatchingPid {
                    pidsToWatch.append(pid)
                }
            } else if let removed = active.removeValue(forKey: layerId), let pid = removed.ownerPid {
                if !active.values.contains(where: { $0.ownerPid == pid }) {
                    pidsToUnwatch.append(pid)
                }
            }
        }
        lock.unlock()

        for pid in pidsToUnwatch {
            processWatcher?.unwatch(pid: pid)
        }
        for pid in pidsToWatch {
            try processWatcher?.watch(pid: pid) { [weak self] exitedPid in
                self?.handleProcessExit(pid: exitedPid)
            }
        }
    }

    /// Pops any active layers whose renewable `ttl_ms` lease has expired at `nowMs`.
    @discardableResult
    public func expireLeases(nowMs: UInt64? = nil) -> [String] {
        let now = nowMs ?? clock.nowMs()
        var expiredIds: [String] = []
        var pidsToUnwatch: [Int32] = []

        lock.lock()
        for (layerId, layer) in active {
            if let exp = layer.expiresAtMs, now >= exp {
                expiredIds.append(layerId)
            }
        }
        var candidatePids: [Int32] = []
        for id in expiredIds {
            if let removed = active.removeValue(forKey: id), let pid = removed.ownerPid {
                candidatePids.append(pid)
            }
        }
        for pid in candidatePids {
            if !active.values.contains(where: { $0.ownerPid == pid }) {
                pidsToUnwatch.append(pid)
            }
        }
        lock.unlock()

        for pid in pidsToUnwatch {
            processWatcher?.unwatch(pid: pid)
        }
        return expiredIds
    }

    /// Auto-pops all active layers owned by `pid` when `EVFILT_PROC` signals `NOTE_EXIT`.
    @discardableResult
    public func handleProcessExit(pid: Int32) -> [String] {
        var popped: [String] = []
        lock.lock()
        for (layerId, layer) in active where layer.ownerPid == pid {
            popped.append(layerId)
        }
        for id in popped {
            active.removeValue(forKey: id)
        }
        lock.unlock()
        return popped
    }

    /// Returns all currently active (non-expired) layers ordered by descending priority.
    public func activeLayers(nowMs: UInt64? = nil) -> [ActiveMacroLayer] {
        _ = expireLeases(nowMs: nowMs)
        lock.lock()
        let snapshot = Array(active.values)
        lock.unlock()
        return snapshot.sorted { lhs, rhs in
            if lhs.priority != rhs.priority {
                return lhs.priority > rhs.priority
            }
            if lhs.activatedAtMs != rhs.activatedAtMs {
                return lhs.activatedAtMs > rhs.activatedAtMs
            }
            return lhs.layerId < rhs.layerId
        }
    }

    /// Returns the highest-priority active layer, if any.
    public func topActiveLayer(nowMs: UInt64? = nil) -> ActiveMacroLayer? {
        activeLayers(nowMs: nowMs).first
    }

    /// Returns `true` when any active layer requires `0 ms` key-down dispatch for `key`.
    public func requiresZeroDownLag(forKey key: String, nowMs: UInt64? = nil) -> Bool {
        let layers = activeLayers(nowMs: nowMs)
        for layer in layers where layer.zeroDownLag {
            if layer.bindings.isEmpty || layer.bindings.contains(where: { $0.key == key }) {
                return true
            }
        }
        return false
    }

    private static func triggerMatches(_ trigger: MacroLayerTrigger, delta: StateDeltaParams) -> Bool {
        if let expectedSummary = trigger.summaryState, delta.summaryState != expectedSummary {
            return false
        }
        if let expectedEquals = trigger.equals {
            guard let payload = delta.payload else { return false }
            switch expectedEquals {
            case .object(let expectedMap):
                for (k, v) in expectedMap where payload[k] != v {
                    return false
                }
            default:
                if payload["value"] != expectedEquals && payload["active"] != expectedEquals {
                    return false
                }
            }
        }
        return true
    }
}
