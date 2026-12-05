#!/usr/bin/env bash
# rm-answer.sh - Answer a worker's blocking question.
#
# Usage:
#   rm-answer.sh <task-id> <answer...>
#
# The gate is the artefact, not the status: a worker that wrote
# state/workers/<task>.blocking-question is waiting for an answer even when its
# status file is stale or wrong (e.g. still "working" because the worker never
# reported "blocked"). A task whose status is "blocked" is accepted too, so an
# answer is never lost just because the question file was already consumed.
#
# What it does:
#   1. writes state/workers/<task>.blocking-answer atomically (the worker reads
#      it with rm_read_blocking_answer and unlinks it);
#   2. wakes the worker's pane with rm-send.sh so an idle worker notices.
#
# The answer file is written even when the pane wake fails; the wake result is
# reported on its own line instead of being swallowed.
#
# Exit codes:
#   0  answer written and the worker pane was woken
#   1  refused: no question file and status is not "blocked" (or no such task)
#   2  usage error
#   3  answer written but the pane wake failed (the worker must poll the file)
#
# Output (one fact per line, so the manager extension can report it):
#   rm-answer: task=<id> gated=<question|status> status=<status> answer=written
#   rm-answer: pane=<pane-id> wake=<ok|failed> detail=<...>

set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/rm-lib.sh
. "$SCRIPT_DIR/rm-lib.sh"

usage() {
  echo "Usage: $0 <task-id> <answer...>"
  echo ""
  echo "Writes state/workers/<task-id>.blocking-answer and wakes the worker pane."
  echo "Acceptance is gated on the blocking-question file (or a blocked status),"
  echo "so a worker with a stale status can still be answered."
  echo ""
  echo "Exit codes: 0 ok, 1 not blocked / unknown task, 2 usage, 3 wake failed."
}

case "${1:-}" in
  --help|-h) usage; exit 0 ;;
  '') usage >&2; exit 2 ;;
esac

TASK_ID=$1
shift
ANSWER="$*"
[ -n "$ANSWER" ] || { usage >&2; exit 2; }

STATUS_FILE=$(rm_task_status_file "$TASK_ID")
QUESTION_FILE=$(rm_task_blocking_question_file "$TASK_ID")
ANSWER_FILE=$(rm_task_blocking_answer_file "$TASK_ID")

STATUS="unknown"
[ -f "$STATUS_FILE" ] && STATUS=$(rm_status_field "$TASK_ID" status 2>/dev/null || printf 'unknown')

GATE=""
if [ -s "$QUESTION_FILE" ]; then
  GATE="question"
elif [ "$STATUS" = "blocked" ]; then
  GATE="status"
fi

if [ -z "$GATE" ]; then
  if [ ! -f "$STATUS_FILE" ]; then
    printf 'rm-answer: task=%s refused=unknown-task\n' "$TASK_ID"
  else
    printf 'rm-answer: task=%s refused=not-blocked status=%s (no blocking question file)\n' \
      "$TASK_ID" "$STATUS"
  fi
  exit 1
fi

# 1) Durable answer file, written atomically: the worker may read it the
#    instant the pane message lands.
mkdir -p "$(dirname "$ANSWER_FILE")"
tmp=$(mktemp "$ANSWER_FILE.XXXXXX") || { rm_log_error "cannot write $ANSWER_FILE"; exit 1; }
printf '%s\n' "$ANSWER" > "$tmp" && mv -f "$tmp" "$ANSWER_FILE"
rm_status_append "$TASK_ID" "event=answer_provided"
rm_log "answer written for $TASK_ID (gate: $GATE, status: $STATUS)"

# Answering unblocks the worker, so the semantic status must stop saying
# "blocked": otherwise herdr reporting "working" while the status still says
# "blocked" looks like a contradiction and fires an anomaly notification for an
# expected transition. A working write is not a notification, and any later real
# status write from the worker overrides this one.
if [ "$STATUS" = "blocked" ]; then
  rm_status_write "$TASK_ID" "working" \
    "Answer delivered by the manager; resuming (was blocked)." >/dev/null 2>&1 || true
fi

# 2) Wake the worker. Without this an idle worker never learns that an answer
#    exists; a failure here is reported, not fatal.
PANE_ID=$("$SCRIPT_DIR/rm-herdr-workspace.sh" get-pane "$TASK_ID" 2>/dev/null || true)
WAKE_RC=0
WAKE_OUT=$("$SCRIPT_DIR/rm-send.sh" "$TASK_ID" \
  "The manager has answered your blocking question. Call rm_read_blocking_answer now and continue the task." 2>&1) \
  || WAKE_RC=$?

printf 'rm-answer: task=%s gated=%s status=%s answer=written\n' "$TASK_ID" "$GATE" "$STATUS"
if [ "$WAKE_RC" -eq 0 ]; then
  printf 'rm-answer: pane=%s wake=ok detail=%s\n' "${PANE_ID:-?}" "$(printf '%s' "$WAKE_OUT" | tr '\n' ' ')"
  exit 0
fi

printf 'rm-answer: pane=%s wake=failed detail=%s\n' "${PANE_ID:-?}" "$(printf '%s' "$WAKE_OUT" | tr '\n' ' ')"
exit 3
