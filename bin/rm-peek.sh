#!/usr/bin/env bash
# rm-peek.sh - Read the last message/output from a worker's pane.
#
# Usage:
#   rm-peek.sh <task-id> [lines]
#
# Captures the last N lines of output from the worker's herdr pane.
# Default lines is 40.
#
# Uses `herdr pane read <PANE_ID> --lines N` (herdr >= 0.9.5) and falls back to
# `herdr pane capture --pane <PANE_ID> --lines N` for older CLIs. Failures are
# reported with the CLI response instead of being swallowed.

set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/rm-lib.sh
. "$SCRIPT_DIR/rm-lib.sh"

TASK_ID="${1:-}"
[ -n "$TASK_ID" ] || { echo "usage: $0 <task-id> [lines]" >&2; exit 2; }
LINES="${2:-40}"

# Get the pane id
PANE_ID=$("$SCRIPT_DIR/rm-herdr-workspace.sh" get-pane "$TASK_ID") || {
  rm_log_error "no herdr workspace for task '$TASK_ID'"
  exit 1
}

# Capture the last N lines from the pane
rm_herdr_pane_read "$PANE_ID" "$LINES" || {
  rm_log_error "failed to read pane output for task '$TASK_ID' (pane $PANE_ID)"
  exit 1
}
