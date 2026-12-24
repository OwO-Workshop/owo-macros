#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CANONICAL_BUNDLE_ID="dev.owo.macrosd"
VERSION_OVERRIDE=""
BUNDLE_VERSION_OVERRIDE=""
NO_SIGN=0
DRY_RUN_SIGN=0
USE_TIMESTAMP=0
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
    --no-sign)
      NO_SIGN=1
      shift
      ;;
    --dry-run-sign)
      DRY_RUN_SIGN=1
      shift
      ;;
    --timestamp)
      USE_TIMESTAMP=1
      shift
      ;;
    -h|--help)
      echo "Usage: bash scripts/bundle-app.sh [--version <VER>] [--bundle-version <VER>] [--no-sign] [--dry-run-sign] [--timestamp] [BINARY_PATH] [OUT_DIR]"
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

is_sha1_hex() {
  printf '%s\n' "$1" | grep -Eq '^[0-9A-Fa-f]{40}$'
}

validate_team_id() {
  printf '%s\n' "$1" | grep -Eq '^[A-Za-z0-9]{10}$'
}

# Resolves signing target as "<sign_arg>\t<display_cn>" preferring Developer ID Application -> Apple Development.
resolve_signing_identity() {
  local raw=""
  if [ -n "${OWO_CODESIGN_IDENTITY:-}" ]; then
    raw="$OWO_CODESIGN_IDENTITY"
  elif [ -n "${OWO_DEV_CERT:-}" ]; then
    raw="$OWO_DEV_CERT"
  fi

  local identities line sha cn
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"

  if [ -n "$raw" ]; then
    if is_sha1_hex "$raw"; then
      cn="$(printf '%s\n' "$identities" | grep -i "$raw" | sed -n 's/.*"\([^"]*\)".*/\1/p' | head -n 1)"
      printf '%s\t%s\n' "$raw" "${cn:-$raw}"
      return 0
    fi
    printf '%s\t%s\n' "$raw" "$raw"
    return 0
  fi

  line="$(printf '%s\n' "$identities" | grep 'Developer ID Application:' | head -n 1 || true)"
  if [ -z "$line" ]; then
    line="$(printf '%s\n' "$identities" | grep 'Apple Development:' | head -n 1 || true)"
  fi
  if [ -n "$line" ]; then
    sha="$(printf '%s\n' "$line" | sed -n 's/^[[:space:]]*[0-9]*)[[:space:]]*\([0-9A-Fa-f]\{40\}\)[[:space:]].*/\1/p')"
    cn="$(printf '%s\n' "$line" | sed -n 's/.*"\([^"]*\)".*/\1/p')"
    printf '%s\t%s\n' "${sha:-$cn}" "$cn"
    return 0
  fi
  return 1
}

resolve_team_id() {
  local sign_arg="$1"
  local display_cn="$2"
  if [ -n "${OWO_TEAM_ID:-}" ]; then
    if ! validate_team_id "$OWO_TEAM_ID"; then
      echo "ERROR: OWO_TEAM_ID must be a 10-character alphanumeric Apple Team ID, got '$OWO_TEAM_ID'" >&2
      return 1
    fi
    printf '%s\n' "$OWO_TEAM_ID"
    return 0
  fi

  local pem="" subject="" ou=""
  if is_sha1_hex "$sign_arg"; then
    pem="$(security find-certificate -Z -a -p 2>/dev/null | awk -v sha="$(printf '%s' "$sign_arg" | tr '[:lower:]' '[:upper:]')" '
      /SHA-1 hash:/ { match_sha = (toupper($0) ~ sha) }
      match_sha && /-----BEGIN CERTIFICATE-----/ { in_pem = 1 }
      in_pem { print }
      in_pem && /-----END CERTIFICATE-----/ { exit }
    ')"
  fi
  if [ -z "$pem" ]; then
    pem="$(security find-certificate -c "$display_cn" -p 2>/dev/null || true)"
  fi
  if [ -n "$pem" ]; then
    subject="$(printf '%s\n' "$pem" | openssl x509 -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject=[[:space:]]*//' || true)"
    ou="$(printf '%s\n' "$subject" | tr ',' '\n' | sed -n 's/^[[:space:]]*OU=\([A-Za-z0-9]\{10\}\)[[:space:]]*$/\1/p' | head -n 1)"
  fi
  if [ -n "$ou" ] && validate_team_id "$ou"; then
    printf '%s\n' "$ou"
    return 0
  fi
  return 1
}

build_designated_requirement() {
  local bundle_id="$1"
  local team_id="$2"
  # Leading '=' tells codesign(1) this -r argument is a literal requirement, not a file path.
  printf '=designated => identifier "%s" and anchor apple generic and certificate leaf[subject.OU] = "%s" and ((certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */) or (certificate 1[field.1.2.840.113635.100.6.2.1] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.2] /* exists */))' \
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
MIC_USAGE_KEY="$(/usr/libexec/PlistBuddy -c "Print :NSMicrophoneUsageDescription" "$BUNDLE_DIR/Contents/Info.plist" 2>/dev/null || true)"
if [ -z "$(printf '%s' "$MIC_USAGE_KEY" | tr -d '[:space:]')" ]; then
  echo "ERROR: Packaging/Info.plist must declare a non-empty NSMicrophoneUsageDescription so macOS TCC prompts instead of aborting mic-recording shell macros" >&2
  exit 1
fi
AE_USAGE_KEY="$(/usr/libexec/PlistBuddy -c "Print :NSAppleEventsUsageDescription" "$BUNDLE_DIR/Contents/Info.plist" 2>/dev/null || true)"
if [ -z "$(printf '%s' "$AE_USAGE_KEY" | tr -d '[:space:]')" ]; then
  echo "ERROR: Packaging/Info.plist must declare a non-empty NSAppleEventsUsageDescription so macOS TCC prompts instead of failing osascript/Automation macros with -1743" >&2
  exit 1
fi

ENTITLEMENTS_FILE="$ROOT_DIR/Packaging/OwOMacros.entitlements"
if [ ! -s "$ENTITLEMENTS_FILE" ]; then
  echo "ERROR: Hardened Runtime entitlements missing at $ENTITLEMENTS_FILE (required for com.apple.security.device.audio-input and com.apple.security.automation.apple-events)" >&2
  exit 1
fi
plutil -lint "$ENTITLEMENTS_FILE"
AUDIO_INPUT_ENTITLEMENT="$(/usr/libexec/PlistBuddy -c "Print :com.apple.security.device.audio-input" "$ENTITLEMENTS_FILE" 2>/dev/null || true)"
if [ "$AUDIO_INPUT_ENTITLEMENT" != "true" ]; then
  echo "ERROR: $ENTITLEMENTS_FILE must set com.apple.security.device.audio-input=true (Hardened Runtime silently denies kTCCServiceMicrophone without it), got '$AUDIO_INPUT_ENTITLEMENT'" >&2
  exit 1
fi
APPLE_EVENTS_ENTITLEMENT="$(/usr/libexec/PlistBuddy -c "Print :com.apple.security.automation.apple-events" "$ENTITLEMENTS_FILE" 2>/dev/null || true)"
if [ "$APPLE_EVENTS_ENTITLEMENT" != "true" ]; then
  echo "ERROR: $ENTITLEMENTS_FILE must set com.apple.security.automation.apple-events=true (Hardened Runtime denies AppleEvents with -1743 without it), got '$APPLE_EVENTS_ENTITLEMENT'" >&2
  exit 1
fi

plutil -lint "$BUNDLE_DIR/Contents/Info.plist"

# Strip extended attributes (quarantine/FinderInfo/detritus) and remove group/other write bits pre-sign.
chmod -R go-w "$BUNDLE_DIR"
xattr -cr "$BUNDLE_DIR"

if [ "$NO_SIGN" -eq 0 ]; then
  if ! RESOLVED_ID="$(resolve_signing_identity)"; then
    echo "ERROR: no Developer ID Application or Apple Development signing identity found in Keychain. Set OWO_CODESIGN_IDENTITY or pass --no-sign for CI." >&2
    exit 1
  fi
  SIGN_IDENTITY="${RESOLVED_ID%%	*}"
  SIGN_DISPLAY_CN="${RESOLVED_ID#*	}"
  if [ "$SIGN_IDENTITY" = "-" ] || [ "$SIGN_IDENTITY" = "OwO Dev" ] || [ "$SIGN_DISPLAY_CN" = "OwO Dev" ]; then
    echo "ERROR: refusing ad-hoc or self-signed identity '$SIGN_DISPLAY_CN' (breaks macOS TCC/PeerAuth stability). Use Developer ID Application / Apple Development or pass --no-sign for CI." >&2
    exit 1
  fi
  if ! TEAM_ID="$(resolve_team_id "$SIGN_IDENTITY" "$SIGN_DISPLAY_CN")"; then
    echo "ERROR: could not extract valid 10-character Apple Team ID (subject.OU) for identity '$SIGN_DISPLAY_CN'. Set OWO_TEAM_ID or verify the certificate in Keychain." >&2
    exit 1
  fi
  DESIGNATED_REQ="$(build_designated_requirement "$CANONICAL_BUNDLE_ID" "$TEAM_ID")"

  # macOS 15.7 codesign(1) requires --sign BEFORE --options runtime.
  CODESIGN_ARGS=(--force --sign "$SIGN_IDENTITY" --options runtime)
  if [ "$USE_TIMESTAMP" -eq 1 ]; then
    CODESIGN_ARGS+=(--timestamp)
  else
    case "$SIGN_DISPLAY_CN" in
      "Developer ID Application"*)
        CODESIGN_ARGS+=(--timestamp)
        ;;
      *)
        CODESIGN_ARGS+=(--timestamp=none)
        ;;
    esac
  fi
  CODESIGN_ARGS+=(--entitlements "$ENTITLEMENTS_FILE" -i "$CANONICAL_BUNDLE_ID" -r "$DESIGNATED_REQ" "$BUNDLE_DIR")

  if [ "$DRY_RUN_SIGN" -eq 1 ]; then
    printf 'DRY_RUN_CODESIGN:'
    for arg in "${CODESIGN_ARGS[@]}"; do
      printf ' [%s]' "$arg"
    done
    printf '\n'
    printf 'DRY_RUN_VERIFY: [codesign] [--verify] [--deep] [--strict] [-v] [%s]\n' "$BUNDLE_DIR"
  else
    codesign "${CODESIGN_ARGS[@]}"
    codesign --verify --deep --strict -v "$BUNDLE_DIR"

    if ! DR_OUT="$(codesign -d -r- "$BUNDLE_DIR" 2>/dev/null)"; then
      echo "ERROR: failed to inspect Designated Requirement for $BUNDLE_DIR" >&2
      exit 1
    fi
    if ! printf '%s\n' "$DR_OUT" | grep -Fq "designated =>" \
      || ! printf '%s\n' "$DR_OUT" | grep -Fq "identifier \"$CANONICAL_BUNDLE_ID\"" \
      || ! printf '%s\n' "$DR_OUT" | grep -Fq "anchor apple generic" \
      || [ "$(printf '%s\n' "$DR_OUT" | grep -Fo 'subject.OU' | wc -l | tr -d '[:space:]')" != "1" ] \
      || ! printf '%s\n' "$DR_OUT" | grep -Eq "certificate leaf\[subject\.OU\] = (\"${TEAM_ID}\"|${TEAM_ID}([[:space:]);]|$))" \
      || ! printf '%s\n' "$DR_OUT" | grep -Fq "1.2.840.113635.100.6.2.6" \
      || ! printf '%s\n' "$DR_OUT" | grep -Fq "1.2.840.113635.100.6.1.13" \
      || ! printf '%s\n' "$DR_OUT" | grep -Fq "1.2.840.113635.100.6.2.1" \
      || ! printf '%s\n' "$DR_OUT" | grep -Fq "1.2.840.113635.100.6.1.2" \
      || printf '%s\n' "$DR_OUT" | grep -Eiq 'cdhash'; then
      echo "ERROR: signed bundle Designated Requirement verification failed: $DR_OUT" >&2
      exit 1
    fi

    if ! DVV_OUT="$(codesign -dvv "$BUNDLE_DIR" 2>&1)"; then
      echo "ERROR: failed to inspect signature metadata for $BUNDLE_DIR: $DVV_OUT" >&2
      exit 1
    fi
    if ! printf '%s\n' "$DVV_OUT" | grep -Fqx "Identifier=$CANONICAL_BUNDLE_ID"; then
      echo "ERROR: signed bundle Identifier verification failed (expected Identifier=$CANONICAL_BUNDLE_ID)" >&2
      exit 1
    fi
    if ! printf '%s\n' "$DVV_OUT" | grep -Eq '^CodeDirectory .*flags=0x[0-9a-fA-F]+\(([^)]*,)?runtime(,[^)]*)?\)'; then
      echo "ERROR: signed bundle Hardened Runtime (runtime) verification failed" >&2
      exit 1
    fi
    DVV_TEAM_ID="$(printf '%s\n' "$DVV_OUT" | sed -n 's/^TeamIdentifier=//p' | head -n 1 | tr -d '\r')"
    if [ -z "$DVV_TEAM_ID" ] || [ "$DVV_TEAM_ID" = "not set" ] || [ "$DVV_TEAM_ID" != "$TEAM_ID" ]; then
      echo "ERROR: signed bundle TeamIdentifier verification failed (expected '$TEAM_ID', got '${DVV_TEAM_ID:-empty}')" >&2
      exit 1
    fi

    echo "Signed $BUNDLE_DIR with '$SIGN_DISPLAY_CN' (id=$CANONICAL_BUNDLE_ID, team=$TEAM_ID)"
  fi
else
  echo "Skipped codesigning (--no-sign)"
fi

echo "Assembled $BUNDLE_DIR"
