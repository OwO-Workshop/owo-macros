#!/usr/bin/env bash
# Opens a folder in your editor (or Finder when APP is empty).
set -euo pipefail

FOLDER="$HOME"
# Application name in /Applications (e.g. "Zed" or "Visual Studio Code"), or "" for Finder.
APP=""

if [ -n "${1:-}" ]; then
    FOLDER="$1"
fi

if [ -n "$APP" ]; then
    open -a "$APP" -- "$FOLDER"
else
    open -- "$FOLDER"
fi
