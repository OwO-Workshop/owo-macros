import Foundation

/// Single failed Carbon hotkey registration attempt for diagnostic logging.
struct HotkeyRegistrationFailure: Equatable {
    let key: Key
    let name: String
    let modifiers: Int
    let status: Int32
}

/// Pure summary of registering a set of Carbon hotkey bindings across modifier masks.
struct HotkeyRegistrationOutcome: Equatable {
    /// Number of distinct bindings whose base unmodified registration (`modifiers == 0`) succeeded.
    let registeredBindingCount: Int
    /// Total individual `(binding, modifier)` registrations that succeeded.
    let registeredComboCount: Int
    /// Failed `(binding, modifier)` attempts with their Carbon `OSStatus`.
    let failures: [HotkeyRegistrationFailure]
}

/// Evaluates Carbon hotkey registrations using an injected registrar closure so partial/full failures are unit-testable.
func registerCarbonBindings(
    _ bindings: [(code: UInt32, name: String, key: Key)],
    modifierMasks: [Int],
    register: (_ index: UInt32, _ code: UInt32, _ modifiers: Int) -> Int32
) -> HotkeyRegistrationOutcome {
    var registeredBindingCount = 0
    var registeredComboCount = 0
    var failures: [HotkeyRegistrationFailure] = []
    for (index, entry) in bindings.enumerated() {
        var baseRegistered = false
        for modifiers in modifierMasks {
            let status = register(UInt32(index), entry.code, modifiers)
            if status == 0 {
                registeredComboCount += 1
                if modifiers == 0 { baseRegistered = true }
            } else {
                failures.append(HotkeyRegistrationFailure(
                    key: entry.key,
                    name: entry.name,
                    modifiers: modifiers,
                    status: status
                ))
            }
        }
        if baseRegistered {
            registeredBindingCount += 1
        }
    }
    return HotkeyRegistrationOutcome(
        registeredBindingCount: registeredBindingCount,
        registeredComboCount: registeredComboCount,
        failures: failures
    )
}
