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

        // Legacy JSON fallback in decide(_:_:) when macrosToml is nil
        let mine = World(actions: #"[{"run": "say owo"}, {"type": "ünïcödé ok"}, {"type": "ok"}]"#)
        expect("legacy fallback run", decide(.slot(.f16), mine), .run(["say", "owo"]))
        expect("legacy fallback type arrives exactly", decide(.slot(.f17), mine), .type("ünïcödé ok"))
        expect("legacy fallback f18", decide(.slot(.f18), mine), .type("ok"))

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
            decide(.slot(.f16), World(actions: #"[{"script": "\#(path)"}]"#, folder: "/h/.config/owo", home: "/h", file: { files[$0] ?? .missing }))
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
        expect("script: rejects NUL byte", decide(.slot(.f16), World(actions: #"[{"script": "a\u0000b.sh"}]"#, folder: "/h/.config/owo", home: "/h", file: { _ in .executable })), nothing)
        expect("script: rejects newline in path", decide(.slot(.f16), World(actions: #"[{"script": "a\nb.sh"}]"#, folder: "/h/.config/owo", home: "/h", file: { _ in .executable })), nothing)

        // Missing file message points to ~/.config/owo/macros.toml
        let missingEffect = decide(.slot(.f16), World(macrosToml: nil, actions: nil))
        expect("missing config file", missingEffect, nothing)
        if case .nothing(let reason) = missingEffect {
            expect("missing config message names ~/.config/owo/macros.toml", reason.contains("~/.config/owo/macros.toml"), true)
        } else {
            failed += 1
            print("FAIL  missing config message check: expected .nothing")
        }

        // Malformed legacy JSON files
        for (name, text) in [
            ("empty file", ""),
            ("not JSON", "yes please"),
            ("missing bracket", #"[{"type": "yes"}"#),
            ("object instead of a list", #"{"type": "yes"}"#),
            ("just a string", #""yes""#),
        ] {
            expect("malformed: \(name)", decide(.slot(.f16), World(actions: text)), nothing)
        }

        // Malformed legacy JSON entries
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
            expect("malformed entry: \(name)", decide(.slot(.f16), World(actions: text)), nothing)
        }

        // Out of range on legacy JSON
        let one = World(actions: #"[{"type": "yes"}]"#)
        expect("only one entry, f16 still works", decide(.slot(.f16), one), .type("yes"))
        expect("only one entry, f17 does nothing", decide(.slot(.f17), one), nothing)
        expect("only one entry, f18 does nothing", decide(.slot(.f18), one), nothing)
        expect("empty list", decide(.slot(.f16), World(actions: "[]")), nothing)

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
        expect("legacy actions.json supports explicit argv array",
               decide(.slot(.f16), World(actions: #"[{"run": ["say", "owo"]}]"#)),
               .run(["say", "owo"]))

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
        expect("decide rejects shell metacharacters in legacy actions.json run",
               decide(.slot(.f16), World(actions: #"[{"run": "say hi | cat"}]"#)),
               nothing)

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

        print(failed == 0 ? "all good" : "\(failed) FAILED")
        exit(failed == 0 ? 0 : 1)
    }
}
