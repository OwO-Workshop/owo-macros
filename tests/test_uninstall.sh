#!/usr/bin/env bash
# Automated tests for scripts/uninstall.sh (Bash 3.2-safe, zero host mutations).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
UNINSTALL="$SCRIPT_DIR/scripts/uninstall.sh"

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
TEST_ROOT=""
PASS_COUNT=0

cleanup() {
    if [ -n "$TEST_ROOT" ] && [ -d "$TEST_ROOT" ]; then
        rm -rf -- "$TEST_ROOT"
        TEST_ROOT=""
    fi
}
trap cleanup EXIT INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'ok %d - %s\n' "$PASS_COUNT" "$*"
}

line_of() {
    local pattern="$1"
    local text="$2"
    awk -v pat="$pattern" 'index($0, pat) { print NR; exit }' <<< "$text"
}

line_of_exact() {
    local exact="$1"
    local text="$2"
    awk -v pat="$exact" '$0 == pat { print NR; exit }' <<< "$text"
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local label="$3"
    if ! grep -qF -- "$needle" <<< "$haystack"; then
        fail "$label (missing: $needle)"
    fi
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local label="$3"
    if grep -qF -- "$needle" <<< "$haystack"; then
        fail "$label (unexpected: $needle)"
    fi
}

assert_fails() {
    local label="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        fail "$label (expected non-zero exit)"
    fi
    pass "$label"
}

make_fixture_home() {
    local root="$1"
    mkdir -p -- \
        "$root/Applications/OwO Macros.app/Contents/MacOS" \
        "$root/Library/LaunchAgents" \
        "$root/Library/Application Support/owo/macros" \
        "$root/Library/Caches/dev.constdecimalserrno.owo-macros" \
        "$root/Library/Preferences" \
        "$root/.config/owo"
    printf '#!/bin/sh\nexit 0\n' > "$root/Applications/OwO Macros.app/Contents/MacOS/OwOMacros"
    chmod 755 "$root/Applications/OwO Macros.app/Contents/MacOS/OwOMacros"
    printf 'plist\n' > "$root/Library/LaunchAgents/dev.constdecimalserrno.owo-macros.plist"
    printf 'sock\n' > "$root/Library/Application Support/owo/macros/control.sock"
    printf 'user-state\n' > "$root/Library/Application Support/owo/macros/state.txt"
    printf 'cache\n' > "$root/Library/Caches/dev.constdecimalserrno.owo-macros/cache.bin"
    printf 'schema_version = 1\n' > "$root/.config/owo/macros.toml"
    printf 'prefs\n' > "$root/Library/Preferences/dev.constdecimalserrno.owo-macros.plist"
}

TEST_ROOT="$(mktemp -d "$TMP_BASE/owo-macros-uninstall-test.XXXXXX")"
# Resolve canonical path so macOS /var -> /private/var never trips HOME symlink checks.
TEST_ROOT="$(cd -- "$TEST_ROOT" && pwd -P)"

# 1. Script exists, is executable, and passes macOS /bin/bash 3.2 syntax check.
[ -x "$UNINSTALL" ] || fail "scripts/uninstall.sh missing or not executable"
/bin/bash -n "$UNINSTALL"
pass "scripts/uninstall.sh is executable and passes /bin/bash -n"

# 2. Zero eval / shell-exec / network commands.
if grep -nE '(^|[[:space:];|&])(eval|curl|wget)[[:space:]]|(sh|bash)[[:space:]]+-c' "$UNINSTALL" >/dev/null; then
    fail "scripts/uninstall.sh contains forbidden eval/sh -c/network command"
fi
pass "scripts/uninstall.sh has zero eval, sh -c, curl, or wget"

# 3. --help succeeds and documents core flags.
help_out="$("$UNINSTALL" --help)"
assert_contains "$help_out" "--purge-data" "--help documents --purge-data"
assert_contains "$help_out" "--dry-run" "--help documents --dry-run"
assert_contains "$help_out" "--yes" "--help documents --yes"
pass "--help exits 0 and documents flags"

# 4. Unknown flags fail closed.
assert_fails "unknown flag rejected" "$UNINSTALL" --unknown-flag

# 5. Tier-1 --dry-run prints expected actions and modifies nothing.
FAKE_HOME="$TEST_ROOT/home-tier1"
make_fixture_home "$FAKE_HOME"
tier1_out="$(HOME="$FAKE_HOME" "$UNINSTALL" --dry-run)"
assert_contains "$tier1_out" "OwOMacros" "tier-1 dry-run stops OwOMacros"
assert_contains "$tier1_out" "Library/LaunchAgents/dev.constdecimalserrno.owo-macros.plist" "tier-1 dry-run handles LaunchAgent"
assert_contains "$tier1_out" "Applications/OwO Macros.app" "tier-1 dry-run removes app"
assert_contains "$tier1_out" "Library/Application Support/owo/macros/control.sock" "tier-1 dry-run removes control.sock"
assert_contains "$tier1_out" "Library/Caches/dev.constdecimalserrno.owo-macros" "tier-1 dry-run removes cache"
assert_not_contains "$tier1_out" "security delete-generic-password" "tier-1 dry-run skips Keychain delete"
assert_not_contains "$tier1_out" "tccutil reset All" "tier-1 dry-run skips tccutil reset All"
assert_not_contains "$tier1_out" "remove $FAKE_HOME/.config/owo/macros.toml" "tier-1 dry-run keeps macros.toml"
assert_not_contains "$tier1_out" "remove $FAKE_HOME/Library/Preferences/dev.constdecimalserrno.owo-macros.plist" "tier-1 dry-run keeps preferences"
if grep -qxF -- "owo-macros-uninstall: [dry-run] remove $FAKE_HOME/Library/Application Support/owo/macros" <<< "$tier1_out"; then
    fail "tier-1 dry-run must not remove Application Support/owo/macros directory"
fi
[ -f "$FAKE_HOME/.config/owo/macros.toml" ] || fail "tier-1 dry-run modified macros.toml"
[ -f "$FAKE_HOME/Library/Application Support/owo/macros/state.txt" ] || fail "tier-1 dry-run modified user state"
[ -f "$FAKE_HOME/Library/Application Support/owo/macros/control.sock" ] || fail "tier-1 dry-run modified control.sock"
[ -d "$FAKE_HOME/Applications/OwO Macros.app" ] || fail "tier-1 dry-run modified app bundle"
pass "Tier-1 --dry-run prints expected actions and leaves fixture untouched"

# 6. Tier-2 --purge-data --dry-run prints crypto-shred order and modifies nothing.
tier2_out="$(HOME="$FAKE_HOME" "$UNINSTALL" --purge-data --dry-run)"
assert_contains "$tier2_out" "security delete-generic-password -s dev.constdecimalserrno.owo-macros" "tier-2 dry-run deletes Keychain first"
assert_contains "$tier2_out" "$FAKE_HOME/Library/Application Support/owo/macros" "tier-2 dry-run removes Application Support/owo/macros"
assert_contains "$tier2_out" "$FAKE_HOME/.config/owo/macros.toml" "tier-2 dry-run removes macros.toml"
assert_contains "$tier2_out" "$FAKE_HOME/Library/Preferences/dev.constdecimalserrno.owo-macros.plist" "tier-2 dry-run removes preferences"
assert_contains "$tier2_out" "tccutil reset All dev.constdecimalserrno.owo-macros" "tier-2 dry-run resets TCC All"

ln_kc="$(line_of "security delete-generic-password -s dev.constdecimalserrno.owo-macros" "$tier2_out")"
ln_as="$(line_of_exact "owo-macros-uninstall: [dry-run] remove $FAKE_HOME/Library/Application Support/owo/macros" "$tier2_out")"
ln_cfg="$(line_of_exact "owo-macros-uninstall: [dry-run] remove $FAKE_HOME/.config/owo/macros.toml" "$tier2_out")"
ln_tcc="$(line_of "tccutil reset All dev.constdecimalserrno.owo-macros" "$tier2_out")"

[ -n "$ln_kc" ] && [ -n "$ln_as" ] && [ -n "$ln_cfg" ] && [ -n "$ln_tcc" ] || fail "missing expected crypto-shred lines in tier-2 output"
[ "$ln_kc" -lt "$ln_as" ] || fail "Keychain delete ($ln_kc) must precede Application Support removal ($ln_as)"
[ "$ln_kc" -lt "$ln_cfg" ] || fail "Keychain delete ($ln_kc) must precede config removal ($ln_cfg)"
[ "$ln_as" -lt "$ln_tcc" ] || fail "Application Support removal ($ln_as) must precede tccutil reset ($ln_tcc)"
[ "$ln_cfg" -lt "$ln_tcc" ] || fail "config removal ($ln_cfg) must precede tccutil reset ($ln_tcc)"
[ -f "$FAKE_HOME/.config/owo/macros.toml" ] || fail "tier-2 dry-run modified macros.toml"
[ -f "$FAKE_HOME/Library/Application Support/owo/macros/state.txt" ] || fail "tier-2 dry-run modified user state"
pass "Tier-2 --purge-data --dry-run enforces Keychain -> data/config -> tccutil order"

# 7. Non-TTY invocation without --yes or --dry-run fails closed.
run_non_tty() {
    HOME="$FAKE_HOME" "$UNINSTALL" </dev/null
}
assert_fails "non-TTY without --yes refuses to proceed" run_non_tty
[ -d "$FAKE_HOME/Applications/OwO Macros.app" ] || fail "non-TTY refusal modified app bundle"

# 8. HOME path validation & symlink refusal.
assert_fails "empty HOME rejected" env HOME="" "$UNINSTALL" --dry-run
assert_fails "relative HOME rejected" env HOME="relative/home" "$UNINSTALL" --dry-run
assert_fails "root HOME rejected" env HOME="/" "$UNINSTALL" --dry-run
assert_fails "multi-slash root HOME rejected" env HOME="///" "$UNINSTALL" --dry-run
assert_fails "dot-root HOME rejected" env HOME="/." "$UNINSTALL" --dry-run
assert_fails "traversal HOME rejected" env HOME="$TEST_ROOT/a/../home-tier1" "$UNINSTALL" --dry-run

SYM_HOME="$TEST_ROOT/symlink-home"
ln -s "$FAKE_HOME" "$SYM_HOME"
assert_fails "symlinked HOME rejected" env HOME="$SYM_HOME" "$UNINSTALL" --dry-run
assert_fails "symlinked HOME with trailing slashes rejected" env HOME="$SYM_HOME//" "$UNINSTALL" --dry-run

# 9. Target and parent symlink refusal.
DECOY="$TEST_ROOT/decoy"
mkdir -p -- "$DECOY"
printf 'keep\n' > "$DECOY/secret.txt"

H_SYM_APP="$TEST_ROOT/home-sym-app"
mkdir -p -- "$H_SYM_APP/Applications"
ln -s "$DECOY" "$H_SYM_APP/Applications/OwO Macros.app"
assert_fails "symlinked OwO Macros.app rejected" env HOME="$H_SYM_APP" "$UNINSTALL" --dry-run

H_SYM_AGENT="$TEST_ROOT/home-sym-agent"
mkdir -p -- "$H_SYM_AGENT/Library/LaunchAgents"
ln -s "$DECOY/secret.txt" "$H_SYM_AGENT/Library/LaunchAgents/dev.constdecimalserrno.owo-macros.plist"
assert_fails "symlinked LaunchAgent plist rejected" env HOME="$H_SYM_AGENT" "$UNINSTALL" --dry-run

H_SYM_OWO="$TEST_ROOT/home-sym-owo"
mkdir -p -- "$H_SYM_OWO/Library/Application Support"
ln -s "$DECOY" "$H_SYM_OWO/Library/Application Support/owo"
assert_fails "symlinked Application Support/owo parent rejected" env HOME="$H_SYM_OWO" "$UNINSTALL" --dry-run

H_SYM_SOCK="$TEST_ROOT/home-sym-sock"
mkdir -p -- "$H_SYM_SOCK/Library/Application Support/owo/macros"
ln -s "$DECOY/secret.txt" "$H_SYM_SOCK/Library/Application Support/owo/macros/control.sock"
assert_fails "symlinked control.sock rejected" env HOME="$H_SYM_SOCK" "$UNINSTALL" --dry-run

H_SYM_CFG_DIR="$TEST_ROOT/home-sym-cfg-dir"
mkdir -p -- "$H_SYM_CFG_DIR/.config"
ln -s "$DECOY" "$H_SYM_CFG_DIR/.config/owo"
assert_fails "symlinked .config/owo parent rejected" env HOME="$H_SYM_CFG_DIR" "$UNINSTALL" --purge-data --dry-run

H_SYM_CFG="$TEST_ROOT/home-sym-cfg"
mkdir -p -- "$H_SYM_CFG/.config/owo"
ln -s "$DECOY/secret.txt" "$H_SYM_CFG/.config/owo/macros.toml"
assert_fails "symlinked macros.toml rejected" env HOME="$H_SYM_CFG" "$UNINSTALL" --purge-data --dry-run

H_SYM_DATA="$TEST_ROOT/home-sym-data"
mkdir -p -- "$H_SYM_DATA/Library/Application Support/owo"
ln -s "$DECOY" "$H_SYM_DATA/Library/Application Support/owo/macros"
assert_fails "symlinked Application Support/owo/macros rejected" env HOME="$H_SYM_DATA" "$UNINSTALL" --purge-data --dry-run

H_SYM_BIN="$TEST_ROOT/home-sym-bin"
mkdir -p -- "$H_SYM_BIN/Applications/OwO Macros.app/Contents/MacOS"
ln -s "/bin/echo" "$H_SYM_BIN/Applications/OwO Macros.app/Contents/MacOS/OwOMacros"
assert_fails "symlinked app executable rejected" env HOME="$H_SYM_BIN" "$UNINSTALL" --dry-run

H_BROKEN_SYM="$TEST_ROOT/home-broken-sym"
mkdir -p -- "$H_BROKEN_SYM/.config/owo"
ln -s "$TEST_ROOT/does-not-exist" "$H_BROKEN_SYM/.config/owo/macros.toml"
assert_fails "broken symlink macros.toml rejected" env HOME="$H_BROKEN_SYM" "$UNINSTALL" --purge-data --dry-run

[ -f "$DECOY/secret.txt" ] || fail "decoy file was modified during symlink tests"
printf 'All %d uninstall tests passed.\n' "$PASS_COUNT"
