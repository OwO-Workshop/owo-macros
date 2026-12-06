#!/usr/bin/env bash
# Creates a fresh, dated folder under ~/scratch/ and starts your agent there via new-agent-session.sh.
set -euo pipefail

SCRATCH="$HOME/scratch"
SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd -P)"

DIR="$SCRATCH/$(date +%Y-%m-%d-%H%M%S)"
mkdir -p -- "$DIR"
exec /usr/bin/env bash -- "$SCRIPT_DIR/new-agent-session.sh" "$DIR"
