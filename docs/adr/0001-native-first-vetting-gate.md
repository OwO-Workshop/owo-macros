---
status: accepted
---

# Native-First Vetting Gate and Override Ratchet Ceilings

OwO Macros adopts a **Native-First Rule** across its macOS daemon (`OwO Macros.app`), local `AF_UNIX` IPC transport, and pure functional core: prefer Swift standard library, `Foundation` (`Codable`), and native AppKit (`NSRunningApplication`, `NSWorkspace`) APIs over hand-rolled POSIX pointer juggling, AppleScript fallbacks, untyped `[String: Any]` JSON parsing, or silent error drops.

Over time, five duplicated `sockaddr_un` `AF_UNIX` socket builders, duplicated `mkstemp`/`O_NOFOLLOW` file helpers, two 2,100+ LOC god-files (`src/ctl_core.swift` and `src/rpc_core.swift`), `NSAppleScript` activation calls, and silent `AXError`/`try?` drops accumulated maintenance cost. This ADR establishes a mandatory vetting gate for future overrides and hard, non-increasing CI ratchet ceilings so debt only moves downward.

## Mandatory Override Vetting Checklist

Every Ticket and PR that adds unsafe pointer manipulation, raw POSIX socket setup, AppleScript invocations, or silent `try?` sites **must** answer these four questions in its plan or PR description before merge:

1. **Native capability:** Does `Foundation` (`Codable`), `NSRunningApplication`, or an existing shared helper (`src/posix_io.swift`) already do this natively?
2. **Shared helper reuse:** If POSIX/Darwin I/O is required, can it extend the single shared helper instead of copy-pasting `sockaddr_un` or `mkstemp` boilerplate?
3. **Error propagation:** Are `AXError`, `OSStatus`, and thrown errors surfaced or logged with context rather than discarded (`_ = ...` / `try?`)?
4. **Test proof:** What automated unit or loopback IPC test in `./install.sh test` proves the behavior and error paths?

## Hard Ratchet Ceilings

`python3 scripts/check-override-ratchet.py` (backed by `scripts/override-ceiling.json`) enforces five non-increasing ceilings in CI across `src/*.swift` (comments and string literals stripped before scanning). Whenever a change lowers a count, the ceiling must be ratcheted down in the same PR:

- **`max_sockaddr_builders`:** Count of raw `sockaddr_un()` initializations (baseline: `6`; **target: `1`**, centralized in `src/posix_io.swift`).
- **`max_unsafe_sites`:** Count of Swift unsafe pointer/cast sites (`withUnsafe*`, `Unsafe*Pointer`, `unsafeBitCast`) (baseline: `34`; Wave 1 target: `<= 18`).
- **`max_file_loc`:** Maximum line count of any single Swift source file in `src/` (baseline: `2199`; Wave 2 target: split `ctl_core.swift` and `rpc_core.swift` to `<= 1300` LOC each and ratchet down).
- **`max_try_optional_sites`:** Count of `try?` sites across `src/*.swift` (baseline: `23`; ratchet downward as error paths are propagated).
- **`max_applescript_calls`:** Count of `applescript(` call sites across `src/*.swift` (baseline: `6`; replace `.activate` with `NSRunningApplication` to eliminate unnecessary AppleEvents TCC).

## Considered Options

- **Advisory review checklist without CI enforcement:** Easy to adopt, but manual checklists erode under parallel agent and human iteration and fail to stop LOC, `unsafe`, and copy-paste creep.
- **Immediate hard ban on all Darwin/POSIX `unsafe` and `NSAppleScript`:** Clean in theory, but `AF_UNIX` sockets (`sockaddr_un`), `mkstemp`/`O_NOFOLLOW` atomic writes, and terminal-session AppleScript focus/list scripts still require scoped Darwin/AppleEvents calls.

## Consequences

- CI fails closed on any ceiling breach and prints ratchet-down hints whenever counts drop below the pinned ceiling.
- All raw `AF_UNIX` socket and atomic POSIX file helpers consolidate into a single audited module (`src/posix_io.swift`).
- God-files cannot silently re-grow once split into cohesive Swift modules.
