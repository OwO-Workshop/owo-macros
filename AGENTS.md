# OwO Macros

Headless, zero-network Apple Silicon (`arm64-apple-macos15`) macOS global-hotkey daemon (`OwO Macros.app`) for **OwO Pad**, **Wooting UwU**, or any macro keypad.

## Ticket runbook

- **Deploy:** none (desktop macOS app built locally via `./install.sh`; GitHub Releases are published exclusively by CI on annotated `v*` tags)
- **Deploy window & freeze:** none
- **Shared code:** `src/core.swift`
- **Merge level:** Free rein (`RULE-013`)
- **Expected outages:** none
- **Step 13 human review:** default

## Architecture & invariants

- **Strict Headless Line (`.owo-spec/CHARTER.md`):** Zero native settings windows (`NSWindow`, `NSPanel`, `NSAlert`) and zero menu-bar status items (`NSStatusBar`, `NSStatusItem`). Configuration is served via `owo ui macros` WebView, MCP, and OwO Mux Session.
- **Pure functional core (`src/core.swift`):** Foundation-only; zero disk, socket, clock, or AppKit I/O. Every branch is unit-tested in `tests/tests.swift` via `./install.sh test`.
- **Zero-network core:** No `URLSession`, `CFNetwork`, `Network`, `AF_INET`, `AF_INET6`, `curl`, or `wget`. Strictly local `AF_UNIX` IPC (`control.sock`), Carbon `HIToolbox` hotkeys, AppleEvents, and user-configured local scripts.
- **Canonical config:** `~/.config/owo/macros.toml` (`0600` inside `0700` `~/.config/owo/`), with non-destructive migration from legacy `~/.config/owo/actions.json` (+ `hotkeys.json`) and `~/.config/uwu/`.
