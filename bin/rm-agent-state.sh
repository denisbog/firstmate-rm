#!/usr/bin/env bash
# rm-agent-state.sh - Ask herdr for the live agent state of a firstmate-rm task.
#
# firstmate-rm has two sources of truth:
#   * state/workers/<task>.status  (written by the worker tools) — authoritative
#     for blocked/completed/failed semantics;
#   * herdr's agent state for the task's pane (idle|working|blocked|done|unknown)
#     — authoritative for whether the agent is actually running.
#
# Usage:
#   rm-agent-state.sh <task-id>            Print key=value lines for one task
#   rm-agent-state.sh <task-id> --json     Print one JSON object
#   rm-agent-state.sh --pane <pane>        Look up a pane directly
#   rm-agent-state.sh --list [--json]      Every agent, from one `herdr agent list`
#
# Keys: pane, agent, agent_status, revision, state_change_seq, completion_seq,
#       session, cwd
#
# Fails soft: exits 1 with a one-line message on stderr when herdr is missing,
# the task has no known pane, or herdr has no agent in that pane — callers can
# then fall back to the status-file path.
#
# Environment:
#   RM_HERDR_BIN   herdr binary to use (default: herdr; tests inject a fake)
#
# Exit codes: 0 ok, 1 unavailable (herdr/pane/agent), 2 usage.

set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/rm-lib.sh
. "$SCRIPT_DIR/rm-lib.sh"

usage() {
  cat <<'USAGE'
Usage:
  rm-agent-state.sh <task-id> [--json]     One task's herdr agent state
  rm-agent-state.sh --pane <pane> [--json] One pane's herdr agent state
  rm-agent-state.sh --list [--json]        Every agent (single herdr call)

Fails soft (exit 1 + message on stderr) when herdr, the pane or the agent is
unavailable, so callers can fall back to the status-file path.
Env: RM_HERDR_BIN (default: herdr).
USAGE
}

fail() {
  printf 'rm-agent-state: %s\n' "$*" >&2
  exit 1
}

json=0
list=0
pane=""
task=""
while [ $# -gt 0 ]; do
  case "$1" in
    --json) json=1 ;;
    --list) list=1 ;;
    --pane) shift; [ $# -gt 0 ] || { usage >&2; exit 2; }; pane=$1 ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; exit 2 ;;
    *) [ -z "$task" ] || { usage >&2; exit 2; }
       # A pane id contains ':' (e.g. w88:p1); anything else is a task id.
       case "$1" in *:*) pane=$1 ;; *) task=$1 ;; esac
       ;;
  esac
  shift
done

bin=$(rm_herdr_bin)
command -v "$bin" >/dev/null 2>&1 \
  || fail "herdr binary '$bin' not found (set RM_HERDR_BIN)"

# --- --list: every agent, one CLI call -------------------------------------
if [ "$list" -eq 1 ]; then
  out=$(rm_herdr_cli agent list 2>/dev/null) || fail "herdr agent list failed"
  agents=$(printf '%s' "$out" | jq -c '.result.agents // []' 2>/dev/null || printf '')
  [ -n "$agents" ] || fail "herdr agent list returned no JSON"
  if [ "$json" -eq 1 ]; then
    printf '%s' "$agents" | jq -c '[ .[] | {
      pane:.pane_id, agent:(.agent // ""), agent_status:(.agent_status // "unknown"),
      revision:(.revision // 0), state_change_seq:(.state_change_seq // 0),
      completion_seq:(.completion_seq // 0),
      session:(.agent_session.value // ""), cwd:(.cwd // "")
    } ]'
    exit 0
  fi
  printf '%s' "$agents" | jq -r '.[] | "pane=\(.pane_id // "")\tagent=\(.agent // "")\tagent_status=\(.agent_status // "unknown")\trevision=\(.revision // 0)\tstate_change_seq=\(.state_change_seq // 0)\tcompletion_seq=\(.completion_seq // 0)"'
  exit 0
fi

# --- single agent: resolve the pane, then `herdr agent get` -----------------
if [ -z "$pane" ]; then
  [ -n "$task" ] || { usage >&2; exit 2; }
  pane=$(rm_resolve_task_pane "$task" 2>/dev/null || true)
  [ -n "$pane" ] || fail "no pane known for task '$task' (state/workers/$task.pane, herdr meta and delivery journal are all empty)"
fi

out=$(rm_herdr_cli agent get "$pane" 2>/dev/null) || fail "herdr agent get $pane failed"
agent=$(printf '%s' "$out" | jq -c '.result.agent // empty' 2>/dev/null || printf '')
[ -n "$agent" ] || fail "herdr has no agent in pane $pane"

if [ "$json" -eq 1 ]; then
  printf '%s' "$agent" | jq -c --arg pane "$pane" '{
    pane:($pane), agent:(.agent // ""), agent_status:(.agent_status // "unknown"),
    revision:(.revision // 0), state_change_seq:(.state_change_seq // 0),
    completion_seq:(.completion_seq // 0),
    session:(.agent_session.value // ""), cwd:(.cwd // "")
  }'
  exit 0
fi

printf '%s' "$agent" | jq -r --arg pane "$pane" '
  "pane=\($pane)",
  "agent=\(.agent // "")",
  "agent_status=\(.agent_status // "unknown")",
  "revision=\(.revision // 0)",
  "state_change_seq=\(.state_change_seq // 0)",
  "completion_seq=\(.completion_seq // 0)",
  "session=\(.agent_session.value // "")",
  "cwd=\(.cwd // "")"'
