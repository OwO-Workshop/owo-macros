# OwO Macros

Native macOS (Apple Silicon, macOS 15+) macro & keypad app (`OwO Macros.app`) and shared `OwoCtlSwift` SwiftPM client library for the OwO Line.

## Install

### Homebrew (recommended)

```bash
brew tap OwO-Workshop/owo
brew install --cask owo-macros
```

### Build from Source

Requires Xcode / Swift 6.0+ on macOS 15+.

```bash
swift build -c release
bash scripts/bundle-app.sh
```

This builds `.build/release/owo-macrosd` and assembles `.build/release/OwO Macros.app` (bundle identifier `dev.owo.macrosd`, `LSUIElement = true`).

## Input Sources & Hardware

- **Wooting UwU USB HID Keypad (`VID 0x31E3`)**: Native `IOHIDManager` listener supporting Wooting UwU (`0x1500` / `0x1510`) and other USB HID keypads, with optional exclusive device seize (`kIOHIDOptionsTypeSeizeDevice`, controlled by `macros.seize_wooting_uwu`) so bound keys trigger macros without typing stray characters into focused apps.
- **Global Hotkeys (`CGEventTap`)**: Selective macOS `CGEventTap` interception for host-wide keybinds.
- **Hardware Chords & Gestures**: Converged gesture engine (`single_tap`, `double_tap`, `hold`, and multi-key `chord` windows) across USB HID keypads, `CGEventTap`, `hw.input.key` events over `owod`, and in-process `macros.inject` batches.

### Default Wooting UwU 5-Key Preset

Seeded automatically on first run when `~/.owo/products/macros/macros.json` does not exist yet:

| Position | Key | Gesture | Action |
| --- | --- | --- | --- |
| Left | `z` | Single tap | `speak.dictation_toggle` |
| Left | `z` | Double tap | `speak.dictation_start` |
| Middle | `x` | Single tap | `mux.session_next` |
| Right | `c` | Single tap | `sendKeystroke("return")` (Enter) |
| Bottom-Left | `f13` | Single tap | `"ticket"` placeholder (`observeOnly`) |

## Menu-Bar UI, Vault & RPC Surface

- **Menu-Bar `NSStatusItem` & Variant C Studio Window**: Monochrome top-bar status item (with connected/paused/recording indicators) and a minimal pinnable `660x462` Studio Window with three tabs (`Macros`, `Keypad`, `Settings`) plus press-to-record keybind capture.
- **Hardened `MacroVault`**: Stores `macros.json` and `lkg-config.json` under `~/.owo/products/macros/` using `0700` directories, `0600` atomic writes, `O_NOFOLLOW`, and ancestor symlink refusal.
- **12 `macros.*` RPCs** (exposed over `owod` `service_id: "macros"`):
  - `macros.status`, `macros.list`, `macros.upsert`, `macros.delete`, `macros.trigger`
  - `macros.devices`, `macros.list_layers`, `macros.inject`
  - `macros.capture_start`, `macros.capture_stop`, `macros.panel_open`, `macros.panel_close`
- **Standalone & Reconnect Resilience**: Includes `ReconnectMachine` (deterministic jittered exponential backoff with terminal fail-closed `.securityHalted` on host-security errors) so macros continue operating standalone when `owod` is offline and reconcile cleanly on reconnect.

## Shared `OwoCtlSwift` Library

This package exports `OwoCtlSwift` for Swift macOS apps talking to `owod` over `0600` `AF_UNIX` (`~/.owo/global/run/owod.sock`):

- Darwin `LOCAL_PEERPID` / `LOCAL_PEERTOKEN` (`audit_token_t`) peer verification and offline `Security.framework` code-signing identity checks.
- Wire codec & models with v2 `HelloSnapshot` and `AbilityManifest` interop.
- Shared `ReconnectMachine` with parity to Rust `owo_ctl::reconnect`.

## Security & Permissions

- **Zero Network Entitlements**: `owo-macrosd` and `OwoCtlSwift` perform zero outbound/inbound network I/O and communicate locally over `0600` Unix domain sockets.
- **macOS TCC Permissions (Fail-Closed)**:
  - **Accessibility** (`Privacy_Accessibility`) is required for global hotkeys (`CGEventTap`) and synthesized keystroke injection (`sendKeystroke`).
  - **Input Monitoring** (`Privacy_ListenEvent`) is required for `IOHIDManager` USB HID keypad capture.
  - Missing permissions fail closed cleanly without crashing or looping.

## Verification

```bash
swift test -Xswiftc -warnings-as-errors
swift build -c release -Xswiftc -warnings-as-errors
```
