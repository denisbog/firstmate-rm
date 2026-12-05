#!/usr/bin/env bash
# rm-send.sh - Send a message/input to a worker's herdr pane.
#
# Usage:
#   rm-send.sh <task-id> <text...>            # send text + Enter
#   rm-send.sh <task-id> --key <key-name>     # send a keyboard key
#   rm-send.sh <task-id> <text...> --no-verify
#
# Delivery chain (first one that works wins):
#   1. herdr agent prompt <pane-id> <text>     (herdr >= 0.9.5, agent panes;
#      honours bracketed paste, rejects prompts to a blocked dialog)
#   2. herdr pane run <pane-id> <text>         (herdr >= 0.9.5, text + Enter)
#   3. herdr pane send-text <pane-id> <text> + herdr pane send-keys <pane-id> enter
#   4. legacy: pane send-text --pane ... + pane send-key --pane ... --key Enter
#
# Every attempt is checked for a herdr error payload; failures are logged with
# the pane id and the CLI reply and the script exits non-zero. Success is
# verified by reading the pane back and looking for the message marker.
#
# Each message carries an invisible marker "[rm-msg:<id>]" which the worker
# extension strips before the prompt reaches the model. That lets the worker
# journal "consumed" and the manager distinguish "typed into the pane" from
# "pi actually received it" (see bin/rm-status.sh view).

set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/rm-lib.sh
. "$SCRIPT_DIR/rm-lib.sh"

usage() {
  echo "Usage: $0 <task-id> <text...> [--no-verify]"
  echo "       $0 <task-id> --key <key-name>"
  echo ""
  echo "Keys: enter, esc, ctrl+c (aliases: Enter, Escape, C-c)"
  echo ""
  echo "Sends a message to the worker agent running in its herdr pane."
  echo "Exits non-zero when herdr rejects the send (nothing is swallowed)."
}

die() { rm_log_error "$*"; exit 1; }

TASK_ID="${1:-}"
[ -n "$TASK_ID" ] || { usage >&2; exit 2; }
shift

VERIFY=1
if [ "${1:-}" = "--key" ]; then
  [ $# -ge 2 ] || { usage >&2; exit 2; }
  KEY=$2
  case "$KEY" in
    Enter|enter)  KEY=enter ;;
    Escape|escape) KEY=esc ;;
    C-c|CtrlC|ctrl-c|c-c) KEY=ctrl+c ;;
    *) echo "error: unknown key '$KEY' (supported: Enter, Escape, C-c)" >&2; exit 2 ;;
  esac
  PANE_ID=$("$SCRIPT_DIR/rm-herdr-workspace.sh" get-pane "$TASK_ID") || \
    die "no herdr workspace for task '$TASK_ID'"
  rm_log "sending key '$KEY' to $TASK_ID (pane $PANE_ID)..."
  rm_herdr_pane_send_keys "$PANE_ID" "$KEY" || die "failed to send key '$KEY' to pane $PANE_ID (task $TASK_ID)"
  printf 'rm-send: task=%s pane=%s key=%s delivered=ok\n' "$TASK_ID" "$PANE_ID" "$KEY"
  exit 0
fi

# Collect text and flags
TEXT_PARTS=()
for arg in "$@"; do
  case "$arg" in
    --no-verify) VERIFY=0 ;;
    *) TEXT_PARTS+=("$arg") ;;
  esac
done
[ "${#TEXT_PARTS[@]}" -gt 0 ] || { usage >&2; exit 2; }
TEXT="${TEXT_PARTS[*]}"

PANE_ID=$("$SCRIPT_DIR/rm-herdr-workspace.sh" get-pane "$TASK_ID") || \
  die "no herdr workspace for task '$TASK_ID'"

MSG_ID=$(rm_make_msg_id)
MARKER="[rm-msg:$MSG_ID]"
# Marker stays on the same line as the text: single-line submissions survive
# terminal line input and TUI "Steering:" previews; the worker extension strips
# the marker before the prompt reaches the model.
DELIVERY_TEXT="$TEXT $MARKER"
TS=$(date +%s)

# --- Attempt delivery -------------------------------------------------------
DELIVERED_VIA=""
FAILURES=()
try() {  # <label> <command...>
  local label=$1
  shift
  if "$@" >/dev/null; then
    DELIVERED_VIA=$label
    return 0
  fi
  FAILURES+=("$label")
  return 1
}

AGENT_ACK=0
if rm_herdr_agent_present "$PANE_ID"; then
  if try "herdr-agent-prompt" rm_herdr_agent_prompt "$PANE_ID" "$DELIVERY_TEXT"; then
    AGENT_ACK=1   # herdr acknowledged text + Enter submission to the agent
  fi
fi
[ -z "$DELIVERED_VIA" ] && { try "pane-run" rm_herdr_pane_run "$PANE_ID" "$DELIVERY_TEXT" || true; }
if [ -z "$DELIVERED_VIA" ]; then
  if rm_herdr_pane_send_text "$PANE_ID" "$DELIVERY_TEXT"; then
    if rm_herdr_pane_send_keys "$PANE_ID" enter; then
      DELIVERED_VIA="send-text+send-keys"
    else
      FAILURES+=("send-keys-enter")
    fi
  else
    FAILURES+=("send-text")
  fi
fi

if [ -z "$DELIVERED_VIA" ]; then
  rm_outbox_append "$TASK_ID" "$(jq -cn --arg id "$MSG_ID" --arg task "$TASK_ID" \
    --arg pane "$PANE_ID" --argjson ts "$TS" --arg text "$TEXT" \
    --arg failures "${FAILURES[*]}" \
    '{id:$id, task_id:$task, ts:$ts, event:"failed", pane:$pane, text:$text, attempts:$failures}')"
  die "could not deliver message to task '$TASK_ID' (pane $PANE_ID); attempts failed: ${FAILURES[*]}"
fi

rm_log "message $MSG_ID delivered to $TASK_ID via $DELIVERED_VIA (pane $PANE_ID)"

# --- Verify the text is present in the pane --------------------------------
# verified   the pane read shows the message marker (or the start of the text)
# submitted  herdr acknowledged agent-prompt submission (text + Enter written)
# unverified only the raw pane primitives succeeded; check rm-peek.sh
STATUS="unverified"
PROBE=${TEXT:0:40}
if [ "$VERIFY" -eq 1 ]; then
  for _ in 1 2 3 4 5; do
    if PANE_TEXT=$(rm_herdr_pane_read "$PANE_ID" 400 2>/dev/null); then
      PANE_FLAT=$(printf '%s' "$PANE_TEXT" | tr -d '[:space:]')
      PROBE_FLAT=$(printf '%s' "$PROBE" | tr -d '[:space:]')
      if printf '%s' "$PANE_FLAT" | grep -qF "$MSG_ID"; then
        STATUS="verified"
        break
      fi
      if [ -n "$PROBE_FLAT" ] && printf '%s' "$PANE_FLAT" | grep -qF "$PROBE_FLAT"; then
        STATUS="verified"
        break
      fi
    fi
    sleep 0.4
  done
fi
if [ "$STATUS" != "verified" ] && [ "$AGENT_ACK" -eq 1 ]; then
  STATUS="submitted"
fi

rm_outbox_append "$TASK_ID" "$(jq -cn --arg id "$MSG_ID" --arg task "$TASK_ID" \
  --arg pane "$PANE_ID" --argjson ts "$TS" --arg via "$DELIVERED_VIA" \
  --arg status "$STATUS" --arg text "$TEXT" \
  --argjson verified "$([ "$STATUS" = verified ] && echo true || echo false)" \
  --argjson agent_ack "$([ "$AGENT_ACK" -eq 1 ] && echo true || echo false)" \
  '{id:$id, task_id:$task, ts:$ts, event:"sent", pane:$pane, via:$via, status:$status, verified:$verified, agent_ack:$agent_ack, text:$text}')"

case "$STATUS" in
  verified)
    printf 'rm-send: task=%s pane=%s msg=%s delivered=%s verified=yes (pane shows the message; the worker journals consumption when pi receives it)\n' \
      "$TASK_ID" "$PANE_ID" "$MSG_ID" "$DELIVERED_VIA"
    ;;
  submitted)
    printf 'rm-send: task=%s pane=%s msg=%s delivered=%s verified=submitted (herdr acknowledged text + Enter to the agent; the worker journals consumption when pi receives it)\n' \
      "$TASK_ID" "$PANE_ID" "$MSG_ID" "$DELIVERED_VIA"
    ;;
  *)
    printf 'rm-send: task=%s pane=%s msg=%s delivered=%s verified=no (herdr accepted the send but the pane read did not show it yet; check with: bash bin/rm-peek.sh %s)\n' \
      "$TASK_ID" "$PANE_ID" "$MSG_ID" "$DELIVERED_VIA" "$TASK_ID"
    ;;
esac

# A message revives a worker that had reported a terminal semantic status, so
# the status record must stop saying completed/blocked/failed: otherwise herdr
# running while the status still says "completed" looks like a contradiction and
# fires an anomaly notification for a transition the manager itself caused.
# Working writes are not notifications, and the worker's next report overrides.
STATUS_FILE=$(rm_task_status_file "$TASK_ID" 2>/dev/null || true)
if [ -n "$STATUS_FILE" ] && [ -f "$STATUS_FILE" ]; then
  SEM_STATUS=$(rm_status_field "$TASK_ID" status 2>/dev/null || true)
  case "$SEM_STATUS" in
    completed|blocked|failed)
      rm_status_write "$TASK_ID" working \
        "Manager sent a message; resuming (was $SEM_STATUS)." >/dev/null 2>&1 || true
      ;;
  esac
fi
exit 0
