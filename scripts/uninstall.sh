#!/usr/bin/env bash
# Clean removal script for OwO Macros (Tier-1 default, Tier-2 --purge-data).
# Conforms to OwO-Workshop/owo-spec policies/release-and-versioning.md §6 and policies/security.md §2, §4-5.
set -euo pipefail

BUNDLE_ID="dev.constdecimalserrno.owo-macros"
APP_NAME="OwO Macros.app"
EXE_NAME="OwOMacros"

PURGE_DATA=0
DRY_RUN=0
ASSUME_YES=0

usage() {
    cat <<'EOF'
Usage: uninstall.sh [--purge-data] [--dry-run] [--yes] [-h|--help]

Removes OwO Macros cleanly from macOS.

Modes:
  (default)      Tier-1: stops OwO Macros, unregisters login item / LaunchAgent,
                 removes app bundles, runtime socket, and caches; keeps user
                 config (~/.config/owo/macros.toml) and data intact.
  --purge-data   Tier-2 (Crypto-Shred): runs Tier-1, then deletes macOS Keychain
                 items first, removes ~/Library/Application Support/owo/macros,
                 ~/.config/owo/macros.toml, and preferences, then resets TCC grants.

Options:
  --dry-run      Print every action and path without modifying the system.
  --yes, -y      Skip interactive confirmation (for non-interactive / owo uninstall).
  -h, --help     Show this help message and exit.
EOF
}

say() {
    printf 'owo-macros-uninstall: %s\n' "$*"
}

die() {
    printf 'owo-macros-uninstall: ERROR: %s\n' "$*" >&2
    exit 1
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --purge-data)
            PURGE_DATA=1
            ;;
        --dry-run)
            DRY_RUN=1
            ;;
        --yes|-y)
            ASSUME_YES=1
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf 'owo-macros-uninstall: ERROR: unknown option: %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

validate_home() {
    if [ -z "${HOME:-}" ]; then
        die "HOME is unset or empty"
    fi
    case "$HOME" in
        /*) ;;
        *) die "HOME must be an absolute path: $HOME" ;;
    esac
    case "$HOME" in
        *$'\n'*|*$'\r'*) die "HOME contains control characters" ;;
    esac
    if LC_ALL=C grep -q '[[:cntrl:]]' <<< "$HOME"; then
        die "HOME contains control characters"
    fi
    case "/$HOME/" in
        */../*|*/./*) die "HOME must not contain dot/traversal components: $HOME" ;;
    esac
    local normalized="$HOME"
    while [ "$normalized" != "/" ] && [ "${normalized%/}" != "$normalized" ]; do
        normalized="${normalized%/}"
    done
    if [ -z "$normalized" ] || [ "$normalized" = "/" ]; then
        die "refusing root directory as HOME"
    fi
    if [ -L "$normalized" ]; then
        die "refusing symlinked HOME: $normalized"
    fi
    if [ ! -d "$normalized" ]; then
        die "HOME directory does not exist: $normalized"
    fi
    local canonical
    canonical="$(cd -- "$normalized" && pwd -P)"
    if [ -z "$canonical" ] || [ "$canonical" = "/" ]; then
        die "refusing root directory as HOME"
    fi
    HOME_DIR="$canonical"
}

# Walks every component of a relative path under HOME_DIR and refuses symlinks.
check_safe_home_rel() {
    local rel="$1"
    local cur="$HOME_DIR"
    local rest="$rel"
    local part=""
    while [ -n "$rest" ]; do
        case "$rest" in
            */*)
                part="${rest%%/*}"
                rest="${rest#*/}"
                ;;
            *)
                part="$rest"
                rest=""
                ;;
        esac
        [ -n "$part" ] || continue
        cur="$cur/$part"
        if [ -L "$cur" ]; then
            die "refusing symlink at $cur"
        fi
        if [ ! -e "$cur" ]; then
            break
        fi
    done
}

check_safe_system_app() {
    if [ -L "/Applications" ]; then
        die "refusing symlink at /Applications"
    fi
    if [ -L "/Applications/$APP_NAME" ]; then
        die "refusing symlink at /Applications/$APP_NAME"
    fi
}

check_safe_app_binary() {
    local app="$1"
    local sub
    for sub in "$app" "$app/Contents" "$app/Contents/MacOS" "$app/Contents/MacOS/$EXE_NAME"; do
        if [ -L "$sub" ]; then
            die "refusing symlink inside app bundle: $sub"
        fi
    done
}

remove_home_path() {
    local rel="$1"
    local kind="$2"
    check_safe_home_rel "$rel"
    local path="$HOME_DIR/$rel"
    if [ ! -e "$path" ]; then
        if [ "$DRY_RUN" -eq 1 ]; then
            say "[dry-run] skip $path (not present)"
        fi
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        say "[dry-run] remove $path"
        return 0
    fi
    say "removing $path"
    if [ "$kind" = "dir" ]; then
        rm -rf -- "$path"
    else
        rm -f -- "$path"
    fi
}

remove_system_app() {
    check_safe_system_app
    if [ ! -e "$SYSTEM_APP" ]; then
        if [ "$DRY_RUN" -eq 1 ]; then
            say "[dry-run] skip $SYSTEM_APP (not present)"
        fi
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        say "[dry-run] remove $SYSTEM_APP"
        return 0
    fi
    say "removing $SYSTEM_APP"
    if ! rm -rf -- "$SYSTEM_APP"; then
        say "WARNING: could not remove $SYSTEM_APP (permissions); remove it with sudo or drag it to Trash" >&2
    fi
}

delete_keychain_items() {
    if [ "$DRY_RUN" -eq 1 ]; then
        say "[dry-run] security delete-generic-password -s $BUNDLE_ID"
        return 0
    fi
    say "deleting macOS Keychain items for $BUNDLE_ID"
    local status=0
    while true; do
        status=0
        security delete-generic-password -s "$BUNDLE_ID" >/dev/null 2>&1 || status=$?
        if [ "$status" -eq 0 ]; then
            continue
        elif [ "$status" -eq 44 ]; then
            # errSecItemNotFound: no more matching Keychain entries.
            break
        else
            die "security delete-generic-password failed with exit code $status"
        fi
    done
}

validate_home

USER_APP_REL="Applications/$APP_NAME"
LAUNCH_AGENT_REL="Library/LaunchAgents/$BUNDLE_ID.plist"
APP_SUPPORT_REL="Library/Application Support/owo/macros"
CONTROL_SOCK_REL="$APP_SUPPORT_REL/control.sock"
CACHE_REL="Library/Caches/$BUNDLE_ID"
CONFIG_REL=".config/owo/macros.toml"
PREFS_REL="Library/Preferences/$BUNDLE_ID.plist"

USER_APP="$HOME_DIR/$USER_APP_REL"
SYSTEM_APP="/Applications/$APP_NAME"
LAUNCH_AGENT="$HOME_DIR/$LAUNCH_AGENT_REL"
APP_SUPPORT_DIR="$HOME_DIR/$APP_SUPPORT_REL"
CONFIG_FILE="$HOME_DIR/$CONFIG_REL"

# Fail-closed symlink/path validation before prompting or touching anything.
check_safe_home_rel "$USER_APP_REL"
check_safe_system_app
check_safe_home_rel "$LAUNCH_AGENT_REL"
check_safe_home_rel "$CONTROL_SOCK_REL"
check_safe_home_rel "$CACHE_REL"
if [ -e "$USER_APP" ]; then
    check_safe_app_binary "$USER_APP"
fi
if [ -e "$SYSTEM_APP" ]; then
    check_safe_app_binary "$SYSTEM_APP"
fi
if [ "$PURGE_DATA" -eq 1 ]; then
    check_safe_home_rel "$CONFIG_REL"
    check_safe_home_rel "$PREFS_REL"
fi

if [ "$DRY_RUN" -eq 0 ] && [ "$ASSUME_YES" -eq 0 ]; then
    if [ ! -t 0 ]; then
        die "non-interactive stdin requires --yes or --dry-run"
    fi
    if [ "$PURGE_DATA" -eq 1 ]; then
        printf 'Purge OwO Macros app, Keychain items, config, data, and TCC grants? [y/N] '
    else
        printf 'Uninstall OwO Macros app and runtime files (keeping config and data)? [y/N] '
    fi
    reply=""
    IFS= read -r reply || true
    case "$reply" in
        y|Y|yes|YES) ;;
        *)
            say "aborted"
            exit 1
            ;;
    esac
fi

# Tier-1: unregister login item & LaunchAgent first (prevents respawn), then stop daemon and remove app/runtime files.
for app in "$USER_APP" "$SYSTEM_APP"; do
    if [ -x "$app/Contents/MacOS/$EXE_NAME" ]; then
        check_safe_app_binary "$app"
        if [ "$DRY_RUN" -eq 1 ]; then
            say "[dry-run] $app/Contents/MacOS/$EXE_NAME --uninstall"
        else
            "$app/Contents/MacOS/$EXE_NAME" --uninstall >/dev/null 2>&1 || true
        fi
    fi
done

UID_NUM="$(id -u)"
if [ -e "$LAUNCH_AGENT" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
        say "[dry-run] launchctl bootout gui/$UID_NUM $LAUNCH_AGENT"
    else
        launchctl bootout "gui/$UID_NUM" "$LAUNCH_AGENT" >/dev/null 2>&1 || true
    fi
fi
remove_home_path "$LAUNCH_AGENT_REL" "file"

if [ "$DRY_RUN" -eq 1 ]; then
    say "[dry-run] pkill -u $UID_NUM -x $EXE_NAME"
else
    pkill -u "$UID_NUM" -x "$EXE_NAME" >/dev/null 2>&1 || true
fi

remove_home_path "$USER_APP_REL" "dir"
remove_system_app
remove_home_path "$CONTROL_SOCK_REL" "file"
remove_home_path "$CACHE_REL" "dir"

if [ "$PURGE_DATA" -eq 0 ]; then
    say "Tier-1 uninstall complete; user config ($CONFIG_FILE) and data ($APP_SUPPORT_DIR) kept"
    exit 0
fi

# Tier-2 (Crypto-Shred order per policies/security.md §2 & release-and-versioning.md §6):
# 1. Delete macOS Keychain items FIRST.
delete_keychain_items

# 2. Remove Application Support data, config overlay, and preferences.
remove_home_path "$APP_SUPPORT_REL" "dir"
remove_home_path "$CONFIG_REL" "file"
if [ "$DRY_RUN" -eq 1 ]; then
    say "[dry-run] defaults delete $BUNDLE_ID"
else
    defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
fi
remove_home_path "$PREFS_REL" "file"

# 3. Reset TCC permissions last.
if [ "$DRY_RUN" -eq 1 ]; then
    say "[dry-run] tccutil reset All $BUNDLE_ID"
else
    if ! tccutil reset All "$BUNDLE_ID" >/dev/null 2>&1; then
        say "WARNING: tccutil reset All $BUNDLE_ID failed; remove $BUNDLE_ID manually in System Settings > Privacy & Security" >&2
    fi
fi

say "Tier-2 purge complete for $BUNDLE_ID"
