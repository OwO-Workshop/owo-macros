<p align="left">
  <img src=".owo-spec/assets/product-icons/png/owo-macros.png" alt="OwO Macros" width="72" />
</p>

# OwO Macros

Strictly headless, zero-network Apple Silicon (`arm64-apple-macos15`) macOS global-hotkey daemon (`OwO Macros.app`) for **OwO Pad**, **Wooting UwU**, or any macro keypad.

Per [`.owo-spec/CHARTER.md`](.owo-spec/CHARTER.md), **OwO Macros** is a strictly headless `LSUIElement` daemon with zero native settings windows and zero menu-bar status items. Configuration and setup are served via **`owo ui macros`** (WebView / OwO Mux Session) and MCP. **OwO Macros** handles only what a browser sandbox cannot: OS-level Carbon global hotkeys (`F13` Hop, `F16`–`F18` Macros), **OwO Mux**-first focus hopping, local user-configured script/type/run macros, and opt-in `dock-window` stage docking.

## What It Does

| Hotkey | Default Role | Behavior |
|---|---|---|
| `Right Ctrl` | **Talk** | Handled on the keypad directly (pairs with OwO Speak, Wispr Flow, or macOS Dictation) |
| `F13` | **Hop** | Probes **OwO Mux** (`~/Library/Application Support/owo/mux/control.sock` -> `owo-mux/control.sock`, `<= 500 ms`) first (`next-attention` for yellow `needs_attention` or red `error` sessions -> `cycle next`), falling back cleanly to iTerm2 and Ghostty |
| `Return` | **Confirm** | Plain Return directly from the keypad |
| `F16` / `F17` / `F18` | **Macro 1 / 2 / 3** | Executes `~/.config/owo/macros.toml` `[[macros]]` entries: `type = "..."`, `run = "..."`, `script = "..."`, or built-in `action = "mux.focus_next_attention"` |

## Configuration (`~/.config/owo/macros.toml`)

```toml
# OwO Macros configuration (~/.config/owo/macros.toml)
schema_version = 1

[hotkeys]
hop = "F13"
macros = ["F16", "F17", "F18"]

[[macros]]
script = "examples/new-agent-session.sh"

[[macros]]
type = "yes"

[[macros]]
type = "no"
```

- Stored at `~/.config/owo/macros.toml` (mode `0600` inside `0700` `~/.config/owo/`).
- Send `SIGHUP` (or press any bound key) to reload hotkey changes immediately without restarting.
- Relaunching `OwO Macros.app` while running opens `owo ui macros --detach` (when `owo` is installed).

## Automatic Migration from Legacy Installs

- **Config migration:** On first launch, if `~/.config/owo/macros.toml` does not exist, OwO Macros non-destructively migrates `~/.config/owo/actions.json` (+ optional `hotkeys.json`) or legacy `~/.config/uwu/actions.json` (+ `scripts/`) into `~/.config/owo/macros.toml` (`0600`), rewriting unmodified legacy `examples/new-claude-session.sh` references to `examples/new-agent-session.sh` and leaving legacy files intact.
- **Process & app retirement:** Startup terminates any running legacy `dev.constdecimalserrno.owo-helper` or `dev.constdecimalserrno.uwu` instances, and `./install.sh` retires legacy `OwO Helper.app`, `UwU Helper.app`, and `3-key Claude.app` bundles so hotkeys never collide.

## Opt-In Generic `AXUIElement` Stage-Docker (`dock-window`)

```bash
"~/Applications/OwO Macros.app/Contents/MacOS/OwOMacros" dock-window \
  --pid <pid> \
  --session-id <id> \
  [--mux-socket <path>]
```

- Dispatches early before the single-instance guard, `SMAppService` login-item check, or Carbon hotkey startup.
- Subscribes to **OwO Mux**'s zero-polling `ctl/watch_stage` NDJSON stream (`kqueue` + `EVFILT_PROC` `NOTE_EXIT` + `SIGTERM`/`SIGINT`) and positions non-plugin desktop windows via `AXUIElement` (`AXPosition`, `AXSize`, `AXRaise` / hide).
- Suppresses geometry mutations automatically during native macOS Full Screen (`native_fullscreen` / `AXFullScreen`).

## Build, Test, Install & Package

```bash
# Run pure Swift unit tests (src/core.swift + tests/tests.swift)
./install.sh test

# Build OwO Macros.app without installing
./install.sh build

# Build and install into ~/Applications/OwO Macros.app (starts at login)
./install.sh

# Build Apple Silicon OwOMacros.dmg without installing
./install.sh dmg

# Uninstall app bundles and login item (keeps ~/.config/owo/)
./install.sh uninstall
```

## Diagnostics

```bash
/usr/bin/log stream --style compact --predicate 'eventMessage BEGINSWITH "owo-macros:"'
```

## License

Apache License 2.0 — see [`LICENSE`](LICENSE).
