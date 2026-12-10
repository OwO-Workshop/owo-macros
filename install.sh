#!/usr/bin/env bash
# Builds, tests, packages, and installs OwO Macros for Apple Silicon Macs (arm64-apple-macos15).
#
#   ./install.sh                 install or update into /Applications
#   ./install.sh uninstall       remove app from /Applications (and any legacy ~/Applications copy), keep ~/.config/owo/
#   ./install.sh build           build OwO Macros.app only, install nothing
#   ./install.sh dmg             build OwO-Macros-<version>-arm64.dmg for Apple Silicon Macs, install nothing
#   ./install.sh test            run the Swift core unit tests
#
# Optional local signing & notarization environment variables:
#   CODESIGN_IDENTITY   Developer ID Application identity (default: "-" ad-hoc)
#   NOTARY_PROFILE      xcrun notarytool keychain profile name (dmg only; requires CODESIGN_IDENTITY)
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd -P)"
cd -- "$SCRIPT_DIR"

ID="dev.constdecimalserrno.owo-macros"
LEGACY_IDS=("dev.constdecimalserrno.owo-helper" "dev.constdecimalserrno.uwu")
NAME="OwO Macros"
EXE="OwOMacros"
ICON_PNG="$SCRIPT_DIR/.owo-spec/assets/product-icons/png/owo-macros.png"
ENTITLEMENTS="$SCRIPT_DIR/entitlements.plist"
SIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

# Build outside the git checkout so iCloud/sync extended attributes never break codesign.
TMP_ROOT="${TMPDIR:-/tmp}"
TMP_ROOT="${TMP_ROOT%/}"
VERSION="$(plutil -extract CFBundleShortVersionString raw Info.plist)"
BUILD="$TMP_ROOT/owo-macros-build"
BUILT="$BUILD/$NAME.app"
DMG="$BUILD/OwO-Macros-${VERSION}-arm64.dmg"
APP="/Applications/$NAME.app"
LEGACY_USER_APP="$HOME/Applications/$NAME.app"
CONFIG="$HOME/.config/owo/macros.toml"

# Script-global cleanup targets (bash 3.2 EXIT traps cannot read function-local variables under set -u).
CLEANUP_TEST_DIR=""
CLEANUP_IPC_DIR=""
CLEANUP_DMG_STAGE=""
CLEANUP_DMG_RW=""
CLEANUP_DMG_VOL=""

say() { printf 'owo-macros: %s\n' "$*"; }

require_apple_silicon() {
    local arch
    arch="$(uname -m)"
    if [ "$arch" != "arm64" ]; then
        say "OwO Macros targets Apple Silicon (arm64) Macs only; found $arch"
        exit 1
    fi
}

need_tools() {
    if ! xcode-select -p >/dev/null 2>&1; then
        say "Apple Command Line Tools are required first; requesting installation now"
        say "Click Install, wait for completion, then run this script again"
        xcode-select --install >/dev/null 2>&1 || true
        exit 1
    fi
}

ensure_build_dir() {
    if [ -L "$BUILD" ]; then
        say "refusing symlink build directory: $BUILD"
        exit 1
    fi
    mkdir -p -- "$BUILD"
    chmod -- 700 "$BUILD"
}

build_icon() {
    if [ ! -f "$ICON_PNG" ]; then
        say "missing canonical product icon: $ICON_PNG"
        exit 1
    fi
    local iconset="$BUILD/AppIcon.iconset"
    rm -rf -- "$iconset"
    mkdir -p -- "$iconset"
    local pt px2
    for pt in 16 32 128 256 512; do
        px2=$((pt * 2))
        sips -z "$pt" "$pt" "$ICON_PNG" --out "$iconset/icon_${pt}x${pt}.png" >/dev/null
        sips -z "$px2" "$px2" "$ICON_PNG" --out "$iconset/icon_${pt}x${pt}@2x.png" >/dev/null
    done
    iconutil -c icns "$iconset" -o "$BUILT/Contents/Resources/AppIcon.icns"
}

build() {
    require_apple_silicon
    need_tools
    ensure_build_dir
    say "building $NAME for Apple Silicon (arm64-apple-macos15.0)"
    rm -rf -- "$BUILT" "$BUILD/AppIcon.iconset"
    mkdir -p -- "$BUILT/Contents/MacOS" "$BUILT/Contents/Resources" "$BUILT/Contents/Resources/schemas/v1" "$BUILT/Contents/Resources/ui/icons"
    cp -- Info.plist "$BUILT/Contents/Info.plist"
    cp -- macros.toml "$BUILT/Contents/Resources/macros.toml"
    cp -- owo-component.json "$BUILT/Contents/Resources/owo-component.json"
    cp -- .owo-spec/schemas/v1/macros.schema.json "$BUILT/Contents/Resources/schemas/v1/macros.schema.json"
    cp -- ui/index.html ui/macros.css ui/macros.js "$BUILT/Contents/Resources/ui/"
    cp -- ui/icons/owo-macros.svg "$BUILT/Contents/Resources/ui/icons/owo-macros.svg"
    python3 scripts/build-ui-manifest.py "$BUILT/Contents/Resources/ui" "$VERSION"
    python3 scripts/build-ui-manifest.py --verify "$BUILT/Contents/Resources/ui"
    cp -- scripts/uninstall.sh "$BUILT/Contents/Resources/uninstall.sh"
    chmod -- 755 "$BUILT/Contents/Resources/uninstall.sh"
    cp -R -- examples "$BUILT/Contents/Resources/"

    build_icon

    swiftc -O -whole-module-optimization -swift-version 5 -target arm64-apple-macos15.0 \
        src/core.swift src/rpc_core.swift src/ctl_core.swift src/stage_docker.swift src/rpc_server.swift src/ctl_client.swift src/main.swift \
        -o "$BUILT/Contents/MacOS/$EXE"

    xattr -cr -- "$BUILT"
    if [ "$SIGN_IDENTITY" = "-" ]; then
        codesign --force --options runtime --entitlements "$ENTITLEMENTS" --sign - -- "$BUILT"
    else
        say "signing $NAME.app with configured identity"
        codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" -- "$BUILT"
    fi
}

cleanup_dmg() {
    if [ -n "$CLEANUP_DMG_VOL" ] && [ -e "$CLEANUP_DMG_VOL" ]; then
        hdiutil detach -quiet "$CLEANUP_DMG_VOL" >/dev/null 2>&1 || hdiutil detach -quiet -force "$CLEANUP_DMG_VOL" >/dev/null 2>&1 || true
    fi
    if [ -n "$CLEANUP_DMG_STAGE" ]; then
        rm -rf -- "$CLEANUP_DMG_STAGE"
    fi
    if [ -n "$CLEANUP_DMG_RW" ]; then
        rm -f -- "$CLEANUP_DMG_RW"
    fi
    CLEANUP_DMG_VOL=""
    CLEANUP_DMG_STAGE=""
    CLEANUP_DMG_RW=""
}

cleanup_tests() {
    if [ -n "$CLEANUP_TEST_DIR" ]; then
        rm -rf -- "$CLEANUP_TEST_DIR"
        CLEANUP_TEST_DIR=""
    fi
    if [ -n "$CLEANUP_IPC_DIR" ]; then
        rm -rf -- "$CLEANUP_IPC_DIR"
        CLEANUP_IPC_DIR=""
    fi
}

dmg() {
    if [ -n "$NOTARY_PROFILE" ] && [ "$SIGN_IDENTITY" = "-" ]; then
        say "NOTARY_PROFILE requires CODESIGN_IDENTITY (cannot notarize an ad-hoc signed bundle)"
        exit 1
    fi
    build
    if [ -n "$NOTARY_PROFILE" ]; then
        local app_zip="$BUILD/owo-macros-app-$$.zip"
        rm -f -- "$app_zip"
        ditto -c -k --keepParent -- "$BUILT" "$app_zip"
        say "notarizing $NAME.app via xcrun notarytool"
        local app_notary_out app_notary_rc=0
        app_notary_out="$(xcrun notarytool submit "$app_zip" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1)" || app_notary_rc=$?
        rm -f -- "$app_zip"
        printf '%s\n' "$app_notary_out"
        if [ "$app_notary_rc" -ne 0 ] || ! grep -q "status: Accepted" <<< "$app_notary_out"; then
            say ".app notarization did not succeed (expected status: Accepted); inspect the submission id above with xcrun notarytool log"
            exit 1
        fi
        say "stapling notarization ticket to $NAME.app"
        xcrun stapler staple "$BUILT"
        xcrun stapler validate "$BUILT"
    fi
    local volume="/Volumes/$NAME"
    if [ -e "$volume" ]; then
        say "eject the $NAME disk first (Finder cannot tell two mounted copies apart)"
        exit 1
    fi

    CLEANUP_DMG_VOL="$volume"
    CLEANUP_DMG_STAGE="$(mktemp -d "$BUILD/dmg-stage.XXXXXX")"
    CLEANUP_DMG_RW="$BUILD/rw-$$.dmg"
    trap cleanup_dmg EXIT INT TERM

    rm -f -- "$DMG"
    mkdir -p -- "$CLEANUP_DMG_STAGE/.background"
    ditto -- "$BUILT" "$CLEANUP_DMG_STAGE/$NAME.app"
    ln -s /Applications "$CLEANUP_DMG_STAGE/Applications"
    swift src/icon.swift "$BUILD" >/dev/null
    tiffutil -cathidpicheck "$BUILD/background.png" "$BUILD/background@2x.png" \
        -out "$CLEANUP_DMG_STAGE/.background/background.tiff" >/dev/null 2>&1

    hdiutil create -quiet -volname "$NAME" -srcfolder "$CLEANUP_DMG_STAGE" -fs HFS+ -format UDRW "$CLEANUP_DMG_RW"
    hdiutil attach -quiet -readwrite -noverify -noautoopen "$CLEANUP_DMG_RW"

    osascript - "$NAME" >/dev/null <<'EOF'
on run {volName}
    tell application "Finder"
        tell disk volName
            open
            set current view of container window to icon view
            set toolbar visible of container window to false
            set statusbar visible of container window to false
            set bounds of container window to {200, 120, 840, 548}
            set opts to icon view options of container window
            set arrangement of opts to not arranged
            set icon size of opts to 128
            set text size of opts to 13
            set background picture of opts to file ".background:background.tiff"
            set position of item (volName & ".app") of container window to {160, 185}
            set position of item "Applications" of container window to {480, 185}
            update without registering applications
            delay 1
            close
        end tell
    end tell
end run
EOF

    for _ in 1 2 3 4 5; do
        [ -e "$volume/.DS_Store" ] && break
        sleep 1
    done

    cp -- "$BUILT/Contents/Resources/AppIcon.icns" "$volume/.VolumeIcon.icns"
    if [ -x /usr/bin/SetFile ]; then
        SetFile -a C "$volume"
    else
        xattr -wx com.apple.FinderInfo 0000000000000000040000000000000000000000000000000000000000000000 "$volume"
    fi
    sync
    hdiutil detach -quiet "$volume" || { sleep 2; hdiutil detach -quiet -force "$volume"; }
    hdiutil convert -quiet "$CLEANUP_DMG_RW" -format UDZO -imagekey zlib-level=9 -o "$DMG"
    cleanup_dmg
    trap - EXIT INT TERM

    local dmg_name
    dmg_name="$(basename "$DMG")"
    if [ "$SIGN_IDENTITY" != "-" ]; then
        say "signing $dmg_name"
        codesign --force --timestamp --sign "$SIGN_IDENTITY" -- "$DMG"
    fi
    if [ -n "$NOTARY_PROFILE" ]; then
        say "notarizing $dmg_name via xcrun notarytool"
        local notary_out
        notary_out="$(xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1)"
        printf '%s\n' "$notary_out"
        if ! grep -q "status: Accepted" <<< "$notary_out"; then
            say "notarization did not succeed (expected status: Accepted); inspect the submission id above with xcrun notarytool log"
            exit 1
        fi
        say "stapling notarization ticket to $dmg_name"
        xcrun stapler staple "$DMG"
        xcrun stapler validate "$DMG"
    fi
}

stop() {
    local app
    for app in "$APP" "$LEGACY_USER_APP"; do
        if [ ! -L "$app" ] && [ ! -L "$app/Contents/MacOS/$EXE" ] && [ -x "$app/Contents/MacOS/$EXE" ]; then
            "$app/Contents/MacOS/$EXE" --uninstall >/dev/null 2>&1 || true
        fi
    done
    pkill -x "$EXE" >/dev/null 2>&1 || true
}

# Retire legacy OwO Helper.app, UwU Helper.app, 3-key Claude.app, and ~/Applications/OwO Macros.app installs so old hotkeys never collide.
migrate() {
    local legacy_apps=(
        "$HOME/Applications/OwO Helper.app"
        "/Applications/OwO Helper.app"
        "$HOME/Applications/UwU Helper.app"
        "/Applications/UwU Helper.app"
        "$HOME/Applications/3-key Claude.app"
        "/Applications/3-key Claude.app"
    )
    local found=0
    local legacy_id old_agent legacy_app

    for legacy_id in "${LEGACY_IDS[@]}"; do
        old_agent="$HOME/Library/LaunchAgents/$legacy_id.plist"
        if [ -e "$old_agent" ]; then
            found=1
            launchctl bootout "gui/$(id -u)" "$old_agent" >/dev/null 2>&1 || true
            rm -f -- "$old_agent"
        fi
    done

    for legacy_app in "${legacy_apps[@]}"; do
        if [ -e "$legacy_app" ]; then
            found=1
            if [ -x "$legacy_app/Contents/MacOS/OwOHelper" ]; then
                "$legacy_app/Contents/MacOS/OwOHelper" --uninstall >/dev/null 2>&1 || true
            fi
            if [ -x "$legacy_app/Contents/MacOS/3KeyClaude" ]; then
                "$legacy_app/Contents/MacOS/3KeyClaude" --uninstall >/dev/null 2>&1 || true
            fi
        fi
    done

    if [ "$found" -eq 1 ]; then
        say "retiring legacy OwO Helper / UwU Helper / 3-key Claude installs"
    fi

    pkill -x OwOHelper >/dev/null 2>&1 || true
    pkill -x 3KeyClaude >/dev/null 2>&1 || true

    for legacy_app in "${legacy_apps[@]}"; do
        if [ -e "$legacy_app" ]; then
            rm -rf -- "$legacy_app" || say "couldn't remove legacy $legacy_app; drag it to the Trash manually"
        fi
    done

    for legacy_id in "${LEGACY_IDS[@]}"; do
        tccutil reset Accessibility "$legacy_id" >/dev/null 2>&1 || true
        tccutil reset AppleEvents "$legacy_id" >/dev/null 2>&1 || true
    done

    if [ -e "$LEGACY_USER_APP" ] || [ -L "$LEGACY_USER_APP" ]; then
        say "retiring legacy $LEGACY_USER_APP"
        rm -rf -- "$LEGACY_USER_APP" || say "couldn't remove legacy $LEGACY_USER_APP; drag it to the Trash manually"
    fi
}

reset_grants() {
    tccutil reset Accessibility "$ID" >/dev/null 2>&1 && tccutil reset AppleEvents "$ID" >/dev/null 2>&1
}

run_tests() {
    require_apple_silicon
    need_tools
    ensure_build_dir
    CLEANUP_TEST_DIR="$(mktemp -d "$BUILD/tests.XXXXXX")"
    CLEANUP_IPC_DIR="$(mktemp -d "$TMP_ROOT/om.XXXXXX")"
    chmod -- 700 "$CLEANUP_IPC_DIR"
    trap cleanup_tests EXIT INT TERM
    swiftc -swift-version 5 -target arm64-apple-macos15.0 \
        src/core.swift src/rpc_core.swift src/ctl_core.swift tests/tests.swift -o "$CLEANUP_TEST_DIR/tests"
    "$CLEANUP_TEST_DIR/tests" macros.toml owo-component.json .owo-spec/schemas/v1/macros.schema.json
    swiftc -swift-version 5 -target arm64-apple-macos15.0 \
        src/core.swift src/rpc_core.swift src/ctl_core.swift src/rpc_server.swift src/ctl_client.swift tests/ipc_tests.swift -o "$CLEANUP_TEST_DIR/ipc_tests"
    "$CLEANUP_TEST_DIR/ipc_tests" "$CLEANUP_IPC_DIR"
    if command -v node >/dev/null 2>&1; then
        node --test ui/tests/macros.test.mjs
    else
        say "WARNING: node not found in PATH; skipped ui/tests/macros.test.mjs"
    fi
    cleanup_tests
    trap - EXIT INT TERM
}

case "${1:-install}" in
install)
    if [ -L /Applications ] || [ ! -d /Applications ] || [ ! -w /Applications ]; then
        say "ERROR: /Applications is not a writable directory; grant write access to /Applications or install via Homebrew/DMG"
        exit 1
    fi
    build
    stop
    migrate
    say "installing to $APP"
    rm -rf -- "$APP"
    ditto -- "$BUILT" "$APP"
    # Ad-hoc signing changes the CDHash each build; Developer ID keeps TCC grants intact across updates.
    if [ "$SIGN_IDENTITY" = "-" ]; then
        reset_grants || say "couldn't reset old permission grants (fine on a first install); if $NAME is already listed under Accessibility, remove it with - first"
    fi
    [ -e "$CONFIG" ] || say "first launch populates ~/.config/owo/macros.toml (migrating legacy actions.json / ~/.config/uwu/ automatically if present)"
    open -- "$APP"
    say "$NAME is running headlessly and starts at login"
    say "configure hotkeys and macros via: owo ui macros"
    say "enable $NAME in Accessibility settings if needed for typing macros or dock-window"
    ;;
uninstall)
    exec "$SCRIPT_DIR/scripts/uninstall.sh" --yes
    ;;
build)
    build
    say "built into $BUILT; nothing was installed"
    ;;
dmg)
    dmg
    say "built $DMG; nothing was installed"
    ;;
test)
    run_tests
    ;;
*)
    say "usage: ./install.sh [uninstall | build | dmg | test]"
    exit 1
    ;;
esac
