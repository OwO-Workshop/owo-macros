#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BINARY_PATH="${1:-$ROOT_DIR/.build/release/owo-macrosd}"
OUT_DIR="${2:-$ROOT_DIR/.build/release}"
BUNDLE_DIR="$OUT_DIR/OwO Macros.app"

if [ ! -x "$BINARY_PATH" ]; then
  echo "ERROR: executable binary not found at $BINARY_PATH" >&2
  exit 1
fi

rm -rf "$BUNDLE_DIR"
mkdir -p "$BUNDLE_DIR/Contents/MacOS" "$BUNDLE_DIR/Contents/Resources"

install -m 0755 "$BINARY_PATH" "$BUNDLE_DIR/Contents/MacOS/owo-macrosd"
install -m 0644 "$ROOT_DIR/Packaging/Info.plist" "$BUNDLE_DIR/Contents/Info.plist"
install -m 0644 "$ROOT_DIR/owo-component.json" "$BUNDLE_DIR/Contents/Resources/owo-component.json"

plutil -lint "$BUNDLE_DIR/Contents/Info.plist"
echo "Assembled $BUNDLE_DIR"
