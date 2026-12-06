// Pure decision engine for OwO Macros: maps a key press and world snapshot to one Effect.
// Kept free of disk, socket, clock, and AppKit dependencies so tests.swift can exercise every branch directly.
import Foundation

/// Supported fallback terminal bundle identifiers in deterministic cycle order.
let terminals = ["com.googlecode.iterm2", "com.mitchellh.ghostty"]

/// Canonical user-facing config paths used in error diagnostics.
let macrosDisplayPath = "~/.config/owo/macros.toml"
let actionsDisplayPath = "~/.config/owo/actions.json"
let hotkeysDisplayPath = "~/.config/owo/hotkeys.json"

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

/// Configurable global hotkeys loaded from `~/.config/owo/macros.toml` (or legacy `hotkeys.json`).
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

/// Typed validation errors for hotkey configuration.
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

/// Validates and normalizes a `HotkeyConfig`, rejecting unknown keys and collisions across Hop and Macro 1-3.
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

/// Formats a `HotkeyConfig` into deterministic JSON.
func formatHotkeyConfig(_ config: HotkeyConfig) -> String {
    let macroItems = config.macros.map { compact($0) }.joined(separator: ", ")
    return "{\n  \"hop\": \(compact(config.hop)),\n  \"macros\": [\(macroItems)]\n}\n"
}

/// Resolves a `HotkeyConfig` into ordered Carbon hotkey registrations; returns `nil` if invalid.
func resolveCarbonHotkeys(_ config: HotkeyConfig) -> [(code: UInt32, name: String, key: Key)]? {
    guard case .success(let valid) = validateHotkeyConfig(config),
          let hopCode = virtualKeyCode(for: valid.hop) else {
        return nil
    }
    var bindings: [(code: UInt32, name: String, key: Key)] = [(hopCode, valid.hop, .cycle)]
    for (index, macroName) in valid.macros.enumerated() {
        guard let macroCode = virtualKeyCode(for: macroName) else { return nil }
        bindings.append((macroCode, macroName, .action(index + 1)))
    }
    return bindings
}

/// Maximum accepted size for a single JSON-RPC response payload from OwO Mux (1 MiB).
let maxOwoMuxResponseBytes = 1_048_576

/// Unmodified legacy example script paths rewritten during ~/.config/uwu -> ~/.config/owo migration.
private let legacyScriptMigrations: [String: String] = [
    "examples/new-claude-session.sh": "examples/new-agent-session.sh", // legacy migrate
    "examples/scratch-claude.sh": "examples/scratch-agent.sh", // legacy migrate
    "examples/new-claude-session.applescript": "examples/new-agent-session.applescript", // legacy migrate
]

/// Hotkeys handled by OwO Macros: `.cycle` is the Hop key (F13), `.action(1..3)` are the Macro keys (F16-F18).
enum Key: Equatable, CustomStringConvertible {
    case cycle
    case action(Int)

    var description: String {
        switch self {
        case .cycle: return "Hop key"
        case .action(let n): return "Macro key \(n)"
        }
    }
}

/// Minimal file state needed to decide how to execute a script macro.
enum File { case missing, plain, executable }

/// Immutable snapshot of external state passed into `decide(_:_:)`.
struct World {
    var macrosToml: String? = nil
    var actions: String? = nil
    var owoMuxLive: Bool = false
    var owoMuxHasAttention: Bool = false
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
    case run(String)
    case script(runner: String?, path: String)
    case owoMuxNextAttention
    case owoMuxCycleNext
    case focus(app: String, session: String)
    case activate(String)
    case nothing(String)
}

/// Built-in zero-network OwO Macros actions selectable under `action = "<id>"`.
enum BuiltInAction: String, CaseIterable, Equatable {
    case focusNextAttention = "mux.focus_next_attention"

    var title: String {
        switch self {
        case .focusNextAttention:
            return "Focus Next Attention (OwO Mux)"
        }
    }
}

/// Parsed macro entry from `macros.toml` or legacy `actions.json`.
struct Entry: Equatable {
    enum Kind: String { case type, run, script, action, odd }
    var kind: Kind
    var text: String
}

/// Parsed `~/.config/owo/macros.toml` document.
struct MacrosConfig: Equatable {
    var schemaVersion: Int = 1
    var hotkeys: HotkeyConfig = .default
    var macros: [Entry] = []
}

/// Typed parse and validation errors for `~/.config/owo/macros.toml`.
enum MacrosTomlError: Equatable, Error, CustomStringConvertible {
    case unsupportedSchemaVersion(Int)
    case invalidLine(Int)
    case invalidString(Int)
    case invalidArray(Int)
    case invalidHotkeys(HotkeyConfigError)
    case invalidMacroEntry(Int, String)

    var description: String {
        switch self {
        case .unsupportedSchemaVersion(let v):
            return "macros.toml unsupported schema_version \(v) (expected 1)"
        case .invalidLine(let line):
            return "macros.toml syntax error on line \(line)"
        case .invalidString(let line):
            return "macros.toml invalid string literal on line \(line)"
        case .invalidArray(let line):
            return "macros.toml invalid string array on line \(line)"
        case .invalidHotkeys(let err):
            return "macros.toml [hotkeys] error: \(err.description)"
        case .invalidMacroEntry(let index, let reason):
            return "macros.toml [[macros]] entry \(index): \(reason)"
        }
    }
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

/// Parses a single-line TOML array of strings such as `["F16", "F17", "F18"]`.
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

/// Parses `~/.config/owo/macros.toml` into a validated `MacrosConfig`.
func parseMacrosToml(_ text: String) -> Result<MacrosConfig, MacrosTomlError> {
    enum Section { case root, hotkeys, macro }

    var section: Section = .root
    var schemaVersion = 1
    var hopKey = HotkeyConfig.default.hop
    var macroHotkeys = HotkeyConfig.default.macros
    var sawHotkeysSection = false
    var rawMacros: [[String: String]] = []

    let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    for (zeroIdx, rawLine) in lines.enumerated() {
        let lineNo = zeroIdx + 1
        let line = stripTomlComment(String(rawLine))
        if line.isEmpty { continue }

        if line == "[hotkeys]" {
            section = .hotkeys
            sawHotkeysSection = true
            continue
        }
        if line == "[[macros]]" {
            section = .macro
            rawMacros.append([:])
            continue
        }
        if line.hasPrefix("[") {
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
                guard let parsed = Int(val) else { return .failure(.invalidLine(lineNo)) }
                guard parsed == 1 else { return .failure(.unsupportedSchemaVersion(parsed)) }
                schemaVersion = parsed
            } else {
                return .failure(.invalidLine(lineNo))
            }
        case .hotkeys:
            switch key {
            case "hop":
                guard let parsed = parseTomlString(val) else { return .failure(.invalidString(lineNo)) }
                hopKey = parsed
            case "macros":
                guard let parsed = parseTomlStringArray(val) else { return .failure(.invalidArray(lineNo)) }
                macroHotkeys = parsed
            default:
                return .failure(.invalidLine(lineNo))
            }
        case .macro:
            guard !rawMacros.isEmpty else { return .failure(.invalidLine(lineNo)) }
            guard let parsed = parseTomlString(val) else { return .failure(.invalidString(lineNo)) }
            let currentIdx = rawMacros.count - 1
            if rawMacros[currentIdx][key] != nil {
                return .failure(.invalidMacroEntry(currentIdx + 1, "duplicate key \"\(sanitizeDiagnosticToken(key))\""))
            }
            rawMacros[currentIdx][key] = parsed
        }
    }

    let hotkeys: HotkeyConfig
    if sawHotkeysSection {
        switch validateHotkeyConfig(HotkeyConfig(hop: hopKey, macros: macroHotkeys)) {
        case .success(let valid): hotkeys = valid
        case .failure(let err): return .failure(.invalidHotkeys(err))
        }
    } else {
        hotkeys = .default
    }

    var parsedEntries: [Entry] = []
    for (idx, table) in rawMacros.enumerated() {
        let entryNo = idx + 1
        var actionPair: (Entry.Kind, String)?
        for (k, v) in table {
            if k == "label" { continue }
            guard let kind = Entry.Kind(rawValue: k), kind != .odd else {
                return .failure(.invalidMacroEntry(entryNo, "unknown key \"\(sanitizeDiagnosticToken(k))\""))
            }
            if actionPair != nil {
                return .failure(.invalidMacroEntry(entryNo, "must define exactly one of type, run, script, or action"))
            }
            if kind == .action, BuiltInAction(rawValue: v) == nil {
                return .failure(.invalidMacroEntry(entryNo, "unknown built-in action \"\(sanitizeDiagnosticToken(v))\""))
            }
            actionPair = (kind, v)
        }
        guard let (kind, text) = actionPair else {
            return .failure(.invalidMacroEntry(entryNo, "must define one of type, run, script, or action"))
        }
        parsedEntries.append(Entry(kind: kind, text: text))
    }

    return .success(MacrosConfig(schemaVersion: schemaVersion, hotkeys: hotkeys, macros: parsedEntries))
}

/// Formats a `MacrosConfig` into deterministic, diff-friendly `~/.config/owo/macros.toml`.
func formatMacrosToml(_ config: MacrosConfig) -> String {
    var lines: [String] = [
        "# OwO Macros configuration (~/.config/owo/macros.toml)",
        "schema_version = \(config.schemaVersion)",
        "",
        "[hotkeys]",
        "hop = \(escapeTomlString(config.hotkeys.hop))",
        "macros = [\(config.hotkeys.macros.map(escapeTomlString).joined(separator: ", "))]",
    ]
    for entry in config.macros {
        lines.append("")
        lines.append("[[macros]]")
        lines.append("\(entry.kind.rawValue) = \(escapeTomlString(entry.text))")
    }
    return lines.joined(separator: "\n") + "\n"
}

/// Typed errors for legacy JSON -> `macros.toml` migration.
enum LegacyMigrationError: Equatable, Error, CustomStringConvertible {
    case invalidActionsJSON
    case unsupportedEntry(Int)

    var description: String {
        switch self {
        case .invalidActionsJSON:
            return "legacy actions.json is not a JSON list"
        case .unsupportedEntry(let index):
            return "legacy actions.json entry \(index) has unsupported shape"
        }
    }
}

/// Migrates legacy `actions.json` (and optional `hotkeys.json`) into canonical `macros.toml` text.
func migrateLegacyJsonToToml(actionsText: String, hotkeysText: String? = nil) -> Result<String, LegacyMigrationError> {
    guard let list = (try? JSONSerialization.jsonObject(with: Data(actionsText.utf8))) as? [Any] else {
        return .failure(.invalidActionsJSON)
    }
    let hotkeys: HotkeyConfig
    switch parseHotkeyConfig(hotkeysText) {
    case .success(let valid): hotkeys = valid
    case .failure: hotkeys = .default
    }

    var migrated: [Entry] = []
    for (index, raw) in list.enumerated() {
        let parsed = entry(raw)
        guard parsed.kind != .odd else {
            return .failure(.unsupportedEntry(index + 1))
        }
        if parsed.kind == .script, let replacement = legacyScriptMigrations[parsed.text] {
            migrated.append(Entry(kind: .script, text: replacement))
        } else {
            migrated.append(parsed)
        }
    }
    return .success(formatMacrosToml(MacrosConfig(schemaVersion: 1, hotkeys: hotkeys, macros: migrated)))
}

/// Decides the single effect to run for `key` given `world`.
func decide(_ key: Key, _ world: World) -> Effect {
    switch key {
    case .cycle:
        return cycle(world)
    case .action(let n):
        if let toml = world.macrosToml {
            switch parseMacrosToml(toml) {
            case .failure(let error):
                return .nothing(error.description)
            case .success(let config):
                guard n >= 1, config.macros.indices.contains(n - 1) else {
                    return .nothing("macros.toml has no entry \(n)")
                }
                return effectForEntry(config.macros[n - 1], index: n, source: "macros.toml", world: world)
            }
        }
        guard let text = world.actions else {
            return .nothing("no config file at \(macrosDisplayPath)")
        }
        guard let list = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any] else {
            return .nothing("actions.json isn't a JSON list, look for a typo")
        }
        guard n >= 1, list.indices.contains(n - 1) else {
            return .nothing("actions.json has no entry \(n)")
        }
        return effectForEntry(entry(list[n - 1]), index: n, source: "actions.json", world: world)
    }
}

private func effectForEntry(_ item: Entry, index n: Int, source: String, world: World) -> Effect {
    switch item.kind {
    case .type: return .type(item.text)
    case .run: return .run(item.text)
    case .script: return script(item.text, world)
    case .action:
        guard let builtIn = BuiltInAction(rawValue: item.text) else {
            return .nothing("unknown built-in action \"\(sanitizeDiagnosticToken(item.text))\"")
        }
        switch builtIn {
        case .focusNextAttention:
            return .owoMuxNextAttention
        }
    case .odd:
        return .nothing(#"entry \#(n) in \#(source) must be {"type": "..."}, {"run": "..."}, {"script": "..."} or {"action": "..."}"#)
    }
}

/// Parses one legacy JSON entry strictly: objects must hold exactly one valid key (`type`, `run`, `script`, or a known `action`).
func entry(_ any: Any) -> Entry {
    if let pair = any as? [String: String], pair.count == 1, let only = pair.first,
       let kind = Entry.Kind(rawValue: only.key), kind != .odd {
        if kind == .action, BuiltInAction(rawValue: only.value) == nil {
            return Entry(kind: .odd, text: compact(any))
        }
        return Entry(kind: kind, text: only.value)
    }
    return Entry(kind: .odd, text: compact(any))
}

/// Loads legacy `actions.json` into at least three entries; returns `nil` if the file isn't a JSON list.
func entries(_ text: String?) -> [Entry]? {
    let blank = Entry(kind: .type, text: "")
    guard let text else { return [blank, blank, blank] }
    guard let list = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any] else { return nil }
    return list.map(entry) + Array(repeating: blank, count: max(0, 3 - list.count))
}

/// Formats entries into deterministic, diff-friendly JSON with one entry per line.
func json(_ entries: [Entry]) -> String {
    let lines = entries.map { $0.kind == .odd ? $0.text : "{\(compact($0.kind.rawValue)): \(compact($0.text))}" }
    return "[\n  " + lines.joined(separator: ",\n  ") + "\n]\n"
}

/// Serializes one JSON value compactly with sorted keys and unescaped slashes.
func compact(_ any: Any) -> String {
    (try? JSONSerialization.data(withJSONObject: any, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]))
        .flatMap { String(data: $0, encoding: .utf8) } ?? "null"
}

/// Rewrites unmodified legacy default example script paths during first-launch migration from ~/.config/uwu.
func migrateLegacyActionsText(_ text: String) -> String {
    guard let list = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any] else {
        return text
    }
    var changed = false
    let updated: [Entry] = list.map { raw in
        let parsed = entry(raw)
        if parsed.kind == .script, let replacement = legacyScriptMigrations[parsed.text] {
            changed = true
            return Entry(kind: .script, text: replacement)
        }
        return parsed
    }
    return changed ? json(updated) : text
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

/// Shortens an absolute script path to the shortest form `script(_:_:)` resolves back to the same file.
func shorten(_ path: String, _ world: World) -> String {
    if !world.folder.isEmpty, path.hasPrefix(world.folder + "/") { return String(path.dropFirst(world.folder.count + 1)) }
    if !world.home.isEmpty, path.hasPrefix(world.home + "/") { return "~" + path.dropFirst(world.home.count) }
    return path
}

/// Resolves a script macro path, rejecting empty paths, control characters, and `..` traversal components.
func script(_ path: String, _ world: World) -> Effect {
    guard !path.isEmpty else { return .nothing("empty script path") }
    if path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
        return .nothing("invalid control character in script path")
    }
    if path.split(separator: "/").contains("..") {
        return .nothing("path traversal ('..') is not allowed in script path")
    }
    let full = path.hasPrefix("/") ? path : path.hasPrefix("~/") ? world.home + path.dropFirst() : world.folder + "/" + path
    let file = world.file(full)
    if file == .missing { return .nothing("no script at \(full)") }
    if ["applescript", "scpt"].contains((full as NSString).pathExtension.lowercased()) {
        return .script(runner: "/usr/bin/osascript", path: full)
    }
    return file == .executable ? .script(runner: nil, path: full) : .script(runner: "/bin/sh", path: full)
}

/// Routes Hop to OwO Mux first when live (`next-attention` -> `cycle next`), else falls back to iTerm2 / Ghostty.
func cycle(_ world: World) -> Effect {
    if world.owoMuxLive {
        return world.owoMuxHasAttention ? .owoMuxNextAttention : .owoMuxCycleNext
    }
    var sessions: [(app: String, id: String)] = []
    var current: String?
    for app in terminals {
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
    if let frontmost = world.frontmost, terminals.contains(frontmost) {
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
