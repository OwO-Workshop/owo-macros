#!/usr/bin/env python3
"""Generate or verify ui/bundle-manifest.json with FIPS 180-4 SHA-256 digests."""
import hashlib
import json
import os
import plistlib
import sys

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
UI_DIR = os.path.join(REPO_ROOT, "ui")
MANIFEST_PATH = os.path.join(UI_DIR, "bundle-manifest.json")
INFO_PLIST = os.path.join(REPO_ROOT, "Info.plist")


def read_app_version() -> str:
    with open(INFO_PLIST, "rb") as fh:
        plist = plistlib.load(fh)
    version = str(plist.get("CFBundleShortVersionString", "")).strip()
    if not version:
        raise RuntimeError("CFBundleShortVersionString missing in Info.plist")
    return version


def build_manifest() -> dict:
    files = {}
    for name in sorted(os.listdir(UI_DIR)):
        if name == "bundle-manifest.json" or name.startswith("."):
            continue
        full = os.path.join(UI_DIR, name)
        if not os.path.isfile(full) or os.path.islink(full):
            raise RuntimeError(f"unexpected non-regular entry in ui/: {name}")
        with open(full, "rb") as fh:
            data = fh.read()
        files[name] = {
            "sha256": hashlib.sha256(data).hexdigest(),
            "bytes": len(data),
        }
    if "index.html" not in files:
        raise RuntimeError("ui/index.html is required")
    return {
        "schemaVersion": 1,
        "surface": "macros",
        "version": read_app_version(),
        "entry": "index.html",
        "files": files,
    }


def main() -> int:
    check_mode = "--check" in sys.argv[1:]
    expected = json.dumps(build_manifest(), indent=2) + "\n"
    if check_mode:
        if not os.path.isfile(MANIFEST_PATH):
            print("FAIL: ui/bundle-manifest.json missing", file=sys.stderr)
            return 1
        with open(MANIFEST_PATH, "r", encoding="utf-8") as fh:
            actual = fh.read()
        if actual != expected:
            print("FAIL: ui/bundle-manifest.json is out of date; run scripts/gen-ui-manifest.py", file=sys.stderr)
            return 1
        print("OK: ui/bundle-manifest.json matches ui/ files")
        return 0
    with open(MANIFEST_PATH, "w", encoding="utf-8") as fh:
        fh.write(expected)
    print(f"Wrote {MANIFEST_PATH}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
