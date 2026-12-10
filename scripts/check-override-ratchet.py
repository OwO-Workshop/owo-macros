#!/usr/bin/env python3
"""ADR-0001 native-first override governance ratchet linter for OwO Macros.

Enforces the structural ceilings pinned in `scripts/override-ceiling.json` across `src/*.swift`:
1. `max_sockaddr_builders`: raw `sockaddr_un()` initializations.
2. `max_unsafe_sites`: Swift unsafe pointer/cast tokens (`withUnsafe*`, `Unsafe*Pointer`, `unsafeBitCast`).
3. `max_file_loc`: maximum line count of any single `.swift` file in `src/`.
4. `max_try_optional_sites`: `try?` occurrences across `src/*.swift`.
5. `max_applescript_calls`: `applescript(` call sites (excluding `func applescript(`).

Strips Swift comments and string literals before scanning so doc comments and
error strings never false-positive.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

SOCKADDR_BUILDER_RE = re.compile(r"\bsockaddr_un\s*\(\s*\)")
UNSAFE_SITE_RE = re.compile(
    r"\b(?:"
    r"withUnsafe(?:Mutable)?(?:Raw)?(?:Buffer)?Pointer|"
    r"withUnsafe(?:Mutable)?Bytes|"
    r"Unsafe(?:Mutable)?(?:Raw)?(?:Buffer)?Pointer|"
    r"unsafeBitCast"
    r")\b"
)
TRY_OPTIONAL_RE = re.compile(r"\btry\?")
APPLESCRIPT_CALL_RE = re.compile(r"(?<![A-Za-z0-9_])applescript\s*\(")
APPLESCRIPT_DECL_RE = re.compile(r"\bfunc\s+applescript\s*\(")


def strip_swift_comments_and_strings(source: str) -> str:
    """Replaces Swift comments and string literals with spaces while preserving line numbers."""
    n = len(source)
    i = 0
    out: list[str] = []

    if source.startswith("#!"):
        newline = source.find("\n")
        if newline == -1:
            return ""
        out.append(" " * newline)
        out.append("\n")
        i = newline + 1

    while i < n:
        ch = source[i]

        # Line comments: // ...
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            while i < n and source[i] != "\n":
                i += 1
            continue

        # Nested block comments: /* ... */
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            depth = 1
            i += 2
            out.append(" ")
            while i < n and depth > 0:
                if source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                    depth += 1
                    i += 2
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    if source[i] == "\n":
                        out.append("\n")
                    i += 1
            continue

        # Raw / extended string literals: #"..."#, #"""..."""#, etc.
        if ch == "#":
            k = i
            while k < n and source[k] == "#":
                k += 1
            hashes = k - i
            if k + 2 < n and source[k : k + 3] == '"""':
                end_seq = '"""' + "#" * hashes
                i = k + 3
                out.append(" ")
                while i < n:
                    if source.startswith(end_seq, i):
                        i += len(end_seq)
                        break
                    if source[i] == "\n":
                        out.append("\n")
                    i += 1
                continue
            if k < n and source[k] == '"':
                end_seq = '"' + "#" * hashes
                i = k + 1
                out.append(" ")
                while i < n:
                    if source.startswith(end_seq, i):
                        i += len(end_seq)
                        break
                    if source[i] == "\n":
                        out.append("\n")
                    i += 1
                continue

        # Multiline string literals: """..."""
        if ch == '"' and i + 2 < n and source[i : i + 3] == '"""':
            i += 3
            out.append(" ")
            while i < n:
                if source[i] == "\\":
                    if i + 1 < n and source[i + 1] == "\n":
                        out.append("\n")
                    i += 2
                    continue
                if source[i : i + 3] == '"""':
                    i += 3
                    break
                if source[i] == "\n":
                    out.append("\n")
                i += 1
            continue

        # Normal string literals: "..."
        if ch == '"':
            i += 1
            out.append(" ")
            while i < n:
                if source[i] == "\\":
                    if i + 1 < n and source[i + 1] == "\n":
                        out.append("\n")
                    i += 2
                    continue
                if source[i] == "\n":
                    out.append("\n")
                if source[i] == '"':
                    i += 1
                    break
                i += 1
            continue

        out.append(ch)
        i += 1

    return "".join(out)


def find_pattern_lines(stripped: str, pattern: re.Pattern[str]) -> list[int]:
    """Returns 1-based line numbers for every match of `pattern`."""
    lines: list[int] = []
    for line_no, line in enumerate(stripped.splitlines(), start=1):
        for _ in pattern.finditer(line):
            lines.append(line_no)
    return lines


def find_applescript_calls(stripped: str) -> list[int]:
    """Returns 1-based line numbers for `applescript(...)` call sites (excluding `func applescript`)."""
    lines: list[int] = []
    for line_no, line in enumerate(stripped.splitlines(), start=1):
        decl_spans = [m.span() for m in APPLESCRIPT_DECL_RE.finditer(line)]
        for match in APPLESCRIPT_CALL_RE.finditer(line):
            pos = match.start()
            if any(start <= pos < end for start, end in decl_spans):
                continue
            lines.append(line_no)
    return lines


def validate_non_neg_int(config: dict, key: str, config_path: pathlib.Path) -> int | None:
    """Validates that `config[key]` is a non-negative integer (excluding bool)."""
    value = config.get(key)
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        print(
            f"error: invalid `{key}` in {config_path} (expected non-negative int)",
            file=sys.stderr,
        )
        return None
    return value


def parse_args(argv: list[str]) -> argparse.Namespace:
    default_root = pathlib.Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="ADR-0001 override governance ratchet gate.")
    parser.add_argument(
        "--repo-root",
        type=pathlib.Path,
        default=default_root,
        help="Repository root containing `src/` and `scripts/`.",
    )
    parser.add_argument(
        "--config",
        type=pathlib.Path,
        default=None,
        help="Path to override-ceiling.json (defaults to <repo-root>/scripts/override-ceiling.json).",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    repo_root = args.repo_root.resolve()
    config_path = (
        args.config.resolve()
        if args.config is not None
        else (repo_root / "scripts" / "override-ceiling.json")
    )

    try:
        config = json.loads(config_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as err:
        print(f"error: failed to read {config_path}: {err}", file=sys.stderr)
        return 2

    if not isinstance(config, dict):
        print(f"error: {config_path} must contain a JSON object", file=sys.stderr)
        return 2

    max_sockaddr = validate_non_neg_int(config, "max_sockaddr_builders", config_path)
    max_unsafe = validate_non_neg_int(config, "max_unsafe_sites", config_path)
    max_file_loc = validate_non_neg_int(config, "max_file_loc", config_path)
    max_try_opt = validate_non_neg_int(config, "max_try_optional_sites", config_path)
    max_applescript = validate_non_neg_int(config, "max_applescript_calls", config_path)

    if None in (max_sockaddr, max_unsafe, max_file_loc, max_try_opt, max_applescript):
        return 2

    src_dir = repo_root / "src"
    if not src_dir.is_dir():
        print(f"error: src directory missing: {src_dir}", file=sys.stderr)
        return 2

    swift_files = sorted(src_dir.rglob("*.swift"))
    if not swift_files:
        print(f"error: no .swift files found under {src_dir}", file=sys.stderr)
        return 2

    sockaddr_hits: list[tuple[str, int]] = []
    unsafe_hits: list[tuple[str, int]] = []
    try_opt_hits: list[tuple[str, int]] = []
    applescript_hits: list[tuple[str, int]] = []
    loc_by_file: list[tuple[str, int]] = []

    for full_path in swift_files:
        rel_path = full_path.relative_to(repo_root).as_posix()
        try:
            source = full_path.read_text(encoding="utf-8")
        except OSError as err:
            print(f"error: failed to read {rel_path}: {err}", file=sys.stderr)
            return 2

        loc = len(source.splitlines())
        loc_by_file.append((rel_path, loc))
        stripped = strip_swift_comments_and_strings(source)

        for ln in find_pattern_lines(stripped, SOCKADDR_BUILDER_RE):
            sockaddr_hits.append((rel_path, ln))
        for ln in find_pattern_lines(stripped, UNSAFE_SITE_RE):
            unsafe_hits.append((rel_path, ln))
        for ln in find_pattern_lines(stripped, TRY_OPTIONAL_RE):
            try_opt_hits.append((rel_path, ln))
        for ln in find_applescript_calls(stripped):
            applescript_hits.append((rel_path, ln))

    errors: list[str] = []
    hints: list[str] = []

    def check_ceiling(
        label: str, key: str, actual: int, ceiling: int, detail: str = ""
    ) -> None:
        if actual > ceiling:
            msg = f"{label} ceiling breach: {actual} exceeds {key} ({ceiling})"
            if detail:
                msg += f" [{detail}]"
            errors.append(msg)
        elif actual < ceiling:
            hints.append(f"ratchet-down hint: lower {key} from {ceiling} to {actual}")

    assert max_sockaddr is not None
    assert max_unsafe is not None
    assert max_file_loc is not None
    assert max_try_opt is not None
    assert max_applescript is not None

    largest_file, largest_loc = max(loc_by_file, key=lambda pair: pair[1])

    check_ceiling(
        "sockaddr_builders",
        "max_sockaddr_builders",
        len(sockaddr_hits),
        max_sockaddr,
        ", ".join(f"{p}:{ln}" for p, ln in sockaddr_hits[:10]),
    )
    check_ceiling(
        "unsafe_sites",
        "max_unsafe_sites",
        len(unsafe_hits),
        max_unsafe,
        ", ".join(f"{p}:{ln}" for p, ln in unsafe_hits[:10]),
    )
    check_ceiling(
        "max_file_loc",
        "max_file_loc",
        largest_loc,
        max_file_loc,
        f"{largest_file}={largest_loc}",
    )
    check_ceiling(
        "try_optional_sites",
        "max_try_optional_sites",
        len(try_opt_hits),
        max_try_opt,
        ", ".join(f"{p}:{ln}" for p, ln in try_opt_hits[:10]),
    )
    check_ceiling(
        "applescript_calls",
        "max_applescript_calls",
        len(applescript_hits),
        max_applescript,
        ", ".join(f"{p}:{ln}" for p, ln in applescript_hits[:10]),
    )

    if errors:
        print("override-ratchet failed (ADR-0001):", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(
        f"override-ratchet ok: sockaddr_builders={len(sockaddr_hits)}/{max_sockaddr}, "
        f"unsafe_sites={len(unsafe_hits)}/{max_unsafe}, "
        f"max_file_loc={largest_loc}/{max_file_loc} ({largest_file}), "
        f"try_optional={len(try_opt_hits)}/{max_try_opt}, "
        f"applescript_calls={len(applescript_hits)}/{max_applescript} "
        f"(scanned {len(swift_files)} .swift files)"
    )
    for hint in hints:
        print(f"  {hint}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
