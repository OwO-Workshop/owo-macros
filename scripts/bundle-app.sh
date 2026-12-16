#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CANONICAL_BUNDLE_ID="dev.owo.macrosd"
VERSION_OVERRIDE=""
BUNDLE_VERSION_OVERRIDE=""
NO_SIGN=0
DRY_RUN_SIGN=0
SIGN_IDENTITY_OVERRIDE=""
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
    --bundle-version)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "ERROR: --bundle-version requires a non-empty version string" >&2
        exit 2
      fi
      BUNDLE_VERSION_OVERRIDE="$2"
      shift 2
      ;;
    --bundle-version=*)
      BUNDLE_VERSION_OVERRIDE="${1#--bundle-version=}"
      if [ -z "$BUNDLE_VERSION_OVERRIDE" ]; then
        echo "ERROR: --bundle-version requires a non-empty version string" >&2
        exit 2
      fi
      shift
      ;;
    --sign-identity)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "ERROR: --sign-identity requires a non-empty signing identity" >&2
        exit 2
      fi
      SIGN_IDENTITY_OVERRIDE="$2"
      shift 2
      ;;
    --sign-identity=*)
      SIGN_IDENTITY_OVERRIDE="${1#--sign-identity=}"
      if [ -z "$SIGN_IDENTITY_OVERRIDE" ]; then
        echo "ERROR: --sign-identity requires a non-empty signing identity" >&2
        exit 2
      fi
      shift
      ;;
    --no-sign)
      NO_SIGN=1
      shift
      ;;
    --dry-run-sign)
      DRY_RUN_SIGN=1
      shift
      ;;
    -h|--help)
      echo "Usage: bash scripts/bundle-app.sh [--version <VER>] [--bundle-version <VER>] [--sign-identity <ID>] [--no-sign] [--dry-run-sign] [BINARY_PATH] [OUT_DIR]"
      exit 0
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        POSITIONAL+=("$1")
        shift
      done
      ;;
    -*)
      echo "ERROR: unknown flag '$1'" >&2
      exit 2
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

resolve_signing_identity() {
  if [ -n "$SIGN_IDENTITY_OVERRIDE" ]; then
    printf '%s\n' "$SIGN_IDENTITY_OVERRIDE"
    return 0
  fi
  if [ -n "${OWO_CODESIGN_IDENTITY:-}" ]; then
    printf '%s\n' "$OWO_CODESIGN_IDENTITY"
    return 0
  fi
  if [ -n "${OWO_DEV_CERT:-}" ]; then
    printf '%s\n' "$OWO_DEV_CERT"
    return 0
  fi
  local identities dev_id apple_dev
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  dev_id="$(printf '%s\n' "$identities" | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -n 1)"
  if [ -n "$dev_id" ]; then
    printf '%s\n' "$dev_id"
    return 0
  fi
  apple_dev="$(printf '%s\n' "$identities" | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1)"
  if [ -n "$apple_dev" ]; then
    printf '%s\n' "$apple_dev"
    return 0
  fi
  return 1
}

resolve_team_id() {
  local identity="$1"
  if [ -n "${OWO_TEAM_ID:-}" ]; then
    printf '%s\n' "$OWO_TEAM_ID"
    return 0
  fi
  local subject ou
  subject="$(security find-certificate -c "$identity" -p 2>/dev/null | openssl x509 -noout -subject -nameopt RFC2253 2>/dev/null || true)"
  ou="$(printf '%s\n' "$subject" | tr ',' '\n' | sed -n 's/^[[:space:]]*OU=\([A-Za-z0-9]\{10\}\)[[:space:]]*$/\1/p' | head -n 1)"
  if [ -n "$ou" ]; then
    printf '%s\n' "$ou"
    return 0
  fi
  return 1
}

build_designated_requirement() {
  local bundle_id="$1"
  local team_id="$2"
  printf 'designated => identifier "%s" and anchor apple generic and certificate leaf[subject.OU] = "%s" and ((certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */) or (certificate 1[field.1.2.840.113635.100.6.2.1] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.2] /* exists */))' \
    "$bundle_id" "$team_id"
}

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

if [ -n "$BUNDLE_VERSION_OVERRIDE" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUNDLE_VERSION_OVERRIDE" "$BUNDLE_DIR/Contents/Info.plist"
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
BUNDLE_ID_KEY="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$BUNDLE_DIR/Contents/Info.plist")"
if [ "$BUNDLE_ID_KEY" != "$CANONICAL_BUNDLE_ID" ]; then
  echo "ERROR: expected CFBundleIdentifier=$CANONICAL_BUNDLE_ID, got '$BUNDLE_ID_KEY'" >&2
  exit 1
fi
HIGH_RES_KEY="$(/usr/libexec/PlistBuddy -c "Print :NSHighResolutionCapable" "$BUNDLE_DIR/Contents/Info.plist")"
if [ "$HIGH_RES_KEY" != "true" ]; then
  echo "ERROR: expected NSHighResolutionCapable=true, got '$HIGH_RES_KEY'" >&2
  exit 1
fi

plutil -lint "$BUNDLE_DIR/Contents/Info.plist"

if [ "$NO_SIGN" -eq 0 ]; then
  if ! SIGN_IDENTITY="$(resolve_signing_identity)"; then
    echo "ERROR: no Developer ID Application or Apple Development signing identity found in Keychain. Set OWO_CODESIGN_IDENTITY or pass --no-sign for CI." >&2
    exit 1
  fi
  if [ "$SIGN_IDENTITY" = "-" ] || [ "$SIGN_IDENTITY" = "OwO Dev" ]; then
    echo "ERROR: refusing ad-hoc or self-signed identity '$SIGN_IDENTITY' (breaks macOS TCC/PeerAuth stability). Use Developer ID Application / Apple Development or pass --no-sign for CI." >&2
    exit 1
  fi
  if ! TEAM_ID="$(resolve_team_id "$SIGN_IDENTITY")"; then
    echo "ERROR: could not extract 10-character Apple Team ID (subject.OU) for identity '$SIGN_IDENTITY'. Set OWO_TEAM_ID or verify the certificate in Keychain." >&2
    exit 1
  fi
  DESIGNATED_REQ="$(build_designated_requirement "$CANONICAL_BUNDLE_ID" "$TEAM_ID")"

  # macOS 15.7 codesign(1) requires --sign BEFORE --options runtime.
  CODESIGN_ARGS=(--force --sign "$SIGN_IDENTITY" --options runtime)
  case "$SIGN_IDENTITY" in
    "Developer ID Application"*)
      CODESIGN_ARGS+=(--timestamp)
      ;;
    *)
      CODESIGN_ARGS+=(--timestamp=none)
      ;;
  esac
  CODESIGN_ARGS+=(-i "$CANONICAL_BUNDLE_ID" -r="$DESIGNATED_REQ" "$BUNDLE_DIR")

  if [ "$DRY_RUN_SIGN" -eq 1 ]; then
    printf 'DRY_RUN_CODESIGN:'
    for arg in "${CODESIGN_ARGS[@]}"; do
      printf ' [%s]' "$arg"
    done
    printf '\n'
  else
    codesign "${CODESIGN_ARGS[@]}"
    codesign --verify --deep --strict "$BUNDLE_DIR"
    DR_OUT="$(codesign -d -r - "$BUNDLE_DIR" 2>&1)"
    if ! printf '%s\n' "$DR_OUT" | grep -Fq "identifier \"$CANONICAL_BUNDLE_ID\"" \
      || ! printf '%s\n' "$DR_OUT" | grep -Fq "subject.OU" \
      || ! printf '%s\n' "$DR_OUT" | grep -Fq "1.2.840.113635.100.6.2.6" \
      || ! printf '%s\n' "$DR_OUT" | grep -Fq "1.2.840.113635.100.6.2.1"; then
      echo "ERROR: signed bundle Designated Requirement verification failed: $DR_OUT" >&2
      exit 1
    fi
    echo "Signed $BUNDLE_DIR with '$SIGN_IDENTITY' (id=$CANONICAL_BUNDLE_ID, team=$TEAM_ID)"
  fi
else
  echo "Skipped codesigning (--no-sign)"
fi

echo "Assembled $BUNDLE_DIR"
