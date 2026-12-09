// Pure decision engine for OwO Macros: maps a key press and world snapshot to one Effect.
// Kept free of disk, socket, clock, and AppKit dependencies so tests.swift can exercise every branch directly.
import Foundation

/// Supported fallback terminal apps per `schemas/v1/macros.schema.json`.
enum FallbackTerminal: String, CaseIterable, Equatable {
    case ghostty = "ghostty"
    case iterm2 = "iterm2"
    case terminal = "terminal"

    var bundleID: String {
        switch self {
        case .ghostty: return "com.mitchellh.ghostty"
        case .iterm2: return "com.googlecode.iterm2"
        case .terminal: return "com.apple.Terminal"
        }
    }

    static let defaultOrder: [FallbackTerminal] = [.ghostty, .iterm2]
}

/// All supported fallback terminal bundle identifiers for focus tracking.
let allFallbackTerminalBundleIDs = FallbackTerminal.allCases.map(\.bundleID)

/// Canonical user-facing config paths used in error diagnostics.
let macrosDisplayPath = "~/.config/owo/macros.toml"
let legacyHardwareDisplayPath = "~/.config/owo/hardware.toml"
let actionsDisplayPath = "~/.config/owo/actions.json"
let hotkeysDisplayPath = "~/.config/owo/hotkeys.json"

/// Supported keypad presets per `schemas/v1/macros.schema.json`.
enum KeypadProfile: String, CaseIterable, Equatable {
    case owoPad = "owo-pad"
    case wootingUwu = "wooting-uwu"
    case custom = "custom"

    var defaultSlots: [MacroSlot] {
        switch self {
        case .owoPad: return [.f16, .f17, .f18]
        case .wootingUwu: return [.macro_1, .macro_2, .macro_3, .macro_4, .macro_5, .macro_6]
        case .custom: return [.f16, .f17, .f18]
        }
    }
}

/// Valid macro action slots matching `^(f1[6-8]|macro_[1-8])$` in `schemas/v1/macros.schema.json`.
enum MacroSlot: String, CaseIterable, Equatable, Hashable {
    case f16, f17, f18
    case macro_1, macro_2, macro_3, macro_4, macro_5, macro_6, macro_7, macro_8

    var defaultKeyName: String {
        switch self {
        case .f16: return "F16"
        case .f17: return "F17"
        case .f18: return "F18"
        case .macro_1: return "F14"
        case .macro_2: return "F15"
        case .macro_3: return "F16"
        case .macro_4: return "F17"
        case .macro_5: return "F18"
        case .macro_6: return "F19"
        case .macro_7: return "F20"
        case .macro_8: return "F12"
        }
    }

    var legacyActionIndex: Int {
        switch self {
        case .f16, .macro_1: return 0
        case .f17, .macro_2: return 1
        case .f18, .macro_3: return 2
        case .macro_4: return 3
        case .macro_5: return 4
        case .macro_6: return 5
        case .macro_7: return 6
        case .macro_8: return 7
        }
    }

    static func fromLegacyZeroIndex(_ index: Int, totalCount: Int) -> MacroSlot? {
        if totalCount <= 3 {
            switch index {
            case 0: return .f16
            case 1: return .f17
            case 2: return .f18
            default: return nil
            }
        }
        switch index {
        case 0: return .macro_1
        case 1: return .macro_2
        case 2: return .macro_3
        case 3: return .macro_4
        case 4: return .macro_5
        case 5: return .macro_6
        case 6: return .macro_7
        case 7: return .macro_8
        default: return nil
        }
    }
}

/// macOS Carbon HIToolbox virtual keycodes (`kVK_F1`..`kVK_F20`) kept in Foundation-only core for unit testing.
private let supportedVirtualKeyCodes: [String: UInt32] = [
    "F1": 122, "F2": 120, "F3": 99, "F4": 118,
    "F5": 96, "F6": 97, "F7": 98, "F8": 100,
    "F9": 101, "F10": 109, "F11": 103, "F12": 111,
    "F13": 105, "F14": 107, "F15": 113, "F16": 106,
    "F17": 64, "F18": 79, "F19": 80, "F20": 90,
]

/// Resolves a normalized function key name (`F1`..`F20`) to its macOS Carbon virtual keycode.
func virtualKeyCode(for keyName: String) -> UInt32? {
    let normalized = keyName.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    return supportedVirtualKeyCodes[normalized]
}

/// Legacy global hotkey config loaded from `~/.config/owo/hotkeys.json` during migration.
struct HotkeyConfig: Equatable {
    var hop: String
    var macros: [String]

    static let `default` = HotkeyConfig(hop: "F13", macros: ["F16", "F17", "F18"])
}

/// Strips control characters and bounds untrusted tokens before interpolation into logs or diagnostics.
private func sanitizeDiagnosticToken(_ text: String, maxChars: Int = 24) -> String {
    let cleaned = String(text.unicodeScalars.map { ($0.value < 0x20 || $0.value == 0x7F) ? " " : Character($0) })
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.count <= maxChars { return cleaned }
    return String(cleaned.prefix(maxChars)) + "…"
}

/// Typed validation errors for legacy `hotkeys.json` configuration.
enum HotkeyConfigError: Equatable, Error, CustomStringConvertible {
    case invalidJSON
    case missingOrInvalidHop
    case invalidMacrosCount
    case unknownKeyName(String)
    case duplicateBindings([String])

    var description: String {
        switch self {
        case .invalidJSON:
            return "hotkeys.json must be a JSON object like {\"hop\": \"F13\", \"macros\": [\"F16\", \"F17\", \"F18\"]}"
        case .missingOrInvalidHop:
            return "hotkey config is missing a string \"hop\" key"
        case .invalidMacrosCount:
            return "hotkey config \"macros\" must be an array of 3 key names"
        case .unknownKeyName(let key):
            return "unsupported hotkey \"\(sanitizeDiagnosticToken(key))\" (use F1-F20)"
        case .duplicateBindings(let keys):
            return "duplicate hotkey binding: \(keys.joined(separator: ", "))"
        }
    }
}

/// Validates and normalizes a legacy `HotkeyConfig`, rejecting unknown keys and collisions across Hop and Macro 1-3.
func validateHotkeyConfig(_ config: HotkeyConfig) -> Result<HotkeyConfig, HotkeyConfigError> {
    let hop = config.hop.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    guard !hop.isEmpty else { return .failure(.missingOrInvalidHop) }
    guard virtualKeyCode(for: hop) != nil else { return .failure(.unknownKeyName(hop)) }

    guard config.macros.count == 3 else { return .failure(.invalidMacrosCount) }
    var normalizedMacros: [String] = []
    for raw in config.macros {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard virtualKeyCode(for: name) != nil else { return .failure(.unknownKeyName(name)) }
        normalizedMacros.append(name)
    }

    var seen = Set<String>()
    var duplicates: [String] = []
    for key in [hop] + normalizedMacros {
        if !seen.insert(key).inserted, !duplicates.contains(key) {
            duplicates.append(key)
        }
    }
    if !duplicates.isEmpty {
        return .failure(.duplicateBindings(duplicates))
    }
    return .success(HotkeyConfig(hop: hop, macros: normalizedMacros))
}

/// Parses legacy `~/.config/owo/hotkeys.json`; `nil` (missing file) defaults cleanly to `F13` + `F16-F18`.
func parseHotkeyConfig(_ text: String?) -> Result<HotkeyConfig, HotkeyConfigError> {
    guard let text else { return .success(.default) }
    guard let root = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
        return .failure(.invalidJSON)
    }
    guard let hop = root["hop"] as? String else {
        return .failure(.missingOrInvalidHop)
    }
    guard let macros = root["macros"] as? [String], macros.count == 3 else {
        return .failure(.invalidMacrosCount)
    }
    return validateHotkeyConfig(HotkeyConfig(hop: hop, macros: macros))
}

/// Maximum accepted size for a single JSON-RPC response payload from OwO Mux (1 MiB).
let maxOwoMuxResponseBytes = 1_048_576

/// Bounds for `mux_probe_timeout_ms` per `schemas/v1/macros.schema.json`.
let minMuxProbeTimeoutMs = 50
let maxMuxProbeTimeoutMs = 2000
let defaultMuxProbeTimeoutMs = 500

/// Unmodified legacy example script paths rewritten during ~/.config/uwu -> ~/.config/owo migration.
private let legacyScriptMigrations: [String: String] = [
    "examples/new-claude-session.sh": "examples/new-agent-session.sh", // legacy migrate
    "examples/scratch-claude.sh": "examples/scratch-agent.sh", // legacy migrate
    "examples/new-claude-session.applescript": "examples/new-agent-session.applescript", // legacy migrate
]

/// Hotkeys handled by OwO Macros: `.cycle` is the Hop key (default `F13`), `.slot` is one of `f16..f18` / `macro_1..macro_8`.
enum Key: Equatable, CustomStringConvertible {
    case cycle
    case slot(MacroSlot)

    var description: String {
        switch self {
        case .cycle: return "Hop key"
        case .slot(let slot): return "Macro \(slot.rawValue)"
        }
    }
}

/// Trusted directories searched in order when resolving a bare binary name for a `run` macro.
let allowedRunSearchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin"]

/// Returns true if `path` contains a `..` component at the UTF-8 byte level (immune to grapheme-cluster combining marks).
private func hasDotDotPathSegment(_ path: String) -> Bool {
    path.utf8.split(separator: UInt8(ascii: "/")).contains { $0.elementsEqual("..".utf8) }
}

/// Validates a `script` macro path, returning an error string if invalid or `nil` if safe.
func validateScriptPath(_ path: String) -> String? {
    guard !path.isEmpty && path.count <= 512 else {
        return "script must be 1..512 characters"
    }
    if path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
        return "invalid control character in script path"
    }
    if hasDotDotPathSegment(path) {
        return "path traversal ('..') is not allowed in script path"
    }
    return nil
}

/// Validates a `run` macro argv array, returning an error string if invalid or `nil` if safe.
func validateRunArgv(_ argv: [String]) -> String? {
    guard !argv.isEmpty && argv.count <= 32,
          argv.allSatisfy({ !$0.isEmpty && $0.count <= 512 }) else {
        return "run must contain 1..32 non-empty strings (max 512 chars each)"
    }
    if argv.contains(where: { $0.unicodeScalars.contains(where: { $0.value == 0 }) }) {
        return "run arguments must not contain NUL bytes"
    }
    let program = argv[0]
    if program.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
        return "run program must not contain control characters"
    }
    if hasDotDotPathSegment(program) {
        return "run program must not contain '..' path traversal"
    }
    let bytes = program.utf8
    let slash = UInt8(ascii: "/")
    let isAbsolute = bytes.first == slash && bytes.count > 1 && bytes.last != slash
        && bytes.split(separator: slash).last.map({ !$0.elementsEqual(".".utf8) }) == true
    let isBareName = !bytes.contains(slash) && program != "."
    guard isAbsolute || isBareName else {
        return "run program must be an absolute path or bare binary name"
    }
    return nil
}

/// Resolves a validated `run` program to an executable absolute path without invoking `/usr/bin/env` or a shell.
func resolveRunProgram(_ program: String, isExecutable: (String) -> Bool) -> String? {
    guard validateRunArgv([program]) == nil else { return nil }
    if program.utf8.first == UInt8(ascii: "/") {
        return isExecutable(program) ? program : nil
    }
    return allowedRunSearchPaths.lazy
        .map { $0 + "/" + program }
        .first(where: isExecutable)
}

/// Shell metacharacters rejected when parsing legacy string `run` commands into direct argv arrays.
private let legacyRunShellMetacharacters = Set<UnicodeScalar>(";|&$`<>(){}\\'\"*?[]~#".unicodeScalars)

/// Parses a legacy single-string `run` command into a direct argv array, rejecting shell metacharacters and control chars.
func parseLegacyRunArgv(_ command: String) -> [String]? {
    let hasForbiddenScalar = command.unicodeScalars.contains { scalar in
        (scalar.value < 0x20 && scalar.value != 0x09)
            || scalar.value == 0x7F
            || legacyRunShellMetacharacters.contains(scalar)
    }
    guard !hasForbiddenScalar else { return nil }
    let argv = command.split(omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    guard validateRunArgv(argv) == nil else { return nil }
    return argv
}

/// Minimal file state needed to decide how to execute a script macro.
enum File: Equatable {
    case missing
    case plain
    case executable
    case rejected(String)
}

/// Pure `lstat` metadata snapshot for classifying a script and its parent directory.
struct ScriptNodeMeta: Equatable {
    var isSymlink: Bool
    var isDirectory: Bool
    var isRegularFile: Bool
    var uid: UInt32
    var mode: UInt16
}

/// Classifies a script file from pure `lstat` metadata, rejecting symlinks, non-regular files, foreign ownership, and group/world write bits.
func classifyScriptFile(path: String, parent: ScriptNodeMeta?, file: ScriptNodeMeta?, expectedUid: UInt32) -> File {
    guard let parent else { return .missing }
    if parent.isSymlink {
        return .rejected("refusing script in symlink parent directory for \(path)")
    }
    if !parent.isDirectory {
        return .rejected("script parent is not a directory for \(path)")
    }
    if parent.uid != expectedUid {
        return .rejected("refusing script in directory not owned by current user for \(path)")
    }
    if (parent.mode & 0o022) != 0 {
        return .rejected("refusing script in group/world-writable directory for \(path)")
    }
    guard let file else { return .missing }
    if file.isSymlink {
        return .rejected("refusing symlink script at \(path)")
    }
    if !file.isRegularFile {
        return .rejected("refusing non-regular script file at \(path)")
    }
    if file.uid != expectedUid {
        return .rejected("refusing script not owned by current user at \(path)")
    }
    if (file.mode & 0o022) != 0 {
        return .rejected("refusing group/world-writable script at \(path)")
    }
    return (file.mode & 0o100) != 0 ? .executable : .plain
}

/// Immutable snapshot of external state passed into `decide(_:_:)`.
struct World {
    var macrosToml: String? = nil
    var actions: String? = nil
    var owoMuxLive: Bool = false
    var owoMuxHasAttention: Bool = false
    var fallbackTerminals: [FallbackTerminal] = FallbackTerminal.defaultOrder
    var listings: [String: String] = [:]
    var frontmost: String? = nil
    var lastTerminal: String? = nil
    var folder = ""
    var home = ""
    var file: (String) -> File = { _ in .missing }
}

/// Single side effect returned by `decide(_:_:)` for the headless shell to execute.
enum Effect: Equatable {
    case type(String)
    case run([String])
    case script(runner: String?, path: String)
    case owoMuxNextAttention
    case owoMuxCycleNext
    case focus(app: String, session: String)
    case activate(String)
    case nothing(String)
}

/// Exactly one macro action variant per `schemas/v1/macros.schema.json` `$defs/macroAction`.
enum MacroActionKind: Equatable {
    case type(String)
    case run([String])
    case script(String)
}

/// Validated macro action table under `[macros.actions.<slot>]`.
struct MacroAction: Equatable {
    var label: String? = nil
    var kind: MacroActionKind
}

/// Parsed and validated `~/.config/owo/macros.toml` document matching `schemas/v1/macros.schema.json`.
struct MacrosConfig: Equatable {
    var schemaVersion: Int = 1
    var enabled: Bool = true
    var keypadProfile: KeypadProfile = .owoPad
    var hopHotkey: String = "F13"
    var muxProbeTimeoutMs: Int = defaultMuxProbeTimeoutMs
    var fallbackTerminals: [FallbackTerminal] = FallbackTerminal.defaultOrder
    var actions: [MacroSlot: MacroAction] = [:]

    static let `default` = MacrosConfig()
}

/// Typed parse and validation errors for `~/.config/owo/macros.toml`.
enum MacrosTomlError: Equatable, Error, CustomStringConvertible {
    case missingSchemaVersion
    case unsupportedSchemaVersion(Int)
    case invalidLine(Int)
    case invalidString(Int)
    case invalidArray(Int)
    case invalidBool(Int)
    case invalidInteger(Int)
    case duplicateKey(Int, String)
    case duplicateSection(Int, String)
    case invalidField(String)
    case invalidSlot(Int, String)
    case invalidAction(MacroSlot, String)
    case duplicateBindings([String])

    var description: String {
        switch self {
        case .missingSchemaVersion:
            return "macros.toml is missing required schema_version = 1"
        case .unsupportedSchemaVersion(let v):
            return "macros.toml unsupported schema_version \(v) (expected 1)"
        case .invalidLine(let line):
            return "macros.toml syntax error on line \(line)"
        case .invalidString(let line):
            return "macros.toml invalid string literal on line \(line)"
        case .invalidArray(let line):
            return "macros.toml invalid string array on line \(line)"
        case .invalidBool(let line):
            return "macros.toml invalid boolean on line \(line)"
        case .invalidInteger(let line):
            return "macros.toml invalid integer on line \(line)"
        case .duplicateKey(let line, let key):
            return "macros.toml duplicate key \"\(sanitizeDiagnosticToken(key))\" on line \(line)"
        case .duplicateSection(let line, let section):
            return "macros.toml duplicate section \(sanitizeDiagnosticToken(section)) on line \(line)"
        case .invalidField(let reason):
            return "macros.toml [macros] error: \(reason)"
        case .invalidSlot(let line, let slot):
            return "macros.toml invalid action slot \"\(sanitizeDiagnosticToken(slot))\" on line \(line) (expected f16-f18 or macro_1-macro_8)"
        case .invalidAction(let slot, let reason):
            return "macros.toml [macros.actions.\(slot.rawValue)]: \(reason)"
        case .duplicateBindings(let keys):
            return "macros.toml duplicate hotkey binding: \(keys.joined(separator: ", "))"
        }
    }
}

/// Computes the ordered active slots for `config` based on `keypadProfile` and configured `actions`.
private func activeSlots(for config: MacrosConfig) -> [MacroSlot] {
    var slots = Set(config.actions.keys)
    if config.keypadProfile != .custom || slots.isEmpty {
        let usedKeys = Set(slots.map(\.defaultKeyName))
        for slot in config.keypadProfile.defaultSlots where !usedKeys.contains(slot.defaultKeyName) {
            slots.insert(slot)
        }
    }
    return MacroSlot.allCases.filter { slots.contains($0) }
}

/// Validates a `MacrosConfig` against `schemas/v1/macros.schema.json` constraints and hotkey collisions.
func validateMacrosConfig(_ config: MacrosConfig) -> Result<MacrosConfig, MacrosTomlError> {
    guard config.schemaVersion == 1 else {
        return .failure(.unsupportedSchemaVersion(config.schemaVersion))
    }
    let normalizedHop = config.hopHotkey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    guard !normalizedHop.isEmpty, normalizedHop.count <= 64 else {
        return .failure(.invalidField("hop_hotkey must be 1..64 characters"))
    }
    guard virtualKeyCode(for: normalizedHop) != nil else {
        return .failure(.invalidField("unsupported hop_hotkey \"\(sanitizeDiagnosticToken(normalizedHop))\" (use F1-F20)"))
    }
    guard config.muxProbeTimeoutMs >= minMuxProbeTimeoutMs && config.muxProbeTimeoutMs <= maxMuxProbeTimeoutMs else {
        return .failure(.invalidField("mux_probe_timeout_ms must be between \(minMuxProbeTimeoutMs) and \(maxMuxProbeTimeoutMs)"))
    }
    guard config.fallbackTerminals.count <= 4 else {
        return .failure(.invalidField("fallback_terminals may contain at most 4 items"))
    }
    var seenTerminals = Set<FallbackTerminal>()
    for term in config.fallbackTerminals {
        if !seenTerminals.insert(term).inserted {
            return .failure(.invalidField("fallback_terminals must not contain duplicates"))
        }
    }

    for slot in MacroSlot.allCases {
        guard let action = config.actions[slot] else { continue }
        if let label = action.label, label.isEmpty || label.count > 64 {
            return .failure(.invalidAction(slot, "label must be 1..64 characters"))
        }
        switch action.kind {
        case .type(let text):
            guard !text.isEmpty && text.count <= 1024 else {
                return .failure(.invalidAction(slot, "type must be 1..1024 characters"))
            }
        case .run(let argv):
            if let reason = validateRunArgv(argv) {
                return .failure(.invalidAction(slot, reason))
            }
        case .script(let path):
            if let reason = validateScriptPath(path) {
                return .failure(.invalidAction(slot, reason))
            }
        }
    }

    var normalized = config
    normalized.hopHotkey = normalizedHop

    var seenKeys: Set<String> = [normalizedHop]
    var duplicates: [String] = []
    for slot in activeSlots(for: normalized) {
        let keyName = slot.defaultKeyName
        if !seenKeys.insert(keyName).inserted, !duplicates.contains(keyName) {
            duplicates.append(keyName)
        }
    }
    if !duplicates.isEmpty {
        return .failure(.duplicateBindings(duplicates))
    }

    return .success(normalized)
}

/// Parses and validates a brokered `macros.toml` JSON object (from `owod` `config.get`) through `validateMacrosConfig`.
func parseMacrosConfigFromJSON(_ root: [String: Any]) -> Result<MacrosConfig, MacrosTomlError> {
    func strictBool(_ raw: Any?) -> Bool? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
        return num.boolValue
    }
    func strictInt(_ raw: Any?) -> Int? {
        guard let num = raw as? NSNumber,
              CFGetTypeID(num) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(num) else { return nil }
        return num.intValue
    }

    let allowedRootKeys: Set<String> = ["schema_version", "macros"]
    for key in root.keys.sorted() where !allowedRootKeys.contains(key) {
        return .failure(.invalidField("unknown root key \"\(sanitizeDiagnosticToken(key))\""))
    }
    guard let rawVersion = root["schema_version"] else {
        return .failure(.missingSchemaVersion)
    }
    guard let schemaVersion = strictInt(rawVersion) else {
        return .failure(.invalidField("schema_version must be an integer"))
    }
    guard schemaVersion == 1 else {
        return .failure(.unsupportedSchemaVersion(schemaVersion))
    }

    var config = MacrosConfig.default
    config.schemaVersion = schemaVersion

    guard let rawMacros = root["macros"] else {
        return validateMacrosConfig(config)
    }
    guard let macros = rawMacros as? [String: Any] else {
        return .failure(.invalidField("[macros] must be an object"))
    }

    let allowedMacrosKeys: Set<String> = [
        "enabled", "keypad_profile", "hop_hotkey", "mux_probe_timeout_ms", "fallback_terminals", "actions",
    ]
    for key in macros.keys.sorted() where !allowedMacrosKeys.contains(key) {
        return .failure(.invalidField("unknown key \"\(sanitizeDiagnosticToken(key))\""))
    }

    if let rawEnabled = macros["enabled"] {
        guard let enabled = strictBool(rawEnabled) else {
            return .failure(.invalidField("enabled must be a boolean"))
        }
        config.enabled = enabled
    }
    if let rawProfile = macros["keypad_profile"] {
        guard let str = rawProfile as? String, let profile = KeypadProfile(rawValue: str) else {
            return .failure(.invalidField("keypad_profile must be owo-pad, wooting-uwu, or custom"))
        }
        config.keypadProfile = profile
    }
    if let rawHop = macros["hop_hotkey"] {
        guard let hop = rawHop as? String else {
            return .failure(.invalidField("hop_hotkey must be a string"))
        }
        config.hopHotkey = hop
    }
    if let rawTimeout = macros["mux_probe_timeout_ms"] {
        guard let ms = strictInt(rawTimeout) else {
            return .failure(.invalidField("mux_probe_timeout_ms must be an integer"))
        }
        config.muxProbeTimeoutMs = ms
    }
    if let rawFallbacks = macros["fallback_terminals"] {
        guard let arr = rawFallbacks as? [Any] else {
            return .failure(.invalidField("fallback_terminals must be a string array"))
        }
        var terminals: [FallbackTerminal] = []
        for item in arr {
            guard let s = item as? String, let term = FallbackTerminal(rawValue: s) else {
                return .failure(.invalidField("fallback_terminals must contain ghostty, iterm2, or terminal"))
            }
            terminals.append(term)
        }
        config.fallbackTerminals = terminals
    }
    if let rawActions = macros["actions"] {
        guard let actionsDict = rawActions as? [String: Any] else {
            return .failure(.invalidField("actions must be an object"))
        }
        let allowedActionKeys: Set<String> = ["label", "type", "run", "script"]
        for slotKey in actionsDict.keys.sorted() {
            guard let slot = MacroSlot(rawValue: slotKey) else {
                return .failure(.invalidSlot(0, slotKey))
            }
            guard let actionDict = actionsDict[slotKey] as? [String: Any] else {
                return .failure(.invalidAction(slot, "action entry must be an object"))
            }
            for k in actionDict.keys.sorted() where !allowedActionKeys.contains(k) {
                return .failure(.invalidAction(slot, "unknown key \"\(sanitizeDiagnosticToken(k))\""))
            }
            var label: String? = nil
            if let rawLabel = actionDict["label"] {
                guard let s = rawLabel as? String else {
                    return .failure(.invalidAction(slot, "label must be a string"))
                }
                label = s
            }
            var kinds: [MacroActionKind] = []
            if let rawType = actionDict["type"] {
                guard let s = rawType as? String else {
                    return .failure(.invalidAction(slot, "type must be a string"))
                }
                kinds.append(.type(s))
            }
            if let rawRun = actionDict["run"] {
                guard let arr = rawRun as? [Any] else {
                    return .failure(.invalidAction(slot, "run must be a string array"))
                }
                var argv: [String] = []
                for item in arr {
                    guard let s = item as? String else {
                        return .failure(.invalidAction(slot, "run argv items must be strings"))
                    }
                    argv.append(s)
                }
                kinds.append(.run(argv))
            }
            if let rawScript = actionDict["script"] {
                guard let s = rawScript as? String else {
                    return .failure(.invalidAction(slot, "script must be a string"))
                }
                kinds.append(.script(s))
            }
            guard kinds.count == 1, let kind = kinds.first else {
                return .failure(.invalidAction(slot, "must define exactly one of type, run, or script"))
            }
            config.actions[slot] = MacroAction(label: label, kind: kind)
        }
    }

    return validateMacrosConfig(config)
}

/// Resolves a `MacrosConfig` into ordered Carbon hotkey registrations; returns `[]` when disabled, `nil` if invalid.
func resolveCarbonHotkeys(_ config: MacrosConfig) -> [(code: UInt32, name: String, key: Key)]? {
    guard case .success(let valid) = validateMacrosConfig(config) else {
        return nil
    }
    if !valid.enabled { return [] }
    guard let hopCode = virtualKeyCode(for: valid.hopHotkey) else { return nil }
    var bindings: [(code: UInt32, name: String, key: Key)] = [(hopCode, valid.hopHotkey, .cycle)]
    for slot in activeSlots(for: valid) {
        let keyName = slot.defaultKeyName
        guard let code = virtualKeyCode(for: keyName) else { return nil }
        bindings.append((code, keyName, .slot(slot)))
    }
    return bindings
}

/// Strips a `# ...` comment outside single- or double-quoted TOML strings.
private func stripTomlComment(_ line: String) -> String {
    var inDouble = false
    var inSingle = false
    var escaped = false
    var result = ""
    for ch in line {
        if inDouble {
            result.append(ch)
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                inDouble = false
            }
        } else if inSingle {
            result.append(ch)
            if ch == "'" { inSingle = false }
        } else {
            if ch == "#" { break }
            if ch == "\"" { inDouble = true }
            else if ch == "'" { inSingle = true }
            result.append(ch)
        }
    }
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Parses one TOML basic (`"..."`) or literal (`'...'`) string value.
private func parseTomlString(_ raw: String) -> String? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard s.count >= 2 else { return nil }
    if s.hasPrefix("'") && s.hasSuffix("'") {
        let inner = String(s.dropFirst().dropLast())
        return inner.contains("'") ? nil : inner
    }
    guard s.hasPrefix("\"") && s.hasSuffix("\"") else { return nil }
    let inner = s.dropFirst().dropLast()
    var out = ""
    var idx = inner.startIndex
    while idx < inner.endIndex {
        let ch = inner[idx]
        if ch == "\"" { return nil }
        if ch != "\\" {
            out.append(ch)
            idx = inner.index(after: idx)
            continue
        }
        idx = inner.index(after: idx)
        guard idx < inner.endIndex else { return nil }
        let esc = inner[idx]
        switch esc {
        case "\"": out.append("\"")
        case "\\": out.append("\\")
        case "n": out.append("\n")
        case "r": out.append("\r")
        case "t": out.append("\t")
        case "b": out.append("\u{08}")
        case "f": out.append("\u{0C}")
        case "u":
            let hexStart = inner.index(after: idx)
            guard let hexEnd = inner.index(hexStart, offsetBy: 4, limitedBy: inner.endIndex) else { return nil }
            let hex = String(inner[hexStart..<hexEnd])
            guard hex.count == 4, let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) else { return nil }
            out.append(Character(scalar))
            idx = hexEnd
            continue
        default:
            return nil
        }
        idx = inner.index(after: idx)
    }
    return out
}

/// Parses a single-line TOML array of strings such as `["ghostty", "iterm2"]`.
private func parseTomlStringArray(_ raw: String) -> [String]? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard s.hasPrefix("[") && s.hasSuffix("]") else { return nil }
    let inner = s.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
    if inner.isEmpty { return [] }

    var items: [String] = []
    var current = ""
    var inDouble = false
    var inSingle = false
    var escaped = false
    for ch in inner {
        if inDouble {
            current.append(ch)
            if escaped { escaped = false }
            else if ch == "\\" { escaped = true }
            else if ch == "\"" { inDouble = false }
        } else if inSingle {
            current.append(ch)
            if ch == "'" { inSingle = false }
        } else if ch == "," {
            let token = current.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty, let parsed = parseTomlString(token) else { return nil }
            items.append(parsed)
            current = ""
        } else {
            if ch == "\"" { inDouble = true }
            else if ch == "'" { inSingle = true }
            current.append(ch)
        }
    }
    if inDouble || inSingle { return nil }
    let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
    if !tail.isEmpty {
        guard let parsed = parseTomlString(tail) else { return nil }
        items.append(parsed)
    }
    return items
}

/// Escapes a string as a TOML basic string (`"..."`).
private func escapeTomlString(_ value: String) -> String {
    var out = "\""
    for scalar in value.unicodeScalars {
        switch scalar.value {
        case 0x22: out += "\\\""
        case 0x5C: out += "\\\\"
        case 0x0A: out += "\\n"
        case 0x0D: out += "\\r"
        case 0x09: out += "\\t"
        case 0x08: out += "\\b"
        case 0x0C: out += "\\f"
        case 0x00..<0x20, 0x7F:
            out += String(format: "\\u%04X", scalar.value)
        default:
            out.unicodeScalars.append(scalar)
        }
    }
    out += "\""
    return out
}

/// Parses `~/.config/owo/macros.toml` strictly per `schemas/v1/macros.schema.json`.
func parseMacrosToml(_ text: String) -> Result<MacrosConfig, MacrosTomlError> {
    enum Section { case root, macros, actionsHeader, action(MacroSlot) }

    var section: Section = .root
    var sawSchemaVersion = false
    var seenSections = Set<String>()
    var seenMacrosKeys = Set<String>()
    var config = MacrosConfig.default
    var rawActions: [MacroSlot: (label: String?, kind: MacroActionKind?, seenKeys: Set<String>)] = [:]

    let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    for (zeroIdx, rawLine) in lines.enumerated() {
        let lineNo = zeroIdx + 1
        let line = stripTomlComment(String(rawLine))
        if line.isEmpty { continue }

        if line.hasPrefix("[") {
            guard line.hasSuffix("]"), !line.hasPrefix("[[") else {
                return .failure(.invalidLine(lineNo))
            }
            let header = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            if !seenSections.insert(header).inserted {
                return .failure(.duplicateSection(lineNo, "[\(header)]"))
            }
            if header == "macros" {
                section = .macros
                continue
            }
            if header == "macros.actions" {
                section = .actionsHeader
                continue
            }
            if header.hasPrefix("macros.actions.") {
                let slotName = String(header.dropFirst("macros.actions.".count))
                guard let slot = MacroSlot(rawValue: slotName) else {
                    return .failure(.invalidSlot(lineNo, slotName))
                }
                rawActions[slot] = (label: nil, kind: nil, seenKeys: [])
                section = .action(slot)
                continue
            }
            return .failure(.invalidLine(lineNo))
        }

        guard let eqIdx = line.firstIndex(of: "=") else {
            return .failure(.invalidLine(lineNo))
        }
        let key = line[..<eqIdx].trimmingCharacters(in: .whitespacesAndNewlines)
        let val = line[line.index(after: eqIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !val.isEmpty else {
            return .failure(.invalidLine(lineNo))
        }

        switch section {
        case .root:
            if key == "schema_version" {
                if sawSchemaVersion { return .failure(.duplicateKey(lineNo, key)) }
                guard let parsed = Int(val) else { return .failure(.invalidInteger(lineNo)) }
                guard parsed == 1 else { return .failure(.unsupportedSchemaVersion(parsed)) }
                config.schemaVersion = parsed
                sawSchemaVersion = true
            } else {
                return .failure(.invalidLine(lineNo))
            }
        case .macros:
            if !seenMacrosKeys.insert(key).inserted {
                return .failure(.duplicateKey(lineNo, key))
            }
            switch key {
            case "enabled":
                guard let parsed = Bool(val) else { return .failure(.invalidBool(lineNo)) }
                config.enabled = parsed
            case "keypad_profile":
                guard let raw = parseTomlString(val) else { return .failure(.invalidString(lineNo)) }
                guard let profile = KeypadProfile(rawValue: raw) else {
                    return .failure(.invalidField("keypad_profile must be one of owo-pad, wooting-uwu, custom"))
                }
                config.keypadProfile = profile
            case "hop_hotkey":
                guard let parsed = parseTomlString(val) else { return .failure(.invalidString(lineNo)) }
                config.hopHotkey = parsed
            case "mux_probe_timeout_ms":
                guard let parsed = Int(val) else { return .failure(.invalidInteger(lineNo)) }
                config.muxProbeTimeoutMs = parsed
            case "fallback_terminals":
                guard let rawList = parseTomlStringArray(val) else { return .failure(.invalidArray(lineNo)) }
                var parsedList: [FallbackTerminal] = []
                for item in rawList {
                    guard let term = FallbackTerminal(rawValue: item) else {
                        return .failure(.invalidField("fallback_terminals entries must be iterm2, ghostty, or terminal"))
                    }
                    parsedList.append(term)
                }
                config.fallbackTerminals = parsedList
            default:
                return .failure(.invalidLine(lineNo))
            }
        case .actionsHeader:
            return .failure(.invalidLine(lineNo))
        case .action(let slot):
            guard var entry = rawActions[slot] else { return .failure(.invalidLine(lineNo)) }
            if !entry.seenKeys.insert(key).inserted {
                return .failure(.duplicateKey(lineNo, key))
            }
            switch key {
            case "label":
                guard let parsed = parseTomlString(val) else { return .failure(.invalidString(lineNo)) }
                entry.label = parsed
            case "type":
                guard let parsed = parseTomlString(val) else { return .failure(.invalidString(lineNo)) }
                if entry.kind != nil {
                    return .failure(.invalidAction(slot, "must define exactly one of type, run, or script"))
                }
                entry.kind = .type(parsed)
            case "run":
                guard let parsed = parseTomlStringArray(val) else { return .failure(.invalidArray(lineNo)) }
                if entry.kind != nil {
                    return .failure(.invalidAction(slot, "must define exactly one of type, run, or script"))
                }
                entry.kind = .run(parsed)
            case "script":
                guard let parsed = parseTomlString(val) else { return .failure(.invalidString(lineNo)) }
                if entry.kind != nil {
                    return .failure(.invalidAction(slot, "must define exactly one of type, run, or script"))
                }
                entry.kind = .script(parsed)
            default:
                return .failure(.invalidAction(slot, "unknown key \"\(sanitizeDiagnosticToken(key))\""))
            }
            rawActions[slot] = entry
        }
    }

    guard sawSchemaVersion else {
        return .failure(.missingSchemaVersion)
    }

    for slot in MacroSlot.allCases {
        guard let raw = rawActions[slot] else { continue }
        guard let kind = raw.kind else {
            return .failure(.invalidAction(slot, "must define one of type, run, or script"))
        }
        config.actions[slot] = MacroAction(label: raw.label, kind: kind)
    }

    return validateMacrosConfig(config)
}

/// Formats a `MacrosConfig` into deterministic, schema-compliant `~/.config/owo/macros.toml`.
func formatMacrosToml(_ config: MacrosConfig) -> String {
    let terms = config.fallbackTerminals.map { escapeTomlString($0.rawValue) }.joined(separator: ", ")
    var lines: [String] = [
        "# OwO Macros configuration (~/.config/owo/macros.toml)",
        "schema_version = \(config.schemaVersion)",
        "",
        "[macros]",
        "enabled = \(config.enabled ? "true" : "false")",
        "keypad_profile = \(escapeTomlString(config.keypadProfile.rawValue))",
        "hop_hotkey = \(escapeTomlString(config.hopHotkey))",
        "mux_probe_timeout_ms = \(config.muxProbeTimeoutMs)",
        "fallback_terminals = [\(terms)]",
    ]
    for slot in MacroSlot.allCases {
        guard let action = config.actions[slot] else { continue }
        lines.append("")
        lines.append("[macros.actions.\(slot.rawValue)]")
        if let label = action.label {
            lines.append("label = \(escapeTomlString(label))")
        }
        switch action.kind {
        case .type(let text):
            lines.append("type = \(escapeTomlString(text))")
        case .run(let argv):
            let formatted = argv.map(escapeTomlString).joined(separator: ", ")
            lines.append("run = [\(formatted)]")
        case .script(let path):
            lines.append("script = \(escapeTomlString(path))")
        }
    }
    return lines.joined(separator: "\n") + "\n"
}

/// Typed errors for legacy config -> canonical `macros.toml` migration.
enum LegacyMigrationError: Equatable, Error, CustomStringConvertible {
    case invalidActionsJSON
    case unsupportedEntry(Int)
    case noMacrosSection
    case invalidLegacyToml(String)

    var description: String {
        switch self {
        case .invalidActionsJSON:
            return "legacy actions.json is not a JSON list"
        case .unsupportedEntry(let index):
            return "legacy actions.json entry \(index) has unsupported shape"
        case .noMacrosSection:
            return "legacy config contains no [macros] section"
        case .invalidLegacyToml(let reason):
            return "legacy TOML migration failed: \(reason)"
        }
    }
}

/// Rewrites unmodified legacy example script paths (`new-claude-session.sh` -> `new-agent-session.sh`).
private func rewriteLegacyScriptPath(_ path: String) -> String {
    legacyScriptMigrations[path] ?? path
}

/// Migrates legacy `~/.config/owo/hardware.toml` `[macros]` / `[macros.actions.*]` into canonical `macros.toml`.
func migrateLegacyHardwareToml(_ text: String) -> Result<String, LegacyMigrationError> {
    var extracted: [String] = ["schema_version = 1"]
    var inMacrosScope = false
    var sawMacrosSection = false

    for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
        let stripped = stripTomlComment(String(rawLine))
        if stripped.isEmpty { continue }
        if stripped.hasPrefix("[[") && stripped.hasSuffix("]]") {
            inMacrosScope = false
            continue
        }
        if stripped.hasPrefix("[") && stripped.hasSuffix("]") {
            let header = String(stripped.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            if header == "macros" || header == "macros.actions" || header.hasPrefix("macros.actions.") {
                inMacrosScope = true
                sawMacrosSection = true
                extracted.append("")
                extracted.append(stripped)
            } else {
                inMacrosScope = false
            }
            continue
        }
        if inMacrosScope {
            extracted.append(stripped)
        }
    }

    guard sawMacrosSection else {
        return .failure(.noMacrosSection)
    }

    switch parseMacrosToml(extracted.joined(separator: "\n") + "\n") {
    case .failure(let err):
        return .failure(.invalidLegacyToml(err.description))
    case .success(var config):
        for (slot, action) in config.actions {
            if case .script(let path) = action.kind {
                config.actions[slot] = MacroAction(label: action.label, kind: .script(rewriteLegacyScriptPath(path)))
            }
        }
        return .success(formatMacrosToml(config))
    }
}

/// Migrates legacy `[hotkeys]` + `[[macros]]` `macros.toml` into canonical `schemas/v1/macros.schema.json` TOML.
func migrateLegacyMacrosToml(_ text: String) -> Result<String, LegacyMigrationError> {
    enum Section { case root, hotkeys, macro }

    var section: Section = .root
    var hopKey = "F13"
    var sawLegacySection = false
    var rawMacros: [[String: String]] = []

    for (zeroIdx, rawLine) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
        let lineNo = zeroIdx + 1
        let line = stripTomlComment(String(rawLine))
        if line.isEmpty { continue }

        if line == "[hotkeys]" {
            section = .hotkeys
            sawLegacySection = true
            continue
        }
        if line == "[[macros]]" {
            section = .macro
            sawLegacySection = true
            rawMacros.append([:])
            continue
        }
        if line.hasPrefix("[") {
            return .failure(.invalidLegacyToml("unexpected section on line \(lineNo)"))
        }
        guard let eqIdx = line.firstIndex(of: "=") else {
            return .failure(.invalidLegacyToml("syntax error on line \(lineNo)"))
        }
        let key = line[..<eqIdx].trimmingCharacters(in: .whitespacesAndNewlines)
        let val = line[line.index(after: eqIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)

        switch section {
        case .root:
            if key != "schema_version" {
                return .failure(.invalidLegacyToml("unexpected root key on line \(lineNo)"))
            }
        case .hotkeys:
            if key == "hop", let parsed = parseTomlString(val) {
                hopKey = parsed
            }
        case .macro:
            guard !rawMacros.isEmpty, let parsed = parseTomlString(val) else {
                return .failure(.invalidLegacyToml("invalid macro entry on line \(lineNo)"))
            }
            rawMacros[rawMacros.count - 1][key] = parsed
        }
    }

    guard sawLegacySection else {
        return .failure(.noMacrosSection)
    }

    var config = MacrosConfig.default
    config.hopHotkey = hopKey
    let migratedCount = min(rawMacros.count, 8)
    if migratedCount > 3 {
        config.keypadProfile = migratedCount <= 6 ? .wootingUwu : .custom
    }
    for (idx, table) in rawMacros.enumerated() {
        guard let slot = MacroSlot.fromLegacyZeroIndex(idx, totalCount: migratedCount) else { break }
        let label = table["label"].flatMap { !$0.isEmpty && $0.count <= 64 ? $0 : nil }
        let actionKeys = ["type", "run", "script"].filter { table[$0] != nil }
        guard actionKeys.count == 1 else {
            return .failure(.unsupportedEntry(idx + 1))
        }
        if let text = table["type"], !text.isEmpty {
            config.actions[slot] = MacroAction(label: label, kind: .type(text))
        } else if let cmd = table["run"], !cmd.isEmpty {
            guard let argv = parseLegacyRunArgv(cmd) else {
                return .failure(.unsupportedEntry(idx + 1))
            }
            config.actions[slot] = MacroAction(label: label, kind: .run(argv))
        } else if let path = table["script"], !path.isEmpty {
            config.actions[slot] = MacroAction(label: label, kind: .script(rewriteLegacyScriptPath(path)))
        } else {
            return .failure(.unsupportedEntry(idx + 1))
        }
    }

    switch validateMacrosConfig(config) {
    case .failure(let err):
        return .failure(.invalidLegacyToml(err.description))
    case .success(let valid):
        return .success(formatMacrosToml(valid))
    }
}

/// Migrates legacy `actions.json` (and optional `hotkeys.json`) into canonical `macros.toml` text.
func migrateLegacyJsonToToml(actionsText: String, hotkeysText: String? = nil) -> Result<String, LegacyMigrationError> {
    guard let list = (try? JSONSerialization.jsonObject(with: Data(actionsText.utf8))) as? [Any] else {
        return .failure(.invalidActionsJSON)
    }
    let hopKey: String
    switch parseHotkeyConfig(hotkeysText) {
    case .success(let valid): hopKey = valid.hop
    case .failure: hopKey = "F13"
    }

    var config = MacrosConfig.default
    config.hopHotkey = hopKey
    let migratedCount = min(list.count, 8)
    if migratedCount > 3 {
        config.keypadProfile = migratedCount <= 6 ? .wootingUwu : .custom
    }
    for (index, raw) in list.enumerated() {
        guard let slot = MacroSlot.fromLegacyZeroIndex(index, totalCount: migratedCount) else { break }
        guard let action = legacyJsonAction(raw) else {
            return .failure(.unsupportedEntry(index + 1))
        }
        if case .script(let path) = action.kind {
            config.actions[slot] = MacroAction(label: action.label, kind: .script(rewriteLegacyScriptPath(path)))
        } else {
            config.actions[slot] = action
        }
    }
    switch validateMacrosConfig(config) {
    case .failure(let err):
        return .failure(.invalidLegacyToml(err.description))
    case .success(let valid):
        return .success(formatMacrosToml(valid))
    }
}

/// Parses one legacy JSON action entry strictly: objects must hold exactly one valid key (`type`, `run`, or `script`).
private func legacyJsonAction(_ any: Any) -> MacroAction? {
    guard let dict = any as? [String: Any], dict.count == 1, let only = dict.first else {
        return nil
    }
    switch only.key {
    case "type":
        guard let text = only.value as? String, !text.isEmpty else { return nil }
        return MacroAction(kind: .type(text))
    case "run":
        if let cmd = only.value as? String {
            guard let argv = parseLegacyRunArgv(cmd) else { return nil }
            return MacroAction(kind: .run(argv))
        }
        if let argv = only.value as? [String], validateRunArgv(argv) == nil {
            return MacroAction(kind: .run(argv))
        }
        return nil
    case "script":
        guard let path = only.value as? String, !path.isEmpty else { return nil }
        return MacroAction(kind: .script(path))
    default:
        return nil
    }
}

/// Decides the single effect to run for `key` given `world`.
func decide(_ key: Key, _ world: World) -> Effect {
    switch key {
    case .cycle:
        var terminalsToUse = world.fallbackTerminals
        if let toml = world.macrosToml {
            switch parseMacrosToml(toml) {
            case .failure(let error):
                return .nothing(error.description)
            case .success(let config):
                guard config.enabled else { return .nothing("macros are disabled in macros.toml") }
                terminalsToUse = config.fallbackTerminals
            }
        }
        return cycle(world, fallbackTerminals: terminalsToUse)
    case .slot(let slot):
        if let toml = world.macrosToml {
            switch parseMacrosToml(toml) {
            case .failure(let error):
                return .nothing(error.description)
            case .success(let config):
                guard config.enabled else { return .nothing("macros are disabled in macros.toml") }
                guard let action = config.actions[slot] else {
                    return .nothing("macros.toml has no action for \(slot.rawValue)")
                }
                return effectForAction(action, world: world)
            }
        }
        guard let text = world.actions else {
            return .nothing("no config file at \(macrosDisplayPath)")
        }
        guard let list = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any] else {
            return .nothing("actions.json isn't a JSON list, look for a typo")
        }
        let idx = slot.legacyActionIndex
        guard list.indices.contains(idx) else {
            return .nothing("actions.json has no entry \(idx + 1)")
        }
        guard let action = legacyJsonAction(list[idx]) else {
            return .nothing(#"entry \#(idx + 1) in actions.json must be {"type": "..."}, {"run": "..."}, or {"script": "..."}"#)
        }
        return effectForAction(action, world: world)
    }
}

private func effectForAction(_ action: MacroAction, world: World) -> Effect {
    switch action.kind {
    case .type(let text): return .type(text)
    case .run(let argv): return .run(argv)
    case .script(let path): return script(path, world)
    }
}

/// Serializes one JSON value compactly with sorted keys and unescaped slashes.
func compact(_ any: Any) -> String {
    (try? JSONSerialization.data(withJSONObject: any, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]))
        .flatMap { String(data: $0, encoding: .utf8) } ?? "null"
}

/// Extracts a validated JSON-RPC 2.0 `result` object from an OwO Mux `control.sock` response.
func parseOwoMuxResult(_ data: Data, expectedId: Int = 1) -> [String: Any]? {
    guard !data.isEmpty, data.count <= maxOwoMuxResponseBytes else { return nil }
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          root["jsonrpc"] as? String == "2.0",
          root["error"] == nil,
          let id = root["id"] as? Int, id == expectedId,
          let result = root["result"] as? [String: Any] else {
        return nil
    }
    return result
}

/// OwO Mux sidebar session statuses that represent actionable attention (yellow or red).
private let owoMuxAttentionStatuses: Set<String> = ["needs_attention", "error"]

/// Parses a JSON-RPC 2.0 `list_sessions` reply from OwO Mux `control.sock`.
/// Returns `live: true` only when OwO Mux responded validly and has at least one open session to hop across.
/// Flags `hasAttention: true` for both yellow (`needs_attention`) and red (`error`) sessions.
func parseOwoMuxSessionsResponse(_ data: Data, expectedId: Int = 1) -> (live: Bool, hasAttention: Bool) {
    guard let result = parseOwoMuxResult(data, expectedId: expectedId),
          let sessions = result["sessions"] as? [[String: Any]],
          !sessions.isEmpty else {
        return (false, false)
    }
    let hasAttention = sessions.contains { session in
        guard let status = session["status"] as? String else { return false }
        return owoMuxAttentionStatuses.contains(status)
    }
    return (true, hasAttention)
}

/// Parses a JSON-RPC 2.0 `focus_next_attention` reply from OwO Mux `control.sock`.
func parseOwoMuxFocusResult(_ data: Data, expectedId: Int = 1) -> Bool {
    guard let result = parseOwoMuxResult(data, expectedId: expectedId),
          let focused = result["focused"] as? Bool else {
        return false
    }
    return focused
}

/// Resolves a script macro path, rejecting empty paths, control characters, and `..` traversal components.
func script(_ path: String, _ world: World) -> Effect {
    if let reason = validateScriptPath(path) {
        return .nothing(reason)
    }
    let full = path.utf8.first == UInt8(ascii: "/") ? path
        : path.hasPrefix("~/") ? world.home + path.dropFirst()
        : world.folder + "/" + path
    let file = world.file(full)
    switch file {
    case .missing:
        return .nothing("no script at \(full)")
    case .rejected(let reason):
        return .nothing(reason)
    case .plain, .executable:
        if ["applescript", "scpt"].contains((full as NSString).pathExtension.lowercased()) {
            return .script(runner: "/usr/bin/osascript", path: full)
        }
        if file == .executable {
            return .script(runner: nil, path: full)
        }
        return .nothing("script at \(full) is not executable (chmod u+x)")
    }
}

/// Routes Hop to OwO Mux first when live (`next-attention` -> `cycle next`), else falls back across configured `fallbackTerminals`.
func cycle(_ world: World, fallbackTerminals: [FallbackTerminal] = FallbackTerminal.defaultOrder) -> Effect {
    if world.owoMuxLive {
        return world.owoMuxHasAttention ? .owoMuxNextAttention : .owoMuxCycleNext
    }
    let orderedBundleIDs = fallbackTerminals.map(\.bundleID)
    var sessions: [(app: String, id: String)] = []
    var current: String?
    for app in orderedBundleIDs {
        var mine: [(window: String, tab: Int, pane: Int, id: String)] = []
        for line in (world.listings[app] ?? "").split(whereSeparator: \.isNewline) {
            let field = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if field.count == 2, field[0] == "current", app == world.frontmost { current = field[1] }
            if field.count == 6, field[0] == "session", let tab = Int(field[2]), let pane = Int(field[3]),
               !field[5].split(separator: " ").contains(where: { $0 == "minimized" || $0 == "dropdown" }) {
                mine.append((field[1], tab, pane, field[4]))
            }
        }
        // Sort by window id rather than AppleScript's front-to-back order, which reshuffles on every focus.
        mine.sort { a, b in
            a.window != b.window ? a.window.compare(b.window, options: .numeric) == .orderedAscending : (a.tab, a.pane) < (b.tab, b.pane)
        }
        sessions += mine.map { (app, $0.id) }
    }
    guard let first = sessions.first else { return .nothing("no Sessions to cycle through") }
    if let frontmost = world.frontmost, orderedBundleIDs.contains(frontmost) {
        guard let i = sessions.firstIndex(where: { $0.app == frontmost && $0.id == current }) else {
            return .focus(app: first.app, session: first.id)
        }
        let next = sessions[(i + 1) % sessions.count]
        return .focus(app: next.app, session: next.id)
    }
    if let last = world.lastTerminal, sessions.contains(where: { $0.app == last }) { return .activate(last) }
    return .focus(app: first.app, session: first.id)
}

// MARK: - Generic AXUIElement Stage-Docker (`owo-macros dock-window`)

/// Maximum UTF-8 byte length for a macOS `sockaddr_un.sun_path` excluding its NUL terminator.
let maxUnixSocketPathBytes = 103

/// Validated CLI arguments for `owo-macros dock-window --pid <pid> --session-id <id> [--mux-socket <path>]`.
struct DockWindowArgs: Equatable {
    /// Positive target macOS process identifier whose window is docked into OwO Mux's center stage.
    let pid: Int32
    /// Non-empty ASCII session identifier subscribed over `ctl/watch_stage`.
    let sessionId: String
    /// Optional explicit `control.sock` override path validated against traversal and `sun_path` bounds.
    let muxSocket: String?
}

/// Typed validation errors for `parseDockWindowArgs(_:)`.
enum DockWindowArgError: Equatable, Error, CustomStringConvertible {
    case missingPid
    case invalidPid(String)
    case missingSessionId
    case invalidSessionId(String)
    case invalidMuxSocket(String)
    case missingValue(String)
    case duplicateFlag(String)
    case unknownArgument(String)

    var description: String {
        switch self {
        case .missingPid:
            return "missing required flag --pid <pid>"
        case .invalidPid(let raw):
            return "invalid --pid \"\(sanitizeDiagnosticToken(raw))\" (expected a positive integer)"
        case .missingSessionId:
            return "missing required flag --session-id <id>"
        case .invalidSessionId(let raw):
            return "invalid --session-id \"\(sanitizeDiagnosticToken(raw))\" (expected non-empty printable ASCII without whitespace)"
        case .invalidMuxSocket(let raw):
            return "invalid --mux-socket \"\(sanitizeDiagnosticToken(raw, maxChars: 64))\""
        case .missingValue(let flag):
            return "flag \(flag) requires a value"
        case .duplicateFlag(let flag):
            return "duplicate flag \(flag)"
        case .unknownArgument(let arg):
            return "unknown argument \"\(sanitizeDiagnosticToken(arg))\""
        }
    }
}

/// Validates `--session-id`: non-empty printable ASCII (`0x21...0x7E`) with no whitespace or control chars.
private func isValidStageSessionId(_ value: String) -> Bool {
    guard !value.isEmpty, value.utf8.count <= 128 else { return false }
    return value.unicodeScalars.allSatisfy { $0.value >= 0x21 && $0.value <= 0x7E }
}

/// Validates an optional `--mux-socket` path against control chars, `..` traversal, and `sun_path` limits.
private func isValidMuxSocketPath(_ path: String) -> Bool {
    guard !path.isEmpty, path.utf8.count <= maxUnixSocketPathBytes else { return false }
    if path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
        return false
    }
    if path.split(separator: "/").contains("..") {
        return false
    }
    return true
}

/// Parses CLI flags for `owo-macros dock-window --pid <pid> --session-id <id> [--mux-socket <path>]`.
func parseDockWindowArgs(_ args: [String]) -> Result<DockWindowArgs, DockWindowArgError> {
    var pid: Int32?
    var sessionId: String?
    var muxSocket: String?
    var index = 0

    func consumeValue(flag: String, inline: String?) -> Result<String, DockWindowArgError> {
        if let inline { return .success(inline) }
        guard index + 1 < args.count else { return .failure(.missingValue(flag)) }
        index += 1
        return .success(args[index])
    }

    while index < args.count {
        let token = args[index]
        let flag: String
        let inlineValue: String?
        if let eq = token.firstIndex(of: "=") {
            flag = String(token[..<eq])
            inlineValue = String(token[token.index(after: eq)...])
        } else {
            flag = token
            inlineValue = nil
        }

        switch flag {
        case "--pid":
            if pid != nil { return .failure(.duplicateFlag("--pid")) }
            switch consumeValue(flag: "--pid", inline: inlineValue) {
            case .failure(let error): return .failure(error)
            case .success(let raw):
                guard !raw.isEmpty, raw.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                      let parsed = Int32(raw), parsed > 0 else {
                    return .failure(.invalidPid(raw))
                }
                pid = parsed
            }
        case "--session-id":
            if sessionId != nil { return .failure(.duplicateFlag("--session-id")) }
            switch consumeValue(flag: "--session-id", inline: inlineValue) {
            case .failure(let error): return .failure(error)
            case .success(let raw):
                guard isValidStageSessionId(raw) else { return .failure(.invalidSessionId(raw)) }
                sessionId = raw
            }
        case "--mux-socket":
            if muxSocket != nil { return .failure(.duplicateFlag("--mux-socket")) }
            switch consumeValue(flag: "--mux-socket", inline: inlineValue) {
            case .failure(let error): return .failure(error)
            case .success(let raw):
                guard isValidMuxSocketPath(raw) else { return .failure(.invalidMuxSocket(raw)) }
                muxSocket = raw
            }
        default:
            return .failure(.unknownArgument(token))
        }
        index += 1
    }

    guard let validPid = pid else { return .failure(.missingPid) }
    guard let validSessionId = sessionId else { return .failure(.missingSessionId) }
    return .success(DockWindowArgs(pid: validPid, sessionId: validSessionId, muxSocket: muxSocket))
}

/// Encodes a JSON-RPC 2.0 `ctl/watch_stage` subscription request matching `OwO Mux` `control.sock`.
/// Numeric session IDs encode as integers; non-numeric IDs (such as `"session-42"`) encode as strings.
func encodeWatchStageRequest(sessionId: String, id: Int = 1) -> String {
    let sessionValue: Any
    if !sessionId.isEmpty,
       sessionId.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
       let numeric = Int64(sessionId), numeric > 0 {
        sessionValue = numeric
    } else {
        sessionValue = sessionId
    }
    let payload: [String: Any] = [
        "jsonrpc": "2.0",
        "id": id,
        "method": "ctl/watch_stage",
        "params": ["session_id": sessionValue],
    ]
    return compact(payload)
}

/// Global top-left macOS Accessibility (`AXUIElement`) logical window rectangle in screen points.
struct StageRect: Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

/// Normalized stage update parsed from a single `watch-stage` NDJSON line.
struct StageEvent: Equatable {
    let rect: StageRect
    let visible: Bool
    let focused: Bool
    let nativeFullscreen: Bool
}

/// Typed parse errors for incoming `watch-stage` NDJSON frames.
enum StageEventError: Equatable, Error, CustomStringConvertible {
    case invalidJSON
    case rpcError(String)
    case missingOrInvalidField(String)
    case invalidDimensions

    var description: String {
        switch self {
        case .invalidJSON:
            return "malformed watch-stage JSON line"
        case .rpcError(let message):
            return "owo-mux watch-stage error: \(sanitizeDiagnosticToken(message, maxChars: 160))"
        case .missingOrInvalidField(let field):
            return "missing or invalid watch-stage field \"\(field)\""
        case .invalidDimensions:
            return "watch-stage rect width and height must be finite positive numbers"
        }
    }
}

/// Extracts a strict JSON number (`Double`), rejecting `CFBoolean` values that bridge to `NSNumber`.
private func strictJSONDouble(_ raw: Any?) -> Double? {
    guard let number = raw as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID() else {
        return nil
    }
    let value = number.doubleValue
    return value.isFinite ? value : nil
}

/// Extracts a strict JSON boolean (`Bool`), rejecting numeric `0`/`1` values that bridge to `NSNumber`.
private func strictJSONBool(_ raw: Any?) -> Bool? {
    guard let number = raw as? NSNumber,
          CFGetTypeID(number) == CFBooleanGetTypeID() else {
        return nil
    }
    return number.boolValue
}

/// Converts an AppKit bottom-left screen rectangle into AX top-left logical points (`y = (screenHeight - (y + height)) / scale`).
func appKitRectToAXTopLeft(
    x: Double,
    y: Double,
    width: Double,
    height: Double,
    screenHeight: Double,
    scale: Double = 1.0
) -> StageRect? {
    guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
          screenHeight.isFinite, scale.isFinite,
          width > 0, height > 0, screenHeight > 0, scale > 0 else {
        return nil
    }
    let axX = x / scale
    let axY = (screenHeight - (y + height)) / scale
    let axWidth = width / scale
    let axHeight = height / scale
    guard axX.isFinite, axY.isFinite, axWidth.isFinite, axHeight.isFinite else {
        return nil
    }
    return StageRect(x: axX, y: axY, width: axWidth, height: axHeight)
}

/// Parses one NDJSON line from `OwO Mux` `watch-stage` (canonical `StageRectSnapshot` or AppKit `screen_height` rect).
func parseStageEvent(_ line: String) -> Result<StageEvent, StageEventError> {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          let root = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else {
        return .failure(.invalidJSON)
    }

    if root["jsonrpc"] as? String == "2.0", let errorObj = root["error"] as? [String: Any] {
        let message = (errorObj["message"] as? String) ?? "unknown error"
        return .failure(.rpcError(message))
    }

    guard let rawX = strictJSONDouble(root["x"]) else { return .failure(.missingOrInvalidField("x")) }
    guard let rawY = strictJSONDouble(root["y"]) else { return .failure(.missingOrInvalidField("y")) }
    guard let rawWidth = strictJSONDouble(root["width"]) else { return .failure(.missingOrInvalidField("width")) }
    guard let rawHeight = strictJSONDouble(root["height"]) else { return .failure(.missingOrInvalidField("height")) }
    guard rawWidth > 0, rawHeight > 0 else { return .failure(.invalidDimensions) }

    let scale: Double
    if let rawScale = root["scale"] {
        guard let parsedScale = strictJSONDouble(rawScale), parsedScale > 0 else {
            return .failure(.missingOrInvalidField("scale"))
        }
        scale = parsedScale
    } else {
        scale = 1.0
    }

    let rect: StageRect
    if let rawScreenHeight = root["screen_height"] {
        guard let screenHeight = strictJSONDouble(rawScreenHeight), screenHeight > 0,
              let converted = appKitRectToAXTopLeft(
                  x: rawX, y: rawY, width: rawWidth, height: rawHeight,
                  screenHeight: screenHeight, scale: scale
              ) else {
            return .failure(.missingOrInvalidField("screen_height"))
        }
        rect = converted
    } else {
        let axX = rawX / scale
        let axY = rawY / scale
        let axWidth = rawWidth / scale
        let axHeight = rawHeight / scale
        guard axX.isFinite, axY.isFinite, axWidth.isFinite, axHeight.isFinite, axWidth > 0, axHeight > 0 else {
            return .failure(.invalidDimensions)
        }
        rect = StageRect(x: axX, y: axY, width: axWidth, height: axHeight)
    }

    let nativeFullscreen: Bool
    if let rawFull = root["native_fullscreen"] {
        guard let parsed = strictJSONBool(rawFull) else {
            return .failure(.missingOrInvalidField("native_fullscreen"))
        }
        nativeFullscreen = parsed
    } else {
        nativeFullscreen = false
    }

    let visible: Bool
    let focused: Bool
    let hasMuxStateKeys = root["selected"] != nil || root["mux_visible"] != nil || root["mux_frontmost"] != nil
    if hasMuxStateKeys {
        let selected: Bool
        if let rawSelected = root["selected"] {
            guard let parsed = strictJSONBool(rawSelected) else {
                return .failure(.missingOrInvalidField("selected"))
            }
            selected = parsed
        } else {
            selected = true
        }
        let muxVisible: Bool
        if let rawMuxVisible = root["mux_visible"] {
            guard let parsed = strictJSONBool(rawMuxVisible) else {
                return .failure(.missingOrInvalidField("mux_visible"))
            }
            muxVisible = parsed
        } else {
            muxVisible = true
        }
        let muxFrontmost: Bool
        if let rawFront = root["mux_frontmost"] {
            guard let parsed = strictJSONBool(rawFront) else {
                return .failure(.missingOrInvalidField("mux_frontmost"))
            }
            muxFrontmost = parsed
        } else {
            muxFrontmost = true
        }
        visible = selected && muxVisible
        focused = visible && muxFrontmost
    } else {
        if let rawVisible = root["visible"] {
            guard let parsed = strictJSONBool(rawVisible) else {
                return .failure(.missingOrInvalidField("visible"))
            }
            visible = parsed
        } else {
            visible = true
        }
        if let rawFocused = root["focused"] {
            guard let parsed = strictJSONBool(rawFocused) else {
                return .failure(.missingOrInvalidField("focused"))
            }
            focused = visible && parsed
        } else {
            focused = false
        }
    }

    return .success(StageEvent(rect: rect, visible: visible, focused: focused, nativeFullscreen: nativeFullscreen))
}

/// Minimal side-effect command emitted by `StageDockerPlanner` for the thin `AXUIElement` adapter.
enum StageCommand: Equatable {
    case noop
    case applyFrame(StageRect, raise: Bool)
    case raise
    case hide
    case fallbackNativeFullscreen
}

/// Stateful pure reducer that deduplicates unchanged stage frames and suppresses AX writes during native fullscreen.
struct StageDockerPlanner: Equatable {
    private(set) var lastEvent: StageEvent?
    private(set) var inNativeFullscreenFallback = false

    /// Reduces the next `StageEvent` and target window's `AXFullScreen` state into zero or one `StageCommand`.
    mutating func plan(next event: StageEvent, targetWindowFullScreen: Bool = false) -> StageCommand {
        let effectiveFullscreen = event.nativeFullscreen || targetWindowFullScreen
        if effectiveFullscreen {
            lastEvent = StageEvent(
                rect: event.rect,
                visible: event.visible,
                focused: event.focused,
                nativeFullscreen: true
            )
            guard !inNativeFullscreenFallback else { return .noop }
            inNativeFullscreenFallback = true
            return .fallbackNativeFullscreen
        }

        if inNativeFullscreenFallback {
            inNativeFullscreenFallback = false
            lastEvent = nil
        }

        if lastEvent == event {
            return .noop
        }

        let previous = lastEvent
        lastEvent = event

        if !event.visible {
            return previous?.visible == false ? .noop : .hide
        }

        if previous == nil || previous?.visible == false || previous?.rect != event.rect {
            return .applyFrame(event.rect, raise: event.focused)
        }

        if previous?.focused == false && event.focused {
            return .raise
        }

        return .noop
    }
}

/// Target `owo ui` surface for headless daemon lifecycle events (first run, login-item autostart, relaunch).
enum LaunchSurface: Equatable {
    case none
    case macros
    case macrosSetup
}

/// Canonical install command shown in macOS notifications when `owo` CLI is absent.
let missingOwoInstallCommand = "brew install OwO-Workshop/owo/owo"

/// Notification body shown when the user triggers `owo ui macros` without `owo` installed.
let missingOwoNotificationBody = "Install the OwO CLI to configure hotkeys: \(missingOwoInstallCommand)"

/// Pure headless lifecycle rule: relaunch opens `macros`, login-item autostart stays silent, interactive first run opens `macros/setup`.
func decideLaunchSurface(isFirstRun: Bool, isLoginItemLaunch: Bool, isRelaunch: Bool) -> LaunchSurface {
    if isRelaunch { return .macros }
    if isLoginItemLaunch { return .none }
    return isFirstRun ? .macrosSetup : .none
}

/// Maps a `LaunchSurface` to detached `owo` CLI arguments (`nil` when no UI should open).
func owoUILaunchArguments(for surface: LaunchSurface) -> [String]? {
    switch surface {
    case .none: return nil
    case .macros: return ["ui", "macros", "--detach"]
    case .macrosSetup: return ["ui", "macros/setup", "--detach"]
    }
}
