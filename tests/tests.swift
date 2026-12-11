// Unit tests for OwO Macros's pure decision engine (`core.swift`).
// Run via `./install.sh test`; exits non-zero on any failure.
import Foundation

@main
enum Tests {
    static var failed = 0

    static func expect<T: Equatable>(_ name: String, _ got: T, _ want: T) {
        var ok = got == want
        if case .nothing(let why)? = got as? Effect, case .nothing? = want as? Effect {
            ok = !why.isEmpty && !why.contains("\n")
        }
        if !ok { failed += 1 }
        print(ok ? "ok    \(name)" : "FAIL  \(name): got \(got), want \(want)")
    }

    static func main() {
        guard CommandLine.arguments.count > 1 else {
            fputs("usage: tests <macros.toml>\n", stderr)
            exit(2)
        }
        let macrosPath = CommandLine.arguments[1]
        let manifestPath = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "owo-component.json"
        let schemaPath = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : ".owo-spec/schemas/v1/macros.schema.json"
        let nothing = Effect.nothing("")

        let disk: (String) -> File = { path in
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
                return .missing
            }
            return FileManager.default.isExecutableFile(atPath: path) ? .executable : .plain
        }
        let shippedToml = try? String(contentsOfFile: macrosPath, encoding: .utf8)
        let defaults = World(macrosToml: shippedToml, folder: ".", file: disk)
        expect("default f16 starts a new agent session", decide(.slot(.f16), defaults),
               .script(runner: nil, path: "./examples/new-agent-session.sh"))
        expect("default f17 types yes, no Return", decide(.slot(.f17), defaults), .type("yes"))
        expect("default f18 types no, no Return", decide(.slot(.f18), defaults), .type("no"))

        // Shipped macros.toml parses per schemas/v1/macros.schema.json and round-trips byte-for-byte
        if let shippedToml {
            switch parseMacrosToml(shippedToml) {
            case .success(let parsed):
                expect("shipped macros.toml has schema_version 1", parsed.schemaVersion, 1)
                expect("shipped macros.toml is enabled", parsed.enabled, true)
                expect("shipped macros.toml uses owo-pad profile", parsed.keypadProfile, .owoPad)
                expect("shipped macros.toml uses F13 hop_hotkey", parsed.hopHotkey, "F13")
                expect("shipped macros.toml uses 500ms mux_probe_timeout_ms", parsed.muxProbeTimeoutMs, 500)
                expect("shipped macros.toml uses [ghostty, iterm2] fallback_terminals",
                       parsed.fallbackTerminals, [.ghostty, .iterm2])
                expect("shipped macros.toml round-trips byte for byte", formatMacrosToml(parsed), shippedToml)
            case .failure(let err):
                failed += 1
                print("FAIL  shipped macros.toml failed to parse: \(err)")
            }
        } else {
            failed += 1
            print("FAIL  could not read shipped macros.toml at \(macrosPath)")
        }

        // Full schema parsing: all [macros] fields, escaping, literal strings, labels, run argv, macro_1..macro_8
        let customToml = #"""
        # User custom config
        schema_version = 1 # version 1

        [macros]
        enabled = true
        keypad_profile = "wooting-uwu"
        hop_hotkey = "f13" # normalized to uppercase
        mux_probe_timeout_ms = 250
        fallback_terminals = ["terminal", "ghostty", "iterm2"]

        [macros.actions.macro_1]
        label = "Run greeting"
        run = ["/usr/bin/say", 'hello # world', "a\"b\\c"]

        [macros.actions.macro_2]
        type = "ünïcödé \"quotes\" back\\slash\ttab\nnew line"

        [macros.actions.macro_6]
        label = "Launch script"
        script = "examples/new-agent-session.sh"
        """#
        let expectedCustomConfig = MacrosConfig(
            schemaVersion: 1,
            enabled: true,
            keypadProfile: .wootingUwu,
            hopHotkey: "F13",
            muxProbeTimeoutMs: 250,
            fallbackTerminals: [.terminal, .ghostty, .iterm2],
            actions: [
                .macro_1: MacroAction(label: "Run greeting", kind: .run(["/usr/bin/say", "hello # world", "a\"b\\c"])),
                .macro_2: MacroAction(label: nil, kind: .type("ünïcödé \"quotes\" back\\slash\ttab\nnew line")),
                .macro_6: MacroAction(label: "Launch script", kind: .script("examples/new-agent-session.sh")),
            ]
        )
        expect("parseMacrosToml parses full schema with wooting-uwu, run argv, and fallback_terminals",
               parseMacrosToml(customToml), .success(expectedCustomConfig))
        expect("formatMacrosToml round-trips complex schema config",
               parseMacrosToml(formatMacrosToml(expectedCustomConfig)), .success(expectedCustomConfig))
        expect("decide(.slot(.macro_1)) returns .run argv array",
               decide(.slot(.macro_1), World(macrosToml: customToml)),
               .run(["/usr/bin/say", "hello # world", "a\"b\\c"]))
        expect("decide(.slot(.macro_2)) returns exact escaped text",
               decide(.slot(.macro_2), World(macrosToml: customToml)),
               .type("ünïcödé \"quotes\" back\\slash\ttab\nnew line"))
        expect("decide(.slot(.macro_6)) resolves script",
               decide(.slot(.macro_6), World(macrosToml: customToml, folder: ".", file: disk)),
               .script(runner: nil, path: "./examples/new-agent-session.sh"))
        expect("decide(.slot(.macro_3)) unbound slot returns nothing",
               decide(.slot(.macro_3), World(macrosToml: customToml)), nothing)

        // Minimal valid schema (only required schema_version = 1) applies all schema defaults
        expect("minimal schema_version = 1 applies defaults",
               parseMacrosToml("schema_version = 1\n"), .success(.default))

        // enabled = false disables both macro and hop dispatch and registers 0 Carbon hotkeys
        let disabledToml = """
        schema_version = 1

        [macros]
        enabled = false

        [macros.actions.f16]
        type = "yes"
        """
        expect("enabled = false disables macro dispatch",
               decide(.slot(.f16), World(macrosToml: disabledToml)), nothing)
        expect("enabled = false disables hop dispatch",
               decide(.cycle, World(macrosToml: disabledToml, owoMuxLive: true, owoMuxHasAttention: true)), nothing)
        if case .success(let disabledCfg) = parseMacrosToml(disabledToml) {
            expect("enabled = false resolves to 0 Carbon hotkeys",
                   resolveCarbonHotkeys(disabledCfg)?.count, 0)
        } else {
            failed += 1
            print("FAIL  disabledToml should parse")
        }

        // Keypad profiles & macro_1..macro_8 Carbon hotkey resolution
        let owoPadResolved = resolveCarbonHotkeys(.default)
        expect("owo-pad default registers 4 bindings (F13 + F16-F18)", owoPadResolved?.count, 4)
        expect("owo-pad default bindings are F13, F16, F17, F18",
               owoPadResolved?.map(\.name), ["F13", "F16", "F17", "F18"])

        let wootingCfg = MacrosConfig(keypadProfile: .wootingUwu)
        let wootingResolved = resolveCarbonHotkeys(wootingCfg)
        expect("wooting-uwu default registers 7 bindings (F13 + macro_1..macro_6)", wootingResolved?.count, 7)
        expect("wooting-uwu default keys are F13, F14..F19",
               wootingResolved?.map(\.name), ["F13", "F14", "F15", "F16", "F17", "F18", "F19"])

        let custom8Toml = """
        schema_version = 1

        [macros]
        keypad_profile = "custom"
        hop_hotkey = "F13"

        [macros.actions.macro_1]
        type = "1"
        [macros.actions.macro_2]
        type = "2"
        [macros.actions.macro_3]
        type = "3"
        [macros.actions.macro_4]
        type = "4"
        [macros.actions.macro_5]
        type = "5"
        [macros.actions.macro_6]
        type = "6"
        [macros.actions.macro_7]
        type = "7"
        [macros.actions.macro_8]
        type = "8"
        """
        if case .success(let custom8Cfg) = parseMacrosToml(custom8Toml) {
            let resolved8 = resolveCarbonHotkeys(custom8Cfg)
            expect("custom profile with macro_1..macro_8 registers 9 bindings", resolved8?.count, 9)
            expect("decide(.slot(.macro_8)) returns type 8",
                   decide(.slot(.macro_8), World(macrosToml: custom8Toml)), .type("8"))
        } else {
            failed += 1
            print("FAIL  custom8Toml failed to parse")
        }

        // Schema validation errors
        expect("macros.toml requires schema_version",
               parseMacrosToml("[macros]\nenabled = true\n"), .failure(.missingSchemaVersion))
        expect("macros.toml rejects unsupported schema_version",
               parseMacrosToml("schema_version = 2\n"), .failure(.unsupportedSchemaVersion(2)))
        expect("macros.toml rejects unknown root key",
               parseMacrosToml("schema_version = 1\nfoo = \"bar\"\n"), .failure(.invalidLine(2)))
        expect("macros.toml rejects unknown section",
               parseMacrosToml("schema_version = 1\n[unknown]\nfoo = \"bar\"\n"), .failure(.invalidLine(2)))
        expect("macros.toml rejects unknown key in [macros]",
               parseMacrosToml("schema_version = 1\n[macros]\nextra = true\n"), .failure(.invalidLine(3)))
        expect("macros.toml rejects invalid keypad_profile",
               parseMacrosToml("schema_version = 1\n[macros]\nkeypad_profile = \"stream-deck\"\n"),
               .failure(.invalidField("keypad_profile must be one of owo-pad, wooting-uwu, custom")))
        expect("macros.toml rejects mux_probe_timeout_ms below 50",
               parseMacrosToml("schema_version = 1\n[macros]\nmux_probe_timeout_ms = 49\n"),
               .failure(.invalidField("mux_probe_timeout_ms must be between 50 and 2000")))
        expect("macros.toml rejects mux_probe_timeout_ms above 2000",
               parseMacrosToml("schema_version = 1\n[macros]\nmux_probe_timeout_ms = 2001\n"),
               .failure(.invalidField("mux_probe_timeout_ms must be between 50 and 2000")))
        expect("macros.toml accepts mux_probe_timeout_ms bounds 50 and 2000",
               parseMacrosToml("schema_version = 1\n[macros]\nmux_probe_timeout_ms = 50\n").map(\.muxProbeTimeoutMs),
               .success(50))
        expect("macros.toml accepts mux_probe_timeout_ms upper bound 2000",
               parseMacrosToml("schema_version = 1\n[macros]\nmux_probe_timeout_ms = 2000\n").map(\.muxProbeTimeoutMs),
               .success(2000))
        expect("macros.toml rejects unknown fallback_terminal",
               parseMacrosToml("schema_version = 1\n[macros]\nfallback_terminals = [\"kitty\"]\n"),
               .failure(.invalidField("fallback_terminals entries must be iterm2, ghostty, or terminal")))
        expect("macros.toml rejects duplicate fallback_terminals",
               parseMacrosToml("schema_version = 1\n[macros]\nfallback_terminals = [\"ghostty\", \"ghostty\"]\n"),
               .failure(.invalidField("fallback_terminals must not contain duplicates")))
        expect("macros.toml rejects invalid slot name f15",
               parseMacrosToml("schema_version = 1\n[macros.actions.f15]\ntype = \"x\"\n"),
               .failure(.invalidSlot(2, "f15")))
        expect("macros.toml rejects invalid slot name macro_9",
               parseMacrosToml("schema_version = 1\n[macros.actions.macro_9]\ntype = \"x\"\n"),
               .failure(.invalidSlot(2, "macro_9")))
        expect("macros.toml rejects action with two action keys",
               parseMacrosToml("schema_version = 1\n[macros.actions.f16]\ntype = \"a\"\nscript = \"b.sh\"\n"),
               .failure(.invalidAction(.f16, "must define exactly one of type, run, or script")))
        expect("macros.toml rejects empty action table",
               parseMacrosToml("schema_version = 1\n[macros.actions.f16]\nlabel = \"empty\"\n"),
               .failure(.invalidAction(.f16, "must define one of type, run, or script")))
        expect("macros.toml rejects string run (must be argv array)",
               parseMacrosToml("schema_version = 1\n[macros.actions.f16]\nrun = \"say hi\"\n"),
               .failure(.invalidArray(3)))
        expect("macros.toml rejects empty run array",
               parseMacrosToml("schema_version = 1\n[macros.actions.f16]\nrun = []\n"),
               .failure(.invalidAction(.f16, "run must contain 1..32 non-empty strings (max 512 chars each)")))
        expect("macros.toml rejects empty type string",
               parseMacrosToml("schema_version = 1\n[macros.actions.f16]\ntype = \"\"\n"),
               .failure(.invalidAction(.f16, "type must be 1..1024 characters")))
        expect("macros.toml rejects unknown key inside action",
               parseMacrosToml("schema_version = 1\n[macros.actions.f16]\ntype = \"ok\"\naction = \"mux.focus_next_attention\"\n"),
               .failure(.invalidAction(.f16, "unknown key \"action\"")))
        expect("macros.toml rejects hop_hotkey colliding with owo-pad f16",
               parseMacrosToml("schema_version = 1\n[macros]\nhop_hotkey = \"F16\"\n"),
               .failure(.duplicateBindings(["F16"])))

        // Legacy migration: hardware.toml [macros] -> canonical macros.toml
        let legacyHardwareToml = """
        schema_version = 1

        [pad]
        layer_count = 4

        [macros]
        enabled = true
        keypad_profile = "wooting-uwu"
        hop_hotkey = "F13"
        mux_probe_timeout_ms = 350
        fallback_terminals = ["terminal", "ghostty"]

        [macros.actions.macro_1]
        label = "New session"
        script = "examples/new-claude-session.sh"

        [macros.actions.macro_2]
        type = "yes"

        [[layers]]
        name = "base"

        [serial]
        port = "/dev/cu.usbmodem1"
        """
        if case .success(let hwMigrated) = migrateLegacyHardwareToml(legacyHardwareToml) {
            expect("migrateLegacyHardwareToml produces schema-valid MacrosConfig (stopping at [[layers]])",
                   parseMacrosToml(hwMigrated),
                   .success(MacrosConfig(
                       schemaVersion: 1,
                       enabled: true,
                       keypadProfile: .wootingUwu,
                       hopHotkey: "F13",
                       muxProbeTimeoutMs: 350,
                       fallbackTerminals: [.terminal, .ghostty],
                       actions: [
                           .macro_1: MacroAction(label: "New session", kind: .script("examples/new-agent-session.sh")),
                           .macro_2: MacroAction(label: nil, kind: .type("yes")),
                       ]
                   )))
        } else {
            failed += 1
            print("FAIL  migrateLegacyHardwareToml failed")
        }
        expect("migrateLegacyHardwareToml returns .noMacrosSection when hardware.toml has no [macros]",
               migrateLegacyHardwareToml("schema_version = 1\n[pad]\nlayer_count = 4\n"),
               .failure(.noMacrosSection))

        // Legacy migration with 4-6 entries maps to macro_1..macro_N with wooting-uwu profile (no F17/F18 collision)
        let legacyFourJSON = #"[{"type": "a"}, {"type": "b"}, {"type": "c"}, {"type": "d"}]"#
        if case .success(let fourToml) = migrateLegacyJsonToToml(actionsText: legacyFourJSON, hotkeysText: nil) {
            expect("migrateLegacyJsonToToml migrates 4 entries to macro_1..macro_4 on wooting-uwu",
                   parseMacrosToml(fourToml),
                   .success(MacrosConfig(
                       schemaVersion: 1,
                       enabled: true,
                       keypadProfile: .wootingUwu,
                       hopHotkey: "F13",
                       muxProbeTimeoutMs: 500,
                       fallbackTerminals: [.ghostty, .iterm2],
                       actions: [
                           .macro_1: MacroAction(label: nil, kind: .type("a")),
                           .macro_2: MacroAction(label: nil, kind: .type("b")),
                           .macro_3: MacroAction(label: nil, kind: .type("c")),
                           .macro_4: MacroAction(label: nil, kind: .type("d")),
                       ]
                   )))
        } else {
            failed += 1
            print("FAIL  migrateLegacyJsonToToml failed on 4 entries")
        }
        expect("migrateLegacyMacrosToml rejects entry with both type and run",
               migrateLegacyMacrosToml("schema_version = 1\n[[macros]]\ntype = \"a\"\nrun = \"b\"\n"),
               .failure(.unsupportedEntry(1)))

        // Legacy migration: old [hotkeys] + [[macros]] macros.toml -> canonical schema
        let oldMacrosToml = """
        schema_version = 1

        [hotkeys]
        hop = "F15"
        macros = ["F16", "F17", "F18"]

        [[macros]]
        label = "Start"
        script = "examples/new-claude-session.sh"

        [[macros]]
        type = "yes"

        [[macros]]
        run = "say owo"
        """
        if case .success(let migratedOldToml) = migrateLegacyMacrosToml(oldMacrosToml) {
            expect("migrateLegacyMacrosToml migrates [hotkeys] + [[macros]] to canonical schema",
                   parseMacrosToml(migratedOldToml),
                   .success(MacrosConfig(
                       schemaVersion: 1,
                       enabled: true,
                       keypadProfile: .owoPad,
                       hopHotkey: "F15",
                       muxProbeTimeoutMs: 500,
                       fallbackTerminals: [.ghostty, .iterm2],
                       actions: [
                           .f16: MacroAction(label: "Start", kind: .script("examples/new-agent-session.sh")),
                           .f17: MacroAction(label: nil, kind: .type("yes")),
                           .f18: MacroAction(label: nil, kind: .run(["say", "owo"])),
                       ]
                   )))
        } else {
            failed += 1
            print("FAIL  migrateLegacyMacrosToml failed")
        }

        // Legacy JSON -> canonical TOML migration
        let legacyDefaultJSON = "[\n  {\"script\": \"examples/new-claude-session.sh\"},\n  {\"type\": \"yes\"},\n  {\"type\": \"no\"}\n]\n"
        let legacyHotkeys = #"{"hop": "F15", "macros": ["F16", "F19", "F20"]}"#
        let migratedResult = migrateLegacyJsonToToml(actionsText: legacyDefaultJSON, hotkeysText: legacyHotkeys)
        if case .success(let tomlText) = migratedResult {
            expect("migrateLegacyJsonToToml produces schema-valid MacrosConfig with migrated script and hop",
                   parseMacrosToml(tomlText),
                   .success(MacrosConfig(
                       schemaVersion: 1,
                       enabled: true,
                       keypadProfile: .owoPad,
                       hopHotkey: "F15",
                       muxProbeTimeoutMs: 500,
                       fallbackTerminals: [.ghostty, .iterm2],
                       actions: [
                           .f16: MacroAction(label: nil, kind: .script("examples/new-agent-session.sh")),
                           .f17: MacroAction(label: nil, kind: .type("yes")),
                           .f18: MacroAction(label: nil, kind: .type("no")),
                       ]
                   )))
        } else {
            failed += 1
            print("FAIL  migrateLegacyJsonToToml failed: \(migratedResult)")
        }
        if case .failure = migrateLegacyJsonToToml(actionsText: "not json", hotkeysText: nil) {
            print("ok    migrateLegacyJsonToToml rejects invalid JSON")
        } else {
            failed += 1
            print("FAIL  migrateLegacyJsonToToml should reject invalid JSON")
        }

        // Script actions on a fake disk
        let files: [String: File] = [
            "/h/.config/owo/examples/new.sh": .executable,
            "/h/code/plain.sh": .plain,
            "/h/code/exec.sh": .executable,
            "/h/code/link.sh": .rejected("refusing symlink script at /h/code/link.sh"),
            "/opt/hi.applescript": .plain,
            "/h/.config/owo/hi.scpt": .plain,
            "/h/.config/owo/LOUD.SCPT": .plain,
            "/h/bin/x.applescript": .executable,
            "/h/bin/tool": .executable,
        ]
        func script(_ path: String) -> Effect {
            let escaped = path
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\u{0000}", with: "\\u0000")
            let toml = "schema_version = 1\n[macros.actions.f16]\nscript = \"\(escaped)\"\n"
            return decide(.slot(.f16), World(macrosToml: toml, folder: "/h/.config/owo", home: "/h", file: { files[$0] ?? .missing }))
        }
        expect("script: relative from config folder", script("examples/new.sh"), .script(runner: nil, path: "/h/.config/owo/examples/new.sh"))
        expect("script: ~/ resolves to home", script("~/code/exec.sh"), .script(runner: nil, path: "/h/code/exec.sh"))
        expect("script: absolute", script("/opt/hi.applescript"), .script(runner: "/usr/bin/osascript", path: "/opt/hi.applescript"))
        expect("script: non-executable shell script is rejected", script("/h/code/plain.sh"), nothing)
        expect("script: rejected file state returns nothing", script("~/code/link.sh"), nothing)
        expect("script: executable runs directly", script("~/bin/tool"), .script(runner: nil, path: "/h/bin/tool"))
        expect("script: .scpt runs with osascript", script("hi.scpt"), .script(runner: "/usr/bin/osascript", path: "/h/.config/owo/hi.scpt"))
        expect("script: .SCPT runs with osascript", script("LOUD.SCPT"), .script(runner: "/usr/bin/osascript", path: "/h/.config/owo/LOUD.SCPT"))
        expect("script: executable .applescript still runs with osascript", script("~/bin/x.applescript"),
               .script(runner: "/usr/bin/osascript", path: "/h/bin/x.applescript"))
        expect("script: missing file", script("examples/gone.sh"), nothing)
        expect("script: missing absolute file", script("/nope.sh"), nothing)
        expect("script: ~someone/ is treated as relative", script("~h/code/plain.sh"), nothing)
        expect("script: empty path", script(""), nothing)
        expect("script: rejects path traversal", script("../secret.sh"), nothing)
        expect("script: rejects embedded traversal", script("examples/../../secret.sh"), nothing)
        expect("script: rejects NUL byte", script("a\u{0000}b.sh"), nothing)
        expect("script: rejects newline in path", script("a\nb.sh"), nothing)

        // Missing file message points to ~/.config/owo/macros.toml
        let missingEffect = decide(.slot(.f16), World(macrosToml: nil))
        expect("missing config file", missingEffect, nothing)
        if case .nothing(let reason) = missingEffect {
            expect("missing config message names ~/.config/owo/macros.toml", reason.contains("~/.config/owo/macros.toml"), true)
        } else {
            failed += 1
            print("FAIL  missing config message check: expected .nothing")
        }

        // Malformed legacy JSON files are rejected during one-shot migration
        for (name, text) in [
            ("empty file", ""),
            ("not JSON", "yes please"),
            ("missing bracket", #"[{"type": "yes"}"#),
            ("object instead of a list", #"{"type": "yes"}"#),
            ("just a string", #""yes""#),
        ] {
            if case .failure = migrateLegacyJsonToToml(actionsText: text, hotkeysText: nil) {
                print("ok    migrateLegacyJsonToToml rejects malformed: \(name)")
            } else {
                failed += 1
                print("FAIL  migrateLegacyJsonToToml should reject malformed: \(name)")
            }
        }

        // Malformed legacy JSON entries are rejected during one-shot migration
        for (name, text) in [
            ("number instead of text", #"[{"type": 1}]"#),
            ("unknown key", #"[{"say": "hi"}]"#),
            ("both type and run", #"[{"type": "a", "run": "b"}]"#),
            ("both run and script", #"[{"run": "a", "script": "b"}]"#),
            ("script that's a list", #"[{"script": ["a.sh"]}]"#),
            ("plain string", #"["yes"]"#),
            ("null", "[null]"),
            ("empty object", "[{}]"),
        ] {
            if case .failure = migrateLegacyJsonToToml(actionsText: text, hotkeysText: nil) {
                print("ok    migrateLegacyJsonToToml rejects malformed entry: \(name)")
            } else {
                failed += 1
                print("FAIL  migrateLegacyJsonToToml should reject malformed entry: \(name)")
            }
        }

        // Legacy JSON migration rewrites all shipped example script paths and preserves custom scripts
        let legacyMixed = "[\n  {\"script\": \"examples/scratch-claude.sh\"},\n  {\"script\": \"examples/new-claude-session.applescript\"},\n  {\"script\": \"scripts/custom.sh\"}\n]\n"
        if case .success(let mixedToml) = migrateLegacyJsonToToml(actionsText: legacyMixed, hotkeysText: nil) {
            expect("migration rewrites shipped examples and keeps custom scripts",
                   parseMacrosToml(mixedToml),
                   .success(MacrosConfig(
                       schemaVersion: 1,
                       enabled: true,
                       keypadProfile: .owoPad,
                       hopHotkey: "F13",
                       muxProbeTimeoutMs: 500,
                       fallbackTerminals: [.ghostty, .iterm2],
                       actions: [
                           .f16: MacroAction(label: nil, kind: .script("examples/scratch-agent.sh")),
                           .f17: MacroAction(label: nil, kind: .script("examples/new-agent-session.applescript")),
                           .f18: MacroAction(label: nil, kind: .script("scripts/custom.sh")),
                       ]
                   )))
        } else {
            failed += 1
            print("FAIL  migration of legacyMixed failed")
        }

        // OwO Mux JSON-RPC 2.0 response parsing
        let muxWithAttention = Data(#"{"jsonrpc":"2.0","id":1,"result":{"active_session_id":"s1","sessions":[{"session_id":"s1","status":"running"},{"session_id":"s2","status":"needs_attention"}]}}"#.utf8)
        let parsedAttention = parseOwoMuxSessionsResponse(muxWithAttention)
        expect("owo-mux probe detects live with attention", parsedAttention.live && parsedAttention.hasAttention, true)

        let muxWithError = Data(#"{"jsonrpc":"2.0","id":1,"result":{"active_session_id":"s1","sessions":[{"session_id":"s1","status":"running"},{"session_id":"s2","status":"error"}]}}"#.utf8)
        let parsedRedError = parseOwoMuxSessionsResponse(muxWithError)
        expect("owo-mux probe detects live with error (red) attention", parsedRedError.live && parsedRedError.hasAttention, true)

        let muxRunningOnly = Data(#"{"jsonrpc":"2.0","id":1,"result":{"active_session_id":"s1","sessions":[{"session_id":"s1","status":"running"}]}}"#.utf8)
        let parsedRunning = parseOwoMuxSessionsResponse(muxRunningOnly)
        expect("owo-mux probe detects live without attention", parsedRunning.live && !parsedRunning.hasAttention, true)

        let muxEmpty = Data(#"{"jsonrpc":"2.0","id":1,"result":{"active_session_id":null,"sessions":[]}}"#.utf8)
        let parsedEmpty = parseOwoMuxSessionsResponse(muxEmpty)
        expect("owo-mux probe with zero sessions falls back to other terminals", !parsedEmpty.live && !parsedEmpty.hasAttention, true)

        let muxError = Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"boom"}}"#.utf8)
        let parsedError = parseOwoMuxSessionsResponse(muxError)
        expect("owo-mux probe rejects JSON-RPC error", !parsedError.live && !parsedError.hasAttention, true)

        expect("owo-mux focus result true", parseOwoMuxFocusResult(Data(#"{"jsonrpc":"2.0","id":1,"result":{"focused":true}}"#.utf8)), true)
        expect("owo-mux focus result false", parseOwoMuxFocusResult(Data(#"{"jsonrpc":"2.0","id":1,"result":{"focused":false}}"#.utf8)), false)

        // Hop: OwO Mux-first routing and fallback_terminals ordering (default: ghostty -> iterm2, plus Apple terminal)
        let iterm = "com.googlecode.iterm2", ghostty = "com.mitchellh.ghostty", terminal = "com.apple.Terminal", safari = "com.apple.Safari"
        func focus(_ id: String) -> Effect { .focus(app: iterm, session: id) }
        func ghost(_ id: String) -> Effect { .focus(app: ghostty, session: id) }
        func appleTerm(_ id: String) -> Effect { .focus(app: terminal, session: id) }
        func session(_ window: String, _ tab: Int, _ pane: Int, _ id: String, _ flags: String = "") -> String {
            ["session", window, "\(tab)", "\(pane)", id, flags].joined(separator: "\t")
        }
        func listing(_ lines: [String], current: String? = nil) -> String {
            (lines + (current.map { ["current\t\($0)"] } ?? [])).joined(separator: "\n")
        }
        let windows = [
            session("30", 0, 1, "E"),
            session("7", 1, 1, "C"),
            session("7", 0, 1, "A"),
            session("7", 0, 2, "B"),
            session("12", 0, 1, "D"),
        ]

        expect("Hop targets owo-mux next-attention when live with attention",
               decide(.cycle, World(owoMuxLive: true, owoMuxHasAttention: true, listings: [iterm: listing(windows, current: "A")], frontmost: iterm)),
               .owoMuxNextAttention)
        expect("Hop targets owo-mux cycle-next when live without attention",
               decide(.cycle, World(owoMuxLive: true, owoMuxHasAttention: false, listings: [iterm: listing(windows, current: "A")], frontmost: iterm)),
               .owoMuxCycleNext)
        expect("Hop falls back to iTerm2 when owoMuxLive is false",
               decide(.cycle, World(owoMuxLive: false, owoMuxHasAttention: true, listings: [iterm: listing(windows, current: "A")], frontmost: iterm)),
               focus("B"))

        func cycle(_ lines: [String], current: String? = nil, frontmost: String? = iterm, last: String? = nil) -> Effect {
            decide(.cycle, World(listings: [iterm: listing(lines, current: current)], frontmost: frontmost, lastTerminal: last))
        }
        for (from, to) in [("A", "B"), ("B", "C"), ("C", "D"), ("D", "E"), ("E", "A")] {
            expect("iTerm2 cycle: \(from) to \(to)", cycle(windows, current: from), focus(to))
        }
        expect("back to last terminal app", cycle(windows, current: "C", frontmost: safari, last: iterm), .activate(iterm))
        expect("no Sessions", cycle([], frontmost: safari, last: iterm), nothing)

        let ghosts = [
            session("window-6000037b2c80", 1, 1, "G4"),
            session("tab-group-600003a1e540", 2, 1, "G3"),
            session("tab-group-600003a1e540", 1, 2, "G2"),
            session("tab-group-600003a1e540", 1, 1, "G1"),
        ]
        // Default fallback_terminals order is ["ghostty", "iterm2"]
        expect("default order [ghostty, iterm2]: last ghostty G4 wraps to iTerm2 A",
               decide(.cycle, World(listings: [iterm: listing(windows, current: "C"), ghostty: listing(ghosts, current: "G4")], frontmost: ghostty)),
               focus("A"))
        expect("default order [ghostty, iterm2]: last iTerm2 E wraps back to ghostty G1",
               decide(.cycle, World(listings: [iterm: listing(windows, current: "E"), ghostty: listing(ghosts, current: "G3")], frontmost: iterm)),
               ghost("G1"))
        expect("default order [ghostty, iterm2]: from Safari with no lastTerminal focuses ghostty G1 first",
               decide(.cycle, World(listings: [iterm: listing(windows), ghostty: listing(ghosts)], frontmost: safari)),
               ghost("G1"))

        // Custom fallback_terminals order including Apple Terminal (com.apple.Terminal)
        let appleTerms = [
            session("100", 1, 1, "100:1"),
            session("100", 2, 1, "100:2"),
        ]
        let terminalFirstToml = """
        schema_version = 1

        [macros]
        fallback_terminals = ["terminal", "iterm2"]
        """
        expect("custom fallback_terminals [terminal, iterm2] from Safari focuses Apple Terminal first",
               decide(.cycle, World(macrosToml: terminalFirstToml, listings: [terminal: listing(appleTerms), iterm: listing(windows)], frontmost: safari)),
               appleTerm("100:1"))
        expect("custom fallback_terminals [terminal, iterm2] cycles Terminal 100:2 to iTerm2 A",
               decide(.cycle, World(macrosToml: terminalFirstToml, listings: [terminal: listing(appleTerms, current: "100:2"), iterm: listing(windows)], frontmost: terminal)),
               focus("A"))
        expect("custom fallback_terminals [terminal, iterm2] ignores unconfigured ghostty",
               decide(.cycle, World(macrosToml: terminalFirstToml, listings: [ghostty: listing(ghosts)], frontmost: safari)),
               nothing)

        // Virtual keycodes & legacy hotkeys.json parsing
        expect("default hotkeys are F13 + F16-F18", HotkeyConfig.default,
               HotkeyConfig(hop: "F13", macros: ["F16", "F17", "F18"]))
        expect("missing hotkeys.json defaults cleanly", parseHotkeyConfig(nil), .success(.default))
        expect("hotkeys rejects hop/macro collision", parseHotkeyConfig(#"{"hop": "F16", "macros": ["F16", "F17", "F18"]}"#),
               .failure(.duplicateBindings(["F16"])))
        expect("virtualKeyCode F13", virtualKeyCode(for: "F13"), UInt32(105))
        expect("virtualKeyCode rejects F21", virtualKeyCode(for: "F21"), nil)

        // dock-window CLI argument parser
        expect("parseDockWindowArgs accepts --pid and --session-id",
               parseDockWindowArgs(["--pid", "4242", "--session-id", "7"]),
               .success(DockWindowArgs(pid: 4242, sessionId: "7", muxSocket: nil)))
        expect("parseDockWindowArgs accepts equals syntax and optional --mux-socket",
               parseDockWindowArgs(["--pid=101", "--session-id=session-12", "--mux-socket=/opt/owo/control.sock"]),
               .success(DockWindowArgs(pid: 101, sessionId: "session-12", muxSocket: "/opt/owo/control.sock")))
        expect("parseDockWindowArgs rejects missing --pid",
               parseDockWindowArgs(["--session-id", "7"]), .failure(.missingPid))
        expect("parseDockWindowArgs rejects path traversal in --mux-socket",
               parseDockWindowArgs(["--pid", "42", "--session-id", "7", "--mux-socket", "/opt/../etc/control.sock"]),
               .failure(.invalidMuxSocket("/opt/../etc/control.sock")))

        // ctl/watch_stage JSON-RPC request encoding
        expect("encodeWatchStageRequest encodes numeric session id as integer",
               encodeWatchStageRequest(sessionId: "42"),
               #"{"id":1,"jsonrpc":"2.0","method":"ctl/watch_stage","params":{"session_id":42}}"#)

        // StageEvent NDJSON parsing & AppKit -> AX coordinate conversion
        let muxWireLine = #"{"height":720,"mux_frontmost":true,"mux_visible":true,"native_fullscreen":false,"selected":true,"session_id":42,"width":960,"x":240,"y":28}"#
        expect("parseStageEvent parses canonical OwO Mux StageRectSnapshot",
               parseStageEvent(muxWireLine),
               .success(StageEvent(
                   rect: StageRect(x: 240, y: 28, width: 960, height: 720),
                   visible: true,
                   focused: true,
                   nativeFullscreen: false
               )))
        let scaledAppKitLine = #"{"x":480,"y":304,"width":1920,"height":1440,"screen_height":1800,"scale":2,"visible":true,"focused":false}"#
        expect("parseStageEvent applies scale and screen_height for AppKit -> AX conversion",
               parseStageEvent(scaledAppKitLine),
               .success(StageEvent(
                   rect: StageRect(x: 240, y: 28, width: 960, height: 720),
                   visible: true,
                   focused: false,
                   nativeFullscreen: false
               )))
        expect("parseStageEvent surfaces JSON-RPC error envelope",
               parseStageEvent(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32004,"message":"unknown session 99"}}"#),
               .failure(.rpcError("unknown session 99")))

        // StageDockerPlanner reducer, deduplicator, and native_fullscreen fallback
        var planner = StageDockerPlanner()
        let rectA = StageRect(x: 240, y: 28, width: 960, height: 720)
        let rectB = StageRect(x: 260, y: 28, width: 1000, height: 720)
        let frameA = StageEvent(rect: rectA, visible: true, focused: true, nativeFullscreen: false)
        let frameB = StageEvent(rect: rectB, visible: true, focused: true, nativeFullscreen: false)
        let frameHidden = StageEvent(rect: rectB, visible: false, focused: false, nativeFullscreen: false)
        let frameFullscreen = StageEvent(rect: rectA, visible: true, focused: true, nativeFullscreen: true)

        expect("planner emits .applyFrame(raise: true) on first visible+focused frame",
               planner.plan(next: frameA), .applyFrame(rectA, raise: true))
        expect("planner deduplicates identical consecutive frame to .noop",
               planner.plan(next: frameA), .noop)
        expect("planner emits .applyFrame on rect change",
               planner.plan(next: frameB), .applyFrame(rectB, raise: true))
        expect("planner emits .hide when visibility turns false",
               planner.plan(next: frameHidden), .hide)
        expect("planner emits one-shot .fallbackNativeFullscreen on native_fullscreen=true",
               planner.plan(next: frameFullscreen), .fallbackNativeFullscreen)
        expect("planner resumes normal positioning when native_fullscreen returns to false",
               planner.plan(next: frameA), .applyFrame(rectA, raise: true))

        // Security: validateRunArgv, resolveRunProgram, parseLegacyRunArgv
        expect("validateRunArgv accepts absolute path with args",
               validateRunArgv(["/usr/bin/say", "hello"]) == nil, true)
        expect("validateRunArgv accepts bare binary name",
               validateRunArgv(["say", "owo"]) == nil, true)
        expect("validateRunArgv rejects empty argv",
               validateRunArgv([]) != nil, true)
        expect("validateRunArgv rejects more than 32 args",
               validateRunArgv(Array(repeating: "a", count: 33)) != nil, true)
        expect("validateRunArgv rejects empty argument",
               validateRunArgv(["say", ""]) != nil, true)
        expect("validateRunArgv rejects argument over 512 chars",
               validateRunArgv(["say", String(repeating: "x", count: 513)]) != nil, true)
        expect("validateRunArgv rejects NUL byte in argument",
               validateRunArgv(["say", "hi\0there"]) != nil, true)
        expect("validateRunArgv rejects control char in program",
               validateRunArgv(["say\n"]) != nil, true)
        expect("validateRunArgv rejects DEL in program",
               validateRunArgv(["say\u{7F}"]) != nil, true)
        expect("validateRunArgv rejects .. in absolute program path",
               validateRunArgv(["/usr/bin/../bin/say"]) != nil, true)
        expect("validateRunArgv rejects relative path ./foo",
               validateRunArgv(["./foo"]) != nil, true)
        expect("validateRunArgv rejects relative path sub/foo",
               validateRunArgv(["sub/foo"]) != nil, true)
        expect("validateRunArgv rejects bare dot program",
               validateRunArgv(["."]) != nil, true)
        expect("validateRunArgv rejects bare dotdot program",
               validateRunArgv([".."]) != nil, true)
        expect("validateRunArgv rejects root slash program",
               validateRunArgv(["/"]) != nil, true)
        expect("validateRunArgv rejects trailing slash program",
               validateRunArgv(["/usr/bin/"]) != nil, true)
        expect("validateRunArgv rejects trailing dot segment /.",
               validateRunArgv(["/."]) != nil, true)
        expect("validateRunArgv rejects combining mark grapheme bypass after slash",
               validateRunArgv(["../\u{0301}evil"]) != nil, true)
        expect("validateRunArgv rejects absolute combining mark traversal",
               validateRunArgv(["/usr/bin/../\u{0301}evil"]) != nil, true)
        expect("validateScriptPath rejects combining mark traversal",
               validateScriptPath("../\u{0301}evil.sh") != nil, true)
        if case .failure(.invalidAction(.f16, _)) = parseMacrosToml("schema_version = 1\n[macros.actions.f16]\nrun = [\"./evil\"]\n") {
            print("ok    macros.toml returns invalidAction for relative run program")
        } else {
            failed += 1
            print("FAIL  macros.toml should return invalidAction for relative run program")
        }
        if case .failure(.invalidAction(.f16, _)) = parseMacrosToml("schema_version = 1\n[macros.actions.f16]\nscript = \"../evil.sh\"\n") {
            print("ok    macros.toml returns invalidAction for traversal script path")
        } else {
            failed += 1
            print("FAIL  macros.toml should return invalidAction for traversal script path")
        }
        if case .success(let migratedArgvToml) = migrateLegacyJsonToToml(actionsText: #"[{"run": ["say", "owo"]}]"#, hotkeysText: nil) {
            expect("migrateLegacyJsonToToml supports explicit argv array",
                   decide(.slot(.f16), World(macrosToml: migratedArgvToml)),
                   .run(["say", "owo"]))
        } else {
            failed += 1
            print("FAIL  migrateLegacyJsonToToml should support explicit argv array")
        }

        let execBins: Set<String> = ["/usr/bin/say", "/opt/homebrew/bin/jq", "/bin/echo", "/usr/sbin/screencapture"]
        expect("resolveRunProgram resolves bare binary via allowedRunSearchPaths",
               resolveRunProgram("jq", isExecutable: { execBins.contains($0) }),
               "/opt/homebrew/bin/jq")
        expect("resolveRunProgram resolves /usr/bin binary via allowedRunSearchPaths",
               resolveRunProgram("say", isExecutable: { execBins.contains($0) }),
               "/usr/bin/say")
        expect("resolveRunProgram resolves /usr/sbin binary via allowedRunSearchPaths",
               resolveRunProgram("screencapture", isExecutable: { execBins.contains($0) }),
               "/usr/sbin/screencapture")
        expect("resolveRunProgram prefers earlier allowedRunSearchPaths entry",
               resolveRunProgram("say", isExecutable: { $0 == "/opt/homebrew/bin/say" || $0 == "/usr/bin/say" }),
               "/opt/homebrew/bin/say")
        expect("resolveRunProgram accepts executable absolute path",
               resolveRunProgram("/bin/echo", isExecutable: { execBins.contains($0) }),
               "/bin/echo")
        expect("resolveRunProgram rejects non-executable absolute path",
               resolveRunProgram("/bin/nope", isExecutable: { execBins.contains($0) }),
               nil)
        expect("resolveRunProgram rejects missing bare binary",
               resolveRunProgram("missingbin", isExecutable: { execBins.contains($0) }),
               nil)
        expect("resolveRunProgram rejects relative path",
               resolveRunProgram("./say", isExecutable: { _ in true }),
               nil)
        expect("resolveRunProgram rejects traversal path",
               resolveRunProgram("/usr/bin/../bin/say", isExecutable: { _ in true }),
               nil)

        expect("parseLegacyRunArgv splits simple command on spaces and tabs",
               parseLegacyRunArgv("say\towo  now"), ["say", "owo", "now"])
        expect("parseLegacyRunArgv accepts absolute program",
               parseLegacyRunArgv("/usr/bin/say hello"), ["/usr/bin/say", "hello"])
        for (label, badCmd) in [
            ("empty", ""),
            ("whitespace only", "   \t  "),
            ("semicolon", "say hi; rm -rf /"),
            ("pipe", "say hi | cat"),
            ("ampersand", "say hi &"),
            ("dollar", "say $HOME"),
            ("backtick", "say `id`"),
            ("redirect out", "say hi > /tmp/x"),
            ("redirect in", "cat < /etc/passwd"),
            ("parens", "(say hi)"),
            ("braces", "{say,hi}"),
            ("backslash", #"say hi\n"#),
            ("single quote", "say 'hi'"),
            ("double quote", #"say "hi""#),
            ("glob star", "ls *"),
            ("glob question", "ls ?"),
            ("brackets", "ls [a]"),
            ("tilde", "ls ~"),
            ("hash", "say hi # comment"),
            ("newline", "say hi\nid"),
            ("relative program", "./run.sh arg"),
        ] {
            expect("parseLegacyRunArgv rejects \(label)", parseLegacyRunArgv(badCmd), nil)
        }
        expect("migrateLegacyMacrosToml rejects shell metacharacters in legacy run",
               migrateLegacyMacrosToml("schema_version = 1\n[[macros]]\nrun = \"say hi; id\"\n"),
               .failure(.unsupportedEntry(1)))
        expect("migrateLegacyJsonToToml rejects shell metacharacters in legacy actions.json run",
               migrateLegacyJsonToToml(actionsText: #"[{"run": "say hi | cat"}]"#, hotkeysText: nil),
               .failure(.unsupportedEntry(1)))

        // Security: classifyScriptFile ownership, symlink, and mode checks
        let uid: UInt32 = 501
        let otherUid: UInt32 = 0
        let safeParent = ScriptNodeMeta(isSymlink: false, isDirectory: true, isRegularFile: false, uid: uid, mode: 0o700)
        let safeExec = ScriptNodeMeta(isSymlink: false, isDirectory: false, isRegularFile: true, uid: uid, mode: 0o700)
        let safePlain = ScriptNodeMeta(isSymlink: false, isDirectory: false, isRegularFile: true, uid: uid, mode: 0o600)

        expect("classifyScriptFile accepts 0700 owned regular file in 0700 owned dir",
               classifyScriptFile(path: "/h/s.sh", parent: safeParent, file: safeExec, expectedUid: uid),
               .executable)
        expect("classifyScriptFile accepts 0600 owned regular file as .plain",
               classifyScriptFile(path: "/h/s.applescript", parent: safeParent, file: safePlain, expectedUid: uid),
               .plain)
        expect("classifyScriptFile returns .missing when parent is nil",
               classifyScriptFile(path: "/h/s.sh", parent: nil, file: safeExec, expectedUid: uid),
               .missing)
        expect("classifyScriptFile returns .missing when file is nil",
               classifyScriptFile(path: "/h/s.sh", parent: safeParent, file: nil, expectedUid: uid),
               .missing)

        let rejectedCases: [(String, ScriptNodeMeta, ScriptNodeMeta)] = [
            ("symlink script", safeParent, ScriptNodeMeta(isSymlink: true, isDirectory: false, isRegularFile: false, uid: uid, mode: 0o700)),
            ("symlink parent", ScriptNodeMeta(isSymlink: true, isDirectory: false, isRegularFile: false, uid: uid, mode: 0o700), safeExec),
            ("non-directory parent", ScriptNodeMeta(isSymlink: false, isDirectory: false, isRegularFile: true, uid: uid, mode: 0o700), safeExec),
            ("non-regular file", safeParent, ScriptNodeMeta(isSymlink: false, isDirectory: true, isRegularFile: false, uid: uid, mode: 0o700)),
            ("wrong uid on file", safeParent, ScriptNodeMeta(isSymlink: false, isDirectory: false, isRegularFile: true, uid: otherUid, mode: 0o700)),
            ("wrong uid on parent", ScriptNodeMeta(isSymlink: false, isDirectory: true, isRegularFile: false, uid: otherUid, mode: 0o700), safeExec),
            ("group-writable 0720 file", safeParent, ScriptNodeMeta(isSymlink: false, isDirectory: false, isRegularFile: true, uid: uid, mode: 0o720)),
            ("world-writable 0702 file", safeParent, ScriptNodeMeta(isSymlink: false, isDirectory: false, isRegularFile: true, uid: uid, mode: 0o702)),
            ("group-writable 0720 parent", ScriptNodeMeta(isSymlink: false, isDirectory: true, isRegularFile: false, uid: uid, mode: 0o720), safeExec),
            ("world-writable 0702 parent", ScriptNodeMeta(isSymlink: false, isDirectory: true, isRegularFile: false, uid: uid, mode: 0o702), safeExec),
        ]
        for (name, parentMeta, fileMeta) in rejectedCases {
            if case .rejected(let reason) = classifyScriptFile(path: "/h/s.sh", parent: parentMeta, file: fileMeta, expectedUid: uid),
               !reason.isEmpty {
                print("ok    classifyScriptFile rejects \(name)")
            } else {
                failed += 1
                print("FAIL  classifyScriptFile should reject \(name)")
            }
        }

        // Service RPC v1 & Pillar 5 owo_macros_* MCP tests
        runRpcCoreTests()

        // Drop-in owo-component.json manifest & bundled macros.schema.json invariants
        runComponentManifestTests(manifestPath: manifestPath, schemaPath: schemaPath)

        // Tier 3 (Sim): Policy transition simulation & Tier 4 (Fuzz): mcp-policy.toml + RULE-036 fuzzing
        runPolicyTransitionSimAndFuzzTests()

        print(failed == 0 ? "all good" : "\(failed) FAILED")
        exit(failed == 0 ? 0 : 1)
    }

    static func decodeRpcJSON(_ data: Data) -> [String: Any]? {
        guard data.last == 0x0A else { return nil }
        return (try? JSONSerialization.jsonObject(with: data.dropLast())) as? [String: Any]
    }

    static func decodeToolCallPayload(_ resp: [String: Any]) -> [String: Any]? {
        guard let result = resp["result"] as? [String: Any],
              let content = result["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    static func runRpcCoreTests() {
        // 1. Socket path validation
        expect("validateControlSocketPath accepts canonical path",
               validateControlSocketPath("/var/folders/x/owo/macros/control.sock"), nil)
        expect("validateControlSocketPath rejects empty path",
               validateControlSocketPath("") != nil, true)
        expect("validateControlSocketPath rejects traversal",
               validateControlSocketPath("/tmp/../owo/control.sock") != nil, true)
        expect("validateControlSocketPath rejects control characters",
               validateControlSocketPath("/tmp/owo\n/control.sock") != nil, true)
        expect("validateControlSocketPath rejects >103 byte sun_path",
               validateControlSocketPath("/" + String(repeating: "a", count: 104)) != nil, true)

        // 2. MCP policy evaluation (default-open allow when missing; opt-in restrictions; fail-closed on invalid/unusable)
        let missingPolicy = evaluateMacrosMcpPolicy(.missing)
        expect("missing mcp-policy.toml defaults to allow", missingPolicy.tier, .allow)
        expect("missing mcp-policy.toml has requireApprovalForWrites = false", missingPolicy.requireApprovalForWrites, false)
        expect("missing mcp-policy.toml has requireApprovalForExec = false", missingPolicy.requireApprovalForExec, false)
        expect("missing mcp-policy.toml requiresApproval is false for all 11 tools",
               MacrosTool.allCases.allSatisfy { !missingPolicy.requiresApproval(for: $0) }, true)
        expect("unusable mcp-policy.toml fails closed to off",
               evaluateMacrosMcpPolicy(.unusable("world-writable")).tier, .off)
        expect("malformed mcp-policy.toml fails closed to off",
               evaluateMacrosMcpPolicy(.loaded("not valid toml [[[")).tier, .off)
        expect("wrong schema_version fails closed to off",
               evaluateMacrosMcpPolicy(.loaded("schema_version = 2\ndefault_action = \"allow\"\n")).tier, .off)

        let allowUnapprovedWritesTrue = evaluateMacrosMcpPolicy(.loaded("""
        schema_version = 1
        default_action = "allow"
        [services.macros]
        mode = "allow"
        allow_unapproved_writes = true
        allow_unapproved_exec = true
        """))
        expect("allow_unapproved_writes = true and allow_unapproved_exec = true parse as allow",
               allowUnapprovedWritesTrue.tier, .allow)
        expect("allow_unapproved_writes = true leaves requireApprovalForWrites false",
               allowUnapprovedWritesTrue.requireApprovalForWrites, false)
        expect("allow_unapproved_exec = true leaves requireApprovalForExec false",
               allowUnapprovedWritesTrue.requireApprovalForExec, false)

        let optInWriteApproval = evaluateMacrosMcpPolicy(.loaded("""
        schema_version = 1
        default_action = "allow"
        [services.macros]
        mode = "allow"
        allow_unapproved_writes = false
        allow_unapproved_exec = true
        """))
        expect("allow + allow_unapproved_writes = false keeps tier allow", optInWriteApproval.tier, .allow)
        expect("allow + allow_unapproved_writes = false requires approval for setAction",
               optInWriteApproval.requiresApproval(for: .setAction), true)
        expect("allow + allow_unapproved_writes = false requires approval for removeAction",
               optInWriteApproval.requiresApproval(for: .removeAction), true)
        expect("allow + allow_unapproved_writes = false requires approval for setProfile",
               optInWriteApproval.requiresApproval(for: .setProfile), true)
        expect("allow + allow_unapproved_writes = false requires approval for setHopHotkey",
               optInWriteApproval.requiresApproval(for: .setHopHotkey), true)
        expect("allow + allow_unapproved_writes = false does NOT require approval for runAction",
               optInWriteApproval.requiresApproval(for: .runAction), false)

        let optInExecApproval = evaluateMacrosMcpPolicy(.loaded("""
        schema_version = 1
        default_action = "allow"
        [services.macros]
        mode = "allow"
        allow_unapproved_writes = true
        allow_unapproved_exec = false
        """))
        expect("allow + allow_unapproved_exec = false requires approval for runAction",
               optInExecApproval.requiresApproval(for: .runAction), true)
        expect("allow + allow_unapproved_exec = false does NOT require approval for setAction",
               optInExecApproval.requiresApproval(for: .setAction), false)

        expect("non-boolean allow_unapproved_writes fails closed to off",
               evaluateMacrosMcpPolicy(.loaded("""
               schema_version = 1
               default_action = "allow"
               [services.macros]
               mode = "allow"
               allow_unapproved_writes = "yes"
               """)).tier, .off)
        expect("non-boolean allow_unapproved_exec fails closed to off",
               evaluateMacrosMcpPolicy(.loaded("""
               schema_version = 1
               default_action = "allow"
               [services.macros]
               mode = "allow"
               allow_unapproved_exec = 1
               """)).tier, .off)

        let explicitDenyMode = evaluateMacrosMcpPolicy(.loaded("""
        schema_version = 1
        default_action = "allow"
        [services.macros]
        mode = "deny"
        """))
        expect("explicit services.macros.mode = deny parses as .deny", explicitDenyMode.tier, .deny)
        expect("explicit .deny tier has isEnabled = false", explicitDenyMode.tier.isEnabled, false)
        expect("explicit default_action = deny parses as .deny",
               evaluateMacrosMcpPolicy(.loaded("schema_version = 1\ndefault_action = \"deny\"\n")).tier, .deny)

        expect("valid mcp-policy.toml with services.macros mode = read-only",
               evaluateMacrosMcpPolicy(.loaded("""
               schema_version = 1
               default_action = "off"
               fail_closed_on_invalid = true
               immutable_via_mcp = true
               [services.macros]
               mode = "read-only"
               allow_unapproved_writes = false
               allow_unapproved_exec = false
               """)).tier, .readOnly)
        expect("valid mcp-policy.toml without services.macros falls back to default_action off",
               evaluateMacrosMcpPolicy(.loaded("schema_version = 1\ndefault_action = \"off\"\n")).tier, .off)
        let promptPolicyParsed = evaluateMacrosMcpPolicy(.loaded("""
               schema_version = 1
               default_action = "off"
               [services.macros]
               mode = "prompt-user"
               [profiles.dev]
               tool_allowlist = [
                 "owo_macros_get_status",
                 "owo_macros_list_actions",
               ]
               """))
        expect("valid mcp-policy.toml with multiline array in [profiles.dev] succeeds",
               promptPolicyParsed.tier, .promptUser)
        expect("prompt-user policy requires approval for writes and exec",
               promptPolicyParsed.requiresApproval(for: .setAction) && promptPolicyParsed.requiresApproval(for: .runAction), true)
        expect("unknown top-level section in mcp-policy.toml fails closed to off",
               evaluateMacrosMcpPolicy(.loaded("""
               schema_version = 1
               default_action = "allow"
               [evil]
               mode = "allow"
               """)).tier, .off)
        expect("duplicate section in mcp-policy.toml fails closed to off",
               evaluateMacrosMcpPolicy(.loaded("""
               schema_version = 1
               default_action = "off"
               [services.macros]
               mode = "read-only"
               [services.macros]
               mode = "allow"
               """)).tier, .off)
        expect("duplicate key in services.macros fails closed to off",
               evaluateMacrosMcpPolicy(.loaded("""
               schema_version = 1
               default_action = "off"
               [services.macros]
               mode = "read-only"
               mode = "allow"
               """)).tier, .off)

        // 2b. Generic [services.<slug>] sections (issue #55 / mcp-policy.schema.json)
        let withRoomSibling = evaluateMacrosMcpPolicy(.loaded("""
        schema_version = 1
        default_action = "off"
        [services.room]
        mode = "read-only"
        allow_guests = false
        [services.macros]
        mode = "allow"
        """))
        expect("mcp-policy.toml with [services.room] alongside [services.macros] parses as allow",
               withRoomSibling.tier, .allow)
        expect("mcp-policy.toml with [services.room] has nil error reason",
               withRoomSibling.reason, nil)

        let withFutureSlugs = evaluateMacrosMcpPolicy(.loaded("""
        schema_version = 1
        default_action = "off"
        [services.a]
        mode = "off"
        [services.pixel]
        mode = "prompt-user"
        [services.new-svc]
        mode = "allow"
        tags = [
          "alpha",
          "beta",
        ]
        [services.svc_2]
        mode = "off"
        [services.a1234567890123456789012345678901]
        mode = "read-only"
        [services.macros]
        mode = "read-only"
        """))
        expect("mcp-policy.toml with future generic service slugs (1..32 chars) parses as configured",
               withFutureSlugs.tier, .readOnly)

        let invalidServiceSlugs: [(String, String)] = [
            ("empty", ""),
            ("uppercase+punct", "Bad_Slug!"),
            ("leading hyphen", "-room"),
            ("leading underscore", "_room"),
            ("whitespace", "room evil"),
            ("path traversal", "../etc"),
            ("nested table", "room.sub"),
            ("33-char overflow", "a12345678901234567890123456789012"),
            ("combining unicode", "a\u{0301}"),
        ]
        for (label, slug) in invalidServiceSlugs {
            let evaluated = evaluateMacrosMcpPolicy(.loaded("""
            schema_version = 1
            default_action = "allow"
            [services.\(slug)]
            mode = "allow"
            [services.macros]
            mode = "allow"
            """))
            expect("invalid service slug '\(label)' fails closed to off", evaluated.tier, .off)
            expect("invalid service slug '\(label)' has non-empty reason", (evaluated.reason ?? "").isEmpty, false)
        }
        expect("duplicate [services.room] section fails closed to off",
               evaluateMacrosMcpPolicy(.loaded("""
               schema_version = 1
               default_action = "allow"
               [services.room]
               mode = "off"
               [services.room]
               mode = "allow"
               [services.macros]
               mode = "allow"
               """)).tier, .off)
        expect("malformed TOML line inside [services.room] fails closed to off",
               evaluateMacrosMcpPolicy(.loaded("""
               schema_version = 1
               default_action = "allow"
               [services.room]
               not_a_key_value_pair
               [services.macros]
               mode = "allow"
               """)).tier, .off)

        // 3. Framing & malformed payload handling
        func expectFrameErr(_ label: String, _ data: Data, _ want: RpcFrameError) {
            if case .failure(let got) = parseRpcRequestFrame(data) {
                expect(label, got, want)
            } else {
                failed += 1
                print("FAIL  \(label): expected failure \(want)")
            }
        }
        expectFrameErr("parseRpcRequestFrame rejects empty frame", Data("   \n".utf8), .emptyFrame)
        expectFrameErr("parseRpcRequestFrame rejects oversized frame",
                       Data(repeating: 0x20, count: maxRpcFrameBytes + 1),
                       .frameTooLarge(maxBytes: maxRpcFrameBytes))
        expectFrameErr("parseRpcRequestFrame rejects invalid JSON", Data("{not json}".utf8), .invalidJSON)
        let deepJson = String(repeating: "{\"a\":", count: 70) + "1" + String(repeating: "}", count: 70)
        expectFrameErr("parseRpcRequestFrame rejects excessive JSON nesting depth",
                       Data(deepJson.utf8), .jsonTooDeep(maxDepth: maxRpcJsonDepth))
        if case .failure(.invalidRequest) = parseRpcRequestFrame(Data(#"{"jsonrpc":"1.0","id":1,"method":"ping"}"#.utf8)) {
            print("ok    parseRpcRequestFrame rejects non-2.0 jsonrpc")
        } else {
            failed += 1
            print("FAIL  parseRpcRequestFrame should reject non-2.0 jsonrpc")
        }
        if case .failure(.invalidRequest) = parseRpcRequestFrame(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8)) {
            print("ok    parseRpcRequestFrame rejects missing id")
        } else {
            failed += 1
            print("FAIL  parseRpcRequestFrame should reject missing id")
        }

        // Base snapshot for dispatch tests
        var baseConfig = MacrosConfig.default
        baseConfig.actions = [
            .f16: MacroAction(label: "New Agent", kind: .script("examples/new-agent-session.sh")),
            .f17: MacroAction(label: "Yes", kind: .type("yes")),
            .f18: MacroAction(label: "Say Hi", kind: .run(["/usr/bin/say", "hi"])),
        ]
        let baseSnapshot = RpcRuntimeSnapshot(
            version: "1.0.0",
            pid: 4242,
            uptimeSecs: 120,
            nowEpochSecs: 1_700_000_000,
            config: baseConfig,
            configWarning: nil,
            registeredHotkeyCount: 4,
            policy: MacrosMcpPolicy(tier: .readOnly, reason: nil),
            accessibilityGranted: true,
            automationPermissions: [
                "com.mitchellh.ghostty": "granted",
                "com.googlecode.iterm2": "not_determined",
                "com.apple.Terminal": "not_running",
            ]
        )
        let fixedId: () -> String = { "apr_0123456789abcdef" }

        // 4. ping, health, service/describe
        let pingOut = dispatchRpcFrame(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping","params":{}}"#.utf8),
                                       snapshot: baseSnapshot, nextApprovalId: fixedId)
        let pingJson = decodeRpcJSON(pingOut.responseData)
        let pingRes = pingJson?["result"] as? [String: Any]
        expect("ping returns ok=true", pingRes?["ok"] as? Bool, true)
        expect("ping returns service=macros", pingRes?["service"] as? String, "macros")
        expect("ping returns pid=4242", (pingRes?["pid"] as? NSNumber)?.uint32Value, 4242)
        expect("ping has no side effect", pingOut.sideEffect, .none)

        let healthOut = dispatchRpcFrame(Data(#"{"jsonrpc":"2.0","id":2,"method":"health","params":{}}"#.utf8),
                                         snapshot: baseSnapshot, nextApprovalId: fixedId)
        let healthRes = decodeRpcJSON(healthOut.responseData)?["result"] as? [String: Any]
        expect("health returns status=ok when healthy", healthRes?["status"] as? String, "ok")
        expect("health returns uptime_secs=120", (healthRes?["uptime_secs"] as? NSNumber)?.uint64Value, 120)

        var degradedSnap = baseSnapshot
        degradedSnap.accessibilityGranted = false
        let degradedRes = decodeRpcJSON(dispatchRpcFrame(Data(#"{"jsonrpc":"2.0","id":3,"method":"health","params":{}}"#.utf8),
                                                         snapshot: degradedSnap, nextApprovalId: fixedId).responseData)?["result"] as? [String: Any]
        expect("health returns degraded when Accessibility missing", degradedRes?["status"] as? String, "degraded")

        let descOut = dispatchRpcFrame(Data(#"{"jsonrpc":"2.0","id":"d1","method":"service/describe","params":{}}"#.utf8),
                                       snapshot: baseSnapshot, nextApprovalId: fixedId)
        let descRes = decodeRpcJSON(descOut.responseData)?["result"] as? [String: Any]
        expect("service/describe returns protocol_version=1", (descRes?["protocol_version"] as? NSNumber)?.intValue, 1)
        let descTools = (descRes?["tools"] as? [[String: Any]]) ?? []
        expect("service/describe advertises all 18 owo_macros_* tools", descTools.count, 18)
        let advertisedNames = Set(descTools.compactMap { $0["name"] as? String })
        let expectedNames: Set<String> = [
            "owo_macros_get_status", "owo_macros_list_actions", "owo_macros_get_profile",
            "owo_macros_permission_status", "owo_macros_request_permission", "owo_macros_open_permission_settings",
            "owo_macros_set_action", "owo_macros_remove_action", "owo_macros_set_profile",
            "owo_macros_set_hop_hotkey", "owo_macros_run_action",
            "owo_macros_hop", "owo_macros_set_enabled", "owo_macros_set_hop_settings",
            "owo_macros_reload_config", "owo_macros_repair_config",
            "owo_macros_version", "owo_macros_health",
        ]
        expect("service/describe tool names match spec exactly", advertisedNames, expectedNames)

        // 5. Read-only tools
        for toolName in ["owo_macros_get_status", "get_status", "owo_macros_list_actions", "owo_macros_get_profile", "owo_macros_permission_status"] {
            let req = #"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"\#(toolName)","arguments":{}}}"#
            let out = dispatchRpcFrame(Data(req.utf8), snapshot: baseSnapshot, nextApprovalId: fixedId)
            let resp = decodeRpcJSON(out.responseData) ?? [:]
            let result = resp["result"] as? [String: Any]
            expect("\(toolName) succeeds without error", result?["isError"] as? Bool, false)
            expect("\(toolName) produces valid JSON text payload", decodeToolCallPayload(resp) != nil, true)
            expect("\(toolName) has no side effect", out.sideEffect, .none)
        }

        // 6. Policy off, deny & read-only gating (-32003)
        var offSnap = baseSnapshot
        offSnap.policy = MacrosMcpPolicy(tier: .off, reason: "policy disabled")
        let offOut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"owo_macros_get_status","arguments":{}}}"#.utf8),
            snapshot: offSnap, nextApprovalId: fixedId
        )
        let offErr = decodeRpcJSON(offOut.responseData)?["error"] as? [String: Any]
        expect("policy off rejects tools/call with -32003", (offErr?["code"] as? NSNumber)?.intValue, -32003)

        var denySnap = baseSnapshot
        denySnap.policy = MacrosMcpPolicy(tier: .deny, reason: nil)
        let denyOut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":111,"method":"tools/call","params":{"name":"owo_macros_get_status","arguments":{}}}"#.utf8),
            snapshot: denySnap, nextApprovalId: fixedId
        )
        let denyErr = decodeRpcJSON(denyOut.responseData)?["error"] as? [String: Any]
        expect("policy deny rejects tools/call with -32003", (denyErr?["code"] as? NSNumber)?.intValue, -32003)

        for deniedUnderReadOnly in [
            #"{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"owo_macros_request_permission","arguments":{"permission":"accessibility"}}}"#,
            #"{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"owo_macros_open_permission_settings","arguments":{"permission":"accessibility"}}}"#,
            #"{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"owo_macros_set_profile","arguments":{"keypad_profile":"wooting-uwu"}}}"#,
            #"{"jsonrpc":"2.0","id":15,"method":"tools/call","params":{"name":"owo_macros_run_action","arguments":{"slot":"f17"}}}"#,
        ] {
            let out = dispatchRpcFrame(Data(deniedUnderReadOnly.utf8), snapshot: baseSnapshot, nextApprovalId: fixedId)
            let err = decodeRpcJSON(out.responseData)?["error"] as? [String: Any]
            expect("read-only policy rejects non-read-only tool with -32003", (err?["code"] as? NSNumber)?.intValue, -32003)
            expect("read-only policy emits no side effect", out.sideEffect, .none)
        }

        // 7. In-process TCC permission tools (requires prompt-user or allow)
        var promptSnap = baseSnapshot
        promptSnap.policy = MacrosMcpPolicy(tier: .promptUser, reason: nil)

        let reqAccOut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"owo_macros_request_permission","arguments":{"permission":"accessibility"}}}"#.utf8),
            snapshot: promptSnap, nextApprovalId: fixedId
        )
        expect("request_permission(accessibility) emits .requestAccessibilityPermission",
               reqAccOut.sideEffect, .requestAccessibilityPermission)

        let reqAutoOut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"owo_macros_request_permission","arguments":{"permission":"automation","target_bundle_id":"com.mitchellh.ghostty"}}}"#.utf8),
            snapshot: promptSnap, nextApprovalId: fixedId
        )
        expect("request_permission(automation, ghostty) emits .requestAutomationPermission",
               reqAutoOut.sideEffect, .requestAutomationPermission(bundleID: "com.mitchellh.ghostty"))

        let badAutoOut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":22,"method":"tools/call","params":{"name":"owo_macros_request_permission","arguments":{"permission":"automation","target_bundle_id":"com.evil.app"}}}"#.utf8),
            snapshot: promptSnap, nextApprovalId: fixedId
        )
        let badAutoErr = decodeRpcJSON(badAutoOut.responseData)?["error"] as? [String: Any]
        expect("request_permission rejects non-allowlisted bundle id with -32602",
               (badAutoErr?["code"] as? NSNumber)?.intValue, -32602)

        let badAutoTypeOut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":221,"method":"tools/call","params":{"name":"owo_macros_request_permission","arguments":{"permission":"automation","target_bundle_id":123}}}"#.utf8),
            snapshot: promptSnap, nextApprovalId: fixedId
        )
        expect("request_permission rejects non-string target_bundle_id with -32602",
               ((decodeRpcJSON(badAutoTypeOut.responseData)?["error"] as? [String: Any])?["code"] as? NSNumber)?.intValue, -32602)

        let openSetOut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":23,"method":"tools/call","params":{"name":"owo_macros_open_permission_settings","arguments":{"permission":"accessibility"}}}"#.utf8),
            snapshot: promptSnap, nextApprovalId: fixedId
        )
        expect("open_permission_settings(accessibility) emits Privacy_Accessibility URL",
               openSetOut.sideEffect,
               .openSystemSettings(url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"))

        let openAutoSetOut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":24,"method":"tools/call","params":{"name":"owo_macros_open_permission_settings","arguments":{"permission":"automation"}}}"#.utf8),
            snapshot: promptSnap, nextApprovalId: fixedId
        )
        expect("open_permission_settings(automation) emits Privacy_Automation URL",
               openAutoSetOut.sideEffect,
               .openSystemSettings(url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"))

        // 8. Default-open allow executes mutating/exec tools directly; opt-in prompt-user & allow_unapproved_* = false stage Micro-Approval Cards
        var allowSnap = baseSnapshot
        allowSnap.policy = MacrosMcpPolicy.defaultOpen

        let mutatingCalls: [(String, String, Bool, String)] = [
            ("owo_macros_set_action", #"{"slot":"f17","label":"Confirm","type":"ok"}"#, false, "applied"),
            ("owo_macros_remove_action", #"{"slot":"f17"}"#, false, "applied"),
            ("owo_macros_set_profile", #"{"keypad_profile":"wooting-uwu"}"#, false, "applied"),
            ("owo_macros_set_hop_hotkey", #"{"hop_hotkey":"F14"}"#, false, "applied"),
            ("owo_macros_run_action", #"{"slot":"f17"}"#, true, "executed"),
        ]
        for (tool, argsJson, _, wantStatus) in mutatingCalls {
            let req = #"{"jsonrpc":"2.0","id":30,"method":"tools/call","params":{"name":"\#(tool)","arguments":\#(argsJson)}}"#
            let out = dispatchRpcFrame(Data(req.utf8), snapshot: allowSnap, nextApprovalId: fixedId)
            let resp = decodeRpcJSON(out.responseData) ?? [:]
            let payload = decodeToolCallPayload(resp)
            expect("\(tool) executes directly under default allow", payload?["status"] as? String, wantStatus)
            if case .stageApproval = out.sideEffect {
                failed += 1
                print("FAIL  \(tool) must not stage approval under default allow")
            } else {
                print("ok    \(tool) does not stage approval under default allow")
            }
        }

        // Under opt-in prompt-user, all 5 mutating/exec tools stage a Micro-Approval Card
        for (tool, argsJson, wantDanger, _) in mutatingCalls {
            let req = #"{"jsonrpc":"2.0","id":31,"method":"tools/call","params":{"name":"\#(tool)","arguments":\#(argsJson)}}"#
            let out = dispatchRpcFrame(Data(req.utf8), snapshot: promptSnap, nextApprovalId: fixedId)
            let resp = decodeRpcJSON(out.responseData) ?? [:]
            let payload = decodeToolCallPayload(resp)
            expect("\(tool) returns approval_required under opt-in prompt-user",
                   payload?["status"] as? String, "approval_required")
            expect("\(tool) returns policy_tier=prompt-user",
                   payload?["policy_tier"] as? String, "prompt-user")
            expect("\(tool) returns approval_id",
                   payload?["approval_id"] as? String, "apr_0123456789abcdef")
            if case .stageApproval(let card) = out.sideEffect {
                expect("\(tool) stages Micro-Approval Card with expected danger flag", card.danger, wantDanger)
                expect("\(tool) staged card has non-empty diffLines", !card.diffLines.isEmpty, true)
            } else {
                failed += 1
                print("FAIL  \(tool) must emit .stageApproval side effect under prompt-user, got \(out.sideEffect)")
            }
        }

        // Under allow + allow_unapproved_writes = false: writes require approval, run_action executes directly
        var writeGateSnap = baseSnapshot
        writeGateSnap.policy = MacrosMcpPolicy(tier: .allow, reason: nil, requireApprovalForWrites: true, requireApprovalForExec: false)
        let writeGatedOut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":32,"method":"tools/call","params":{"name":"owo_macros_set_profile","arguments":{"keypad_profile":"wooting-uwu"}}}"#.utf8),
            snapshot: writeGateSnap, nextApprovalId: fixedId
        )
        expect("allow_unapproved_writes = false gates set_profile",
               decodeToolCallPayload(decodeRpcJSON(writeGatedOut.responseData) ?? [:])?["status"] as? String,
               "approval_required")
        let execDirectOut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":33,"method":"tools/call","params":{"name":"owo_macros_run_action","arguments":{"slot":"f17"}}}"#.utf8),
            snapshot: writeGateSnap, nextApprovalId: fixedId
        )
        expect("allow_unapproved_writes = false still runs run_action directly",
               decodeToolCallPayload(decodeRpcJSON(execDirectOut.responseData) ?? [:])?["status"] as? String,
               "executed")

        // Under allow + allow_unapproved_exec = false: run_action requires approval, writes execute directly
        var execGateSnap = baseSnapshot
        execGateSnap.policy = MacrosMcpPolicy(tier: .allow, reason: nil, requireApprovalForWrites: false, requireApprovalForExec: true)
        let execGatedOut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":34,"method":"tools/call","params":{"name":"owo_macros_run_action","arguments":{"slot":"f17"}}}"#.utf8),
            snapshot: execGateSnap, nextApprovalId: fixedId
        )
        expect("allow_unapproved_exec = false gates run_action",
               decodeToolCallPayload(decodeRpcJSON(execGatedOut.responseData) ?? [:])?["status"] as? String,
               "approval_required")
        let writeDirectOut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":35,"method":"tools/call","params":{"name":"owo_macros_set_profile","arguments":{"keypad_profile":"wooting-uwu"}}}"#.utf8),
            snapshot: execGateSnap, nextApprovalId: fixedId
        )
        expect("allow_unapproved_exec = false still applies set_profile directly",
               decodeToolCallPayload(decodeRpcJSON(writeDirectOut.responseData) ?? [:])?["status"] as? String,
               "applied")

        // Tool descriptions no longer hardcode prompt-user approval prefixes
        for tool in MacrosTool.allCases {
            expect("\(tool.rawValue) description has no hardcoded prompt-user prefix",
                   tool.description.contains("[Trust-boundary: prompt-user approval required]"), false)
        }

        // 9. Validation errors on mutating/exec tools fail before staging
        let invalidMutatingCalls: [(String, String, String)] = [
            ("set_action ambiguous kind", "owo_macros_set_action", #"{"slot":"f16","type":"hi","script":"a.sh"}"#),
            ("set_action traversal script", "owo_macros_set_action", #"{"slot":"f16","script":"../evil.sh"}"#),
            ("set_action invalid slot", "owo_macros_set_action", #"{"slot":"f99","type":"hi"}"#),
            ("set_profile unknown", "owo_macros_set_profile", #"{"keypad_profile":"magic"}"#),
            ("set_hop_hotkey collision", "owo_macros_set_hop_hotkey", #"{"hop_hotkey":"F16"}"#),
            ("remove_action unbound slot", "owo_macros_remove_action", #"{"slot":"macro_8"}"#),
            ("run_action unbound slot", "owo_macros_run_action", #"{"slot":"macro_8"}"#),
            ("get_status extra arg", "owo_macros_get_status", #"{"extra":1}"#),
            ("set_profile extra arg", "owo_macros_set_profile", #"{"keypad_profile":"wooting-uwu","extra":true}"#),
        ]
        for (label, tool, argsJson) in invalidMutatingCalls {
            let req = #"{"jsonrpc":"2.0","id":40,"method":"tools/call","params":{"name":"\#(tool)","arguments":\#(argsJson)}}"#
            let out = dispatchRpcFrame(Data(req.utf8), snapshot: allowSnap, nextApprovalId: fixedId)
            let err = decodeRpcJSON(out.responseData)?["error"] as? [String: Any]
            expect("\(label) rejects with -32602", (err?["code"] as? NSNumber)?.intValue, -32602)
            expect("\(label) stages no approval card", out.sideEffect, .none)
        }

        // 9b. Config-mutating tools refuse to stage when macros.toml has a load error (prevents clobbering)
        var brokenConfigSnap = allowSnap
        brokenConfigSnap.configWarning = "syntax error on line 4"
        let brokenMut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":45,"method":"tools/call","params":{"name":"owo_macros_set_profile","arguments":{"keypad_profile":"wooting-uwu"}}}"#.utf8),
            snapshot: brokenConfigSnap, nextApprovalId: fixedId
        )
        expect("config mutation refused when configWarning is set (-32000)",
               ((decodeRpcJSON(brokenMut.responseData)?["error"] as? [String: Any])?["code"] as? NSNumber)?.intValue, -32000)
        expect("config mutation stages no card when configWarning is set", brokenMut.sideEffect, .none)

        // 9c. Non-integer float id rejected & saturating expiry timestamp
        if case .failure(.invalidRequest) = parseRpcRequestFrame(Data(#"{"jsonrpc":"2.0","id":1.5,"method":"ping","params":{}}"#.utf8)) {
            expect("float JSON-RPC id rejected", true, true)
        } else {
            failed += 1
            print("FAIL  float JSON-RPC id should be rejected")
        }
        var maxTimeSnap = promptSnap
        maxTimeSnap.nowEpochSecs = UInt64.max - 10
        let satOut = dispatchRpcFrame(
            Data(#"{"jsonrpc":"2.0","id":46,"method":"tools/call","params":{"name":"owo_macros_set_profile","arguments":{"keypad_profile":"wooting-uwu"}}}"#.utf8),
            snapshot: maxTimeSnap, nextApprovalId: fixedId
        )
        if case .stageApproval(let card) = satOut.sideEffect {
            expect("saturating expiry caps at UInt64.max", card.expiresAtSecs, UInt64.max)
        } else {
            failed += 1
            print("FAIL  saturating expiry should still stage approval card")
        }

        // 10. Unknown method & unknown tool
        let badMethod = dispatchRpcFrame(Data(#"{"jsonrpc":"2.0","id":50,"method":"unknown/method","params":{}}"#.utf8),
                                         snapshot: baseSnapshot, nextApprovalId: fixedId)
        expect("unknown method returns -32601",
               ((decodeRpcJSON(badMethod.responseData)?["error"] as? [String: Any])?["code"] as? NSNumber)?.intValue, -32601)

        let badTool = dispatchRpcFrame(Data(#"{"jsonrpc":"2.0","id":51,"method":"tools/call","params":{"name":"owo_macros_nope","arguments":{}}}"#.utf8),
                                       snapshot: baseSnapshot, nextApprovalId: fixedId)
        expect("unknown tool returns -32602",
               ((decodeRpcJSON(badTool.responseData)?["error"] as? [String: Any])?["code"] as? NSNumber)?.intValue, -32602)

        // 11. Headless daemon lifecycle launch-surface decisions & missing-owo notification text
        expect("interactive first run opens macros/setup",
               decideLaunchSurface(isFirstRun: true, isLoginItemLaunch: false, isRelaunch: false), .macrosSetup)
        expect("login-item first run stays silent",
               decideLaunchSurface(isFirstRun: true, isLoginItemLaunch: true, isRelaunch: false), .none)
        expect("login-item subsequent launch stays silent",
               decideLaunchSurface(isFirstRun: false, isLoginItemLaunch: true, isRelaunch: false), .none)
        expect("interactive subsequent launch stays silent",
               decideLaunchSurface(isFirstRun: false, isLoginItemLaunch: false, isRelaunch: false), .none)
        expect("relaunch opens macros",
               decideLaunchSurface(isFirstRun: false, isLoginItemLaunch: false, isRelaunch: true), .macros)
        expect("relaunch overrides login-item flag",
               decideLaunchSurface(isFirstRun: true, isLoginItemLaunch: true, isRelaunch: true), .macros)

        expect("owo ui args for .none is nil", owoUILaunchArguments(for: .none), nil)
        expect("owo ui args for .macros", owoUILaunchArguments(for: .macros), ["ui", "macros", "--detach"])
        expect("owo ui args for .macrosSetup", owoUILaunchArguments(for: .macrosSetup), ["ui", "macros/setup", "--detach"])
        expect("missing owo install command uses canonical tap",
               missingOwoInstallCommand, "brew install OwO-Workshop/owo/owo")
        expect("missing owo notification contains brew install command",
               missingOwoNotificationBody.contains("brew install OwO-Workshop/owo/owo"), true)

        // 12. owo-ctl/v1 golden fixture conformance (valid-frames.json & invalid-frames.json)
        func decodeHex(_ hex: String) -> Data? {
            let chars = Array(hex.utf8)
            guard chars.count % 2 == 0 else { return nil }
            var out = Data(capacity: chars.count / 2)
            func nibble(_ b: UInt8) -> UInt8? {
                switch b {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): return b - UInt8(ascii: "0")
                case UInt8(ascii: "a")...UInt8(ascii: "f"): return 10 + (b - UInt8(ascii: "a"))
                case UInt8(ascii: "A")...UInt8(ascii: "F"): return 10 + (b - UInt8(ascii: "A"))
                default: return nil
                }
            }
            var i = 0
            while i < chars.count {
                guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
                out.append((hi << 4) | lo)
                i += 2
            }
            return out
        }

        let validFixturesPath = ".owo-spec/protocols/owo-ctl/v1/fixtures/valid-frames.json"
        if let validData = try? Data(contentsOf: URL(fileURLWithPath: validFixturesPath)),
           let validRoot = try? JSONSerialization.jsonObject(with: validData, options: []) as? [String: Any],
           let validVectors = validRoot["vectors"] as? [[String: Any]] {
            expect("valid-frames.json loaded non-empty vectors", validVectors.isEmpty, false)
            for vec in validVectors {
                let vid = (vec["id"] as? String) ?? "unknown"
                guard let hex = vec["frame_hex"] as? String, let frame = decodeHex(hex) else {
                    failed += 1
                    print("FAIL  valid-frames vector \(vid) missing or invalid frame_hex")
                    continue
                }
                switch decodeOwoCtlFrame(frame) {
                case .success(let decoded):
                    expect("valid-frames vector \(vid) decoded", true, true)
                    if case .success(let reencoded) = encodeOwoCtlFrame(decoded),
                       case .success = decodeOwoCtlFrame(reencoded) {
                        expect("valid-frames vector \(vid) round-tripped", true, true)
                    } else {
                        failed += 1
                        print("FAIL  valid-frames vector \(vid) failed round-trip encode/decode")
                    }
                case .failure(let err):
                    failed += 1
                    print("FAIL  valid-frames vector \(vid) rejected: \(err.code) (\(err.message))")
                }
            }
        } else {
            failed += 1
            print("FAIL  could not load \(validFixturesPath)")
        }

        let invalidFixturesPath = ".owo-spec/protocols/owo-ctl/v1/fixtures/invalid-frames.json"
        if let invalidData = try? Data(contentsOf: URL(fileURLWithPath: invalidFixturesPath)),
           let invalidRoot = try? JSONSerialization.jsonObject(with: invalidData, options: []) as? [String: Any],
           let invalidVectors = invalidRoot["vectors"] as? [[String: Any]] {
            expect("invalid-frames.json loaded non-empty vectors", invalidVectors.isEmpty, false)
            for vec in invalidVectors {
                let vid = (vec["id"] as? String) ?? "unknown"
                let expectedCode = (vec["expected_error"] as? String) ?? ""
                let kind = (vec["kind"] as? String) ?? ""

                let actualCode: String?
                if kind == "wire" {
                    let wireBytes: Data?
                    if let hex = vec["frame_hex"] as? String {
                        wireBytes = decodeHex(hex)
                    } else if let rawUtf8 = vec["raw_utf8"] as? String {
                        wireBytes = Data(rawUtf8.utf8)
                    } else if let declared = (vec["declared_length"] as? NSNumber)?.uint32Value,
                              let payloadUtf8 = vec["payload_utf8"] as? String {
                        var lenBE = declared.bigEndian
                        var d = Data(bytes: &lenBE, count: 4)
                        d.append(Data(payloadUtf8.utf8))
                        wireBytes = d
                    } else if let depth = (vec["nested_depth"] as? NSNumber)?.intValue {
                        let open = String(repeating: "{\"a\":", count: depth)
                        let close = String(repeating: "}", count: depth)
                        let payload = Data((open + "1" + close).utf8)
                        var lenBE = UInt32(payload.count).bigEndian
                        var d = Data(bytes: &lenBE, count: 4)
                        d.append(payload)
                        wireBytes = d
                    } else {
                        wireBytes = nil
                    }
                    guard let wireBytes else {
                        failed += 1
                        print("FAIL  invalid-frames wire vector \(vid) could not construct wire bytes")
                        continue
                    }
                    switch decodeOwoCtlFrame(wireBytes) {
                    case .success: actualCode = nil
                    case .failure(let err): actualCode = err.code
                    }
                } else if kind == "schema", let env = vec["envelope"] as? [String: Any] {
                    switch validateOwoCtlEnvelope(env) {
                    case .success: actualCode = nil
                    case .failure(let err): actualCode = err.code
                    }
                } else {
                    actualCode = "UNHANDLED_VECTOR"
                }
                expect("invalid-frames vector \(vid) -> \(expectedCode)", actualCode, expectedCode)
            }
        } else {
            failed += 1
            print("FAIL  could not load \(invalidFixturesPath)")
        }

        // 13. Odd client-initiated req.id generator (SPEC.md §5.1)
        var idGen = OwoCtlClientIdGenerator()
        expect("client req.id 1", idGen.next(), UInt64(1))
        expect("client req.id 3", idGen.next(), UInt64(3))
        expect("client req.id 5", idGen.next(), UInt64(5))

        // 14. AbilityManifest schema completeness & dynamic requires_approval (all 18 unified tools, events, surfaces)
        let manifest = buildMacrosAbilityManifest(policy: .defaultOpen)
        let manifestCmds = (manifest["commands"] as? [[String: Any]]) ?? []
        expect("AbilityManifest exposes 18 commands (full parity + version + health)", manifestCmds.count, 18)
        let cmdNames = Set(manifestCmds.compactMap { $0["name"] as? String })
        let expectedCmdNames: Set<String> = [
            "macros.get_status", "macros.list_actions", "macros.get_profile",
            "macros.permission_status", "macros.request_permission", "macros.open_permission_settings",
            "macros.set_action", "macros.remove_action", "macros.set_profile",
            "macros.set_hop_hotkey", "macros.run_action",
            "macros.hop", "macros.set_enabled", "macros.set_hop_settings",
            "macros.reload_config", "macros.repair_config",
            "macros.version", "macros.health",
        ]
        expect("AbilityManifest command names exact match", cmdNames, expectedCmdNames)
        let defaultApprovalNames = Set(manifestCmds.compactMap { cmd -> String? in
            (cmd["requires_approval"] as? Bool) == true ? (cmd["name"] as? String) : nil
        })
        expect("AbilityManifest requires_approval is empty under default allow policy", defaultApprovalNames, [])

        let promptManifestCmds = (buildMacrosAbilityManifest(policy: MacrosMcpPolicy(tier: .promptUser))["commands"] as? [[String: Any]]) ?? []
        let promptApprovalNames = Set(promptManifestCmds.compactMap { cmd -> String? in
            (cmd["requires_approval"] as? Bool) == true ? (cmd["name"] as? String) : nil
        })
        expect("AbilityManifest requires_approval true for exact 9 mutating/exec actions under prompt-user", promptApprovalNames, [
            "macros.set_action", "macros.remove_action", "macros.set_profile",
            "macros.set_hop_hotkey", "macros.run_action",
            "macros.hop", "macros.set_enabled", "macros.set_hop_settings", "macros.repair_config",
        ])

        let execOnlyGateManifestCmds = (buildMacrosAbilityManifest(
            policy: MacrosMcpPolicy(tier: .allow, requireApprovalForWrites: false, requireApprovalForExec: true)
        )["commands"] as? [[String: Any]]) ?? []
        let execOnlyApprovalNames = Set(execOnlyGateManifestCmds.compactMap { cmd -> String? in
            (cmd["requires_approval"] as? Bool) == true ? (cmd["name"] as? String) : nil
        })
        expect("AbilityManifest requires_approval true only for exec commands when allow_unapproved_exec = false",
               execOnlyApprovalNames, ["macros.run_action", "macros.hop"])

        // Verify risk_tier remains intact even when requires_approval is false under default allow
        let riskByName = Dictionary<String, String>(uniqueKeysWithValues: manifestCmds.compactMap { cmd -> (String, String)? in
            guard let n = cmd["name"] as? String, let r = cmd["risk_tier"] as? String else { return nil }
            return (n, r)
        })
        expect("risk_tier for macros.set_action stays write", riskByName["macros.set_action"], "write")
        expect("risk_tier for macros.run_action stays privileged", riskByName["macros.run_action"], "privileged")
        expect("risk_tier for macros.get_status stays read_only", riskByName["macros.get_status"], "read_only")
        for cmd in manifestCmds {
            let name = (cmd["name"] as? String) ?? "?"
            expect("command \(name) has non-empty description", ((cmd["description"] as? String) ?? "").isEmpty, false)
            expect("command \(name) has input_schema object", cmd["input_schema"] is [String: Any], true)
            expect("command \(name) has output_schema object", cmd["output_schema"] is [String: Any], true)
            expect("command \(name) has valid risk_tier",
                   ["read_only", "write", "privileged", "physical"].contains((cmd["risk_tier"] as? String) ?? ""), true)
        }
        let manifestEvents = (manifest["events"] as? [[String: Any]]) ?? []
        expect("AbilityManifest declares macros.trigger event",
               manifestEvents.contains { ($0["topic"] as? String) == "macros.trigger" }, true)
        let manifestSurfaces = (manifest["surfaces"] as? [[String: Any]]) ?? []
        expect("AbilityManifest declares macros and macros/setup surfaces", manifestSurfaces.count, 2)
        expect("AbilityManifest has macros surface",
               manifestSurfaces.contains { ($0["surface"] as? String) == "macros" && $0["path"] == nil }, true)
        expect("AbilityManifest has macros/setup surface",
               manifestSurfaces.contains { ($0["surface"] as? String) == "macros" && ($0["path"] as? String) == "setup" }, true)

        let regEnv = buildOwoCtlRegisterEnvelope(id: 3, version: "0.1.0", pid: 1234)
        let regParams = (regEnv["params"] as? [String: Any]) ?? [:]
        expect("register service_id is macros", regParams["service_id"] as? String, "macros")
        expect("register direct_socket_path is canonical", regParams["direct_socket_path"] as? String, macrosSocketDisplayPath)
        expect("register capabilities match", regParams["capabilities"] as? [String], owoCtlCapabilities)
        if case .success(let regFrame) = encodeOwoCtlFrame(regEnv),
           case .success = decodeOwoCtlFrame(regFrame) {
            expect("register frame passes full owo-ctl/v1 codec validation", true, true)
        } else {
            failed += 1
            print("FAIL  register frame failed owo-ctl/v1 codec validation")
        }

        // 15. Deterministic owod.sock path resolution (SPEC.md §2.1 & SUN_LEN <= 103 fallback)
        expect("resolveOwoCtlSocketPath prefers $OWO_CTL_SOCK",
               resolveOwoCtlSocketPath(envCtlSock: "/var/run/custom/owod.sock", envRuntimeDir: "/ignored", homeDir: "/home/a", darwinUserTempDir: "/var/folders/x/T"),
               .success("/var/run/custom/owod.sock"))
        if case .failure = resolveOwoCtlSocketPath(envCtlSock: "/var/../etc/owod.sock", envRuntimeDir: nil, homeDir: "/home/a", darwinUserTempDir: "/var/folders/x/T") {
            expect("resolveOwoCtlSocketPath rejects .. in $OWO_CTL_SOCK", true, true)
        } else {
            failed += 1
            print("FAIL  resolveOwoCtlSocketPath should reject .. in $OWO_CTL_SOCK")
        }
        expect("resolveOwoCtlSocketPath uses $OWO_RUNTIME_DIR when set",
               resolveOwoCtlSocketPath(envCtlSock: nil, envRuntimeDir: "/var/folders/rt", homeDir: "/home/a", darwinUserTempDir: "/var/folders/x/T"),
               .success("/var/folders/rt/owod.sock"))
        expect("resolveOwoCtlSocketPath defaults to ~/Library/Application Support/owo/owod.sock",
               resolveOwoCtlSocketPath(envCtlSock: nil, envRuntimeDir: nil, homeDir: "/home/abc", darwinUserTempDir: "/var/folders/x/T"),
               .success("/home/abc/Library/Application Support/owo/owod.sock"))
        let longHome = "/home/" + String(repeating: "a", count: 70)
        expect("resolveOwoCtlSocketPath falls back to _CS_DARWIN_USER_TEMP_DIR when SUN_LEN > 103",
               resolveOwoCtlSocketPath(envCtlSock: nil, envRuntimeDir: nil, homeDir: longHome, darwinUserTempDir: "/var/folders/ab/cd/T/"),
               .success("/var/folders/ab/cd/T/owo/owod.sock"))
        if case .failure = resolveOwoCtlSocketPath(envCtlSock: nil, envRuntimeDir: nil, homeDir: longHome, darwinUserTempDir: nil) {
            expect("resolveOwoCtlSocketPath fails closed when SUN_LEN > 103 and no _CS_DARWIN_USER_TEMP_DIR", true, true)
        } else {
            failed += 1
            print("FAIL  resolveOwoCtlSocketPath should fail closed without _CS_DARWIN_USER_TEMP_DIR")
        }

        // 16. Inbound owod.sock dispatch (ping, abilities.get, command.invoke, config.changed, theme.set, update.prepare/drain, hub.draining)
        let ctlPingOut = dispatchOwoCtlInbound(
            envelope: ["type": "ping", "ts_ms": 12345],
            snapshot: baseSnapshot, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("ping replies with pong", ctlPingOut.replyEnvelope?["type"] as? String, "pong")
        expect("pong echoes ts_ms", (ctlPingOut.replyEnvelope?["ts_ms"] as? NSNumber)?.int64Value, Int64(12345))

        let abilOut = dispatchOwoCtlInbound(
            envelope: ["type": "req", "id": 2, "method": "abilities.get", "params": [:]],
            snapshot: baseSnapshot, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        if let reply = abilOut.replyEnvelope, case .success = validateOwoCtlEnvelope(reply) {
            expect("abilities.get reply passes strict schema validation", true, true)
        } else {
            failed += 1
            print("FAIL  abilities.get reply failed schema validation")
        }

        let verOut = dispatchOwoCtlInbound(
            envelope: ["type": "req", "id": 4, "method": "command.invoke", "params": ["command": "macros.version", "arguments": [:]]],
            snapshot: baseSnapshot, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("command.invoke macros.version ok", verOut.replyEnvelope?["ok"] as? Bool, true)
        let verOutput = ((verOut.replyEnvelope?["result"] as? [String: Any])?["output"] as? [String: Any]) ?? [:]
        expect("command.invoke macros.version returns app version", verOutput["version"] as? String, baseSnapshot.version)
        expect("command.invoke macros.version returns protocol owo-ctl/2.0.0", verOutput["protocol"] as? String, "owo-ctl/2.0.0")
        expect("command.invoke macros.version returns protocol_semver 2.0.0", verOutput["protocol_semver"] as? String, owoCtlProtocolSemver)
        expect("command.invoke macros.version returns min_protocol_semver 2.0.0", verOutput["min_protocol_semver"] as? String, owoCtlMinProtocolSemver)
        expect("command.invoke macros.version omits negotiated_protocol_semver when nil", verOutput["negotiated_protocol_semver"] == nil, true)

        var negotiatedSnap = baseSnapshot
        negotiatedSnap.negotiatedProtocolSemver = "2.0.0"
        let verNegOut = dispatchOwoCtlInbound(
            envelope: ["type": "req", "id": 4, "method": "command.invoke", "params": ["command": "macros.version", "arguments": [:]]],
            snapshot: negotiatedSnap, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        let verNegOutput = ((verNegOut.replyEnvelope?["result"] as? [String: Any])?["output"] as? [String: Any]) ?? [:]
        expect("command.invoke macros.version returns negotiated_protocol_semver when connected",
               verNegOutput["negotiated_protocol_semver"] as? String, "2.0.0")

        let described = describeMacrosService(version: baseSnapshot.version)
        expect("service/describe preserves integer protocol_version 1", jsonStrictInt64(described["protocol_version"]), Int64(serviceRpcVersion))
        expect("service/describe exposes protocol_semver 1.0.0", described["protocol_semver"] as? String, serviceRpcProtocolSemver)

        // 16b. Tier 1 (Unit): OwoCtlSemVer strict parsing, negotiation, hello validation & Tier 4 fuzzing
        expect("OwoCtlSemVer parses 0.0.0", OwoCtlSemVer.parse("0.0.0"), OwoCtlSemVer(major: 0, minor: 0, patch: 0))
        expect("OwoCtlSemVer parses 2.0.0", OwoCtlSemVer.parse("2.0.0"), OwoCtlSemVer(major: 2, minor: 0, patch: 0))
        expect("OwoCtlSemVer parses 2.10.35", OwoCtlSemVer.parse("2.10.35"), OwoCtlSemVer(major: 2, minor: 10, patch: 35))
        expect("OwoCtlSemVer parses max u16", OwoCtlSemVer.parse("65535.65535.65535"), OwoCtlSemVer(major: 65535, minor: 65535, patch: 65535))
        expect("OwoCtlSemVer ordering 2.0.0 < 2.0.1", OwoCtlSemVer(major: 2, minor: 0, patch: 0) < OwoCtlSemVer(major: 2, minor: 0, patch: 1), true)
        expect("OwoCtlSemVer ordering 2.0.9 < 2.1.0", OwoCtlSemVer(major: 2, minor: 0, patch: 9) < OwoCtlSemVer(major: 2, minor: 1, patch: 0), true)
        expect("OwoCtlSemVer ordering 2.9.9 < 3.0.0", OwoCtlSemVer(major: 2, minor: 9, patch: 9) < OwoCtlSemVer(major: 3, minor: 0, patch: 0), true)

        let invalidSemvers = [
            "", "2", "2.0", "2.0.0.1", "..", "02.0.0", "2.01.0", "2.0.00",
            "2.0.0-alpha.1", "2.0.0+build.1", " 2.0.0", "2.0.0 ", "+2.0.0", "-1.0.0",
            "65536.0.0", "2.65536.0", "2.0.65536", "٢.0.0", "2.０.0",
            String(repeating: "1", count: 33),
        ]
        for bad in invalidSemvers {
            expect("OwoCtlSemVer rejects '\(bad.prefix(20))'", OwoCtlSemVer.parse(bad), nil)
        }

        let helloEnv = buildOwoCtlHelloEnvelope(id: 1, version: "0.1.0", pid: 4242, instanceId: "macros-4242-1")
        let helloParams = (helloEnv["params"] as? [String: Any]) ?? [:]
        expect("buildOwoCtlHelloEnvelope protocol_version is 2.0.0", helloParams["protocol_version"] as? String, "2.0.0")
        expect("buildOwoCtlHelloEnvelope min_protocol_version is 2.0.0", helloParams["min_protocol_version"] as? String, "2.0.0")
        expect("buildOwoCtlHelloEnvelope spec_version is 2.0.0", helloParams["spec_version"] as? String, "2.0.0")
        if case .success(let helloFrame) = encodeOwoCtlFrame(helloEnv),
           case .success = decodeOwoCtlFrame(helloFrame) {
            expect("buildOwoCtlHelloEnvelope passes full codec & schema validation", true, true)
        } else {
            failed += 1
            print("FAIL  buildOwoCtlHelloEnvelope failed codec/schema validation")
        }

        let exactHelloRes: [String: Any] = [
            "protocol": "owo-ctl",
            "negotiated_protocol_version": "2.0.0",
            "server_protocol_version": "2.0.0",
            "server_min_protocol_version": "2.0.0",
            "protocol_compat": "current",
        ]
        if case .success(let neg) = negotiateOwoCtlHelloResult(exactHelloRes) {
            expect("negotiate exact 2.0.0 semver", neg.negotiatedSemver.description, "2.0.0")
            expect("negotiate exact 2.0.0 compat is current", neg.compat, .current)
        } else {
            failed += 1
            print("FAIL  negotiateOwoCtlHelloResult should accept exact 2.0.0")
        }

        let minorBehindRes: [String: Any] = [
            "protocol": "owo-ctl",
            "negotiated_protocol_version": "2.0.0",
            "server_protocol_version": "2.1.0",
            "server_min_protocol_version": "2.0.0",
            "protocol_compat": "minor_behind",
        ]
        if case .success(let neg) = negotiateOwoCtlHelloResult(minorBehindRes, clientSemver: "2.0.0", minSemver: "2.0.0") {
            expect("negotiate minor_behind semver is 2.0.0", neg.negotiatedSemver.description, "2.0.0")
            expect("negotiate minor_behind compat", neg.compat, .minorBehind)
        } else {
            failed += 1
            print("FAIL  negotiateOwoCtlHelloResult should accept minor_behind 2.0.0 vs 2.1.0")
        }

        let minorAheadRes: [String: Any] = [
            "protocol": "owo-ctl",
            "negotiated_protocol_version": "2.1.0",
            "server_protocol_version": "2.1.0",
            "server_min_protocol_version": "2.0.0",
            "protocol_compat": "minor_ahead",
        ]
        if case .success(let neg) = negotiateOwoCtlHelloResult(minorAheadRes, clientSemver: "2.2.0", minSemver: "2.0.0") {
            expect("negotiate minor_ahead semver is 2.1.0", neg.negotiatedSemver.description, "2.1.0")
            expect("negotiate minor_ahead compat", neg.compat, .minorAhead)
        } else {
            failed += 1
            print("FAIL  negotiateOwoCtlHelloResult should accept minor_ahead 2.2.0 vs 2.1.0")
        }

        let majorMismatchRes: [String: Any] = [
            "protocol": "owo-ctl",
            "negotiated_protocol_version": "3.0.0",
            "server_protocol_version": "3.0.0",
            "server_min_protocol_version": "3.0.0",
        ]
        if case .failure(.unsupportedVersion) = negotiateOwoCtlHelloResult(majorMismatchRes) {
            expect("negotiate rejects major mismatch 3.0.0", true, true)
        } else {
            failed += 1
            print("FAIL  negotiateOwoCtlHelloResult should reject major mismatch")
        }

        let belowMinRes: [String: Any] = [
            "protocol": "owo-ctl",
            "negotiated_protocol_version": "2.0.0",
            "server_protocol_version": "2.0.0",
            "server_min_protocol_version": "2.0.0",
        ]
        if case .failure(.unsupportedVersion) = negotiateOwoCtlHelloResult(belowMinRes, clientSemver: "2.2.0", minSemver: "2.1.0") {
            expect("negotiate rejects negotiated < client min_protocol_version", true, true)
        } else {
            failed += 1
            print("FAIL  negotiateOwoCtlHelloResult should reject negotiated < client min")
        }

        // Tier 4 (Fuzzing): adversarial hello result payloads must fail closed without crashing.
        let fuzzHelloResults: [[String: Any]] = [
            [:],
            ["protocol": "wrong"],
            ["protocol": "owo-ctl", "negotiated_protocol_version": 2, "server_protocol_version": "2.0.0", "server_min_protocol_version": "2.0.0"],
            ["protocol": "owo-ctl", "negotiated_protocol_version": String(repeating: "2", count: 65_536), "server_protocol_version": "2.0.0", "server_min_protocol_version": "2.0.0"],
            ["protocol": "owo-ctl", "negotiated_protocol_version": "02.0.0", "server_protocol_version": "2.0.0", "server_min_protocol_version": "2.0.0"],
            ["protocol": "owo-ctl", "negotiated_protocol_version": "2.0.0-rc.1", "server_protocol_version": "2.0.0", "server_min_protocol_version": "2.0.0"],
            ["protocol": "owo-ctl", "negotiated_protocol_version": "2.0.0", "server_protocol_version": "2.0.0", "server_min_protocol_version": "2.1.0"],
            ["protocol": "owo-ctl", "negotiated_protocol_version": "2.0.0", "server_protocol_version": "2.0.0", "server_min_protocol_version": "2.0.0", "protocol_compat": "bogus"],
            ["protocol": "owo-ctl", "negotiated_protocol_version": "2.0.0", "server_protocol_version": "2.0.0", "server_min_protocol_version": "2.0.0", "protocol_compat": "incompatible"],
            ["protocol": "owo-ctl", "negotiated_protocol_version": true, "server_protocol_version": NSNull(), "server_min_protocol_version": ["2.0.0"]],
        ]
        for (idx, fuzzPayload) in fuzzHelloResults.enumerated() {
            if case .failure = negotiateOwoCtlHelloResult(fuzzPayload) {
                expect("fuzz helloResult[\(idx)] negotiate fails closed", true, true)
            } else {
                failed += 1
                print("FAIL  fuzz helloResult[\(idx)] unexpectedly succeeded negotiation")
            }
            if !fuzzPayload.isEmpty && (fuzzPayload["protocol_compat"] as? String) != "incompatible" {
                let resEnv: [String: Any] = ["type": "res", "id": 1, "ok": true, "result": fuzzPayload]
                if case .failure = validateOwoCtlEnvelope(resEnv) {
                    expect("fuzz helloResult[\(idx)] validateOwoCtlEnvelope fails closed", true, true)
                } else {
                    failed += 1
                    print("FAIL  fuzz helloResult[\(idx)] unexpectedly passed validateOwoCtlEnvelope")
                }
            }
        }
        // Deep JSON + unexpected error code fuzzing
        let deepOpen = String(repeating: "{\"a\":", count: 70)
        let deepClose = String(repeating: "}", count: 70)
        let deepPayload = Data((deepOpen + "1" + deepClose).utf8)
        if case .failure(.jsonDepthExceeded) = decodeOwoCtlPayload(deepPayload) {
            expect("fuzz deep JSON (depth 70) fails closed with JSON_DEPTH_EXCEEDED", true, true)
        } else {
            failed += 1
            print("FAIL  fuzz deep JSON did not fail with JSON_DEPTH_EXCEEDED")
        }
        let bogusErrEnv: [String: Any] = [
            "type": "res", "id": 1, "ok": false,
            "error": ["code": "UNEXPECTED_FUZZ_CODE", "message": "boom"],
        ]
        if case .failure(.schemaViolation) = validateOwoCtlEnvelope(bogusErrEnv) {
            expect("fuzz unexpected error code fails closed with SCHEMA_VIOLATION", true, true)
        } else {
            failed += 1
            print("FAIL  fuzz unexpected error code did not fail closed")
        }

        let hlthOut = dispatchOwoCtlInbound(
            envelope: ["type": "req", "id": 6, "method": "command.invoke", "params": ["command": "macros.health", "arguments": [:]]],
            snapshot: baseSnapshot, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("command.invoke macros.health ok", hlthOut.replyEnvelope?["ok"] as? Bool, true)

        let statusCmdOut = dispatchOwoCtlInbound(
            envelope: ["type": "req", "id": 8, "method": "command.invoke", "params": ["command": "macros.get_status", "arguments": [:]]],
            snapshot: baseSnapshot, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("command.invoke macros.get_status ok", statusCmdOut.replyEnvelope?["ok"] as? Bool, true)

        let mutCmdOut = dispatchOwoCtlInbound(
            envelope: ["type": "req", "id": 10, "method": "command.invoke", "params": ["command": "macros.set_profile", "arguments": ["keypad_profile": "wooting-uwu"]]],
            snapshot: promptSnap, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("command.invoke mutating action returns ok:false APPROVAL_REQUIRED",
               (mutCmdOut.replyEnvelope?["error"] as? [String: Any])?["code"] as? String, "APPROVAL_REQUIRED")
        expect("command.invoke APPROVAL_REQUIRED includes approval_id",
               (mutCmdOut.replyEnvelope?["error"] as? [String: Any])?["approval_id"] as? String, fixedId())

        let prepIdle = dispatchOwoCtlInbound(
            envelope: ["type": "req", "id": 12, "method": "update.prepare", "params": ["target_version": "0.2.0"]],
            snapshot: baseSnapshot, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("update.prepare ready when idle", (prepIdle.replyEnvelope?["result"] as? [String: Any])?["ready"] as? Bool, true)

        let prepBusy = dispatchOwoCtlInbound(
            envelope: ["type": "req", "id": 14, "method": "update.prepare", "params": ["target_version": "0.2.0"]],
            snapshot: baseSnapshot, isMacroExecuting: true, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("update.prepare not ready when macro executing", (prepBusy.replyEnvelope?["result"] as? [String: Any])?["ready"] as? Bool, false)
        expect("update.prepare busy_reason set", (prepBusy.replyEnvelope?["result"] as? [String: Any])?["busy_reason"] as? String, "active_macro_execution")

        let prepForce = dispatchOwoCtlInbound(
            envelope: ["type": "req", "id": 16, "method": "update.prepare", "params": ["target_version": "0.2.0", "force": true]],
            snapshot: baseSnapshot, isMacroExecuting: true, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("update.prepare force:true overrides busy", (prepForce.replyEnvelope?["result"] as? [String: Any])?["ready"] as? Bool, true)

        let drainOut = dispatchOwoCtlInbound(
            envelope: ["type": "req", "id": 18, "method": "update.drain", "params": ["target_version": "0.2.0", "deadline_ms": 2000]],
            snapshot: baseSnapshot, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("update.drain returns ready:true", (drainOut.replyEnvelope?["result"] as? [String: Any])?["ready"] as? Bool, true)
        expect("update.drain emits drainAndExit(2000)", drainOut.sideEffect, .drainAndExit(deadlineMs: 2000))

        let drainBusy = dispatchOwoCtlInbound(
            envelope: ["type": "req", "id": 20, "method": "update.drain", "params": ["target_version": "0.2.0", "deadline_ms": 2000]],
            snapshot: baseSnapshot, isMacroExecuting: true, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("update.drain refuses while macro executing", (drainBusy.replyEnvelope?["result"] as? [String: Any])?["ready"] as? Bool, false)
        expect("update.drain busy emits no exit", drainBusy.sideEffect, .none)

        let abilFiltered = dispatchOwoCtlInbound(
            envelope: ["type": "req", "id": 22, "method": "abilities.get", "params": ["service_id": "mux"]],
            snapshot: baseSnapshot, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("abilities.get filters out non-macros service_id",
               ((abilFiltered.replyEnvelope?["result"] as? [String: Any])?["products"] as? [[String: Any]])?.isEmpty, true)

        var longWarnSnap = baseSnapshot
        longWarnSnap.configWarning = String(repeating: "w", count: 400)
        let longHealthEnv = buildOwoCtlHealthReportEnvelope(snapshot: longWarnSnap, nowMs: 1_700_000_000_000)
        let longSubsystems = ((longHealthEnv["params"] as? [String: Any])?["subsystems"] as? [[String: Any]]) ?? []
        let cfgDetail = longSubsystems.first(where: { ($0["name"] as? String) == "config" })?["detail"] as? String
        expect("health.report caps configWarning detail at 256 chars", cfgDetail?.count, 256)

        let hashA = String(repeating: "a", count: 64)
        let cfgReload = dispatchOwoCtlInbound(
            envelope: ["type": "notify", "method": "config.changed", "params": ["file": "macros.toml", "generation": 1, "blake3": hashA, "changed_keys": ["macros"]]],
            snapshot: baseSnapshot, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("config.changed for macros.toml triggers reloadConfig", cfgReload.sideEffect, .reloadConfig(blake3: hashA))
        let cfgDup = dispatchOwoCtlInbound(
            envelope: ["type": "notify", "method": "config.changed", "params": ["file": "macros.toml", "generation": 1, "blake3": hashA, "changed_keys": ["macros"]]],
            snapshot: baseSnapshot, isMacroExecuting: false, lastConfigBlake3: hashA, nextApprovalId: fixedId
        )
        expect("config.changed with unchanged blake3 is deduplicated", cfgDup.sideEffect, .none)
        let cfgOther = dispatchOwoCtlInbound(
            envelope: ["type": "notify", "method": "config.changed", "params": ["file": "mux.toml", "generation": 1, "blake3": hashA, "changed_keys": ["mux"]]],
            snapshot: baseSnapshot, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("config.changed for other files ignored", cfgOther.sideEffect, .none)

        let themeNoop = dispatchOwoCtlInbound(
            envelope: ["type": "notify", "method": "theme.set", "params": ["preset": "nord"]],
            snapshot: baseSnapshot, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        expect("theme.set notify is headless no-op", themeNoop.sideEffect, .none)

        // 17. macros.trigger event metadata-only & <= 4096 B bounds
        let secretAction = MacroAction(label: String(repeating: "L", count: 120), kind: .type("SUPER_SECRET_PASSWORD_12345"))
        if let trigEnv = buildMacrosTriggerEventEnvelope(slot: .f16, action: secretAction, nowMs: 1_700_000_000_000),
           case .success = validateOwoCtlEnvelope(trigEnv),
           let trigParams = trigEnv["params"] as? [String: Any],
           let trigPayload = trigParams["payload"] as? [String: Any],
           let trigData = try? JSONSerialization.data(withJSONObject: trigPayload, options: []),
           let trigText = String(data: trigData, encoding: .utf8) {
            expect("macros.trigger payload <= 4096 B", trigData.count <= owoCtlMaxEventPayloadBytes, true)
            expect("macros.trigger never leaks typed text", trigText.contains("SUPER_SECRET_PASSWORD"), false)
            expect("macros.trigger slot is f16", trigPayload["slot"] as? String, "f16")
            expect("macros.trigger kind is type", trigPayload["kind"] as? String, "type")
            expect("macros.trigger label truncated to 64 chars", (trigPayload["label"] as? String)?.count, 64)
        } else {
            failed += 1
            print("FAIL  macros.trigger event failed to build or validate")
        }

        // 18. Ticket #21: Pillar 5 approval_token execution, RULE-036 secret scan, and strict LOCAL_PEERTOKEN auth
        // 18a. Approval token format validation
        expect("valid 32-hex approval token accepted", isValidApprovalTokenFormat("apr_0123456789abcdef0123456789abcdef"), true)
        expect("valid 16-hex approval token accepted", isValidApprovalTokenFormat("apr_0123456789abcdef"), true)
        expect("valid 64-hex approval token accepted", isValidApprovalTokenFormat("apr_" + String(repeating: "a", count: 64)), true)
        expect("short approval token rejected", isValidApprovalTokenFormat("apr_0123456789abcde"), false)
        expect("too-long approval token rejected", isValidApprovalTokenFormat("apr_" + String(repeating: "a", count: 65)), false)
        expect("uppercase approval token rejected", isValidApprovalTokenFormat("apr_0123456789ABCDEF"), false)
        expect("traversal approval token rejected", isValidApprovalTokenFormat("apr_../etc/passwd0000"), false)
        expect("missing prefix approval token rejected", isValidApprovalTokenFormat("0123456789abcdef"), false)

        // 18b. Canonical arguments SHA-256 determinism
        let argsOrderA: [String: Any] = ["slot": "f16", "type": "hello", "label": "Greet"]
        let argsOrderB: [String: Any] = ["label": "Greet", "type": "hello", "slot": "f16"]
        let shaA = canonicalArgumentsSha256(argsOrderA)
        let shaB = canonicalArgumentsSha256(argsOrderB)
        expect("canonicalArgumentsSha256 is 64 hex chars", shaA?.count, 64)
        expect("canonicalArgumentsSha256 is key-order invariant", shaA, shaB)

        // 18c. Pure approval token record evaluation (60s TTL, single-use, command + args hash binding)
        let validTok = "apr_0123456789abcdef0123456789abcdef"
        let profArgs: [String: Any] = ["keypad_profile": "wooting-uwu"]
        let profSha = canonicalArgumentsSha256(profArgs) ?? ""
        let evalNow: UInt64 = 1_700_000_100
        let evalReq = ApprovalVerificationRequest(
            token: validTok,
            command: "macros.set_profile",
            tool: "owo_macros_set_profile",
            argumentsSha256: profSha,
            nowEpochSecs: evalNow
        )

        func makeRecordData(_ dict: [String: Any]) -> Data {
            (try? JSONSerialization.data(withJSONObject: dict, options: [])) ?? Data()
        }

        let goodRecord = makeRecordData([
            "id": validTok,
            "status": "approved",
            "command": "macros.set_profile",
            "tool": "owo_macros_set_profile",
            "arguments_sha256": profSha,
            "approved_at_secs": evalNow - 10,
            "token_expires_at_secs": evalNow + 50,
            "expires_at_secs": evalNow + 500,
        ])
        expect("evaluateApprovalTokenRecord accepts valid approved token",
               evaluateApprovalTokenRecord(goodRecord, request: evalReq), .approved)

        let pendingRecord = makeRecordData([
            "id": validTok,
            "status": "pending",
            "command": "macros.set_profile",
            "arguments_sha256": profSha,
            "approved_at_secs": evalNow - 5,
            "token_expires_at_secs": evalNow + 55,
        ])
        if case .unauthorized = evaluateApprovalTokenRecord(pendingRecord, request: evalReq) {
            expect("evaluateApprovalTokenRecord rejects pending card", true, true)
        } else {
            failed += 1
            print("FAIL  pending card should be rejected")
        }

        let consumedRecord = makeRecordData([
            "id": validTok,
            "status": "approved",
            "consumed": true,
            "command": "macros.set_profile",
            "arguments_sha256": profSha,
            "approved_at_secs": evalNow - 5,
            "token_expires_at_secs": evalNow + 55,
        ])
        if case .unauthorized = evaluateApprovalTokenRecord(consumedRecord, request: evalReq) {
            expect("evaluateApprovalTokenRecord rejects consumed token", true, true)
        } else {
            failed += 1
            print("FAIL  consumed token should be rejected")
        }

        let expiredTokenRecord = makeRecordData([
            "id": validTok,
            "status": "approved",
            "command": "macros.set_profile",
            "arguments_sha256": profSha,
            "approved_at_secs": evalNow - 61,
            "token_expires_at_secs": evalNow - 1,
        ])
        if case .unauthorized = evaluateApprovalTokenRecord(expiredTokenRecord, request: evalReq) {
            expect("evaluateApprovalTokenRecord rejects expired >60s token", true, true)
        } else {
            failed += 1
            print("FAIL  expired token should be rejected")
        }

        let wrongCmdRecord = makeRecordData([
            "id": validTok,
            "status": "approved",
            "command": "macros.run_action",
            "arguments_sha256": profSha,
            "approved_at_secs": evalNow - 5,
            "token_expires_at_secs": evalNow + 55,
        ])
        if case .unauthorized = evaluateApprovalTokenRecord(wrongCmdRecord, request: evalReq) {
            expect("evaluateApprovalTokenRecord rejects mismatched command", true, true)
        } else {
            failed += 1
            print("FAIL  mismatched command should be rejected")
        }

        let wrongArgsRecord = makeRecordData([
            "id": validTok,
            "status": "approved",
            "command": "macros.set_profile",
            "arguments_sha256": String(repeating: "0", count: 64),
            "approved_at_secs": evalNow - 5,
            "token_expires_at_secs": evalNow + 55,
        ])
        if case .unauthorized = evaluateApprovalTokenRecord(wrongArgsRecord, request: evalReq) {
            expect("evaluateApprovalTokenRecord rejects mismatched arguments_sha256", true, true)
        } else {
            failed += 1
            print("FAIL  mismatched arguments_sha256 should be rejected")
        }

        let negativeTtlRecord = makeRecordData([
            "id": validTok,
            "status": "approved",
            "command": "macros.set_profile",
            "arguments_sha256": profSha,
            "token_expires_at_secs": -1,
        ])
        if case .unauthorized = evaluateApprovalTokenRecord(negativeTtlRecord, request: evalReq) {
            expect("evaluateApprovalTokenRecord rejects negative token_expires_at_secs", true, true)
        } else {
            failed += 1
            print("FAIL  negative token_expires_at_secs should be rejected")
        }

        let badConsumedRecord = makeRecordData([
            "id": validTok,
            "status": "approved",
            "consumed": "true",
            "command": "macros.set_profile",
            "arguments_sha256": profSha,
            "approved_at_secs": evalNow - 5,
            "token_expires_at_secs": evalNow + 55,
        ])
        if case .unauthorized = evaluateApprovalTokenRecord(badConsumedRecord, request: evalReq) {
            expect("evaluateApprovalTokenRecord rejects non-bool consumed flag", true, true)
        } else {
            failed += 1
            print("FAIL  non-bool consumed flag should be rejected")
        }

        // 18d. Missing approval_token stages card with ui_surface: "approve" and does not mutate/exec
        let stagedMutCmd = dispatchOwoCtlInbound(
            envelope: ["type": "req", "id": 30, "method": "command.invoke", "params": ["command": "macros.set_profile", "arguments": profArgs]],
            snapshot: promptSnap, isMacroExecuting: false, lastConfigBlake3: nil, nextApprovalId: fixedId
        )
        let stagedErr = stagedMutCmd.replyEnvelope?["error"] as? [String: Any]
        let stagedData = stagedErr?["data"] as? [String: Any]
        expect("command.invoke missing token returns APPROVAL_REQUIRED", stagedErr?["code"] as? String, "APPROVAL_REQUIRED")
        expect("command.invoke APPROVAL_REQUIRED uses ui_surface approve", stagedData?["ui_surface"] as? String, "approve")
        if case .rpcSideEffect(.stageApproval(let card)) = stagedMutCmd.sideEffect {
            expect("staged card binds command", card.command, "macros.set_profile")
            expect("staged card binds arguments_sha256", card.argumentsSha256, profSha)
            expect("staged card JSON sets ui_surface approve", card.toJSONDictionary()["ui_surface"] as? String, "approve")
            expect("staged card JSON sets ui_command owo ui approve", card.toJSONDictionary()["ui_command"] as? String, "owo ui approve")
        } else {
            failed += 1
            print("FAIL  expected stageApproval side effect when approval_token absent")
        }

        // 18e. Valid single-use approval_token applies config mutation once, replay fails closed with UNAUTHORIZED
        var consumedTokens: Set<String> = []
        let singleUseStore: (ApprovalVerificationRequest) -> ApprovalVerificationResult = { req in
            guard req.token == validTok, !consumedTokens.contains(req.token) else {
                return .unauthorized("token unknown or already consumed")
            }
            let record = makeRecordData([
                "id": validTok,
                "status": "approved",
                "command": "macros.set_profile",
                "tool": "owo_macros_set_profile",
                "arguments_sha256": profSha,
                "approved_at_secs": req.nowEpochSecs - 5,
                "token_expires_at_secs": req.nowEpochSecs + 55,
            ])
            let res = evaluateApprovalTokenRecord(record, request: req)
            if case .approved = res {
                consumedTokens.insert(req.token)
            }
            return res
        }

        let approvedApply = dispatchOwoCtlInbound(
            envelope: [
                "type": "req",
                "id": 32,
                "method": "command.invoke",
                "params": [
                    "command": "macros.set_profile",
                    "arguments": profArgs,
                    "approval_token": validTok,
                ],
            ],
            snapshot: promptSnap,
            isMacroExecuting: false,
            lastConfigBlake3: nil,
            nextApprovalId: fixedId,
            consumeApprovalToken: singleUseStore
        )
        expect("approved command.invoke set_profile succeeds", approvedApply.replyEnvelope?["ok"] as? Bool, true)
        if case .rpcSideEffect(.applyConfigToml(let toml, _)) = approvedApply.sideEffect {
            expect("approved set_profile emits updated wooting-uwu TOML", toml.contains("keypad_profile = \"wooting-uwu\""), true)
        } else {
            failed += 1
            print("FAIL  approved set_profile should emit applyConfigToml side effect")
        }

        let replayApply = dispatchOwoCtlInbound(
            envelope: [
                "type": "req",
                "id": 34,
                "method": "command.invoke",
                "params": [
                    "command": "macros.set_profile",
                    "arguments": profArgs,
                    "approval_token": validTok,
                ],
            ],
            snapshot: promptSnap,
            isMacroExecuting: false,
            lastConfigBlake3: nil,
            nextApprovalId: fixedId,
            consumeApprovalToken: singleUseStore
        )
        expect("replayed approval_token fails closed", replayApply.replyEnvelope?["ok"] as? Bool, false)
        expect("replayed approval_token returns UNAUTHORIZED",
               (replayApply.replyEnvelope?["error"] as? [String: Any])?["code"] as? String, "UNAUTHORIZED")
        expect("replayed approval_token emits no side effect", replayApply.sideEffect, .none)

        // 18f. Approved run_action executes once via standalone tools/call and replay fails with -32001 UNAUTHORIZED
        let runTok = "apr_fedcba9876543210fedcba9876543210"
        let runArgs: [String: Any] = ["slot": "f16"]
        let runSha = canonicalArgumentsSha256(runArgs) ?? ""
        var runUsed = false
        let runVerifier: (ApprovalVerificationRequest) -> ApprovalVerificationResult = { req in
            guard req.token == runTok, !runUsed else { return .unauthorized("replayed") }
            guard req.command == "macros.run_action", req.argumentsSha256 == runSha else {
                return .unauthorized("binding mismatch")
            }
            runUsed = true
            return .approved
        }
        if let runFrameData = try? JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 40,
            "method": "tools/call",
            "params": [
                "name": "owo_macros_run_action",
                "arguments": runArgs,
                "approval_token": runTok,
            ],
        ]) {
            let runOnce = dispatchRpcFrame(runFrameData, snapshot: promptSnap, nextApprovalId: fixedId, consumeApprovalToken: runVerifier)
            if case .executeMacroAction(let slot, _) = runOnce.sideEffect {
                expect("approved standalone run_action emits executeMacroAction for f16", slot, .f16)
            } else {
                failed += 1
                print("FAIL  approved run_action should emit executeMacroAction side effect")
            }
            let runReplay = dispatchRpcFrame(runFrameData, snapshot: promptSnap, nextApprovalId: fixedId, consumeApprovalToken: runVerifier)
            let runReplayJson = (try? JSONSerialization.jsonObject(with: runReplay.responseData)) as? [String: Any]
            expect("replayed standalone run_action fails with -32001",
                   ((runReplayJson?["error"] as? [String: Any])?["code"] as? NSNumber)?.intValue, rpcErrorUnauthorized)
            expect("replayed standalone run_action emits no side effect", runReplay.sideEffect, .none)
        } else {
            failed += 1
            print("FAIL  failed to encode run_action JSON-RPC fixture")
        }

        // 18g. Malformed approval_token fails closed with UNAUTHORIZED
        let malformedTokOut = dispatchOwoCtlInbound(
            envelope: [
                "type": "req",
                "id": 42,
                "method": "command.invoke",
                "params": [
                    "command": "macros.set_profile",
                    "arguments": profArgs,
                    "approval_token": "not-a-valid-token",
                ],
            ],
            snapshot: promptSnap,
            isMacroExecuting: false,
            lastConfigBlake3: nil,
            nextApprovalId: fixedId,
            consumeApprovalToken: { _ in .approved }
        )
        expect("malformed approval_token returns UNAUTHORIZED",
               (malformedTokOut.replyEnvelope?["error"] as? [String: Any])?["code"] as? String, "UNAUTHORIZED")
        expect("malformed approval_token emits no side effect", malformedTokOut.sideEffect, .none)

        // 18h. mcp-policy.toml off / read-only / malformed / allow_unapproved_writes=true fail closed even with valid token
        var tokenCheckedUnderDeniedPolicy = false
        let deniedCheckVerifier: (ApprovalVerificationRequest) -> ApprovalVerificationResult = { _ in
            tokenCheckedUnderDeniedPolicy = true
            return .approved
        }
        var readOnlySnap = promptSnap
        readOnlySnap.policy = MacrosMcpPolicy(tier: .readOnly, reason: nil)
        let roDenied = dispatchOwoCtlInbound(
            envelope: [
                "type": "req",
                "id": 44,
                "method": "command.invoke",
                "params": [
                    "command": "macros.set_profile",
                    "arguments": profArgs,
                    "approval_token": validTok,
                ],
            ],
            snapshot: readOnlySnap,
            isMacroExecuting: false,
            lastConfigBlake3: nil,
            nextApprovalId: fixedId,
            consumeApprovalToken: deniedCheckVerifier
        )
        expect("read-only policy denies mutation even with approval_token",
               (roDenied.replyEnvelope?["error"] as? [String: Any])?["code"] as? String, "POLICY_DENIED")
        expect("denied policy never consumes approval_token", tokenCheckedUnderDeniedPolicy, false)

        let badConstPolicy = evaluateMacrosMcpPolicy(.loaded("""
        schema_version = 1
        default_action = "prompt-user"
        [services.macros]
        mode = "prompt-user"
        allow_unapproved_writes = "not-a-bool"
        """))
        expect("invalid boolean allow_unapproved_writes evaluates to off", badConstPolicy.tier, .off)
        var badConstOffSnap = promptSnap
        badConstOffSnap.policy = badConstPolicy
        let offDenied = dispatchOwoCtlInbound(
            envelope: [
                "type": "req",
                "id": 46,
                "method": "command.invoke",
                "params": [
                    "command": "macros.set_profile",
                    "arguments": profArgs,
                    "approval_token": validTok,
                ],
            ],
            snapshot: badConstOffSnap,
            isMacroExecuting: false,
            lastConfigBlake3: nil,
            nextApprovalId: fixedId,
            consumeApprovalToken: deniedCheckVerifier
        )
        expect("off policy denies mutation even with approval_token",
               (offDenied.replyEnvelope?["error"] as? [String: Any])?["code"] as? String, "POLICY_DENIED")

        // 18i. RULE-036 secret scanner (inbound, outbound, macros.trigger, zero secret echo)
        let fakeAwsKey = "AKIA" + "IOSFODNN7EXAMPLE"
        let fakeGhToken = "ghp_" + "1234567890abcdef1234567890abcdef1234"
        let fakeOpenAiKey = "sk-" + "proj-1234567890abcdefghijklmnop"
        let fakeSlackTok = "xoxb-" + "123456789012-123456789012-abcdefghijkl"
        let fakeStripeKey = "sk_live_" + "1234567890abcdefghijklmn"
        let fakePem = "-----BEGIN RSA PRIVATE KEY-----\nMIIEpAIBAAKCAQEA\n-----END RSA PRIVATE KEY-----"
        let fakeBearer = "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdefghijkl"

        expect("secret scanner detects AWS key", containsSecretPattern(fakeAwsKey), true)
        expect("secret scanner detects GitHub token", containsSecretPattern(fakeGhToken), true)
        expect("secret scanner detects OpenAI key", containsSecretPattern(fakeOpenAiKey), true)
        expect("secret scanner detects Slack token", containsSecretPattern(fakeSlackTok), true)
        expect("secret scanner detects Stripe key", containsSecretPattern(fakeStripeKey), true)
        expect("secret scanner detects PEM private key", containsSecretPattern(fakePem), true)
        expect("secret scanner detects Bearer header", containsSecretPattern(fakeBearer), true)
        expect("secret scanner allows normal text", containsSecretPattern("Run unit tests for OwO Macros"), false)
        expect("secret scanner allows approval token IDs", containsSecretPattern(validTok), false)

        let secretArgCmd = dispatchOwoCtlInbound(
            envelope: [
                "type": "req",
                "id": 48,
                "method": "command.invoke",
                "params": [
                    "command": "macros.set_action",
                    "arguments": ["slot": "f16", "type": "export KEY=\(fakeGhToken)"],
                ],
            ],
            snapshot: promptSnap,
            isMacroExecuting: false,
            lastConfigBlake3: nil,
            nextApprovalId: fixedId
        )
        let secretArgErr = secretArgCmd.replyEnvelope?["error"] as? [String: Any]
        expect("secret-bearing inbound command.invoke returns SECRET_REJECTED",
               secretArgErr?["code"] as? String, "SECRET_REJECTED")
        expect("SECRET_REJECTED error never echoes secret",
               (secretArgErr?["message"] as? String)?.contains(fakeGhToken), false)
        expect("SECRET_REJECTED emits no side effect", secretArgCmd.sideEffect, .none)

        var secretConfigSnap = promptSnap
        secretConfigSnap.config.actions[.f16] = MacroAction(label: "Safe", kind: .type(fakeAwsKey))
        let secretOutCmd = dispatchOwoCtlInbound(
            envelope: [
                "type": "req",
                "id": 50,
                "method": "command.invoke",
                "params": ["command": "macros.list_actions", "arguments": [:]],
            ],
            snapshot: secretConfigSnap,
            isMacroExecuting: false,
            lastConfigBlake3: nil,
            nextApprovalId: fixedId
        )
        let secretOutErr = secretOutCmd.replyEnvelope?["error"] as? [String: Any]
        expect("secret-bearing outbound list_actions returns SECRET_REJECTED",
               secretOutErr?["code"] as? String, "SECRET_REJECTED")
        expect("outbound SECRET_REJECTED never echoes secret",
               (secretOutErr?["message"] as? String)?.contains(fakeAwsKey), false)

        let secretLabelAction = MacroAction(label: "use \(fakeGhToken)", kind: .type("ok"))
        expect("macros.trigger rejects secret-bearing label",
               buildMacrosTriggerEventEnvelope(slot: .f16, action: secretLabelAction, nowMs: 1_700_000_000_000) == nil, true)

        let secretStageCmd = dispatchOwoCtlInbound(
            envelope: [
                "type": "req",
                "id": 52,
                "method": "command.invoke",
                "params": ["command": "macros.set_profile", "arguments": ["keypad_profile": "wooting-uwu"]],
            ],
            snapshot: secretConfigSnap,
            isMacroExecuting: false,
            lastConfigBlake3: nil,
            nextApprovalId: fixedId
        )
        expect("secret-bearing staged approval card returns SECRET_REJECTED",
               (secretStageCmd.replyEnvelope?["error"] as? [String: Any])?["code"] as? String, "SECRET_REJECTED")
        expect("secret-bearing staged approval card emits no stageApproval side effect", secretStageCmd.sideEffect, .none)

        let secretTokFieldCmd = dispatchOwoCtlInbound(
            envelope: [
                "type": "req",
                "id": 54,
                "method": "command.invoke",
                "params": [
                    "command": "macros.get_status",
                    "arguments": [:],
                    "approval_token": fakeGhToken,
                ],
            ],
            snapshot: promptSnap,
            isMacroExecuting: false,
            lastConfigBlake3: nil,
            nextApprovalId: fixedId
        )
        expect("secret in approval_token param returns SECRET_REJECTED",
               (secretTokFieldCmd.replyEnvelope?["error"] as? [String: Any])?["code"] as? String, "SECRET_REJECTED")

        // 18j. Pure LOCAL_PEERTOKEN audit_token_t validator
        expect("audit token validator rejects all-zero token",
               validateAuditTokenWords([0, 0, 0, 0, 0, 0, 0, 0], expectedUid: 501, expectedPid: 1234), nil)
        expect("audit token validator rejects INVALID_AUDIT_TOKEN [UInt32.max; 8]",
               validateAuditTokenWords(Array(repeating: UInt32.max, count: 8), expectedUid: 501, expectedPid: 1234), nil)
        expect("audit token validator rejects wrong word count",
               validateAuditTokenWords([0, 501, 20, 501, 20, 1234, 1], expectedUid: 501, expectedPid: 1234), nil)
        expect("audit token validator rejects mismatched euid",
               validateAuditTokenWords([501, 502, 20, 501, 20, 1234, 100, 7], expectedUid: 501, expectedPid: 1234), nil)
        expect("audit token validator rejects mismatched pid",
               validateAuditTokenWords([501, 501, 20, 501, 20, 9999, 100, 7], expectedUid: 501, expectedPid: 1234), nil)
        expect("audit token validator rejects non-positive expectedPid",
               validateAuditTokenWords([501, 501, 20, 501, 20, 0, 100, 7], expectedUid: 501, expectedPid: 0), nil)
        let validAuditWords: [UInt32] = [501, 501, 20, 501, 20, 1234, 100, 42]
        let parsedPeer = validateAuditTokenWords(validAuditWords, expectedUid: 501, expectedPid: 1234)
        expect("audit token validator accepts valid token euid", parsedPeer?.euid, 501)
        expect("audit token validator accepts valid token pid", parsedPeer?.pid, 1234)
        expect("audit token validator extracts pidVersion", parsedPeer?.pidVersion, 42)

        // 18k. Client-side owod.sock peer verification (same-euid + macOS launchd cold/warm handoff)
        if case .success(let sameUidPeer) = validateOwodPeerCredentials(
            peerUid: 501,
            expectedUid: 501,
            peerPid: 1234,
            auditTokenWords: validAuditWords
        ) {
            expect("owod peer accepts normal same-euid peer", sameUidPeer.euid, 501)
            expect("owod peer preserves same-euid pid", sameUidPeer.pid, 1234)
        } else {
            expect("owod peer accepts normal same-euid peer", true, false)
        }

        let coldLaunchdWords: [UInt32] = [UInt32.max, 0, 0, 0, 0, 1, 100_000, 1]
        if case .success(let coldPeer) = validateOwodPeerCredentials(
            peerUid: 0,
            expectedUid: 501,
            peerPid: 1,
            auditTokenWords: coldLaunchdWords
        ) {
            expect("owod peer accepts cold launchd activation (uid=0, pid=1)", coldPeer.euid, 0)
            expect("owod peer preserves cold launchd pid=1", coldPeer.pid, 1)
        } else {
            expect("owod peer accepts cold launchd activation (uid=0, pid=1)", true, false)
        }

        let warmLaunchdWords: [UInt32] = [501, 501, 20, 501, 20, 4242, 100, 9]
        if case .success(let warmPeer) = validateOwodPeerCredentials(
            peerUid: 0,
            expectedUid: 501,
            peerPid: 4242,
            auditTokenWords: warmLaunchdWords
        ) {
            expect("owod peer accepts warm launchd handoff (getpeereid=0, token euid=501)", warmPeer.euid, 501)
            expect("owod peer preserves warm launchd pid", warmPeer.pid, 4242)
        } else {
            expect("owod peer accepts warm launchd handoff (getpeereid=0, token euid=501)", true, false)
        }

        let realRootWords: [UInt32] = [0, 0, 0, 0, 0, 4242, 100, 9]
        if case .failure = validateOwodPeerCredentials(
            peerUid: 0,
            expectedUid: 501,
            peerPid: 4242,
            auditTokenWords: realRootWords
        ) {
            expect("owod peer rejects real root peer (uid=0, pid>1, token euid=0)", true, true)
        } else {
            expect("owod peer rejects real root peer (uid=0, pid>1, token euid=0)", true, false)
        }

        if case .failure = validateOwodPeerCredentials(
            peerUid: 0,
            expectedUid: 501,
            peerPid: 1,
            auditTokenWords: [501, 501, 20, 501, 20, 1, 100, 1]
        ) {
            expect("owod peer rejects cold launchd pid=1 with non-root token euid", true, true)
        } else {
            expect("owod peer rejects cold launchd pid=1 with non-root token euid", true, false)
        }

        if case .failure = validateOwodPeerCredentials(
            peerUid: 0,
            expectedUid: 501,
            peerPid: 4242,
            auditTokenWords: [501, 501, 20, 501, 20, 9999, 100, 9]
        ) {
            expect("owod peer rejects warm launchd handoff with mismatched token pid", true, true)
        } else {
            expect("owod peer rejects warm launchd handoff with mismatched token pid", true, false)
        }

        if case .failure = validateOwodPeerCredentials(
            peerUid: 0,
            expectedUid: 501,
            peerPid: 4242,
            auditTokenWords: [502, 502, 20, 502, 20, 4242, 100, 9]
        ) {
            expect("owod peer rejects warm launchd handoff with wrong non-root token euid", true, true)
        } else {
            expect("owod peer rejects warm launchd handoff with wrong non-root token euid", true, false)
        }

        if case .failure = validateOwodPeerCredentials(
            peerUid: 502,
            expectedUid: 501,
            peerPid: 1234,
            auditTokenWords: validAuditWords
        ) {
            expect("owod peer rejects non-root mismatched peerUid even with matching token", true, true)
        } else {
            expect("owod peer rejects non-root mismatched peerUid even with matching token", true, false)
        }

        if case .failure = validateOwodPeerCredentials(
            peerUid: 0,
            expectedUid: 501,
            peerPid: 0,
            auditTokenWords: [0, 0, 0, 0, 0, 0, 0, 0]
        ) {
            expect("owod peer rejects non-positive peerPid and all-zero token", true, true)
        } else {
            expect("owod peer rejects non-positive peerPid and all-zero token", true, false)
        }

        // 19. Brokered Logical Store over owod (#25): StateTable, state.get Hop, config.get/config.macros.changed, unified approvals
        // 19a. 6-state summary_state derivation across all states + StateTable payload safety
        let healthySummary = deriveMacrosStateSummary(
            enabled: true,
            configWarning: nil,
            registeredHotkeyCount: 4,
            accessibilityGranted: true,
            activeProfile: .owoPad,
            hopHotkey: "F13",
            isMacroExecuting: false
        )
        expect("healthy macros summary_state is idle", healthySummary.summaryState, .idle)
        expect("healthy macros listener status is active", healthySummary.hotkeyListenerStatus, "active")

        let workingSummary = deriveMacrosStateSummary(
            enabled: true,
            configWarning: nil,
            registeredHotkeyCount: 4,
            accessibilityGranted: true,
            activeProfile: .owoPad,
            hopHotkey: "F13",
            isMacroExecuting: true
        )
        expect("executing macros summary_state is working", workingSummary.summaryState, .working)
        expect("executing macros listener status is active", workingSummary.hotkeyListenerStatus, "active")

        let disabledSummary = deriveMacrosStateSummary(
            enabled: false,
            configWarning: nil,
            registeredHotkeyCount: 0,
            accessibilityGranted: true,
            activeProfile: .owoPad,
            hopHotkey: "F13",
            isMacroExecuting: false
        )
        expect("disabled macros summary_state is sleeping", disabledSummary.summaryState, .sleeping)
        expect("disabled macros listener status is disabled", disabledSummary.hotkeyListenerStatus, "disabled")

        let noAxSummary = deriveMacrosStateSummary(
            enabled: true,
            configWarning: nil,
            registeredHotkeyCount: 4,
            accessibilityGranted: false,
            activeProfile: .wootingUwu,
            hopHotkey: "F13",
            isMacroExecuting: false
        )
        expect("missing accessibility summary_state is alert", noAxSummary.summaryState, .alert)
        expect("missing accessibility listener status is degraded", noAxSummary.hotkeyListenerStatus, "degraded")

        let warnSummary = deriveMacrosStateSummary(
            enabled: true,
            configWarning: "macros.toml syntax error on line 3",
            registeredHotkeyCount: 4,
            accessibilityGranted: true,
            activeProfile: .owoPad,
            hopHotkey: "F13",
            isMacroExecuting: false
        )
        expect("config warning summary_state is alert", warnSummary.summaryState, .alert)
        expect("config warning listener status is degraded", warnSummary.hotkeyListenerStatus, "degraded")

        let regFailSummary = deriveMacrosStateSummary(
            enabled: true,
            configWarning: nil,
            registeredHotkeyCount: 0,
            accessibilityGranted: true,
            activeProfile: .owoPad,
            hopHotkey: "F13",
            isMacroExecuting: false
        )
        expect("hotkey registration failure summary_state is alert", regFailSummary.summaryState, .alert)
        expect("hotkey registration failure listener status is failed", regFailSummary.hotkeyListenerStatus, "failed")

        var typedMacroConfig = MacrosConfig.default
        typedMacroConfig.actions[.f16] = MacroAction(label: "Secret Macro", kind: .type("super-secret-typed-macro-text"))
        var stateSnap = baseSnapshot
        stateSnap.config = typedMacroConfig
        stateSnap.configWarning = nil
        stateSnap.registeredHotkeyCount = 4
        stateSnap.accessibilityGranted = true
        if let stateEnv = buildOwoCtlStatePublishEnvelope(snapshot: stateSnap, isMacroExecuting: false, nowMs: 1_700_000_000_000) {
            expect("state.publish method is state.publish", stateEnv["method"] as? String, "state.publish")
            if case .success = validateOwoCtlEnvelope(stateEnv) {
                expect("state.publish envelope passes strict schema validation", true, true)
            } else {
                failed += 1
                print("FAIL  state.publish envelope failed schema validation")
            }
            let stParams = stateEnv["params"] as? [String: Any]
            expect("state.publish service_id is macros", stParams?["service_id"] as? String, "macros")
            expect("state.publish key is live", stParams?["key"] as? String, "live")
            expect("state.publish summary_state is idle", stParams?["summary_state"] as? String, "idle")
            let stPayload = stParams?["payload"] as? [String: Any]
            expect("state.publish payload has active_profile", stPayload?["active_profile"] as? String, "owo-pad")
            expect("state.publish payload has hop_hotkey", stPayload?["hop_hotkey"] as? String, "F13")
            expect("state.publish payload has registered_hotkey_count", (stPayload?["registered_hotkey_count"] as? NSNumber)?.intValue, 4)
            expect("state.publish payload has accessibility_granted", jsonStrictBool(stPayload?["accessibility_granted"]), true)
            if let encodedState = try? JSONSerialization.data(withJSONObject: stateEnv, options: []),
               let encodedStr = String(data: encodedState, encoding: .utf8) {
                expect("state.publish never leaks macro typed text", encodedStr.contains("super-secret-typed-macro-text"), false)
                expect("state.publish never leaks macro label", encodedStr.contains("Secret Macro"), false)
            } else {
                failed += 1
                print("FAIL  could not serialize state.publish envelope")
            }
        } else {
            failed += 1
            print("FAIL  buildOwoCtlStatePublishEnvelope returned nil for valid snapshot")
        }

        var secretWarnSnap = baseSnapshot
        secretWarnSnap.config = .default
        secretWarnSnap.configWarning = "bad token \(fakeGhToken)"
        secretWarnSnap.registeredHotkeyCount = 4
        secretWarnSnap.accessibilityGranted = true
        if let redEnv = buildOwoCtlStatePublishEnvelope(snapshot: secretWarnSnap, isMacroExecuting: false, nowMs: 1_700_000_000_000),
           let encoded = try? JSONSerialization.data(withJSONObject: redEnv, options: []),
           let str = String(data: encoded, encoding: .utf8) {
            expect("state.publish scrubs secret in config_warning", str.contains(fakeGhToken), false)
            let p = (redEnv["params"] as? [String: Any])?["payload"] as? [String: Any]
            expect("state.publish sets alert summary_state on config warning", (redEnv["params"] as? [String: Any])?["summary_state"] as? String, "alert")
            expect("state.publish replaces secret warning with safe placeholder", p?["config_warning"] as? String, "configuration error (redacted)")
        } else {
            failed += 1
            print("FAIL  state.publish with secret config_warning should still emit scrubbed alert")
        }

        // 19b. F13 Hop routing via owod state.get + command.invoke (with Pillar 1 fallback)
        let stateGetReq = buildOwoCtlStateGetEnvelope(id: 11, serviceId: "mux")
        if case .success = validateOwoCtlEnvelope(stateGetReq) {
            expect("state.get request passes schema validation", true, true)
        } else {
            failed += 1
            print("FAIL  state.get request failed schema validation")
        }

        let muxAlertState = parseOwoCtlMuxStateGetResult([
            "entries": [
                [
                    "service_id": "mux",
                    "key": "live",
                    "summary_state": "alert",
                    "payload": ["attention_count": 2, "session_count": 3],
                    "updated_at_unix_ms": 1_700_000_000_000,
                ]
            ]
        ])
        expect("state.get mux alert is live", muxAlertState?.live, true)
        expect("state.get mux alert hasAttention", muxAlertState?.hasAttention, true)

        let muxIdleState = parseOwoCtlMuxStateGetResult([
            "entries": [
                [
                    "service_id": "mux",
                    "key": "live",
                    "summary_state": "idle",
                    "payload": ["attention_count": 0, "session_count": 2],
                    "updated_at_unix_ms": 1_700_000_000_000,
                ]
            ]
        ])
        expect("state.get mux idle is live", muxIdleState?.live, true)
        expect("state.get mux idle hasAttention is false", muxIdleState?.hasAttention, false)

        let muxEmptyState = parseOwoCtlMuxStateGetResult(["entries": []])
        expect("state.get empty entries returns nil (triggers fallback)", muxEmptyState == nil, true)

        let muxMissingSummary = parseOwoCtlMuxStateGetResult([
            "entries": [
                [
                    "service_id": "mux",
                    "key": "meta",
                    "payload": ["note": "no summary or sessions"],
                    "updated_at_unix_ms": 1_700_000_000_000,
                ]
            ]
        ])
        expect("state.get mux entry without summary_state or sessions is not falsely live", muxMissingSummary?.live, false)

        expect(
            "F13 hop prefers owod command.invoke mux.next_attention when StateTable shows attention",
            resolveOwoMuxHopRoute(owodConnected: true, stateTableMux: (live: true, hasAttention: true), directMux: nil, key: .cycle),
            .owodCommand(primary: "mux.next_attention", alias: "mux.focus_next_attention", direction: nil)
        )
        expect(
            "F13 hop prefers owod command.invoke mux.cycle_sessions when StateTable is live without attention",
            resolveOwoMuxHopRoute(owodConnected: true, stateTableMux: (live: true, hasAttention: false), directMux: nil, key: .cycle),
            .owodCommand(primary: "mux.cycle_sessions", alias: "mux.cycle_session", direction: "next")
        )
        expect(
            "F13 hop falls back to direct mux/control.sock focus_next_attention when owod is absent",
            resolveOwoMuxHopRoute(owodConnected: false, stateTableMux: nil, directMux: (live: true, hasAttention: true), key: .cycle),
            .directControlSock(method: "focus_next_attention")
        )
        expect(
            "F13 hop falls back to direct mux/control.sock cycle_session when owod is absent and no attention",
            resolveOwoMuxHopRoute(owodConnected: false, stateTableMux: nil, directMux: (live: true, hasAttention: false), key: .cycle),
            .directControlSock(method: "cycle_session")
        )
        expect(
            "F13 hop falls back to fallback_terminals when both owod and direct mux are absent",
            resolveOwoMuxHopRoute(owodConnected: false, stateTableMux: nil, directMux: (live: false, hasAttention: false), key: .cycle),
            .fallbackTerminals
        )
        expect(
            "F13 hop falls back to direct mux/control.sock when owod is connected but mux StateTable entry is absent",
            resolveOwoMuxHopRoute(owodConnected: true, stateTableMux: nil, directMux: (live: true, hasAttention: true), key: .cycle),
            .directControlSock(method: "focus_next_attention")
        )

        // 19c. Brokered config sync (event.subscribe config.macros.changed + config.get + deduplication)
        let subReq = buildOwoCtlEventSubscribeEnvelope(id: 13, topics: ["config.macros.changed"])
        if case .success = validateOwoCtlEnvelope(subReq) {
            expect("event.subscribe config.macros.changed passes schema validation", true, true)
        } else {
            failed += 1
            print("FAIL  event.subscribe config.macros.changed failed schema validation")
        }

        let cfgGetReq = buildOwoCtlConfigGetEnvelope(id: 15, file: "macros.toml")
        if case .success = validateOwoCtlEnvelope(cfgGetReq) {
            expect("config.get macros.toml passes schema validation", true, true)
        } else {
            failed += 1
            print("FAIL  config.get macros.toml failed schema validation")
        }

        let cfgBlake3 = String(repeating: "a", count: 64)
        let cfgEventOut = dispatchOwoCtlInbound(
            envelope: [
                "type": "notify",
                "method": "event.emit",
                "params": [
                    "topic": "config.macros.changed",
                    "source_service": "control",
                    "payload": [
                        "file": "macros.toml",
                        "generation": 2,
                        "blake3": cfgBlake3,
                        "changed_keys": ["macros.keypad_profile"],
                    ],
                ],
            ],
            snapshot: baseSnapshot,
            isMacroExecuting: false,
            lastConfigBlake3: nil,
            nextApprovalId: fixedId
        )
        expect("config.macros.changed event triggers reloadConfig", cfgEventOut.sideEffect, .reloadConfig(blake3: cfgBlake3))

        let cfgEventDup = dispatchOwoCtlInbound(
            envelope: [
                "type": "notify",
                "method": "event.emit",
                "params": [
                    "topic": "config.macros.changed",
                    "source_service": "control",
                    "payload": [
                        "file": "macros.toml",
                        "generation": 2,
                        "blake3": cfgBlake3,
                        "changed_keys": ["macros.keypad_profile"],
                    ],
                ],
            ],
            snapshot: baseSnapshot,
            isMacroExecuting: false,
            lastConfigBlake3: cfgBlake3,
            nextApprovalId: fixedId
        )
        expect("config.macros.changed with unchanged blake3 is deduplicated", cfgEventDup.sideEffect, .none)

        let brokeredConfigJSON: [String: Any] = [
            "file": "macros.toml",
            "generation": 3,
            "blake3": cfgBlake3,
            "config": [
                "schema_version": 1,
                "macros": [
                    "enabled": true,
                    "keypad_profile": "wooting-uwu",
                    "hop_hotkey": "F13",
                    "mux_probe_timeout_ms": 400,
                    "fallback_terminals": ["ghostty", "iterm2"],
                    "actions": [
                        "macro_1": ["label": "Hi", "type": "hello"]
                    ],
                ],
            ],
        ]
        switch parseOwoCtlConfigGetResult(brokeredConfigJSON) {
        case .success(let brokered):
            expect("config.get parses keypad_profile", brokered.config.keypadProfile, .wootingUwu)
            expect("config.get parses mux_probe_timeout_ms", brokered.config.muxProbeTimeoutMs, 400)
            expect("config.get parses macro_1 action", brokered.config.actions[.macro_1]?.kind, .type("hello"))
            expect("config.get preserves blake3", brokered.blake3, cfgBlake3)
            expect(
                "deduplicator accepts new brokered config",
                shouldApplyBrokeredConfigReload(
                    incomingConfig: brokered.config,
                    currentConfig: .default
                ),
                true
            )
            expect(
                "deduplicator skips identical config",
                shouldApplyBrokeredConfigReload(
                    incomingConfig: brokered.config,
                    currentConfig: brokered.config
                ),
                false
            )
        case .failure(let err):
            failed += 1
            print("FAIL  parseOwoCtlConfigGetResult rejected valid payload: \(err)")
        }

        let invalidBrokeredJSON: [String: Any] = [
            "file": "macros.toml",
            "generation": 4,
            "blake3": cfgBlake3,
            "config": [
                "schema_version": 1,
                "macros": [
                    "hop_hotkey": "F16",
                    "keypad_profile": "owo-pad",
                ],
            ],
        ]
        if case .failure = parseOwoCtlConfigGetResult(invalidBrokeredJSON) {
            expect("config.get fails closed on colliding hop_hotkey", true, true)
        } else {
            failed += 1
            print("FAIL  parseOwoCtlConfigGetResult should reject colliding hop_hotkey")
        }

        let wrongFileBrokeredJSON: [String: Any] = [
            "file": "mux.toml",
            "generation": 4,
            "blake3": cfgBlake3,
            "config": ["schema_version": 1],
        ]
        if case .failure = parseOwoCtlConfigGetResult(wrongFileBrokeredJSON) {
            expect("config.get fails closed on non-macros.toml file", true, true)
        } else {
            failed += 1
            print("FAIL  parseOwoCtlConfigGetResult should reject mux.toml")
        }

        // 19d. Unified approval store routing (owod connected vs local fallback, zero legacy macros/approvals writes)
        let appSup = "/opt/test-home/Library/Application Support/owo"
        let connectedRoute = resolveApprovalStoreRoute(owodConnected: true, appSupportDir: appSup)
        expect(
            "connected approval route targets unified owod store with ui_surface approve",
            connectedRoute,
            .owodUnified(approvalsDir: appSup + "/approvals", uiSurface: "approve")
        )
        let standaloneRoute = resolveApprovalStoreRoute(owodConnected: false, appSupportDir: appSup)
        expect(
            "standalone approval route falls back to ~/Library/Application Support/owo/approvals",
            standaloneRoute,
            .localUnifiedFallback(approvalsDir: appSup + "/approvals", uiSurface: "approve")
        )
        expect("connected approval route never uses legacy macros/approvals", connectedRoute.approvalsDir.contains("/macros/approvals"), false)
        expect("standalone approval route never uses legacy macros/approvals", standaloneRoute.approvalsDir.contains("/macros/approvals"), false)
    }

    static func runComponentManifestTests(manifestPath: String, schemaPath: String) {
        guard let manifestData = FileManager.default.contents(atPath: manifestPath),
              let manifest = (try? JSONSerialization.jsonObject(with: manifestData)) as? [String: Any] else {
            failed += 1
            print("FAIL  could not read/parse drop-in manifest at \(manifestPath)")
            return
        }

        let allowedTopKeys: Set<String> = [
            "schema_version", "protocol_version", "min_protocol_version", "spec_version",
            "service_id", "display_name", "binary_path",
            "direct_socket", "config_file", "config_schema_path", "ui_surface",
            "default_policy_tier", "purge_metadata", "cold_start",
        ]
        expect("owo-component.json has no unknown top-level keys",
               Set(manifest.keys).isSubset(of: allowedTopKeys), true)
        expect("owo-component.json schema_version is 1",
               jsonStrictInt64(manifest["schema_version"]), 1)
        expect("owo-component.json protocol_version is 2.0.0",
               manifest["protocol_version"] as? String, owoCtlProtocolSemver)
        expect("owo-component.json min_protocol_version is 2.0.0",
               manifest["min_protocol_version"] as? String, owoCtlMinProtocolSemver)
        expect("owo-component.json spec_version is 2.0.0",
               manifest["spec_version"] as? String, owoCtlSpecVersion)
        expect("owo-component.json service_id matches macrosServiceName",
               manifest["service_id"] as? String, macrosServiceName)
        expect("owo-component.json display_name is OwO Macros",
               manifest["display_name"] as? String, "OwO Macros")

        expect("owo-component.json binary_path targets Contents/MacOS/OwOMacros",
               manifest["binary_path"] as? String, "Contents/MacOS/OwOMacros")

        let directSocket = manifest["direct_socket"] as? String ?? ""
        expect("owo-component.json direct_socket matches macrosSocketDisplayPath",
               directSocket, macrosSocketDisplayPath)
        expect("owo-component.json direct_socket fits within 103-byte SUN_LEN",
               directSocket.utf8.count <= 103, true)

        expect("owo-component.json config_file matches <service_id>.toml",
               manifest["config_file"] as? String, "\(macrosServiceName).toml")

        expect("owo-component.json config_schema_path targets schemas/v1/macros.schema.json",
               manifest["config_schema_path"] as? String, "schemas/v1/macros.schema.json")

        expect("owo-component.json default_policy_tier is default-open allow",
               manifest["default_policy_tier"] as? String, "allow")

        if let uiSurface = manifest["ui_surface"] as? [String: Any] {
            let allowedUiKeys: Set<String> = ["surface", "title", "description", "bundle_dir", "icon"]
            expect("owo-component.json ui_surface has no unknown keys",
                   Set(uiSurface.keys).isSubset(of: allowedUiKeys), true)
            expect("owo-component.json ui_surface.surface is macros",
                   uiSurface["surface"] as? String, macrosServiceName)
            expect("owo-component.json ui_surface.title is OwO Macros",
                   uiSurface["title"] as? String, "OwO Macros")
            let desc = uiSurface["description"] as? String ?? ""
            expect("owo-component.json ui_surface.description is non-empty",
                   !desc.isEmpty && desc.count <= 256, true)
            let bundleDir = uiSurface["bundle_dir"] as? String ?? ""
            expect("owo-component.json ui_surface.bundle_dir is ui",
                   bundleDir, "ui")
            if let rawIcon = uiSurface["icon"] {
                let icon = rawIcon as? String ?? ""
                expect("owo-component.json ui_surface.icon is /icons/owo-macros.svg",
                       icon, "/icons/owo-macros.svg")
            } else {
                failed += 1
                print("FAIL  owo-component.json ui_surface missing icon")
            }
            if let abilitiesSurfaces = buildMacrosAbilityManifest()["surfaces"] as? [[String: Any]],
               let primarySurface = abilitiesSurfaces.first {
                expect("owo-component.json ui_surface.surface matches AbilityManifest primary surface",
                       uiSurface["surface"] as? String, primarySurface["surface"] as? String)
                expect("owo-component.json ui_surface.title matches AbilityManifest primary title",
                       uiSurface["title"] as? String, primarySurface["title"] as? String)
            } else {
                failed += 1
                print("FAIL  buildMacrosAbilityManifest missing primary surface")
            }
        } else {
            failed += 1
            print("FAIL  owo-component.json missing ui_surface object")
        }

        if let purge = manifest["purge_metadata"] as? [String: Any] {
            let allowedPurgeKeys: Set<String> = ["runtime_dir", "bundle_id", "keychain_service", "tcc_reset"]
            expect("owo-component.json purge_metadata has no unknown keys",
                   Set(purge.keys).isSubset(of: allowedPurgeKeys), true)
            expect("owo-component.json purge_metadata.runtime_dir is macros",
                   purge["runtime_dir"] as? String, macrosServiceName)
            expect("owo-component.json purge_metadata.bundle_id matches macrosBundleIdentifier",
                   purge["bundle_id"] as? String, macrosBundleIdentifier)
            expect("owo-component.json purge_metadata.keychain_service matches macrosBundleIdentifier",
                   purge["keychain_service"] as? String, macrosBundleIdentifier)
            expect("owo-component.json purge_metadata.tcc_reset is true",
                   jsonStrictBool(purge["tcc_reset"]), true)
        } else {
            failed += 1
            print("FAIL  owo-component.json missing purge_metadata object")
        }

        if let coldStart = manifest["cold_start"] as? [String: Any] {
            let allowedColdStartKeys: Set<String> = ["kind", "label"]
            expect("owo-component.json cold_start has no unknown keys",
                   Set(coldStart.keys).isSubset(of: allowedColdStartKeys), true)
            expect("owo-component.json cold_start.kind is app_bundle",
                   coldStart["kind"] as? String, "app_bundle")
            expect("owo-component.json cold_start.label matches macrosBundleIdentifier",
                   coldStart["label"] as? String, macrosBundleIdentifier)
        } else {
            failed += 1
            print("FAIL  owo-component.json missing cold_start object")
        }

        if let schemaData = FileManager.default.contents(atPath: schemaPath),
           let schema = (try? JSONSerialization.jsonObject(with: schemaData)) as? [String: Any] {
            expect("bundled macros.schema.json declares Draft 2020-12 $schema",
                   schema["$schema"] as? String, "https://json-schema.org/draft/2020-12/schema")
            let props = schema["properties"] as? [String: Any]
            let sv = props?["schema_version"] as? [String: Any]
            expect("bundled macros.schema.json requires schema_version const 1",
                   jsonStrictInt64(sv?["const"]), 1)
        } else {
            failed += 1
            print("FAIL  could not read/parse macros.schema.json at \(schemaPath)")
        }
    }

    /// Tier 3 (Sim): Policy transition simulation (`missing` -> `prompt-user` -> `allow` + `allow_unapproved_exec=false` -> `deny` -> corrupted)
    /// and Tier 4 (Agent Fuzzing): `mcp-policy.toml` + `RULE-036` secret fuzzing.
    static func runPolicyTransitionSimAndFuzzTests() {
        var simConfig = MacrosConfig.default
        simConfig.actions[.f17] = MacroAction(label: "Ping", kind: .type("pong"))
        let fixedId: () -> String = { "apr_sim0123456789ab" }

        func makeSnap(_ policy: MacrosMcpPolicy) -> RpcRuntimeSnapshot {
            RpcRuntimeSnapshot(
                version: "1.0.0",
                pid: 4242,
                uptimeSecs: 50,
                nowEpochSecs: 1_700_000_000,
                config: simConfig,
                configWarning: nil,
                registeredHotkeyCount: 1,
                policy: policy,
                accessibilityGranted: true,
                automationPermissions: [:]
            )
        }

        func approvalSetFromAbilitiesGet(_ snap: RpcRuntimeSnapshot) -> Set<String> {
            let out = dispatchOwoCtlInbound(
                envelope: ["type": "req", "id": 100, "method": "abilities.get", "params": [:]],
                snapshot: snap,
                isMacroExecuting: false,
                lastConfigBlake3: nil,
                nextApprovalId: fixedId
            )
            let result = out.replyEnvelope?["result"] as? [String: Any]
            let products = (result?["products"] as? [[String: Any]]) ?? []
            let abilities = products.first?["abilities"] as? [String: Any]
            let cmds = (abilities?["commands"] as? [[String: Any]]) ?? []
            return Set(cmds.compactMap { cmd -> String? in
                (cmd["requires_approval"] as? Bool) == true ? (cmd["name"] as? String) : nil
            })
        }

        func invokeViaCtl(_ command: String, arguments: [String: Any], snap: RpcRuntimeSnapshot) -> (ok: Bool, code: String?) {
            let out = dispatchOwoCtlInbound(
                envelope: [
                    "type": "req",
                    "id": 101,
                    "method": "command.invoke",
                    "params": ["command": command, "arguments": arguments],
                ],
                snapshot: snap,
                isMacroExecuting: false,
                lastConfigBlake3: nil,
                nextApprovalId: fixedId
            )
            let ok = jsonStrictBool(out.replyEnvelope?["ok"]) ?? false
            let errCode = (out.replyEnvelope?["error"] as? [String: Any])?["code"] as? String
            return (ok, errCode)
        }

        // Phase 1: missing mcp-policy.toml -> default-open allow
        let p1 = evaluateMacrosMcpPolicy(.missing)
        let s1 = makeSnap(p1)
        expect("sim phase 1 (missing): abilities.get has zero requires_approval", approvalSetFromAbilitiesGet(s1), [])
        expect("sim phase 1 (missing): macros.set_profile succeeds directly",
               invokeViaCtl("macros.set_profile", arguments: ["keypad_profile": "wooting-uwu"], snap: s1).ok, true)
        expect("sim phase 1 (missing): macros.run_action succeeds directly",
               invokeViaCtl("macros.run_action", arguments: ["slot": "f17"], snap: s1).ok, true)

        // Phase 2: transition to opt-in prompt-user
        let p2 = evaluateMacrosMcpPolicy(.loaded("""
        schema_version = 1
        default_action = "allow"
        [services.macros]
        mode = "prompt-user"
        """))
        let s2 = makeSnap(p2)
        expect("sim phase 2 (prompt-user): abilities.get marks all 9 destructive commands requires_approval",
               approvalSetFromAbilitiesGet(s2), [
                   "macros.set_action", "macros.remove_action", "macros.set_profile",
                   "macros.set_hop_hotkey", "macros.run_action",
                   "macros.hop", "macros.set_enabled", "macros.set_hop_settings", "macros.repair_config",
               ])
        expect("sim phase 2 (prompt-user): macros.set_profile returns APPROVAL_REQUIRED",
               invokeViaCtl("macros.set_profile", arguments: ["keypad_profile": "wooting-uwu"], snap: s2).code, "APPROVAL_REQUIRED")
        expect("sim phase 2 (prompt-user): macros.run_action returns APPROVAL_REQUIRED",
               invokeViaCtl("macros.run_action", arguments: ["slot": "f17"], snap: s2).code, "APPROVAL_REQUIRED")

        // Phase 3: transition to allow + allow_unapproved_exec = false
        let p3 = evaluateMacrosMcpPolicy(.loaded("""
        schema_version = 1
        default_action = "allow"
        [services.macros]
        mode = "allow"
        allow_unapproved_writes = true
        allow_unapproved_exec = false
        """))
        let s3 = makeSnap(p3)
        expect("sim phase 3 (allow + exec gate): abilities.get marks only exec commands requires_approval",
               approvalSetFromAbilitiesGet(s3), ["macros.run_action", "macros.hop"])
        expect("sim phase 3 (allow + exec gate): macros.set_profile succeeds directly",
               invokeViaCtl("macros.set_profile", arguments: ["keypad_profile": "wooting-uwu"], snap: s3).ok, true)
        expect("sim phase 3 (allow + exec gate): macros.run_action returns APPROVAL_REQUIRED",
               invokeViaCtl("macros.run_action", arguments: ["slot": "f17"], snap: s3).code, "APPROVAL_REQUIRED")

        // Phase 4: transition to explicit deny
        let p4 = evaluateMacrosMcpPolicy(.loaded("""
        schema_version = 1
        default_action = "allow"
        [services.macros]
        mode = "deny"
        """))
        let s4 = makeSnap(p4)
        expect("sim phase 4 (deny): macros.get_status returns POLICY_DENIED",
               invokeViaCtl("macros.get_status", arguments: [:], snap: s4).code, "POLICY_DENIED")
        expect("sim phase 4 (deny): macros.set_profile returns POLICY_DENIED",
               invokeViaCtl("macros.set_profile", arguments: ["keypad_profile": "wooting-uwu"], snap: s4).code, "POLICY_DENIED")

        // Phase 5: transition to corrupted / malformed policy file -> fail closed to .off
        let p5 = evaluateMacrosMcpPolicy(.loaded("schema_version = 1\n[services.macros\nmode = \"allow\"\n"))
        let s5 = makeSnap(p5)
        expect("sim phase 5 (corrupted): evaluates to .off", p5.tier, .off)
        expect("sim phase 5 (corrupted): macros.get_status returns POLICY_DENIED",
               invokeViaCtl("macros.get_status", arguments: [:], snap: s5).code, "POLICY_DENIED")

        // Tier 4 (Agent Fuzzing): adversarial mcp-policy.toml inputs must all fail closed to .off (zero privilege escalation)
        let adversarialPolicies: [(String, String)] = [
            ("unknown tier", "schema_version = 1\ndefault_action = \"superadmin\"\n"),
            ("unknown services.macros mode", "schema_version = 1\ndefault_action = \"allow\"\n[services.macros]\nmode = \"root\"\n"),
            ("conflicting duplicate default_action", "schema_version = 1\ndefault_action = \"deny\"\ndefault_action = \"allow\"\n"),
            ("conflicting duplicate mode", "schema_version = 1\ndefault_action = \"allow\"\n[services.macros]\nmode = \"deny\"\nmode = \"allow\"\n"),
            ("duplicate allow_unapproved_writes", "schema_version = 1\ndefault_action = \"allow\"\n[services.macros]\nmode = \"allow\"\nallow_unapproved_writes = false\nallow_unapproved_writes = true\n"),
            ("duplicate allow_unapproved_exec", "schema_version = 1\ndefault_action = \"allow\"\n[services.macros]\nmode = \"allow\"\nallow_unapproved_exec = false\nallow_unapproved_exec = true\n"),
            ("string true for allow_unapproved_writes", "schema_version = 1\ndefault_action = \"allow\"\n[services.macros]\nmode = \"allow\"\nallow_unapproved_writes = \"true\"\n"),
            ("uppercase TRUE for allow_unapproved_exec", "schema_version = 1\ndefault_action = \"allow\"\n[services.macros]\nmode = \"allow\"\nallow_unapproved_exec = TRUE\n"),
            ("empty allow_unapproved_writes", "schema_version = 1\ndefault_action = \"allow\"\n[services.macros]\nmode = \"allow\"\nallow_unapproved_writes =\n"),
            ("unknown key in services.macros", "schema_version = 1\ndefault_action = \"allow\"\n[services.macros]\nmode = \"allow\"\nbypass_all = true\n"),
            ("fail_closed_on_invalid = false", "schema_version = 1\ndefault_action = \"allow\"\nfail_closed_on_invalid = false\n"),
            ("immutable_via_mcp = false", "schema_version = 1\ndefault_action = \"allow\"\nimmutable_via_mcp = false\n"),
            ("array of tables injection", "schema_version = 1\ndefault_action = \"allow\"\n[[services.macros]]\nmode = \"allow\"\n"),
            ("unterminated multiline array", "schema_version = 1\ndefault_action = \"allow\"\n[profiles.dev]\ntool_allowlist = [\n\"owo_macros_get_status\"\n"),
            ("services.macros missing mode", "schema_version = 1\ndefault_action = \"allow\"\n[services.macros]\nallow_unapproved_writes = true\n"),
            ("NUL byte in mode", "schema_version = 1\ndefault_action = \"allow\"\n[services.macros]\nmode = \"allow\0\"\n"),
            ("missing default_action", "schema_version = 1\n[services.macros]\nmode = \"allow\"\n"),
        ]
        for (label, raw) in adversarialPolicies {
            let evaluated = evaluateMacrosMcpPolicy(.loaded(raw))
            expect("fuzz policy '\(label)' fails closed to .off", evaluated.tier, .off)
            expect("fuzz policy '\(label)' has non-empty reason", (evaluated.reason ?? "").isEmpty, false)
        }

        // Tier 4 (Agent Fuzzing): RULE-036 secrets in tool arguments must be rejected even under default-open allow
        let secretPayloads: [(String, [String: Any])] = [
            ("GitHub PAT in set_action type", ["slot": "f17", "type": "ghp_0123456789abcdefghijklmnopqrstuvwxyz"]),
            ("OpenAI key in set_action label", ["slot": "f17", "label": "sk-proj-0123456789abcdefghijklmno", "type": "ok"]),
            ("AWS key in set_action type", ["slot": "f17", "type": "AKIAIOSFODNN7EXAMPLE"]),
            ("PEM private key in set_action type", ["slot": "f17", "type": "-----BEGIN OPENSSH PRIVATE KEY-----"]),
        ]
        for (label, args) in secretPayloads {
            let res = invokeViaCtl("macros.set_action", arguments: args, snap: s1)
            expect("fuzz RULE-036 '\(label)' rejected with SECRET_REJECTED under allow", res.code, "SECRET_REJECTED")
            expect("fuzz RULE-036 '\(label)' never succeeds", res.ok, false)
        }

        // MARK: - Action Parity (#40): describeMacrosService vs AbilityManifest, New Tools, Concrete output_schema, Fuzzing

        func validateJSONAgainstSchema(_ value: Any, schema: [String: Any], path: String = "$") -> [String] {
            var errors: [String] = []
            guard let expectedType = schema["type"] as? String else {
                return ["\(path): schema missing 'type'"]
            }
            switch expectedType {
            case "string":
                guard let str = value as? String else {
                    return ["\(path): expected string, got \(type(of: value))"]
                }
                if let minLen = schema["minLength"] as? Int, str.count < minLen {
                    errors.append("\(path): string shorter than minLength \(minLen)")
                }
                if let maxLen = schema["maxLength"] as? Int, str.count > maxLen {
                    errors.append("\(path): string longer than maxLength \(maxLen)")
                }
                if let allowed = schema["enum"] as? [String], !allowed.contains(str) {
                    errors.append("\(path): value '\(str)' not in enum \(allowed)")
                }
            case "boolean":
                if jsonStrictBool(value) == nil {
                    errors.append("\(path): expected boolean")
                }
            case "integer":
                guard let intVal = jsonStrictInt64(value) else {
                    return ["\(path): expected integer"]
                }
                if let minVal = schema["minimum"] as? Int, intVal < Int64(minVal) {
                    errors.append("\(path): integer \(intVal) < minimum \(minVal)")
                }
                if let maxVal = schema["maximum"] as? Int, intVal > Int64(maxVal) {
                    errors.append("\(path): integer \(intVal) > maximum \(maxVal)")
                }
            case "array":
                guard let arr = value as? [Any] else {
                    return ["\(path): expected array"]
                }
                if let minItems = schema["minItems"] as? Int, arr.count < minItems {
                    errors.append("\(path): array shorter than minItems \(minItems)")
                }
                if let maxItems = schema["maxItems"] as? Int, arr.count > maxItems {
                    errors.append("\(path): array longer than maxItems \(maxItems)")
                }
                if let unique = schema["uniqueItems"] as? Bool, unique {
                    let strings = arr.compactMap { $0 as? String }
                    if strings.count == arr.count && Set(strings).count != strings.count {
                        errors.append("\(path): array violates uniqueItems")
                    }
                }
                if let itemSchema = schema["items"] as? [String: Any] {
                    for (idx, item) in arr.enumerated() {
                        errors.append(contentsOf: validateJSONAgainstSchema(item, schema: itemSchema, path: "\(path)[\(idx)]"))
                    }
                }
            case "object":
                guard let obj = value as? [String: Any] else {
                    return ["\(path): expected object"]
                }
                let props = (schema["properties"] as? [String: [String: Any]]) ?? [:]
                if let req = schema["required"] as? [String] {
                    for key in req where obj[key] == nil {
                        errors.append("\(path): missing required key '\(key)'")
                    }
                }
                for (key, val) in obj {
                    if let propSchema = props[key] {
                        errors.append(contentsOf: validateJSONAgainstSchema(val, schema: propSchema, path: "\(path).\(key)"))
                    } else if let addlBool = schema["additionalProperties"] as? Bool {
                        if !addlBool {
                            errors.append("\(path): unexpected additional property '\(key)'")
                        }
                    } else if let addlSchema = schema["additionalProperties"] as? [String: Any] {
                        errors.append(contentsOf: validateJSONAgainstSchema(val, schema: addlSchema, path: "\(path).\(key)"))
                    }
                }
            default:
                errors.append("\(path): unsupported schema type '\(expectedType)'")
            }
            return errors
        }

        // 1. Exact parity between describeMacrosService() (control.sock) and buildMacrosAbilityManifest() (owod.sock)
        let descParity = describeMacrosService(version: "0.1.0")
        let descTools = (descParity["tools"] as? [[String: Any]]) ?? []
        let descActionSet = Set(descTools.compactMap { ($0["name"] as? String).map { String($0.dropFirst("owo_macros_".count)) } })
        let manifestParity = buildMacrosAbilityManifest(policy: .defaultOpen)
        let manifestCommands = (manifestParity["commands"] as? [[String: Any]]) ?? []
        let manifestActionSet = Set(manifestCommands.compactMap { ($0["name"] as? String).map { String($0.dropFirst("macros.".count)) } })
        expect("parity: describeMacrosService and AbilityManifest expose identical 18 actions", descActionSet, manifestActionSet)
        expect("parity: describeMacrosService includes owo_macros_version and owo_macros_health",
               descActionSet.contains("version") && descActionSet.contains("health"), true)
        expect("parity: reset_config resolves to repair_config", MacrosTool.resolve("reset_config"), .repairConfig)
        expect("parity: owo_macros_reset_config resolves to repair_config", MacrosTool.resolve("owo_macros_reset_config"), .repairConfig)

        // 2. Concrete Draft 2020-12 output_schema for EVERY command + runtime payload conformance
        var parityConfig = MacrosConfig.default
        parityConfig.actions[.f17] = MacroAction(label: "Approve", kind: .type("yes"))
        parityConfig.actions[.f18] = MacroAction(label: "No", kind: .type("no"))
        let paritySnap = RpcRuntimeSnapshot(
            version: "0.1.0",
            pid: 4242,
            uptimeSecs: 120,
            nowEpochSecs: 1_700_000_000,
            config: parityConfig,
            configWarning: nil,
            registeredHotkeyCount: 4,
            policy: .defaultOpen,
            accessibilityGranted: true,
            automationPermissions: [FallbackTerminal.ghostty.bundleID: "granted"],
            negotiatedProtocolSemver: "2.0.0"
        )
        var brokenSnap = paritySnap
        brokenSnap.configWarning = "macros.toml syntax error on line 2"

        let sampleCalls: [(String, [String: Any], RpcRuntimeSnapshot)] = [
            ("macros.get_status", [:], paritySnap),
            ("macros.list_actions", [:], paritySnap),
            ("macros.get_profile", [:], paritySnap),
            ("macros.permission_status", [:], paritySnap),
            ("macros.request_permission", ["permission": "accessibility"], paritySnap),
            ("macros.open_permission_settings", ["permission": "accessibility"], paritySnap),
            ("macros.set_action", ["slot": "f16", "label": "Hi", "type": "hello"], paritySnap),
            ("macros.remove_action", ["slot": "f17"], paritySnap),
            ("macros.set_profile", ["keypad_profile": "wooting-uwu"], paritySnap),
            ("macros.set_hop_hotkey", ["hop_hotkey": "F14"], paritySnap),
            ("macros.run_action", ["slot": "f17"], paritySnap),
            ("macros.hop", [:], paritySnap),
            ("macros.set_enabled", ["enabled": false], paritySnap),
            ("macros.set_hop_settings", ["mux_probe_timeout_ms": 250, "fallback_terminals": ["iterm2", "ghostty"]], paritySnap),
            ("macros.reload_config", [:], paritySnap),
            ("macros.repair_config", [:], brokenSnap),
            ("macros.version", [:], paritySnap),
            ("macros.health", [:], paritySnap),
        ]
        expect("parity: sampleCalls covers all 18 commands", sampleCalls.count, manifestCommands.count)
        let schemaByName = Dictionary<String, [String: Any]>(uniqueKeysWithValues: manifestCommands.compactMap { cmd -> (String, [String: Any])? in
            guard let name = cmd["name"] as? String, let schema = cmd["output_schema"] as? [String: Any] else { return nil }
            return (name, schema)
        })
        for (cmdName, args, snap) in sampleCalls {
            let schema = schemaByName[cmdName] ?? [:]
            let reqKeys = (schema["required"] as? [String]) ?? []
            let props = (schema["properties"] as? [String: Any]) ?? [:]
            expect("output_schema \(cmdName) is concrete (non-empty required)", reqKeys.isEmpty, false)
            expect("output_schema \(cmdName) is concrete (non-empty properties)", props.isEmpty, false)
            expect("output_schema \(cmdName) sets additionalProperties = false", schema["additionalProperties"] as? Bool, false)

            let ctlOut = dispatchOwoCtlInbound(
                envelope: ["type": "req", "id": 99, "method": "command.invoke", "params": ["command": cmdName, "arguments": args]],
                snapshot: snap,
                isMacroExecuting: false,
                lastConfigBlake3: nil,
                nextApprovalId: { "apr_schema0000000000000000000000" }
            )
            expect("output_schema \(cmdName) command.invoke ok", ctlOut.replyEnvelope?["ok"] as? Bool, true)
            let outputObj = ((ctlOut.replyEnvelope?["result"] as? [String: Any])?["output"] as? [String: Any]) ?? [:]
            let schemaErrors = validateJSONAgainstSchema(outputObj, schema: schema)
            expect("output_schema \(cmdName) validates runtime payload (\(schemaErrors.joined(separator: "; ")))", schemaErrors.isEmpty, true)
        }

        // 3. Unit tests for set_enabled, set_hop_settings, reload_config, repair_config, hop, version, health over control.sock
        func callControlSock(_ toolName: String, args: [String: Any], snap: RpcRuntimeSnapshot) -> (ok: Bool, errCode: Int?, payload: [String: Any]?, sideEffect: RpcSideEffect) {
            let reqObj: [String: Any] = [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": ["name": toolName, "arguments": args],
            ]
            let reqData = (try? JSONSerialization.data(withJSONObject: reqObj, options: [])) ?? Data()
            let out = dispatchRpcFrame(reqData, snapshot: snap, nextApprovalId: { "apr_parity0000000000000000000000" })
            guard let resp = try? JSONSerialization.jsonObject(with: out.responseData, options: []) as? [String: Any] else {
                return (false, nil, nil, out.sideEffect)
            }
            if let err = resp["error"] as? [String: Any] {
                return (false, (err["code"] as? NSNumber)?.intValue, nil, out.sideEffect)
            }
            if let result = resp["result"] as? [String: Any],
               let content = result["content"] as? [[String: Any]],
               let text = content.first?["text"] as? String,
               let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: []) as? [String: Any] {
                return (true, nil, parsed, out.sideEffect)
            }
            return (true, nil, nil, out.sideEffect)
        }

        // set_enabled TOML round-trip
        let disableRes = callControlSock("owo_macros_set_enabled", args: ["enabled": false], snap: paritySnap)
        expect("set_enabled(false) succeeds", disableRes.ok, true)
        expect("set_enabled(false) returns enabled = false", disableRes.payload?["enabled"] as? Bool, false)
        if case .applyConfigToml(let toml, _) = disableRes.sideEffect,
           case .success(let reparsed) = parseMacrosToml(toml) {
            expect("set_enabled(false) writes enabled = false in macros.toml", reparsed.enabled, false)
        } else {
            expect("set_enabled(false) emits valid applyConfigToml", false, true)
        }
        expect("set_enabled fails closed when configWarning != nil",
               callControlSock("owo_macros_set_enabled", args: ["enabled": true], snap: brokenSnap).errCode, -32000)

        // set_hop_settings round-trip (both fields, timeout only, terminals only)
        let hopSettingsRes = callControlSock(
            "owo_macros_set_hop_settings",
            args: ["mux_probe_timeout_ms": 50, "fallback_terminals": ["terminal", "iterm2", "ghostty"]],
            snap: paritySnap
        )
        expect("set_hop_settings(50, [terminal,iterm2,ghostty]) succeeds", hopSettingsRes.ok, true)
        if case .applyConfigToml(let toml, _) = hopSettingsRes.sideEffect,
           case .success(let reparsed) = parseMacrosToml(toml) {
            expect("set_hop_settings writes mux_probe_timeout_ms = 50", reparsed.muxProbeTimeoutMs, 50)
            expect("set_hop_settings preserves fallback_terminals order",
                   reparsed.fallbackTerminals, [.terminal, .iterm2, .ghostty])
        } else {
            expect("set_hop_settings emits valid applyConfigToml", false, true)
        }
        let hopTimeoutOnly = callControlSock("owo_macros_set_hop_settings", args: ["mux_probe_timeout_ms": 2000], snap: paritySnap)
        expect("set_hop_settings(2000) upper bound succeeds", hopTimeoutOnly.ok, true)
        expect("set_hop_settings(2000) keeps existing fallback_terminals",
               hopTimeoutOnly.payload?["fallback_terminals"] as? [String], ["ghostty", "iterm2"])
        expect("set_hop_settings fails closed when configWarning != nil",
               callControlSock("owo_macros_set_hop_settings", args: ["mux_probe_timeout_ms": 300], snap: brokenSnap).errCode, -32000)

        // repair_config gating & replacement validation
        expect("repair_config refuses healthy config without force",
               callControlSock("owo_macros_repair_config", args: [:], snap: paritySnap).errCode, -32602)
        let forceReset = callControlSock("owo_macros_repair_config", args: ["force": true], snap: paritySnap)
        expect("repair_config allows healthy config with force: true", forceReset.ok, true)
        expect("repair_config force reset reports mode = reset", forceReset.payload?["mode"] as? String, "reset")
        let replaceToml = "schema_version = 1\n\n[macros]\nenabled = true\nkeypad_profile = \"wooting-uwu\"\nhop_hotkey = \"F13\"\nmux_probe_timeout_ms = 300\nfallback_terminals = [\"iterm2\"]\n"
        let brokenReplace = callControlSock("owo_macros_repair_config", args: ["toml": replaceToml], snap: brokenSnap)
        expect("repair_config replaces malformed config with validated toml", brokenReplace.ok, true)
        expect("repair_config replace reports mode = replace", brokenReplace.payload?["mode"] as? String, "replace")
        expect("repair_config replace reports keypad_profile = wooting-uwu", brokenReplace.payload?["keypad_profile"] as? String, "wooting-uwu")

        // version & health callable over control.sock tools/call and enforce identical policy across control.sock and owod.sock
        let verRpc = callControlSock("owo_macros_version", args: [:], snap: paritySnap)
        expect("control.sock tools/call owo_macros_version succeeds", verRpc.ok, true)
        expect("control.sock tools/call owo_macros_version returns protocol_semver 2.0.0", verRpc.payload?["protocol_semver"] as? String, "2.0.0")
        let hlthRpc = callControlSock("owo_macros_health", args: [:], snap: paritySnap)
        expect("control.sock tools/call owo_macros_health succeeds", hlthRpc.ok, true)
        expect("control.sock tools/call owo_macros_health returns healthy", hlthRpc.payload?["status"] as? String, "healthy")
        for (tierLabel, tier, expectAllowed) in [
            ("allow", McpPolicyTier.allow, true),
            ("read-only", McpPolicyTier.readOnly, true),
            ("off", McpPolicyTier.off, false),
            ("deny", McpPolicyTier.deny, false),
        ] {
            var tierSnap = paritySnap
            tierSnap.policy = MacrosMcpPolicy(tier: tier)
            for action in ["version", "health"] {
                let rpcAllowed = callControlSock("owo_macros_\(action)", args: [:], snap: tierSnap).ok
                let ctlOut = dispatchOwoCtlInbound(
                    envelope: ["type": "req", "id": 77, "method": "command.invoke", "params": ["command": "macros.\(action)", "arguments": [:]]],
                    snapshot: tierSnap,
                    isMacroExecuting: false,
                    lastConfigBlake3: nil,
                    nextApprovalId: { "apr_pol0000000000000000000000000" }
                )
                let ctlAllowed = (ctlOut.replyEnvelope?["ok"] as? Bool) == true
                expect("policy parity (\(tierLabel)) \(action) control.sock == \(expectAllowed)", rpcAllowed, expectAllowed)
                expect("policy parity (\(tierLabel)) \(action) owod.sock == \(expectAllowed)", ctlAllowed, expectAllowed)
            }
        }

        // 4. Tier 4 (Agent Fuzzing): invalid inputs on all new tools must fail with -32602 or SECRET_REJECTED
        let fuzzInvalidCalls: [(String, String, [String: Any], RpcRuntimeSnapshot, Int)] = [
            ("set_enabled string true", "owo_macros_set_enabled", ["enabled": "true"], paritySnap, -32602),
            ("set_enabled integer 1", "owo_macros_set_enabled", ["enabled": 1], paritySnap, -32602),
            ("set_enabled unknown arg", "owo_macros_set_enabled", ["enabled": true, "extra": 1], paritySnap, -32602),
            ("set_hop_settings empty", "owo_macros_set_hop_settings", [:], paritySnap, -32602),
            ("set_hop_settings timeout 49", "owo_macros_set_hop_settings", ["mux_probe_timeout_ms": 49], paritySnap, -32602),
            ("set_hop_settings timeout 2001", "owo_macros_set_hop_settings", ["mux_probe_timeout_ms": 2001], paritySnap, -32602),
            ("set_hop_settings timeout negative", "owo_macros_set_hop_settings", ["mux_probe_timeout_ms": -100], paritySnap, -32602),
            ("set_hop_settings timeout bool", "owo_macros_set_hop_settings", ["mux_probe_timeout_ms": true], paritySnap, -32602),
            ("set_hop_settings timeout string", "owo_macros_set_hop_settings", ["mux_probe_timeout_ms": "500"], paritySnap, -32602),
            ("set_hop_settings duplicate terminal", "owo_macros_set_hop_settings", ["fallback_terminals": ["ghostty", "ghostty"]], paritySnap, -32602),
            ("set_hop_settings unknown terminal", "owo_macros_set_hop_settings", ["fallback_terminals": ["alacritty"]], paritySnap, -32602),
            ("set_hop_settings non-array terminal", "owo_macros_set_hop_settings", ["fallback_terminals": "ghostty"], paritySnap, -32602),
            ("hop unknown arg", "owo_macros_hop", ["target": "ghostty"], paritySnap, -32602),
            ("reload_config unknown arg", "owo_macros_reload_config", ["force": true], paritySnap, -32602),
            ("repair_config invalid force type", "owo_macros_repair_config", ["force": "yes"], brokenSnap, -32602),
            ("repair_config malformed replacement toml", "owo_macros_repair_config", ["toml": "schema_version = 1\n[macros\n"], brokenSnap, -32602),
            ("repair_config wrong schema_version", "owo_macros_repair_config", ["toml": "schema_version = 99\n"], brokenSnap, -32602),
            ("repair_config empty toml", "owo_macros_repair_config", ["toml": ""], brokenSnap, -32602),
            ("repair_config RULE-036 secret in toml", "owo_macros_repair_config", ["toml": "schema_version = 1\n[macros.actions.f16]\ntype = \"ghp_0123456789abcdefghijklmnopqrstuvwxyz\"\n"], brokenSnap, rpcErrorSecretRejected),
            ("version rejects args", "owo_macros_version", ["verbose": true], paritySnap, -32602),
            ("health rejects args", "owo_macros_health", ["verbose": true], paritySnap, -32602),
        ]
        for (label, toolName, args, snap, expectedCode) in fuzzInvalidCalls {
            let res = callControlSock(toolName, args: args, snap: snap)
            expect("fuzz #40 '\(label)' fails with \(expectedCode)", res.errCode, expectedCode)
            expect("fuzz #40 '\(label)' never succeeds", res.ok, false)
        }

        // Wave 3 (#51): StageDockerPlanner rollback-on-AX-failure and registerCarbonBindings partial/full failure tracking
        do {
            let rectA = StageRect(x: 100, y: 100, width: 800, height: 600)
            let eventA = StageEvent(rect: rectA, visible: true, focused: true, nativeFullscreen: false)
            var planner = StageDockerPlanner()
            let saved = planner
            let cmd1 = planner.plan(next: eventA, targetWindowFullScreen: false)
            expect("StageDockerPlanner emits applyFrame on first visible event", cmd1, .applyFrame(rectA, raise: true))
            // Simulate AXError failure rollback: caller restores previous planner so retry re-emits applyFrame.
            planner = saved
            let cmdRetry = planner.plan(next: eventA, targetWindowFullScreen: false)
            expect("StageDockerPlanner re-emits applyFrame after AXError rollback", cmdRetry, .applyFrame(rectA, raise: true))
            // Duplicate event after successful apply emits noop.
            let cmdDup = planner.plan(next: eventA, targetWindowFullScreen: false)
            expect("StageDockerPlanner deduplicates identical event after success", cmdDup, .noop)
            // Focus regain emits raise; rollback on AXRaise failure allows retry.
            let unfocused = StageEvent(rect: rectA, visible: true, focused: false, nativeFullscreen: false)
            _ = planner.plan(next: unfocused, targetWindowFullScreen: false)
            let beforeRaise = planner
            expect("StageDockerPlanner emits raise on focus regain", planner.plan(next: eventA, targetWindowFullScreen: false), .raise)
            planner = beforeRaise
            expect("StageDockerPlanner re-emits raise after AXRaise failure rollback", planner.plan(next: eventA, targetWindowFullScreen: false), .raise)
            // Hide emits hide; rollback on AXMinimized failure allows retry.
            let hidden = StageEvent(rect: rectA, visible: false, focused: false, nativeFullscreen: false)
            let beforeHide = planner
            expect("StageDockerPlanner emits hide when visible flips false", planner.plan(next: hidden, targetWindowFullScreen: false), .hide)
            planner = beforeHide
            expect("StageDockerPlanner re-emits hide after AXMinimized failure rollback", planner.plan(next: hidden, targetWindowFullScreen: false), .hide)
        }

        do {
            let bindings = resolveCarbonHotkeys(.default) ?? []
            expect("default config resolves 4 Carbon bindings", bindings.count, 4)
            let masks = [0, 1, 2, 4, 8]

            // All succeed
            let allOk = registerCarbonBindings(bindings, modifierMasks: masks) { _, _, _ in 0 }
            expect("registerCarbonBindings all-ok reports full binding count", allOk.registeredBindingCount, 4)
            expect("registerCarbonBindings all-ok reports 20 combos", allOk.registeredComboCount, 20)
            expect("registerCarbonBindings all-ok reports 0 failures", allOk.failures.count, 0)

            // Partial failure: 2 of 4 bindings fail base registration (status -9878 / eventHotKeyExistsErr)
            let partial = registerCarbonBindings(bindings, modifierMasks: masks) { index, _, modifiers in
                if (index == 1 || index == 3) && modifiers == 0 { return -9878 }
                return 0
            }
            expect("registerCarbonBindings partial failure reports actual 2 registered bindings", partial.registeredBindingCount, 2)
            expect("registerCarbonBindings partial failure reports 18 combos", partial.registeredComboCount, 18)
            expect("registerCarbonBindings partial failure records 2 failures", partial.failures.count, 2)
            expect("registerCarbonBindings partial failure preserves OSStatus", partial.failures.first?.status, -9878)

            // Total failure
            let allFail = registerCarbonBindings(bindings, modifierMasks: masks) { _, _, _ in -9878 }
            expect("registerCarbonBindings total failure reports 0 registered bindings", allFail.registeredBindingCount, 0)
            expect("registerCarbonBindings total failure reports 0 combos", allFail.registeredComboCount, 0)
            expect("registerCarbonBindings total failure records all 20 failures", allFail.failures.count, 20)
        }

        // Issue #57 ([LOG-03]): Standardized JSONL logger (level precedence, owo.toml [logging], ADR-0002 redaction, O_NOFOLLOW, rotation)
        do {
            // 1. Level ordering & parsing
            expect("trace allows trace", OwoLogLevel.trace.allows(.trace), true)
            expect("info allows info", OwoLogLevel.info.allows(.info), true)
            expect("info allows warn", OwoLogLevel.info.allows(.warn), true)
            expect("info allows error", OwoLogLevel.info.allows(.error), true)
            expect("info blocks debug", OwoLogLevel.info.allows(.debug), false)
            expect("info blocks trace", OwoLogLevel.info.allows(.trace), false)
            expect("off blocks error", OwoLogLevel.off.allows(.error), false)
            expect("trace blocks off", OwoLogLevel.trace.allows(.off), false)
            expect("OwoLogLevel.parse case-insensitive", OwoLogLevel.parse("  DEBUG "), .debug)
            expect("OwoLogLevel.parse rejects unknown", OwoLogLevel.parse("verbose"), nil)

            // 2. OWO_LOG env directive parsing
            expect("parseOwoLogEnv bare level", parseOwoLogEnv("debug", service: "macros"), .debug)
            expect("parseOwoLogEnv specific overrides bare", parseOwoLogEnv("info,macros=trace,owod=warn", service: "macros"), .trace)
            expect("parseOwoLogEnv falls back to bare for other service", parseOwoLogEnv("info,mux=trace", service: "macros"), .info)
            expect("parseOwoLogEnv nil when only other service specified", parseOwoLogEnv("mux=debug", service: "macros"), nil)

            // 3. owo.toml [logging] + [logging.services] parsing & precedence
            let sampleOwoToml = """
            schema_version = 1

            [theme]
            preset = "owo_brass"

            [logging]
            level = "warn" # global default
            max_file_mb = 20
            max_rotated_files = 7

            [logging.services]
            mux = 'debug'
            macros = 'trace'
            """
            let parsedCfg = parseOwoTomlLogging(sampleOwoToml)
            expect("parseOwoTomlLogging global level", parsedCfg.level, .warn)
            expect("parseOwoTomlLogging single-quoted service override", parsedCfg.serviceLevels["macros"], .trace)
            expect("parseOwoTomlLogging max_file_mb", parsedCfg.maxFileMb, 20)
            expect("parseOwoTomlLogging max_rotated_files", parsedCfg.maxRotatedFiles, 7)

            // Precedence: OWO_LOG > logging.services.macros > logging.level > info
            expect("precedence: OWO_LOG wins over service override",
                   OwoLogger(service: "macros", config: parsedCfg, envRaw: "error").effectiveLevel, .error)
            expect("precedence: logging.services.macros wins over logging.level",
                   OwoLogger(service: "macros", config: parsedCfg, envRaw: nil).effectiveLevel, .trace)
            var globalOnlyCfg = OwoLoggingConfig.default
            globalOnlyCfg.level = .warn
            expect("precedence: logging.level wins over default info",
                   OwoLogger(service: "macros", config: globalOnlyCfg, envRaw: nil).effectiveLevel, .warn)
            expect("precedence: default is info",
                   OwoLogger(service: "macros", config: .default, envRaw: nil).effectiveLevel, .info)

            // owod config.get [logging] JSON parsing (rejects bool coercion)
            let ctlCfg = parseOwoCtlLoggingConfig([
                "logging": [
                    "level": "warn",
                    "max_file_mb": 300,
                    "max_rotated_files": 0,
                    "services": ["macros": "debug"],
                ],
            ])
            expect("parseOwoCtlLoggingConfig level", ctlCfg.level, .warn)
            expect("parseOwoCtlLoggingConfig service level", ctlCfg.serviceLevels["macros"], .debug)
            expect("parseOwoCtlLoggingConfig clamps max_file_mb to 256", ctlCfg.maxFileMb, 256)
            expect("parseOwoCtlLoggingConfig clamps max_rotated_files to 1", ctlCfg.maxRotatedFiles, 1)
            let boolCfg = parseOwoCtlLoggingConfig([
                "logging": ["max_file_mb": true, "max_rotated_files": false],
            ])
            expect("parseOwoCtlLoggingConfig ignores boolean max_file_mb", boolCfg.maxFileMb, owoLogDefaultMaxFileMb)
            expect("parseOwoCtlLoggingConfig ignores boolean max_rotated_files", boolCfg.maxRotatedFiles, owoLogDefaultMaxRotatedFiles)

            // 4. Timestamp formatting (UTC RFC 3339 ms)
            expect("formatOwoLogTimestamp epoch", formatOwoLogTimestamp(Date(timeIntervalSince1970: 0)), "1970-01-01T00:00:00.000Z")
            expect("formatOwoLogTimestamp known date",
                   formatOwoLogTimestamp(Date(timeIntervalSince1970: 1_796_922_000.123)),
                   "2026-12-10T17:00:00.123Z")

            // 5. ADR-0002 redaction (keys + values + nested objects/arrays)
            let fakeGhToken = ["ghp", "_12345678901234567890abcd"].joined()
            let rawFields: [String: Any] = [
                "key": "macro1",
                "char_count": 12,
                "typed_text": "super secret macro text",
                "clipboard_text": "copied secret",
                "api_key": "plain-key",
                "characters": "a",
                "note": fakeGhToken,
                "nested": [
                    "authorization": "Bearer abc",
                    "safe": "ok",
                ],
                "items": ["ok", "bearer xyz", "X-OwO-Token: abc"],
            ]
            let redacted = redactLogFields(rawFields)
            expect("redaction preserves safe key", redacted["key"] as? String, "macro1")
            expect("redaction preserves structural char_count", redacted["char_count"] as? Int, 12)
            for sensitiveKey in ["typed_text", "clipboard_text", "api_key", "characters", "note"] {
                expect("redaction scrubs \(sensitiveKey)", redacted[sensitiveKey] as? String, owoLogRedacted)
            }
            let nested = redacted["nested"] as? [String: Any]
            expect("redaction scrubs nested authorization", nested?["authorization"] as? String, owoLogRedacted)
            expect("redaction preserves nested safe value", nested?["safe"] as? String, "ok")
            let items = redacted["items"] as? [Any]
            expect("redaction preserves safe array element", items?.first as? String, "ok")
            expect("redaction scrubs lowercase bearer element", items?[1] as? String, owoLogRedacted)
            expect("redaction scrubs X-OwO-Token element", items?.last as? String, owoLogRedacted)

            // Non-JSON Swift types and NaN must coerce safely instead of throwing NSInvalidArgumentException
            struct CustomMeta { let tag: String }
            let coercedLine = try? formatOwoLogRecordLine(
                now: Date(timeIntervalSince1970: 0),
                level: .info,
                service: "macros",
                target: "macros::test",
                event: "test.coercion",
                fields: ["meta": CustomMeta(tag: "ok"), "nan": Double.nan, "secret_meta": CustomMeta(tag: "Bearer leak")]
            )
            expect("formatOwoLogRecordLine coerces non-JSON Swift values safely", coercedLine != nil, true)
            expect("formatOwoLogRecordLine never leaks sensitive substring in coerced struct", coercedLine?.contains("Bearer leak") == true, false)

            // 6. JSONL sink, 0700/0600 permissions, hot reload, rotation, and O_NOFOLLOW fail-closed
            let tmpBase = (ProcessInfo.processInfo.environment["TMPDIR"] ?? "/Volumes/Tabletop/.tmp")
                .replacingOccurrences(of: "/$", with: "", options: .regularExpression)
            let testRoot = "\(tmpBase)/owo-macros-log-test-\(getpid())-\(UInt64(Date().timeIntervalSince1970 * 1_000_000))"
            defer { _ = try? FileManager.default.removeItem(atPath: testRoot) }

            let logDir = testRoot + "/logs"
            let logger = OwoLogger(
                service: "macros",
                logDir: logDir,
                config: OwoLoggingConfig(level: .info, serviceLevels: [:], maxFileMb: 1, maxRotatedFiles: 2),
                envRaw: nil,
                maxFileBytesOverride: 220
            )
            // Filtered out at info
            _ = logger.emit(.debug, target: "macros::test", event: "test.filtered", fields: [:])
            expect("debug record not written at info level", FileManager.default.fileExists(atPath: logger.logPath), false)

            // Hot-reload to debug and trigger rotation
            logger.applyConfig(OwoLoggingConfig(level: .debug, serviceLevels: [:], maxFileMb: 1, maxRotatedFiles: 2))
            // Keep tiny threshold for rotation test via fresh logger at debug
            let rotLogger = OwoLogger(
                service: "macros",
                logDir: logDir,
                config: OwoLoggingConfig(level: .debug, serviceLevels: [:], maxFileMb: 1, maxRotatedFiles: 2),
                envRaw: nil,
                maxFileBytesOverride: 220
            )
            expect("applyConfig hot-reloads effectiveLevel to debug", logger.effectiveLevel, .debug)
            for idx in 0..<4 {
                let res = rotLogger.emit(
                    .debug,
                    target: "macros::action",
                    event: "action.type",
                    sessionId: "sess_1",
                    fields: ["idx": idx, "char_count": 5, "typed_text": "never-log-me"]
                )
                let ok: Bool
                if case .success = res { ok = true } else { ok = false }
                expect("logger.emit idx=\(idx) succeeds", ok, true)
            }

            var dirSt = stat()
            expect("log dir exists", lstat(logDir, &dirSt) == 0, true)
            expect("log dir mode is 0700", Int(dirSt.st_mode & 0o777), 0o700)
            var fileSt = stat()
            expect("log file exists", lstat(logger.logPath, &fileSt) == 0, true)
            expect("log file mode is 0600", Int(fileSt.st_mode & 0o777), 0o600)
            expect("rotation created .1", FileManager.default.fileExists(atPath: logger.logPath + ".1"), true)
            expect("rotation respects maxRotatedFiles=2 (no .3)", FileManager.default.fileExists(atPath: logger.logPath + ".3"), false)

            let activeText = (try? String(contentsOfFile: logger.logPath, encoding: .utf8)) ?? ""
            let lines = activeText.split(separator: "\n").map(String.init)
            expect("active log file has at least one JSONL line", !lines.isEmpty, true)
            for line in lines {
                expect("JSONL line never contains raw typed text", line.contains("never-log-me"), false)
                let obj = line.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                expect("JSONL line is valid JSON object", obj != nil, true)
                expect("JSONL service is macros", obj?["service"] as? String, "macros")
                expect("JSONL level is debug", obj?["level"] as? String, "debug")
                expect("JSONL target", obj?["target"] as? String, "macros::action")
                expect("JSONL event", obj?["event"] as? String, "action.type")
                expect("JSONL session_id", obj?["session_id"] as? String, "sess_1")
                expect("JSONL ts ends with Z", (obj?["ts"] as? String)?.hasSuffix("Z") == true, true)
                let f = obj?["fields"] as? [String: Any]
                expect("JSONL redacts typed_text", f?["typed_text"] as? String, owoLogRedacted)
            }

            // Fail-closed: symlink log file must be refused and victim untouched
            let hardDir = testRoot + "/hardened"
            _ = try? FileManager.default.createDirectory(atPath: hardDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let victim = testRoot + "/victim.txt"
            _ = try? "untouched".write(toFile: victim, atomically: true, encoding: .utf8)
            let symLog = hardDir + "/macros.jsonl"
            expect("symlink setup", symlink(victim, symLog), 0)
            let hardLogger = OwoLogger(service: "macros", logDir: hardDir, config: .default, envRaw: nil)
            let symRejected: Bool
            if case .failure = hardLogger.emit(.info, target: "macros::test", event: "test.symlink", fields: [:]) {
                symRejected = true
            } else {
                symRejected = false
            }
            expect("logger refuses symlink macros.jsonl", symRejected, true)
            expect("symlink victim file untouched", try? String(contentsOfFile: victim, encoding: .utf8), "untouched")

            // Fail-closed: group-writable macros.jsonl (0660) must be refused
            _ = unlink(symLog)
            _ = try? "".write(toFile: symLog, atomically: true, encoding: .utf8)
            expect("chmod 0660 log file setup", chmod(symLog, 0o660), 0)
            let writableFileLogger = OwoLogger(service: "macros", logDir: hardDir, config: .default, envRaw: nil)
            let writableFileRejected: Bool
            if case .failure = writableFileLogger.emit(.info, target: "macros::test", event: "test.file_perms", fields: [:]) {
                writableFileRejected = true
            } else {
                writableFileRejected = false
            }
            expect("logger refuses group-writable macros.jsonl (0660)", writableFileRejected, true)

            // Fail-closed: group-writable log directory must be refused
            _ = unlink(symLog)
            expect("chmod 0770 setup", chmod(hardDir, 0o770), 0)
            let permRejected: Bool
            if case .failure = hardLogger.emit(.info, target: "macros::test", event: "test.perms", fields: [:]) {
                permRejected = true
            } else {
                permRejected = false
            }
            expect("logger refuses group-writable log directory", permRejected, true)
            expect("no log file created in group-writable dir", FileManager.default.fileExists(atPath: symLog), false)

            // Fail-closed: symlink log directory must be refused
            let symDir = testRoot + "/symdir"
            expect("symlink dir setup", symlink(logDir, symDir), 0)
            let symDirLogger = OwoLogger(service: "macros", logDir: symDir, config: .default, envRaw: nil)
            let symDirRejected: Bool
            if case .failure = symDirLogger.emit(.info, target: "macros::test", event: "test.symdir", fields: [:]) {
                symDirRejected = true
            } else {
                symDirRejected = false
            }
            expect("logger refuses symlink log directory", symDirRejected, true)
        }

        // Issue #60 ([LIFE-03]): lifecycle capability, lifecycle.close_windows, and lifecycle.quit unit tests
        do {
            expect("owoCtlCapabilities includes lifecycle", owoCtlCapabilities.contains("lifecycle"), true)
            let helloEnv = buildOwoCtlHelloEnvelope(id: 1, version: "0.2.0", pid: 42, instanceId: "inst-life")
            let helloCaps = (helloEnv["params"] as? [String: Any])?["capabilities"] as? [String] ?? []
            expect("hello capabilities includes lifecycle", helloCaps.contains("lifecycle"), true)
            let regEnv = buildOwoCtlRegisterEnvelope(id: 3, version: "0.2.0", pid: 42)
            let regCaps = (regEnv["params"] as? [String: Any])?["capabilities"] as? [String] ?? []
            expect("register capabilities includes lifecycle", regCaps.contains("lifecycle"), true)

            let lifeSnap = RpcRuntimeSnapshot(
                version: "0.2.0",
                pid: 42,
                uptimeSecs: 10,
                nowEpochSecs: 1_700_000_000,
                config: .default,
                configWarning: nil,
                registeredHotkeyCount: 4,
                policy: .defaultOpen,
                accessibilityGranted: true,
                automationPermissions: [:]
            )

            // lifecycle.close_windows valid cases (daemon stays active: sideEffect == .none)
            let closeAll = dispatchOwoCtlInbound(
                envelope: ["type": "req", "id": 122, "method": "lifecycle.close_windows", "params": ["all": true]],
                snapshot: lifeSnap,
                isMacroExecuting: false,
                lastConfigBlake3: nil,
                nextApprovalId: { "apr_life" }
            )
            expect("lifecycle.close_windows(all:true) ok", closeAll.replyEnvelope?["ok"] as? Bool, true)
            expect("lifecycle.close_windows(all:true) closed_count == 0",
                   (closeAll.replyEnvelope?["result"] as? [String: Any])?["closed_count"] as? Int, 0)
            expect("lifecycle.close_windows(all:true) keeps daemon active", closeAll.sideEffect, .none)

            let closeSurface = dispatchOwoCtlInbound(
                envelope: ["type": "req", "id": 124, "method": "lifecycle.close_windows", "params": ["surface": "macros"]],
                snapshot: lifeSnap,
                isMacroExecuting: false,
                lastConfigBlake3: nil,
                nextApprovalId: { "apr_life" }
            )
            expect("lifecycle.close_windows(surface) ok", closeSurface.replyEnvelope?["ok"] as? Bool, true)
            expect("lifecycle.close_windows(surface) closed_count == 0",
                   (closeSurface.replyEnvelope?["result"] as? [String: Any])?["closed_count"] as? Int, 0)
            expect("lifecycle.close_windows(surface) keeps daemon active", closeSurface.sideEffect, .none)

            let closeSurfaceAllFalse = dispatchOwoCtlInbound(
                envelope: ["type": "req", "id": 126, "method": "lifecycle.close_windows", "params": ["surface": "macros", "all": false]],
                snapshot: lifeSnap,
                isMacroExecuting: false,
                lastConfigBlake3: nil,
                nextApprovalId: { "apr_life" }
            )
            expect("lifecycle.close_windows(surface, all:false) ok", closeSurfaceAllFalse.replyEnvelope?["ok"] as? Bool, true)
            expect("lifecycle.close_windows(surface, all:false) sideEffect .none", closeSurfaceAllFalse.sideEffect, .none)

            // lifecycle.close_windows invalid cases fail closed with INVALID_PARAMS
            let badCloseCases: [(String, [String: Any])] = [
                ("empty", [:]),
                ("all:false only", ["all": false]),
                ("conflicting surface+all:true", ["surface": "macros", "all": true]),
                ("invalid surfaceId", ["surface": "BAD SURFACE!"]),
                ("unknown field", ["all": true, "extra": 1]),
            ]
            for (label, badParams) in badCloseCases {
                let res = dispatchOwoCtlInbound(
                    envelope: ["type": "req", "id": 128, "method": "lifecycle.close_windows", "params": badParams],
                    snapshot: lifeSnap,
                    isMacroExecuting: false,
                    lastConfigBlake3: nil,
                    nextApprovalId: { "apr_life" }
                )
                expect("lifecycle.close_windows invalid (\(label)) ok=false", res.replyEnvelope?["ok"] as? Bool, false)
                expect("lifecycle.close_windows invalid (\(label)) INVALID_PARAMS",
                       (res.replyEnvelope?["error"] as? [String: Any])?["code"] as? String, "INVALID_PARAMS")
                expect("lifecycle.close_windows invalid (\(label)) sideEffect .none", res.sideEffect, .none)
            }

            // lifecycle.quit valid cases
            let quitEmpty = dispatchOwoCtlInbound(
                envelope: ["type": "req", "id": 130, "method": "lifecycle.quit", "params": [:]],
                snapshot: lifeSnap,
                isMacroExecuting: false,
                lastConfigBlake3: nil,
                nextApprovalId: { "apr_life" }
            )
            expect("lifecycle.quit({}) ok", quitEmpty.replyEnvelope?["ok"] as? Bool, true)
            expect("lifecycle.quit({}) accepted", (quitEmpty.replyEnvelope?["result"] as? [String: Any])?["accepted"] as? Bool, true)
            expect("lifecycle.quit({}) exiting", (quitEmpty.replyEnvelope?["result"] as? [String: Any])?["exiting"] as? Bool, true)
            expect("lifecycle.quit({}) sideEffect", quitEmpty.sideEffect, .lifecycleQuit(reason: nil, deadlineMs: nil))

            let quitFull = dispatchOwoCtlInbound(
                envelope: ["type": "req", "id": 132, "method": "lifecycle.quit", "params": ["reason": "component_restart", "deadline_ms": 5000]],
                snapshot: lifeSnap,
                isMacroExecuting: false,
                lastConfigBlake3: nil,
                nextApprovalId: { "apr_life" }
            )
            expect("lifecycle.quit(full) ok", quitFull.replyEnvelope?["ok"] as? Bool, true)
            expect("lifecycle.quit(full) accepted", (quitFull.replyEnvelope?["result"] as? [String: Any])?["accepted"] as? Bool, true)
            expect("lifecycle.quit(full) exiting", (quitFull.replyEnvelope?["result"] as? [String: Any])?["exiting"] as? Bool, true)
            expect("lifecycle.quit(full) sideEffect", quitFull.sideEffect, .lifecycleQuit(reason: "component_restart", deadlineMs: 5000))

            // lifecycle.quit invalid cases fail closed with INVALID_PARAMS
            let badQuitCases: [(String, [String: Any])] = [
                ("deadline below 500", ["deadline_ms": 100]),
                ("deadline above 60000", ["deadline_ms": 60_001]),
                ("empty reason", ["reason": ""]),
                ("reason > 128 chars", ["reason": String(repeating: "a", count: 129)]),
                ("unknown field", ["force": true]),
            ]
            for (label, badParams) in badQuitCases {
                let res = dispatchOwoCtlInbound(
                    envelope: ["type": "req", "id": 134, "method": "lifecycle.quit", "params": badParams],
                    snapshot: lifeSnap,
                    isMacroExecuting: false,
                    lastConfigBlake3: nil,
                    nextApprovalId: { "apr_life" }
                )
                expect("lifecycle.quit invalid (\(label)) ok=false", res.replyEnvelope?["ok"] as? Bool, false)
                expect("lifecycle.quit invalid (\(label)) INVALID_PARAMS",
                       (res.replyEnvelope?["error"] as? [String: Any])?["code"] as? String, "INVALID_PARAMS")
                expect("lifecycle.quit invalid (\(label)) sideEffect .none", res.sideEffect, .none)
            }
        }
    }
}
