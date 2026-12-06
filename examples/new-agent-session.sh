#!/usr/bin/env bash
# Starts your coding agent in a new terminal session (OwO Mux first, then iTerm2, Ghostty, or Terminal).
# Macro key 1 runs this script out of the box.
#
# Customize via environment variables or by editing the defaults below:
#   AGENT_CMD  — CLI agent command (auto-detects claude/codex/agy/opencode/goose/aider -> $SHELL)
#   TERMINAL   — "owo-mux", "iterm2", "ghostty", "terminal", or "" for automatic detection
set -euo pipefail

FOLDER="$HOME"
TERMINAL="${TERMINAL:-}"
OWO_MUX_SOCK_NEW="$HOME/Library/Application Support/owo/mux/control.sock"
OWO_MUX_SOCK_LEGACY="$HOME/Library/Application Support/owo-mux/control.sock"

if [ -n "${1:-}" ]; then
    FOLDER="$1"
fi

# Extend PATH so launchd-launched scripts can find Homebrew, Cargo, and user-local CLIs.
SEARCH_PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/.cargo/bin"

find_bin() {
    local name="$1"
    PATH="$SEARCH_PATH" command -v "$name" 2>/dev/null || true
}

resolve_agent_cmd() {
    if [ -n "${AGENT_CMD:-}" ]; then
        printf '%s' "$AGENT_CMD"
        return 0
    fi
    local candidate resolved
    for candidate in claude codex agy opencode goose aider; do
        resolved="$(find_bin "$candidate")"
        if [ -n "$resolved" ]; then
            printf '%s' "$resolved"
            return 0
        fi
    done
    printf '%s' "${SHELL:-/bin/zsh}"
}

find_owo_mux_bin() {
    local bin
    bin="$(find_bin owo-mux)"
    if [ -n "$bin" ]; then
        printf '%s' "$bin"
        return 0
    fi
    local app_bin
    for app_bin in \
        "/Applications/OwO Mux.app/Contents/MacOS/owo-mux" \
        "$HOME/Applications/OwO Mux.app/Contents/MacOS/owo-mux"; do
        if [ -x "$app_bin" ]; then
            printf '%s' "$app_bin"
            return 0
        fi
    done
    return 1
}

is_live_owo_mux_socket() {
    local sock
    for sock in "$OWO_MUX_SOCK_NEW" "$OWO_MUX_SOCK_LEGACY"; do
        if [ -S "$sock" ] && [ ! -L "$sock" ] && [ -O "$sock" ]; then
            return 0
        fi
    done
    return 1
}

has_app() {
    [ -d "/Applications/$1.app" ] || [ -d "$HOME/Applications/$1.app" ]
}

AGENT="$(resolve_agent_cmd)"
case "$AGENT" in
    *$'\n'*|*$'\r'*)
        printf 'owo-macros: invalid control character in AGENT_CMD\n' >&2
        exit 1
        ;;
esac

# Split multi-token AGENT_CMD (e.g. "claude --model opus") safely unless AGENT is itself an executable path with spaces.
AGENT_TOKENS=()
if [ -x "$AGENT" ]; then
    AGENT_TOKENS=("$AGENT")
else
    IFS=' ' read -r -a AGENT_TOKENS <<< "$AGENT"
fi
if [ "${#AGENT_TOKENS[@]}" -eq 0 ]; then
    printf 'owo-macros: AGENT_CMD resolved to empty command\n' >&2
    exit 1
fi
AGENT_PROGRAM="${AGENT_TOKENS[0]}"
AGENT_ARGS=()
if [ "${#AGENT_TOKENS[@]}" -gt 1 ]; then
    AGENT_ARGS=("${AGENT_TOKENS[@]:1}")
fi

if [ -z "$TERMINAL" ] || [ "$TERMINAL" = "owo-mux" ]; then
    if is_live_owo_mux_socket; then
        OWO_MUX_BIN="$(find_owo_mux_bin || true)"
        if [ -n "$OWO_MUX_BIN" ]; then
            MUX_CMD=("$OWO_MUX_BIN" ctl sessions create --cwd "$FOLDER" --program "$AGENT_PROGRAM")
            for extra_arg in ${AGENT_ARGS[@]+"${AGENT_ARGS[@]}"}; do
                MUX_CMD+=(--arg "$extra_arg")
            done
            if [ "$TERMINAL" = "owo-mux" ]; then
                "${MUX_CMD[@]}" >/dev/null
                exit 0
            elif "${MUX_CMD[@]}" >/dev/null 2>&1; then
                exit 0
            fi
        fi
    fi
    if [ "$TERMINAL" = "owo-mux" ]; then
        printf 'owo-macros: owo-mux is not running or owo-mux binary was not found\n' >&2
        exit 1
    fi
fi

if [ -z "$TERMINAL" ]; then
    if has_app iTerm; then
        TERMINAL="iterm2"
    elif has_app Ghostty; then
        TERMINAL="ghostty"
    else
        TERMINAL="terminal"
    fi
fi

# Pass folder and each command token as AppleScript argv parameters so spaces or quotes never cause injection.
case "$TERMINAL" in
iterm2)
    osascript - "$FOLDER" "${AGENT_TOKENS[@]}" <<'EOF'
on run argv
    set dir to item 1 of argv
    set cmd to "cd " & quoted form of dir & " && "
    repeat with i from 2 to count of argv
        if i > 2 then set cmd to cmd & " "
        set cmd to cmd & quoted form of (item i of argv)
    end repeat
    tell application id "com.googlecode.iterm2"
        tell current session of (create window with default profile) to write text cmd
        activate
    end tell
end run
EOF
    ;;
ghostty)
    osascript - "$FOLDER" "${AGENT_TOKENS[@]}" <<'EOF'
on run argv
    set dir to item 1 of argv
    set cmd to ""
    repeat with i from 2 to count of argv
        if i > 2 then set cmd to cmd & " "
        set cmd to cmd & quoted form of (item i of argv)
    end repeat
    tell application id "com.mitchellh.ghostty"
        set cfg to new surface configuration
        set initial working directory of cfg to dir
        set initial input of cfg to cmd & linefeed
        new window with configuration cfg
        activate
    end tell
end run
EOF
    ;;
*)
    osascript - "$FOLDER" "${AGENT_TOKENS[@]}" <<'EOF'
on run argv
    set dir to item 1 of argv
    set cmd to "cd " & quoted form of dir & " && "
    repeat with i from 2 to count of argv
        if i > 2 then set cmd to cmd & " "
        set cmd to cmd & quoted form of (item i of argv)
    end repeat
    tell application id "com.apple.Terminal"
        do script cmd
        activate
    end tell
end run
EOF
    ;;
esac
