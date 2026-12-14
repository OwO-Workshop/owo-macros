#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION_OVERRIDE=""
POSITIONAL=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "ERROR: --version requires a non-empty version string" >&2
        exit 2
      fi
      VERSION_OVERRIDE="$2"
      shift 2
      ;;
    --version=*)
      VERSION_OVERRIDE="${1#--version=}"
      if [ -z "$VERSION_OVERRIDE" ]; then
        echo "ERROR: --version requires a non-empty version string" >&2
        exit 2
      fi
      shift
      ;;
    -h|--help)
      echo "Usage: bash scripts/bundle-app.sh [--version <VER>] [BINARY_PATH] [OUT_DIR]"
      exit 0
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

BINARY_PATH="${POSITIONAL[0]:-$ROOT_DIR/.build/release/owo-macrosd}"
OUT_DIR="${POSITIONAL[1]:-$ROOT_DIR/.build/release}"
BUNDLE_DIR="$OUT_DIR/OwO Macros.app"

if [ ! -x "$BINARY_PATH" ]; then
  echo "ERROR: executable binary not found at $BINARY_PATH" >&2
  exit 1
fi

if [ ! -s "$ROOT_DIR/Packaging/AppIcon.icns" ]; then
  echo "ERROR: app icon not found at $ROOT_DIR/Packaging/AppIcon.icns" >&2
  exit 1
fi

rm -rf "$BUNDLE_DIR"
mkdir -p "$BUNDLE_DIR/Contents/MacOS" "$BUNDLE_DIR/Contents/Resources"

install -m 0755 "$BINARY_PATH" "$BUNDLE_DIR/Contents/MacOS/owo-macrosd"
install -m 0644 "$ROOT_DIR/Packaging/Info.plist" "$BUNDLE_DIR/Contents/Info.plist"
install -m 0644 "$ROOT_DIR/Packaging/AppIcon.icns" "$BUNDLE_DIR/Contents/Resources/AppIcon.icns"
install -m 0644 "$ROOT_DIR/owo-component.json" "$BUNDLE_DIR/Contents/Resources/owo-component.json"

if [ -n "$VERSION_OVERRIDE" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION_OVERRIDE" "$BUNDLE_DIR/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION_OVERRIDE" "$BUNDLE_DIR/Contents/Info.plist"
fi

# Enforce non-group/world-writable 0755/0644 permissions across the entire bundle.
find "$BUNDLE_DIR" -type d -exec chmod 0755 {} +
find "$BUNDLE_DIR" -type f ! -path "$BUNDLE_DIR/Contents/MacOS/*" -exec chmod 0644 {} +
chmod 0755 "$BUNDLE_DIR/Contents/MacOS/owo-macrosd"

if [ ! -s "$BUNDLE_DIR/Contents/Resources/AppIcon.icns" ]; then
  echo "ERROR: bundled icon missing at $BUNDLE_DIR/Contents/Resources/AppIcon.icns" >&2
  exit 1
fi
ICON_FILE_KEY="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIconFile" "$BUNDLE_DIR/Contents/Info.plist")"
if [ "$ICON_FILE_KEY" != "AppIcon" ]; then
  echo "ERROR: expected CFBundleIconFile=AppIcon, got '$ICON_FILE_KEY'" >&2
  exit 1
fi

plutil -lint "$BUNDLE_DIR/Contents/Info.plist"
echo "Assembled $BUNDLE_DIR"
