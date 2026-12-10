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
| `F13` | **Hop** | Routes via `owod.sock` (`owo-ctl/v1`) when connected, otherwise probes **OwO Mux** directly at `~/Library/Application Support/owo/mux/control.sock` (configurable `mux_probe_timeout_ms` `50..2000`, default `500 ms`) for `next-attention` (yellow `needs_attention` or red `error` sessions -> `cycle next`), falling back cleanly across configured `fallback_terminals` (`ghostty`, `iterm2`, `terminal`) |
| `Return` | **Confirm** | Plain Return directly from the keypad |
| `F16`–`F18` / `macro_1`–`macro_8` | **Macro slots** | Executes `~/.config/owo/macros.toml` `[macros.actions.<slot>]` entries (`type`, `run` argv array, or `script`, plus optional `label`) for `owo-pad`, `wooting-uwu`, or `custom` profiles |

## Configuration (`~/.config/owo/macros.toml`)

```toml
# OwO Macros configuration (~/.config/owo/macros.toml)
schema_version = 1

[macros]
enabled = true
keypad_profile = "owo-pad"
hop_hotkey = "F13"
mux_probe_timeout_ms = 500
fallback_terminals = ["ghostty", "iterm2"]

[macros.actions.f16]
label = "New agent session"
script = "examples/new-agent-session.sh"

[macros.actions.f17]
label = "Approve"
type = "yes"

[macros.actions.f18]
label = "Reject"
type = "no"
```

- Stored at `~/.config/owo/macros.toml` (mode `0600` inside `0700` `~/.config/owo/`), validated strictly against `.owo-spec/schemas/v1/macros.schema.json`.
- Edits to `~/.config/owo/macros.toml` hot-reload automatically via `kqueue` (`0%` idle CPU, zero polling); `SIGHUP` is also supported.
- Interactive first run opens `owo ui macros/setup --detach` (login-item autostart stays silent), and relaunching `OwO Macros.app` while running opens `owo ui macros --detach`; if `owo` is absent, a macOS notification shows `brew install OwO-Workshop/owo/owo`.

## One-CLI, Component Manifest & Dual-Stack IPC

OwO Macros installs at `/Applications/OwO Macros.app`, ships a code-signed drop-in `owo-component.json` manifest (plus bundled `schemas/v1/macros.schema.json` and `ui/` WebView surface), and installs zero `$PATH` CLI binaries. All CLI, UI, and MCP entrypoints live under the One Master CLI (`owo`):

- **CLI:** `owo macros <action>` (dispatched over `owod.sock` via `owo-ctl/v1`)
- **UI:** `owo ui macros` (and `owo ui macros/setup` on interactive first run)
- **MCP:** `owo mcp --service macros`
- **Dual-stack IPC & `owod` `StateTable`:** Connects opportunistically outbound to `owod.sock` (`owo-ctl/v1`), publishing live state (`state.publish`) and reading peer `mux` state (`state.get`) from the `owod` `StateTable` when the control-plane daemon is running, while also serving its standalone `0600` local socket at `~/Library/Application Support/owo/macros/control.sock` (with `getpeereid` + `LOCAL_PEERTOKEN` peer auth and Pillar 5 `approval_token` enforcement).

## Automatic Migration from Legacy Installs

- **Config migration:** On first launch, OwO Macros non-destructively migrates legacy `[hotkeys]`/`[[macros]]` `macros.toml` (backing up to `macros.toml.legacy.bak`), `~/.config/owo/hardware.toml` `[macros]`, `~/.config/owo/actions.json` (+ optional `hotkeys.json`), or legacy `~/.config/uwu/actions.json` (+ `scripts/`) into schema-compliant `~/.config/owo/macros.toml` (`0600`), rewriting unmodified legacy `examples/new-claude-session.sh` references to `examples/new-agent-session.sh` and leaving legacy files intact.
- **Process & app retirement:** Startup terminates any running legacy `dev.constdecimalserrno.owo-helper` or `dev.constdecimalserrno.uwu` instances, and `./install.sh` retires legacy `OwO Helper.app`, `UwU Helper.app`, and `3-key Claude.app` bundles so hotkeys never collide.

## Opt-In Generic `AXUIElement` Stage-Docker (`dock-window`)

`dock-window` is an internal bundle helper invoked directly from `/Applications/OwO Macros.app` (zero `$PATH` CLI binary):

```bash
"/Applications/OwO Macros.app/Contents/MacOS/OwOMacros" dock-window \
  --pid <pid> \
  --session-id <id> \
  [--mux-socket <path>]
```

- Dispatches early before the single-instance guard, `SMAppService` login-item check, or Carbon hotkey startup.
- Subscribes to **OwO Mux**'s zero-polling `ctl/watch_stage` NDJSON stream (`kqueue` + `EVFILT_PROC` `NOTE_EXIT` + `SIGTERM`/`SIGINT`) and positions non-plugin desktop windows via `AXUIElement` (`AXPosition`, `AXSize`, `AXRaise` / hide).
- Suppresses geometry mutations automatically during native macOS Full Screen (`native_fullscreen` / `AXFullScreen`).

## Build, Test, Install & Package

```bash
# Run pure Swift unit tests (src/core.swift, src/rpc_core.swift, src/ctl_core.swift) and AF_UNIX integration tests
./install.sh test

# Build OwO Macros.app without installing
./install.sh build

# Build and install into /Applications/OwO Macros.app (retires any legacy ~/Applications copy; starts at login)
./install.sh

# Build Apple Silicon OwO-Macros-<version>-arm64.dmg without installing
./install.sh dmg

# Tier-1 uninstall via scripts/uninstall.sh --yes (keeps ~/.config/owo/ and TCC grants)
./install.sh uninstall
```

## Diagnostics

```bash
/usr/bin/log stream --style compact --predicate 'eventMessage BEGINSWITH "owo-macros:"'
```

## License

Apache License 2.0 — see [`LICENSE`](LICENSE).
