#!/usr/bin/env python3
"""Generate or verify SHA-256 bundle-manifest.json for the OwO Macros UI bundle.

Matches the exact fail-closed invariants of owo-control's ui_hardware_bundle.rs:
- schemaVersion == 1
- surface == "macros"
- entry == "index.html"
- Every listed file has exact byte length + lowercase SHA-256 digest
- No symlinks, no dotfiles, no tests/ files, no path traversal.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import sys
from pathlib import Path

MANIFEST_NAME = "bundle-manifest.json"
SURFACE = "macros"
ENTRY = "index.html"
SCHEMA_VERSION = 1
MAX_FILES = 256
MAX_FILE_BYTES = 4 * 1024 * 1024
MAX_TOTAL_BYTES = 16 * 1024 * 1024
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
SEG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")


def is_valid_rel_path(rel: str) -> bool:
    if not rel or len(rel) > 160 or rel.startswith("/") or rel.endswith("/"):
        return False
    return all(SEG_RE.match(seg) is not None for seg in rel.split("/"))


def collect_bundle_files(bundle_dir: Path) -> dict[str, dict[str, object]]:
    files: dict[str, dict[str, object]] = {}
    total_bytes = 0
    for root, dirs, names in os.walk(bundle_dir, followlinks=False):
        dirs[:] = sorted(d for d in dirs if not d.startswith(".") and d != "tests")
        for name in sorted(names):
            if name == MANIFEST_NAME or name.startswith("."):
                continue
            full = Path(root) / name
            if full.is_symlink() or not full.is_file():
                raise ValueError(f"refusing non-regular or symlink file: {full}")
            rel = full.relative_to(bundle_dir).as_posix()
            if not is_valid_rel_path(rel):
                raise ValueError(f"disallowed bundle relative path: {rel}")
            data = full.read_bytes()
            if len(data) > MAX_FILE_BYTES:
                raise ValueError(f"bundle file exceeds {MAX_FILE_BYTES} bytes: {rel}")
            total_bytes += len(data)
            if total_bytes > MAX_TOTAL_BYTES:
                raise ValueError(f"bundle total size exceeds {MAX_TOTAL_BYTES} bytes")
            files[rel] = {
                "sha256": hashlib.sha256(data).hexdigest(),
                "bytes": len(data),
            }
    if not files or len(files) > MAX_FILES:
        raise ValueError(f"bundle file count {len(files)} out of range 1..={MAX_FILES}")
    if ENTRY not in files:
        raise ValueError(f"bundle missing required entry file '{ENTRY}'")
    return files


def generate(bundle_dir: Path, version: str) -> None:
    version = version.strip()
    if not version:
        raise ValueError("version must not be empty")
    files = collect_bundle_files(bundle_dir)
    manifest = {
        "schemaVersion": SCHEMA_VERSION,
        "surface": SURFACE,
        "version": version,
        "entry": ENTRY,
        "files": files,
    }
    out_path = bundle_dir / MANIFEST_NAME
    out_path.write_text(json.dumps(manifest, indent=2, sort_keys=False) + "\n", encoding="utf-8")


def verify(bundle_dir: Path) -> None:
    manifest_path = bundle_dir / MANIFEST_NAME
    if manifest_path.is_symlink() or not manifest_path.is_file():
        raise ValueError(f"missing regular {MANIFEST_NAME} in {bundle_dir}")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    if manifest.get("schemaVersion") != SCHEMA_VERSION:
        raise ValueError(f"unexpected schemaVersion: {manifest.get('schemaVersion')}")
    if manifest.get("surface") != SURFACE:
        raise ValueError(f"unexpected surface: {manifest.get('surface')}")
    if not isinstance(manifest.get("version"), str) or not manifest["version"].strip():
        raise ValueError("version must be a non-empty string")
    if manifest.get("entry") != ENTRY:
        raise ValueError(f"unexpected entry: {manifest.get('entry')}")
    files = manifest.get("files")
    if not isinstance(files, dict) or ENTRY not in files:
        raise ValueError("manifest.files must be an object containing index.html")
    for rel, meta in files.items():
        if not is_valid_rel_path(rel):
            raise ValueError(f"invalid rel path in manifest: {rel}")
        if not isinstance(meta, dict):
            raise ValueError(f"invalid metadata for {rel}")
        sha = meta.get("sha256")
        size = meta.get("bytes")
        if not isinstance(sha, str) or not SHA256_RE.match(sha):
            raise ValueError(f"invalid sha256 for {rel}")
        if not isinstance(size, int) or size < 0 or size > MAX_FILE_BYTES:
            raise ValueError(f"invalid byte size for {rel}")
        target = bundle_dir / rel
        if target.is_symlink() or not target.is_file():
            raise ValueError(f"missing or symlinked asset: {rel}")
        data = target.read_bytes()
        if len(data) != size:
            raise ValueError(f"byte length mismatch for {rel}: expected {size}, got {len(data)}")
        actual = hashlib.sha256(data).hexdigest()
        if actual != sha:
            raise ValueError(f"sha256 mismatch for {rel}: expected {sha}, got {actual}")


def main(argv: list[str]) -> int:
    if len(argv) == 3 and argv[1] == "--verify":
        verify(Path(argv[2]))
        return 0
    if len(argv) == 3:
        generate(Path(argv[1]), argv[2])
        return 0
    sys.stderr.write("usage: build-ui-manifest.py <bundle_dir> <version> | --verify <bundle_dir>\n")
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
