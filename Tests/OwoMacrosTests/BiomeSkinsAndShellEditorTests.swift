import AppKit
import Darwin
import Foundation
import XCTest
@testable import OwoCtlSwift
@testable import OwoMacros
@testable import OwoMacrosUI

private final class ThemeTestSink: ControlPlaneSink, @unchecked Sendable {
    let clientId: String? = "cli_theme_shell_test"
    func emitObservationLog(_ params: LogEmitParams) throws {}
    func invokeServiceCall(_ params: ServiceCallParams) throws -> [String: JSONValue] {
        ["ok": .bool(true)]
    }
}

final class BiomeSkinsAndShellEditorTests: XCTestCase {
    private func makeTempDir(prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/private/tmp/\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Ticket #18: Fun Biome Skins & Enterprise Boring Theme Parity

    func testAllEnterpriseBoringPalettesAndTenFunBiomesResolveWithDistinctTokens() {
        // 1. All Enterprise Boring palettes resolve with distinct (bg, accent) tokens.
        let boringIds: [MacrosBoringPaletteID] = [
            .slateDark, .graphite, .paperLight, .nordClean, .highContrast,
        ]
        var boringSignatures = Set<String>()
        for pid in boringIds {
            let resolved = MacrosBiomePalette.resolve(mode: "boring", palette: pid.rawValue, biome: "cyber-arcade")
            XCTAssertEqual(resolved.mode, .boring)
            XCTAssertFalse(resolved.isFun)
            XCTAssertEqual(resolved.id, pid.rawValue)
            XCTAssertEqual(resolved.isLight, pid == .paperLight)
            let sig = "\(resolved.bg.r),\(resolved.bg.g),\(resolved.bg.b)|\(resolved.accent.r),\(resolved.accent.g),\(resolved.accent.b)"
            XCTAssertTrue(boringSignatures.insert(sig).inserted, "Duplicate boring palette tokens for \(pid.rawValue)")
        }

        // Exact token parity spot-checks against owo-speak / owo-mux palette.rs.
        let slate = MacrosBiomePalette.boring(.slateDark)
        XCTAssertEqual(slate.bg, MacrosRGBA8(r: 0x0F, g: 0x11, b: 0x17))
        XCTAssertEqual(slate.accent, MacrosRGBA8(r: 0x5B, g: 0x8D, b: 0xEF))
        let paper = MacrosBiomePalette.boring(.paperLight)
        XCTAssertEqual(paper.bg, MacrosRGBA8(r: 0xF3, g: 0xF4, b: 0xF6))
        XCTAssertEqual(paper.accent, MacrosRGBA8(r: 0x25, g: 0x63, b: 0xEB))
        XCTAssertTrue(paper.isLight)
        XCTAssertEqual(paper.accentInk, MacrosRGBA8(r: 0xFF, g: 0xFF, b: 0xFF))

        // 2. All 10 canonical Fun biomes resolve cleanly with distinct color tokens.
        XCTAssertEqual(MacrosBiomeID.allCases.count, 10)
        var funSignatures = Set<String>()
        for biome in MacrosBiomeID.allCases {
            let resolved = MacrosBiomePalette.resolve(mode: "fun", palette: "slate-dark", biome: biome.rawValue)
            XCTAssertEqual(resolved.mode, .fun)
            XCTAssertTrue(resolved.isFun)
            XCTAssertEqual(resolved.id, biome.rawValue)
            XCTAssertFalse(resolved.isLight)
            let sig = "\(resolved.bg.r),\(resolved.bg.g),\(resolved.bg.b)|\(resolved.accent.r),\(resolved.accent.g),\(resolved.accent.b)"
            XCTAssertTrue(funSignatures.insert(sig).inserted, "Duplicate fun biome tokens for \(biome.rawValue)")
        }

        // 3. Ergonomic alias slugs from issue #18 resolve to canonical biomes.
        let aliasChecks: [(String, MacrosBiomeID)] = [
            ("cozy-studio", .cozyStudio),
            ("underwater", .deepOcean),
            ("halloween", .halloween),
            ("christmas", .christmas),
            ("cyberpunk", .cyberArcade),
            ("forest", .enchantedForest),
            ("desert", .ancientTemple),
            ("space", .space),
            ("cherry-blossom", .sakuraShrine),
            ("retro-arcade", .cyberArcade),
        ]
        for (alias, expected) in aliasChecks {
            let resolved = MacrosBiomePalette.resolve(mode: "fun", palette: nil, biome: alias)
            XCTAssertEqual(resolved.id, expected.rawValue, "Alias '\(alias)' should resolve to '\(expected.rawValue)'")
            XCTAssertTrue(resolved.isFun)
        }
    }

    func testBoringModeEnforcesEnterprisePalettesAndUnknownFallback() {
        // Option A Boring-first: boring mode MUST ignore Fun biome even when configured.
        let boringDefault = MacrosBiomePalette.resolve(mode: "boring", palette: nil, biome: "halloween")
        XCTAssertEqual(boringDefault, .slateDark)
        XCTAssertFalse(boringDefault.isFun)

        // Fun mode disabled flag forces Enterprise Boring even when mode == "fun".
        let forcedBoring = MacrosBiomePalette.resolve(
            mode: "fun",
            palette: "graphite",
            biome: "cyber-arcade",
            funModeEnabled: false
        )
        XCTAssertEqual(forcedBoring.mode, .boring)
        XCTAssertEqual(forcedBoring.id, "graphite")

        // Unknown mode defaults to boring.
        let unknownMode = MacrosBiomePalette.resolve(mode: "neon-turbo", palette: "paper-light", biome: "space")
        XCTAssertEqual(unknownMode.mode, .boring)
        XCTAssertEqual(unknownMode.id, "paper-light")

        // Unknown boring palette falls back gracefully to slate-dark.
        let unknownPalette = MacrosBiomePalette.resolve(mode: "boring", palette: "does-not-exist", biome: nil)
        XCTAssertEqual(unknownPalette, .slateDark)

        // Unknown Fun IDs retain the shared Fun default.
        let unknownBiome = MacrosBiomePalette.resolve(mode: "fun", palette: "graphite", biome: "mars-colony-99")
        XCTAssertEqual(unknownBiome, .fun(.ancientTemple))
    }

    @MainActor
    func testLegacyCacheAndLiveControlAppearanceReachNativeControls() throws {
        let legacy = try JSONDecoder().decode(MacroLKGConfig.self, from: Data(#"{"config_rev":302}"#.utf8))
        let dispatcher = MacroDispatcher(clock: ManualClock(initialMs: 0), baseBindings: [], sink: ThemeTestSink())
        let vm = MacrosStudioViewModel(dispatcher: dispatcher, initialConfig: legacy)
        let controller = MacrosStudioWindowController(viewModel: vm)
        XCTAssertEqual(vm.config.configRev, 302)

        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        let palettes = MacrosBiomeID.allCases.map(MacrosBiomePalette.fun)
            + MacrosBoringPaletteID.allCases.map(MacrosBiomePalette.boring)
        for theme in palettes {
            XCTAssertGreaterThanOrEqual(theme.accentInk.contrast(with: theme.accent), 4.5)
            XCTAssertGreaterThanOrEqual(theme.err.contrastingInk.contrast(with: theme.err), 4.5)
            for token in [theme.accent, theme.muted, theme.err] {
                XCTAssertGreaterThanOrEqual(theme.labelInk(token, on: theme.panel2).contrast(with: theme.panel2), 4.5)
            }
            vm.applyConfig(.parse(fromConfigResult: ["config": .object([
                "display.mode": .string(theme.mode.rawValue),
                "display.biome": .string(theme.isFun ? theme.id : "deep-ocean"),
                "display.palette": .string(theme.isFun ? "graphite" : theme.id),
            ])]))
            XCTAssertEqual(controller.currentTheme, theme)
            XCTAssertEqual(controller.effectiveAppearanceName, theme.isLight ? .aqua : .darkAqua)
            vm.selectTab(.macros)
            let views = descendants(controller.contentView)
            let menus = views.compactMap { $0 as? NSPopUpButton }
            XCTAssertEqual(menus.count, 2)
            for menu in menus {
                XCTAssertEqual(menu.layer?.backgroundColor, theme.panel2.cgColor)
                XCTAssertEqual(menu.layer?.cornerRadius, theme.controlCornerRadius)
            }
            let fields = views.compactMap { $0 as? NSTextField }.filter { $0.isEditable }
            XCTAssertFalse(fields.isEmpty)
            for field in fields {
                XCTAssertEqual(field.layer?.borderColor, theme.border.cgColor)
                XCTAssertEqual(field.textColor, theme.text.nsColor)
            }
            vm.selectTab(.settings)
            let sliders = descendants(controller.contentView).compactMap { $0 as? NSSlider }
            XCTAssertEqual(sliders.count, 3)
            for slider in sliders { XCTAssertEqual(slider.trackFillColor, theme.accent.nsColor) }
        }
    }

    @MainActor
    func testLiveThemeTransitionsUpdateStudioControllerPaletteAndNSAppearance() throws {
        let clock = ManualClock(initialMs: 1_000)
        let dispatcher = MacroDispatcher(clock: clock, baseBindings: MacroDispatcher.defaultWootingUwUBindings(), sink: ThemeTestSink())
        let vm = MacrosStudioViewModel(dispatcher: dispatcher, initialConfig: .default)
        let controller = MacrosStudioWindowController(viewModel: vm)

        // Initial Boring default -> slate-dark + darkAqua.
        XCTAssertEqual(controller.currentTheme.id, "slate-dark")
        XCTAssertFalse(controller.currentTheme.isFun)
        XCTAssertEqual(controller.effectiveAppearanceName, .darkAqua)

        // Switch live to paper-light -> light aqua NSAppearance.
        vm.applyConfig(MacroLKGConfig(displayMode: "boring", displayBiome: "space", displayPalette: "paper-light"))
        XCTAssertEqual(controller.currentTheme.id, "paper-light")
        XCTAssertTrue(controller.currentTheme.isLight)
        XCTAssertEqual(controller.effectiveAppearanceName, .aqua)

        // Switch live to Fun cyber-arcade -> darkAqua + 3px neon border.
        controller.applyTheme(mode: "fun", palette: "paper-light", biome: "cyber-arcade")
        XCTAssertEqual(controller.currentTheme.id, "cyber-arcade")
        XCTAssertTrue(controller.currentTheme.isFun)
        XCTAssertEqual(controller.currentTheme.borderPx, 3.0)
        XCTAssertEqual(controller.effectiveAppearanceName, .darkAqua)

        // Switch back to Boring high-contrast -> strictly Enterprise Boring.
        controller.applyTheme(mode: "boring", palette: "high-contrast", biome: "cyber-arcade")
        XCTAssertEqual(controller.currentTheme.id, "high-contrast")
        XCTAssertFalse(controller.currentTheme.isFun)
        XCTAssertEqual(controller.effectiveAppearanceName, .darkAqua)
    }

    func testGlobalConfigFileAndOwodThemeEventHydration() throws {
        let root = try makeTempDir(prefix: "owo-theme-cfg")
        defer { try? FileManager.default.removeItem(at: root) }

        let globalDir = root.appendingPathComponent("global", isDirectory: true)
        try FileManager.default.createDirectory(at: globalDir, withIntermediateDirectories: true)
        let globalConfigURL = globalDir.appendingPathComponent("config.json", isDirectory: false)
        let json = """
        {
          "appearance": {
            "mode": "fun",
            "biome": "sakura-shrine",
            "palette": "paper-light"
          }
        }
        """
        try Data(json.utf8).write(to: globalConfigURL)

        let vault = MacroVault(directoryURL: root.appendingPathComponent("products/macros", isDirectory: true))
        let loaded = vault.loadGlobalDisplayConfig(environment: [:])
        XCTAssertEqual(loaded?.mode, "fun")
        XCTAssertEqual(loaded?.biome, "sakura-shrine")
        XCTAssertEqual(loaded?.palette, "paper-light")

        // Verify owod config.get parsing with display.* keys.
        let parsed = MacroLKGConfig.parse(fromConfigResult: [
            "config_rev": .int(9),
            "config": .object([
                "display.mode": .string("fun"),
                "display.biome": .string("deep-ocean"),
                "display.palette": .string("graphite"),
            ]),
        ])
        XCTAssertEqual(parsed.displayMode, "fun")
        XCTAssertEqual(parsed.displayBiome, "deep-ocean")
        XCTAssertEqual(parsed.displayPalette, "graphite")
        XCTAssertEqual(parsed.configRev, 9)

        // Verify owo.theme.changed event payload application.
        let updated = MacroDaemonRunner.applyThemeChangedPayload(
            ["mode": .string("boring"), "palette": .string("paper-light")],
            baseConfig: parsed
        )
        XCTAssertEqual(updated.displayMode, "boring")
        XCTAssertEqual(updated.displayPalette, "paper-light")
        XCTAssertEqual(updated.displayBiome, "deep-ocean")

        // Verify HelloSnapshot themePreset hint helper.
        let hinted = MacroDaemonRunner.applyHelloThemeHint("cozy-studio", to: .default)
        XCTAssertEqual(hinted.displayBiome, "cozy-studio")
    }

    // MARK: - Ticket #19: Shell Script Macros, UI Edit Flow & Live `owo control` Sync

    func testShellScriptPersistenceRoundTripAndLegacyBackwardsCompat() throws {
        let root = try makeTempDir(prefix: "owo-shell-vault")
        defer { try? FileManager.default.removeItem(at: root) }

        let vault = MacroVault(directoryURL: root.appendingPathComponent("products/macros", isDirectory: true))
        let multiLineScript = """
        MSG="hello world"
        echo "$MSG" | tr a-z A-Z && printf 'ok'
        """

        let scriptBinding = MacroBinding(
            id: "script-roundtrip",
            name: "Uppercase Pipe",
            enabled: true,
            trigger: KeybindTrigger(scope: .global, key: "f14", modifiers: ["cmd"], gesture: .singleTap),
            action: .shellScript(multiLineScript, cwd: "/tmp")
        )
        let legacyBinding = MacroBinding(
            id: "legacy-echo",
            name: "Legacy Echo",
            enabled: true,
            trigger: KeybindTrigger(scope: .global, key: "f15", modifiers: ["cmd"], gesture: .singleTap),
            action: .shellCommand(command: "/bin/echo", args: ["hi", "there"], cwd: "/tmp")
        )

        try vault.saveBindings([scriptBinding, legacyBinding])
        let loaded = try XCTUnwrap(try vault.loadBindings())
        XCTAssertEqual(loaded, [scriptBinding, legacyBinding])
        XCTAssertEqual(loaded[0].action.editableShellText, multiLineScript)
        XCTAssertEqual(loaded[0].action.shellWorkingDirectory, "/tmp")
        XCTAssertEqual(loaded[0].action.resolvedShellInvocation?.command, "/bin/zsh")
        XCTAssertEqual(loaded[0].action.resolvedShellInvocation?.args, ["-lc", multiLineScript])

        XCTAssertEqual(loaded[1].action.resolvedShellInvocation?.command, "/bin/echo")
        XCTAssertEqual(loaded[1].action.resolvedShellInvocation?.args, ["hi", "there"])
        XCTAssertEqual(loaded[1].action.editableShellText, "/bin/echo hi there")

        // Decode minimal JSON with ONLY `kind: "shell_command"` + `script` + `cwd` (no command/args).
        let rawScriptJSON = """
        {
          "kind": "shell_command",
          "script": "echo \\"hello\\" | tr a-z A-Z",
          "cwd": "/tmp"
        }
        """
        let decodedScript = try JSONDecoder().decode(MacroAction.self, from: Data(rawScriptJSON.utf8))
        XCTAssertEqual(decodedScript.resolvedShellInvocation?.command, "/bin/zsh")
        XCTAssertEqual(decodedScript.resolvedShellInvocation?.args, ["-lc", "echo \"hello\" | tr a-z A-Z"])
        XCTAssertEqual(decodedScript.resolvedShellInvocation?.cwd, "/tmp")

        // Decode legacy JSON with ONLY `command` + `args`.
        let rawLegacyJSON = """
        {
          "kind": "shell_command",
          "command": "/usr/bin/env",
          "args": ["true"]
        }
        """
        let decodedLegacy = try JSONDecoder().decode(MacroAction.self, from: Data(rawLegacyJSON.utf8))
        XCTAssertEqual(decodedLegacy, .shellCommand(command: "/usr/bin/env", args: ["true"], cwd: nil, script: nil))
    }

    func testSystemMacroActionExecutorRunsMultiLinePipedQuotedZshScript() throws {
        let root = try makeTempDir(prefix: "owo-zsh-exec")
        defer { try? FileManager.default.removeItem(at: root) }

        let outFile = root.appendingPathComponent("result.txt", isDirectory: false)
        let cwdFile = root.appendingPathComponent("cwd.txt", isDirectory: false)
        let script = """
        GREETING="hello world"
        echo "$GREETING" | tr a-z A-Z > "\(outFile.path)" && pwd > "\(cwdFile.path)"
        """
        let action = MacroAction.shellScript(script, cwd: root.path)
        let invocation = try XCTUnwrap(action.resolvedShellInvocation)
        XCTAssertEqual(invocation.command, "/bin/zsh")
        XCTAssertEqual(invocation.args, ["-lc", script])

        let executor = SystemMacroActionExecutor()
        let exp = expectation(description: "zsh multi-line script executed")
        final class StatusBox: @unchecked Sendable {
            private let lock = NSLock()
            var status: Int32?
            var error: Error?
            func set(_ res: Result<Int32, Error>) {
                lock.lock()
                switch res {
                case .success(let s): status = s
                case .failure(let e): error = e
                }
                lock.unlock()
            }
            func get() -> (Int32?, Error?) { lock.lock(); defer { lock.unlock() }; return (status, error) }
        }
        let box = StatusBox()
        executor.executeShellCommand(command: invocation.command, args: invocation.args, cwd: invocation.cwd) { res in
            box.set(res)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5.0)

        let (status, err) = box.get()
        XCTAssertNil(err)
        XCTAssertEqual(status, 0)

        let outputText = try String(contentsOf: outFile, encoding: .utf8)
        XCTAssertEqual(outputText, "HELLO WORLD\n")
        let cwdText = try String(contentsOf: cwdFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(URL(fileURLWithPath: cwdText).standardizedFileURL.path, root.standardizedFileURL.path)
    }

    @MainActor
    func testStudioUIEditFlowPreservesIdAndTogglesMultiLineShellEditor() throws {
        let root = try makeTempDir(prefix: "owo-edit-ui")
        defer { try? FileManager.default.removeItem(at: root) }

        let vault = MacroVault(directoryURL: root.appendingPathComponent("products/macros", isDirectory: true))
        let seeded = try vault.loadOrSeedDefaultBindings()
        let clock = ManualClock(initialMs: 2_000)
        let dispatcher = MacroDispatcher(clock: clock, baseBindings: seeded, sink: ThemeTestSink(), vault: vault)
        let vm = MacrosStudioViewModel(dispatcher: dispatcher, vault: vault)
        let controller = MacrosStudioWindowController(viewModel: vm)

        // Initially not editing and default action kind is .owoAction (single-line field).
        XCTAssertFalse(vm.isEditing)
        XCTAssertEqual(controller.primarySubmitButtonTitle, "Add")
        XCTAssertFalse(controller.hasCancelEditButton)
        XCTAssertFalse(controller.hasShellScriptEditor)

        // Switching to .shell shows the multi-line NSTextView shell editor.
        vm.setDraftActionKind(.shell)
        XCTAssertTrue(controller.hasShellScriptEditor)
        vm.setDraftActionKind(.owoAction)
        XCTAssertFalse(controller.hasShellScriptEditor)

        // Begin editing existing `uwu_bottom_left_ticket` binding in-place.
        XCTAssertTrue(vm.beginEditing(id: "uwu_bottom_left_ticket"))
        XCTAssertTrue(vm.isEditing)
        XCTAssertEqual(vm.editingBindingId, "uwu_bottom_left_ticket")
        XCTAssertEqual(controller.primarySubmitButtonTitle, "Save Changes")
        XCTAssertTrue(controller.hasCancelEditButton)
        XCTAssertTrue(controller.hasShellScriptEditor)

        let script = "echo \"ticket sync\" | tr a-z A-Z\nprintf 'done'"
        let saved = vm.saveEditedBinding(
            name: "Ticket Script",
            trigger: vm.draftTrigger,
            gesture: .doubleTap,
            actionKind: .shell,
            actionTarget: script,
            shellCwd: "/tmp"
        )
        XCTAssertNotNil(saved)
        XCTAssertEqual(saved?.id, "uwu_bottom_left_ticket", "In-place edit must preserve existing binding id")
        XCTAssertEqual(vm.bindings.count, 6, "Editing must not create a duplicate binding")
        XCTAssertFalse(vm.isEditing)
        XCTAssertEqual(controller.primarySubmitButtonTitle, "Add")
        XCTAssertFalse(controller.hasCancelEditButton)

        // Verify persisted to vault and reloading into editor displays full multi-line script + cwd.
        let persisted = try XCTUnwrap(try vault.loadBindings())
        let updatedTicket = try XCTUnwrap(persisted.first(where: { $0.id == "uwu_bottom_left_ticket" }))
        XCTAssertEqual(updatedTicket.name, "Ticket Script")
        XCTAssertEqual(updatedTicket.gesture, .doubleTap)
        XCTAssertEqual(updatedTicket.action.editableShellText, script)
        XCTAssertEqual(updatedTicket.action.shellWorkingDirectory, "/tmp")

        XCTAssertTrue(vm.beginEditing(id: "uwu_bottom_left_ticket"))
        XCTAssertTrue(controller.hasShellScriptEditor)
        XCTAssertEqual(controller.shellScriptEditorText, script)
        XCTAssertEqual(controller.shellCwdFieldText, "/tmp")

        // Cancel exits edit mode cleanly without mutating bindings.
        vm.cancelEditing()
        XCTAssertFalse(vm.isEditing)
        XCTAssertEqual(controller.primarySubmitButtonTitle, "Add")
    }

    @MainActor
    func testMacrosUpsertCreateEditAndLiveStudioUIReloadViaServiceCall() async throws {
        let root = try makeTempDir(prefix: "owo-upsert-live")
        defer { try? FileManager.default.removeItem(at: root) }

        let vault = MacroVault(directoryURL: root.appendingPathComponent("products/macros", isDirectory: true))
        let clock = ManualClock(initialMs: 3_000)
        let dispatcher = MacroDispatcher(clock: clock, baseBindings: [], sink: ThemeTestSink(), vault: vault)
        let vm = MacrosStudioViewModel(dispatcher: dispatcher, vault: vault)
        let controller = MacrosStudioWindowController(viewModel: vm)
        XCTAssertEqual(vm.bindings.count, 0)

        var reloadCount = 0
        var lastReloadIds: [String] = []
        vm.onBindingsReloaded = { updated in
            reloadCount += 1
            lastReloadIds = updated.map(\.id)
        }

        // 1. Create via `macros.upsert` WITHOUT explicit `id` using `script` + `cwd`.
        let createRes = try dispatcher.handleServiceCall(
            action: "upsert",
            arguments: [
                "name": .string("Copy Date"),
                "trigger": .object([
                    "scope": .string("global"),
                    "key": .string("f16"),
                    "modifiers": .array([.string("cmd"), .string("shift")]),
                    "gesture": .string("single_tap"),
                ]),
                "action": .object([
                    "kind": .string("shell_command"),
                    "script": .string("date -u +%Y-%m-%d | tr -d '\\n'"),
                    "cwd": .string("/tmp"),
                ]),
            ]
        )
        let createdId = try XCTUnwrap(createRes["binding"]?.objectValue?["id"]?.stringValue)
        XCTAssertTrue(createdId.hasPrefix("macro_copy_date_"))
        XCTAssertEqual(createRes["total"]?.intValue, 1)

        // Allow MainActor observer task to deliver live reload to Studio ViewModel + WindowController.
        await Task.yield()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(vm.bindings.count, 1)
        XCTAssertEqual(vm.bindings[0].id, createdId)
        XCTAssertEqual(vm.bindings[0].action.editableShellText, "date -u +%Y-%m-%d | tr -d '\\n'")
        XCTAssertGreaterThanOrEqual(reloadCount, 1)
        XCTAssertEqual(lastReloadIds, [createdId])

        // 2. Partial edit existing macro by `id` via `macros.upsert` (updates name & script, preserves trigger!).
        let editRes = try dispatcher.handleServiceCall(
            action: "upsert",
            arguments: [
                "binding": .object([
                    "id": .string(createdId),
                    "name": .string("Copy ISO Timestamp"),
                    "action": .object([
                        "kind": .string("shell_command"),
                        "script": .string("date -u +%FT%TZ | pbcopy"),
                    ]),
                ])
            ]
        )
        XCTAssertEqual(editRes["total"]?.intValue, 1)
        await Task.yield()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(vm.bindings.count, 1)
        XCTAssertEqual(vm.bindings[0].id, createdId)
        XCTAssertEqual(vm.bindings[0].name, "Copy ISO Timestamp")
        XCTAssertEqual(vm.bindings[0].key, "f16", "Partial edit must preserve existing trigger key")
        XCTAssertEqual(vm.bindings[0].modifiers, ["cmd", "shift"], "Partial edit must preserve existing modifiers")
        XCTAssertEqual(vm.bindings[0].action.editableShellText, "date -u +%FT%TZ | pbcopy")

        // Verify vault persisted the edited script atomically.
        let vaultBindings = try XCTUnwrap(try vault.loadBindings())
        XCTAssertEqual(vaultBindings.count, 1)
        XCTAssertEqual(vaultBindings[0].name, "Copy ISO Timestamp")

        // 3. External `macros.delete` live-updates Studio UI immediately and cancels edit mode if active.
        XCTAssertTrue(vm.beginEditing(id: createdId))
        XCTAssertTrue(vm.isEditing)
        let delRes = try dispatcher.handleServiceCall(action: "delete", arguments: ["id": .string(createdId)])
        XCTAssertEqual(delRes["deleted"]?.boolValue, true)
        await Task.yield()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(vm.bindings.isEmpty)
        XCTAssertFalse(vm.isEditing, "External delete of currently edited binding must clear edit state")
        XCTAssertEqual(controller.primarySubmitButtonTitle, "Add")

        // 4. AbilityManifest exposes clear schema for `macros.upsert` including `script` and `cwd`.
        let manifest = MacroDispatcher.defaultAbilityManifest()
        try manifest.validate()
        let upsertSpec = try XCTUnwrap(manifest.commands.first(where: { $0.name == "macros.upsert" }))
        let actionProps = upsertSpec.inputSchema["properties"]?.objectValue?["action"]?.objectValue?["properties"]?.objectValue
        XCTAssertNotNil(actionProps?["script"])
        XCTAssertNotNil(actionProps?["cwd"])
        XCTAssertNotNil(actionProps?["command"])
        XCTAssertNotNil(actionProps?["args"])
    }
}
