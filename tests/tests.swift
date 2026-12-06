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
        expect("default Action 1 starts a new agent session", decide(.action(1), defaults),
               .script(runner: nil, path: "./examples/new-agent-session.sh"))
        expect("default Action 2 types yes, no Return", decide(.action(2), defaults), .type("yes"))
        expect("default Action 3 types no, no Return", decide(.action(3), defaults), .type("no"))

        // Shipped macros.toml parses and round-trips byte-for-byte
        if let shippedToml {
            switch parseMacrosToml(shippedToml) {
            case .success(let parsed):
                expect("shipped macros.toml has schema_version 1", parsed.schemaVersion, 1)
                expect("shipped macros.toml has default hotkeys", parsed.hotkeys, .default)
                expect("shipped macros.toml round-trips byte for byte", formatMacrosToml(parsed), shippedToml)
            case .failure(let err):
                failed += 1
                print("FAIL  shipped macros.toml failed to parse: \(err)")
            }
        } else {
            failed += 1
            print("FAIL  could not read shipped macros.toml at \(macrosPath)")
        }

        // TOML parsing, escaping, comments, literal strings, labels, and built-in actions
        let customToml = #"""
        # User custom config
        schema_version = 1 # version 1

        [hotkeys]
        hop = "f14" # inline comment
        macros = ["F17", 'F18', "f19"]

        [[macros]]
        label = "Focus attention"
        action = "mux.focus_next_attention"

        [[macros]]
        type = "ünïcödé \"quotes\" back\\slash\ttab\nnew line"

        [[macros]]
        run = 'echo "hi" # not a comment'
        """#
        let expectedTomlConfig = MacrosConfig(
            schemaVersion: 1,
            hotkeys: HotkeyConfig(hop: "F14", macros: ["F17", "F18", "F19"]),
            macros: [
                Entry(kind: .action, text: "mux.focus_next_attention"),
                Entry(kind: .type, text: "ünïcödé \"quotes\" back\\slash\ttab\nnew line"),
                Entry(kind: .run, text: #"echo "hi" # not a comment"#),
            ]
        )
        expect("parseMacrosToml handles comments, escapes, literal strings, labels, and built-in actions",
               parseMacrosToml(customToml), .success(expectedTomlConfig))
        expect("formatMacrosToml round-trips complex config",
               parseMacrosToml(formatMacrosToml(expectedTomlConfig)), .success(expectedTomlConfig))
        expect("decide(.action(1)) on macros.toml returns .owoMuxNextAttention",
               decide(.action(1), World(macrosToml: customToml)), .owoMuxNextAttention)
        expect("decide(.action(2)) on macros.toml returns exact escaped text",
               decide(.action(2), World(macrosToml: customToml)), .type("ünïcödé \"quotes\" back\\slash\ttab\nnew line"))
        expect("decide(.action(3)) on macros.toml returns exact literal command",
               decide(.action(3), World(macrosToml: customToml)), .run(#"echo "hi" # not a comment"#))
        expect("decide(.action(4)) out of range on macros.toml returns nothing",
               decide(.action(4), World(macrosToml: customToml)), nothing)

        // macros.toml validation errors
        expect("macros.toml rejects unsupported schema_version",
               parseMacrosToml("schema_version = 2\n"), .failure(.unsupportedSchemaVersion(2)))
        expect("macros.toml rejects unknown section",
               parseMacrosToml("[unknown]\nfoo = \"bar\"\n"), .failure(.invalidLine(1)))
        expect("macros.toml rejects invalid hotkey collision",
               parseMacrosToml("[hotkeys]\nhop = \"F16\"\nmacros = [\"F16\", \"F17\", \"F18\"]\n"),
               .failure(.invalidHotkeys(.duplicateBindings(["F16"]))))
        expect("macros.toml rejects macro with two action keys",
               parseMacrosToml("[[macros]]\ntype = \"a\"\nrun = \"b\"\n"),
               .failure(.invalidMacroEntry(1, "must define exactly one of type, run, script, or action")))
        expect("macros.toml rejects empty macro table",
               parseMacrosToml("[[macros]]\nlabel = \"empty\"\n"),
               .failure(.invalidMacroEntry(1, "must define one of type, run, script, or action")))
        expect("macros.toml rejects unknown built-in action",
               parseMacrosToml("[[macros]]\naction = \"mux.bogus\"\n"),
               .failure(.invalidMacroEntry(1, "unknown built-in action \"mux.bogus\"")))

        // Legacy JSON -> TOML migration
        let legacyDefaultJSON = "[\n  {\"script\": \"examples/new-claude-session.sh\"},\n  {\"type\": \"yes\"},\n  {\"type\": \"no\"}\n]\n"
        let legacyHotkeys = #"{"hop": "F15", "macros": ["F16", "F19", "F20"]}"#
        let migratedResult = migrateLegacyJsonToToml(actionsText: legacyDefaultJSON, hotkeysText: legacyHotkeys)
        if case .success(let tomlText) = migratedResult {
            expect("migrateLegacyJsonToToml produces valid MacrosConfig with migrated script and hotkeys",
                   parseMacrosToml(tomlText),
                   .success(MacrosConfig(
                       schemaVersion: 1,
                       hotkeys: HotkeyConfig(hop: "F15", macros: ["F16", "F19", "F20"]),
                       macros: [
                           Entry(kind: .script, text: "examples/new-agent-session.sh"),
                           Entry(kind: .type, text: "yes"),
                           Entry(kind: .type, text: "no"),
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
        let mine = World(actions: #"[{"run": "say owo"}, {"type": "ünïcödé ok"}, {"type": ""}, {"type": "a fourth one is ignored"}]"#)
        expect("legacy fallback run", decide(.action(1), mine), .run("say owo"))
        expect("legacy fallback type arrives exactly", decide(.action(2), mine), .type("ünïcödé ok"))
        expect("legacy fallback type nothing at all", decide(.action(3), mine), .type(""))

        // Script actions on a fake disk
        let files: [String: File] = [
            "/h/.config/owo/examples/new.sh": .executable,
            "/h/code/plain.sh": .plain,
            "/opt/hi.applescript": .plain,
            "/h/.config/owo/hi.scpt": .plain,
            "/h/.config/owo/LOUD.SCPT": .plain,
            "/h/bin/x.applescript": .executable,
            "/h/bin/tool": .executable,
        ]
        func script(_ path: String) -> Effect {
            decide(.action(1), World(actions: #"[{"script": "\#(path)"}]"#, folder: "/h/.config/owo", home: "/h", file: { files[$0] ?? .missing }))
        }
        expect("script: relative from config folder", script("examples/new.sh"), .script(runner: nil, path: "/h/.config/owo/examples/new.sh"))
        expect("script: ~/ resolves to home", script("~/code/plain.sh"), .script(runner: "/bin/sh", path: "/h/code/plain.sh"))
        expect("script: absolute", script("/opt/hi.applescript"), .script(runner: "/usr/bin/osascript", path: "/opt/hi.applescript"))
        expect("script: non-executable runs with sh", script("/h/code/plain.sh"), .script(runner: "/bin/sh", path: "/h/code/plain.sh"))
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
        expect("script: rejects NUL byte", decide(.action(1), World(actions: #"[{"script": "a\u0000b.sh"}]"#, folder: "/h/.config/owo", home: "/h", file: { _ in .executable })), nothing)
        expect("script: rejects newline in path", decide(.action(1), World(actions: #"[{"script": "a\nb.sh"}]"#, folder: "/h/.config/owo", home: "/h", file: { _ in .executable })), nothing)

        // Missing file message points to ~/.config/owo/macros.toml
        let missingEffect = decide(.action(1), World(macrosToml: nil, actions: nil))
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
            expect("malformed: \(name)", decide(.action(1), World(actions: text)), nothing)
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
            expect("malformed entry: \(name)", decide(.action(1), World(actions: text)), nothing)
        }

        // Out of range
        let one = World(actions: #"[{"type": "yes"}]"#)
        expect("only one entry, Action 1 still works", decide(.action(1), one), .type("yes"))
        expect("only one entry, Action 2 does nothing", decide(.action(2), one), nothing)
        expect("only one entry, Action 3 does nothing", decide(.action(3), one), nothing)
        expect("empty list", decide(.action(1), World(actions: "[]")), nothing)
        expect("Action 0 does nothing", decide(.action(0), defaults), nothing)

        // Legacy JSON serialization & odd entry preservation
        func type(_ text: String) -> Entry { Entry(kind: .type, text: text) }
        func run(_ command: String) -> Entry { Entry(kind: .run, text: command) }
        func odd(_ json: String) -> Entry { Entry(kind: .odd, text: json) }
        let blank = type("")

        let quoted = #"""
            [
              {"run": "\"$HOME/code/owo-macros/scripts/one.sh\""},
              {"run": "\"$HOME/code/owo-macros/scripts/two.sh\""},
              {"run": "\"$HOME/code/owo-macros/scripts/three.sh\""}
            ]

            """#
        expect("quoted run paths load as typed", entries(quoted),
               [run(#""$HOME/code/owo-macros/scripts/one.sh""#), run(#""$HOME/code/owo-macros/scripts/two.sh""#),
                run(#""$HOME/code/owo-macros/scripts/three.sh""#)])
        expect("quoted run paths round-trip byte for byte", entries(quoted).map(json), quoted)

        let kinds = [type("ünïcödé \"quotes\" back\\slash\ttab\nnew line"), run(#"say "owo" && echo 'hi' | tr a-z A-Z"#),
                     Entry(kind: .script, text: "~/code/my scripts/x.applescript")]
        expect("type, run and script round trip", entries(json(kinds)), kinds)
        expect("pretty formatting keeps slashes unescaped", json([type("a/b"), run("ls"), Entry(kind: .script, text: "x.sh")]),
               "[\n  {\"type\": \"a/b\"},\n  {\"run\": \"ls\"},\n  {\"script\": \"x.sh\"}\n]\n")

        let odds = #"[{"say": "hi"}, {"type": "a", "run": "b"}, null, {"odd": "x"}, {"type": 1}, "yes", {"script": ["a.sh"]}]"#
        let oddEntries = [odd(#"{"say":"hi"}"#), odd(#"{"run":"b","type":"a"}"#), odd("null"), odd(#"{"odd":"x"}"#),
                          odd(#"{"type":1}"#), odd(#""yes""#), odd(#"{"script":["a.sh"]}"#)]
        expect("odd entries load as odd", entries(odds), oddEntries)
        expect("odd entries survive a save", entries(entries(odds).map(json)), oddEntries)
        expect("one entry pads to three keys", entries(#"[{"type": "yes"}]"#), [type("yes"), blank, blank])
        expect("no file gives three blank keys", entries(nil), [blank, blank, blank])

        // shorten() matches script()
        let picked = World(folder: "/h/.config/owo", home: "/h", file: { _ in .executable })
        for (path, short) in [("/h/.config/owo/scripts/a.sh", "scripts/a.sh"), ("/h/code/b.sh", "~/code/b.sh"), ("/opt/c.sh", "/opt/c.sh"),
                              ("/h/.config/owo-old/d.sh", "~/.config/owo-old/d.sh")] {
            expect("picked \(path) shortens to \(short)", shorten(path, picked), short)
            var world = picked
            world.actions = json([Entry(kind: .script, text: shorten(path, picked))])
            expect("picked \(path) runs from shortened form", decide(.action(1), world), .script(runner: nil, path: path))
        }

        // Non-destructive legacy actions.json text migration
        let migratedDefault = migrateLegacyActionsText(legacyDefaultJSON)
        expect("migration rewrites unmodified new-claude-session.sh", migratedDefault,
               "[\n  {\"script\": \"examples/new-agent-session.sh\"},\n  {\"type\": \"yes\"},\n  {\"type\": \"no\"}\n]\n")
        let legacyMixed = "[\n  {\"script\": \"examples/scratch-claude.sh\"},\n  {\"script\": \"examples/new-claude-session.applescript\"},\n  {\"script\": \"scripts/custom.sh\"}\n]\n"
        expect("migration rewrites shipped examples and keeps custom scripts", migrateLegacyActionsText(legacyMixed),
               "[\n  {\"script\": \"examples/scratch-agent.sh\"},\n  {\"script\": \"examples/new-agent-session.applescript\"},\n  {\"script\": \"scripts/custom.sh\"}\n]\n")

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

        // Hop: OwO Mux-first routing and fallback to iTerm2 / Ghostty
        let iterm = "com.googlecode.iterm2", ghostty = "com.mitchellh.ghostty", safari = "com.apple.Safari"
        func focus(_ id: String) -> Effect { .focus(app: iterm, session: id) }
        func ghost(_ id: String) -> Effect { .focus(app: ghostty, session: id) }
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
        expect("both, in iTerm2: last iTerm2 Session E on to ghostty G1",
               decide(.cycle, World(listings: [iterm: listing(windows, current: "E"), ghostty: listing(ghosts, current: "G3")], frontmost: iterm)),
               ghost("G1"))
        expect("both, in ghostty: wraps from G4 back to iTerm2 A",
               decide(.cycle, World(listings: [iterm: listing(windows, current: "C"), ghostty: listing(ghosts, current: "G4")], frontmost: ghostty)),
               focus("A"))

        // Configurable hotkeys & Carbon resolution
        expect("default hotkeys are F13 + F16-F18", HotkeyConfig.default,
               HotkeyConfig(hop: "F13", macros: ["F16", "F17", "F18"]))
        expect("missing hotkeys.json defaults cleanly", parseHotkeyConfig(nil), .success(.default))
        expect("hotkeys rejects hop/macro collision", parseHotkeyConfig(#"{"hop": "F16", "macros": ["F16", "F17", "F18"]}"#),
               .failure(.duplicateBindings(["F16"])))
        expect("virtualKeyCode F13", virtualKeyCode(for: "F13"), UInt32(105))
        expect("virtualKeyCode rejects F21", virtualKeyCode(for: "F21"), nil)
        let resolvedDefault = resolveCarbonHotkeys(.default)
        expect("resolveCarbonHotkeys returns 4 bindings for default", resolvedDefault?.count, 4)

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

        print(failed == 0 ? "all good" : "\(failed) FAILED")
        exit(failed == 0 ? 0 : 1)
    }
}
