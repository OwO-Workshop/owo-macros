# OwO Macros

Headless, zero-network Apple Silicon (`arm64-apple-macos15`) macOS global-hotkey daemon (`OwO Macros.app`) for **OwO Pad**, **Wooting UwU**, or any macro keypad.

## Ticket runbook

- **Deploy:** none (desktop macOS app built locally via `./install.sh`; GitHub Releases are published exclusively by CI on annotated `v*` tags)
- **Deploy window & freeze:** none
- **Shared code:** `src/core.swift`, `src/rpc_core.swift`, `src/ctl_core.swift`
- **Merge level:** Free rein (`RULE-013`)
- **Expected outages:** none
- **Step 13 human review:** default

## Architecture & invariants

- **Strict Headless Line (`.owo-spec/CHARTER.md`):** Zero native settings windows (`NSWindow`, `NSPanel`, `NSAlert`) and zero menu-bar status items (`NSStatusBar`, `NSStatusItem`). Configuration and control are served via the One Master CLI (`owo macros <action>`, `owo ui macros`, `owo mcp --service macros`).
- **Canonical install, drop-in manifest & zero `$PATH` binary:** Installs to `/Applications/OwO Macros.app` with code-signed `Contents/Resources/owo-component.json`, `Contents/Resources/schemas/v1/macros.schema.json`, and verified `Contents/Resources/ui/` WebView bundle (`./install.sh` retires any legacy `~/Applications/OwO Macros.app` copy; `./install.sh uninstall` delegates to `scripts/uninstall.sh --yes`). `dock-window` is an internal helper invoked via `"/Applications/OwO Macros.app/Contents/MacOS/OwOMacros" dock-window`.
- **Dual-stack local IPC & `owod` `StateTable` (`owod.sock` + `control.sock`):** Connects opportunistically to `owod.sock` (`owo-ctl/v1`) when present — publishing live state and reading `mux` attention/liveness from the `owod` `StateTable` — and always serves standalone `~/Library/Application Support/owo/macros/control.sock` (`0600` inside `0700`); Hop routes over `owod.sock` first, falling back to canonical `~/Library/Application Support/owo/mux/control.sock` when standalone.
- **Pure functional core (`src/core.swift`, `src/rpc_core.swift`, `src/ctl_core.swift`):** Foundation-only; zero disk, socket, clock, or AppKit I/O. Unit-tested in `tests/tests.swift` and loopback-tested in `tests/ipc_tests.swift` via `./install.sh test`.
- **Zero-network core:** No `URLSession`, `CFNetwork`, `Network`, `AF_INET`, `AF_INET6`, `curl`, or `wget`. Strictly local `AF_UNIX` IPC (`owod.sock` / `control.sock`), Carbon `HIToolbox` hotkeys, AppleEvents, and user-configured local scripts.
- **Canonical config:** `~/.config/owo/macros.toml` (`0600` inside `0700` `~/.config/owo/`), with one-shot non-destructive startup migration (`migrateLegacyConfigIfNeeded`) from legacy `~/.config/owo/actions.json` (+ `hotkeys.json`) and `~/.config/uwu/` (no ongoing runtime legacy fallback).
