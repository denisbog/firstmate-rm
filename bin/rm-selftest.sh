#!/usr/bin/env bash
# rm-selftest.sh - End-to-end self-test for firstmate-rm delivery + notifications.
#
# Proves, unattended, and exits non-zero on any silent failure:
#   1. delivery   manager -> worker pane: rm-send.sh puts the text in a real
#                 herdr pane (verified by reading the pane back), the worker
#                 process receives it with Enter, and failures are loud
#   2. notify     worker -> manager: every status transition is queued exactly
#                 once with previous -> new status, catch-up before the first
#                 poll works, watches do not return stale results, timeouts and
#                 re-arm work, and acks remove entries without duplicates
#   2b. artefact   a question / done report / last message written without a
#                 status write is surfaced exactly once (unreported-*), a normal
#                 blocked/completed notification is not duplicated, an old
#                 artefact present at the first poll does not fire, and the two
#                 benign write races (spawn boilerplate last message, answer echo,
#                 status-then-artefact within RM_ARTEFACT_GRACE_SECS) stay silent
#   2c. answer     rm-answer.sh accepts a question file even when the worker's
#                 status is stale (non-blocked), and refuses when there is none
#   2d. progress   working -> working messages notify as `progress` once per
#                 RM_PROGRESS_NOTIFY_SECS and never twice for the same message;
#                 the long-turn watchdog fires once per idle period, re-arms after
#                 a new write and ignores non-working tasks; concurrent polls
#                 enqueue exactly one notification; blocked -> blocked with an
#                 unchanged question is silent while a changed question notifies
#   3. status     rm-status.sh view reports status / last write / notified /
#                 watch / outbound
#   4. agent      (default) a real spawned pi worker reports working -> blocked
#                 -> completed, consumes a manager message, and the manager side
#                 records each notification exactly once
#
# Usage:
#   bin/rm-selftest.sh [--quick] [--keep] [--verbose]
#
#   --quick    skip the real pi worker phase (fast, no model calls)
#   --keep     keep the temporary project/state and herdr workspace for inspection
#   --verbose  show all commands run in the delivery/notification phases
#
# Environment:
#   RM_SELFTEST_AGENT_TIMEOUT  seconds to wait for each agent status (default 240)
#   RM_SELFTEST_KEEP=1         same as --keep
#
# The test uses its own RM_STATE_OVERRIDE (temporary directory) and its own
# herdr workspace ids, so it never disturbs a running manager or other tasks.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

QUICK=0
KEEP="${RM_SELFTEST_KEEP:-0}"
VERBOSE=0
AGENT_TIMEOUT="${RM_SELFTEST_AGENT_TIMEOUT:-240}"

while [ $# -gt 0 ]; do
  case "$1" in
    --quick) QUICK=1 ;;
    --keep) KEEP=1 ;;
    --verbose|-v) VERBOSE=1 ;;
    --help|-h)
      sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "error: unknown option '$1'" >&2; exit 2 ;;
  esac
  shift
done

# --- isolated state (must be exported BEFORE sourcing rm-lib.sh) -----------
SELFTEST_ID="selftest-$(date +%s)-$$"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/rm-selftest.XXXXXX") || {
  echo "error: cannot create temp dir" >&2
  exit 1
}
export RM_STATE_OVERRIDE="$TEST_ROOT/state"
export RM_DATA_OVERRIDE="$TEST_ROOT/data"
# Pin RM_HOME to THIS checkout. A manager process exports RM_HOME for its
# workers; without this pin a self-test run from a worktree would silently test
# the main checkout's scripts/extension instead of the local changes.
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
export RM_HOME="$REPO_ROOT"
export RM_ROOT_OVERRIDE="$REPO_ROOT"
mkdir -p "$RM_STATE_OVERRIDE" "$RM_DATA_OVERRIDE"

# shellcheck source=bin/rm-lib.sh
. "$SCRIPT_DIR/rm-lib.sh"

PROJ="$TEST_ROOT/proj"
WORKSPACES=()   # task ids whose herdr workspace we created
PASS=0
FAIL=0
FAILED_NAMES=()

say()  { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
info() { printf '[selftest] %s\n' "$*"; }
vrun() {
  if [ "$VERBOSE" -eq 1 ]; then
    printf '[cmd] %s\n' "$*"
    "$@"
  else
    "$@" >/dev/null 2>&1
  fi
}
pass() { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }

assert_eq() {  # <name> <expected> <actual>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected [$2], got [$3]"; fi
}
assert_ne() {  # <name> <unexpected> <actual>
  if [ "$2" != "$3" ]; then pass "$1"; else fail "$1" "did not expect [$2]"; fi
}
assert_contains() {  # <name> <haystack> <needle>
  case "$2" in
    *"$3"*) pass "$1" ;;
    *) fail "$1" "expected to find [$3] in output" ;;
  esac
}
assert_not_contains() {  # <name> <haystack> <needle>
  case "$2" in
    *"$3"*) fail "$1" "did not expect [$3] in output" ;;
    *) pass "$1" ;;
  esac
}
assert_ge() {  # <name> <actual> <min>
  if [ "$2" -ge "$3" ] 2>/dev/null; then pass "$1"; else fail "$1" "expected >= $3, got [$2]"; fi
}

NOTIFY="$SCRIPT_DIR/rm-notify.sh"
STATUS="$SCRIPT_DIR/rm-status.sh"
SEND="$SCRIPT_DIR/rm-send.sh"
PEEK="$SCRIPT_DIR/rm-peek.sh"
SPAWN="$SCRIPT_DIR/rm-spawn.sh"
WORKSPACE="$SCRIPT_DIR/rm-herdr-workspace.sh"
CLEANUP="$SCRIPT_DIR/rm-cleanup.sh"
ANSWER="$SCRIPT_DIR/rm-answer.sh"

# --- queue helpers ----------------------------------------------------------
queue_count() {  # [task] [status]
  local task=${1:-} status=${2:-} file="$RM_NOTIFY_QUEUE"
  [ -s "$file" ] || { printf '0'; return 0; }
  if [ -z "$task" ]; then jq -s 'length' "$file"; return 0; fi
  if [ -z "$status" ]; then
    jq -s --arg t "$task" 'map(select(.task_id == $t)) | length' "$file"
  else
    jq -s --arg t "$task" --arg s "$status" \
      'map(select(.task_id == $t and .status == $s)) | length' "$file"
  fi
}

artefact_count() {  # <task> <kind>
  local task=$1 kind=$2 file="$RM_NOTIFY_QUEUE"
  [ -s "$file" ] || { printf '0'; return 0; }
  jq -s --arg t "$task" --arg k "$kind" \
    'map(select(.task_id == $t and .kind == $k)) | length' "$file"
}

# Count / read notifications of one kind for one task.
kind_count() {  # <task> <kind>
  artefact_count "$@"
}

kind_text() {  # <task> <kind> -> text of the first matching notification
  local task=$1 kind=$2 file="$RM_NOTIFY_QUEUE"
  [ -s "$file" ] || { printf ''; return 0; }
  jq -rs --arg t "$task" --arg k "$kind" \
    'map(select(.task_id == $t and .kind == $k)) | (.[0].text // "")' "$file" 2>/dev/null || printf ''
}
pending_count() {  # [task]
  local task=${1:-}
  if [ -z "$task" ]; then
    "$NOTIFY" pending --json 2>/dev/null | jq -c '.' | wc -l | tr -d ' '
  else
    "$NOTIFY" pending --json 2>/dev/null | jq -c --arg t "$task" 'select(.task_id == $t)' | wc -l | tr -d ' '
  fi
}

poll() { vrun "$NOTIFY" poll --quiet; }

# Poll with environment overrides, e.g. poll_with RM_PROGRESS_NOTIFY_SECS=1
poll_with() {
  if [ "$VERBOSE" -eq 1 ]; then
    env "$@" "$NOTIFY" poll --quiet
  else
    env "$@" "$NOTIFY" poll --quiet >/dev/null 2>&1
  fi
}

# Emulate the manager extension's delivery loop: poll, then ack every pending
# notification (the extension acks after pi.sendUserMessage resolves).
manager_cycle() {
  poll
  local id
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    "$NOTIFY" ack "$id" >/dev/null 2>&1 || true
  done <<<"$("$NOTIFY" pending --json 2>/dev/null | jq -r '.id' 2>/dev/null || true)"
}

ack_count() {  # <task> <status> -> number of acks for that task+status
  local task=$1 status=$2 f="$RM_NOTIFY_ACKS"
  [ -s "$f" ] || { printf '0'; return 0; }
  jq -s --arg t "$task" --arg s "$status" '
    map(select(.task_id == $t and .delivered == true)) | length
  ' "$f"
}

wait_for_status() {  # <task> <status> <timeout-seconds>
  local task=$1 want=$2 timeout=${3:-120} elapsed=0
  while [ "$elapsed" -lt "$timeout" ]; do
    poll
    if [ "$(rm_status_read "$task" 2>/dev/null || printf 'unknown')" = "$want" ]; then
      return 0
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  return 1
}

cleanup_workspace() {  # <task>
  local task=$1
  vrun "$WORKSPACE" destroy "$task" || rm_log "selftest: warning: could not destroy workspace for '$task'"
  vrun "$STATUS" cleanup "$task" || rm_log "selftest: warning: could not clear status for '$task'"
}

# herdr's `worktree create --cwd <repo>` also opens a workspace for the base
# repo itself. That workspace is not in our task metadata, so close every
# workspace whose worktree/repo path lives inside this test's temp dir.
close_test_workspaces() {
  local ids wid path
  ids=$(rm_herdr_cli workspace list 2>/dev/null | jq -r '.result.workspaces[].workspace_id' 2>/dev/null || true)
  [ -n "$ids" ] || return 0
  for wid in $ids; do
    path=$(rm_herdr_cli workspace get "$wid" 2>/dev/null \
      | jq -r '(.result.workspace.worktree.checkout_path // .result.workspace.worktree.repo_root // "")' 2>/dev/null || true)
    case "$path" in
      "$TEST_ROOT"|"$TEST_ROOT"/*)
        rm_herdr_call workspace close "$wid" >/dev/null 2>&1 \
          || rm_log "selftest: warning: could not close test workspace $wid ($path)"
        ;;
    esac
  done
}

on_exit() {
  local rc=$?
  if [ "$KEEP" -eq 1 ]; then
    printf '\n[selftest] kept state: %s\n' "$TEST_ROOT"
  else
    local task
    for task in "${WORKSPACES[@]:-}"; do
      [ -n "$task" ] || continue
      "$WORKSPACE" destroy "$task" >/dev/null 2>&1 || true
      rm -f "$RM_HERDR_META_DIR/$task.meta"
      rm -f "$RM_STATE/$task.launch.sh"
    done
    close_test_workspaces
    rm -rf "$TEST_ROOT"
  fi
  exit "$rc"
}
trap on_exit EXIT

# --- preflight --------------------------------------------------------------
say "Preflight"
for cmd in herdr jq git pi flock; do
  if command -v "$cmd" >/dev/null 2>&1; then
    pass "found '$cmd' ($(command -v "$cmd"))"
  else
    fail "missing required command '$cmd'"
  fi
done
if [ "$FAIL" -gt 0 ]; then
  echo "selftest: aborting, missing requirements" >&2
  exit 1
fi
info "checkout under test: $RM_HOME"
info "temp state: $RM_STATE_OVERRIDE"
info "herdr pane style: $(rm_herdr_pane_style)"

# A small throwaway git repo for the herdr worktree and the agent phase.
(
  cd "$TEST_ROOT"
  mkdir -p proj
  cd proj
  git init -q -b main
  git config user.email "selftest@example.invalid"
  git config user.name "rm-selftest"
  printf 'selftest project\n' > README.md
  git add README.md
  git commit -qm "init"
) || { fail "could not create test git project"; echo "selftest: aborting" >&2; exit 1; }

# ===========================================================================
# 1. Delivery: manager -> worker pane
# ===========================================================================
say "1. Delivery (rm-send.sh -> real herdr pane)"
DELIVER_TASK="${SELFTEST_ID}-deliver"
PANE=$("$WORKSPACE" create "$DELIVER_TASK" "$PROJ" 2>/dev/null) || {
  fail "workspace create for delivery test"
}
if [ -n "${PANE:-}" ]; then
  WORKSPACES+=("$DELIVER_TASK")
  pass "created herdr workspace/pane for delivery test"
else
  PANE=$("$WORKSPACE" get-pane "$DELIVER_TASK" 2>/dev/null || true)
  [ -n "$PANE" ] && WORKSPACES+=("$DELIVER_TASK")
fi
PANE_ID=$("$WORKSPACE" get-pane "$DELIVER_TASK" 2>/dev/null || true)

STUB="$TEST_ROOT/stub-receiver.sh"
cat > "$STUB" <<'STUBEOF'
#!/usr/bin/env bash
# Echo every line it receives on stdin so the test can prove that text + Enter
# actually reached the foreground process in the pane.
echo "STUB-READY"
while IFS= read -r line; do
  case "$line" in
    __QUIT__) echo "STUB-BYE"; exit 0 ;;
  esac
  printf 'STUB-GOT:%s\n' "$line"
done
STUBEOF
chmod +x "$STUB"

if [ -n "$PANE_ID" ]; then
  if rm_herdr_pane_run "$PANE_ID" "bash $STUB" >/dev/null 2>&1; then
    pass "stub receiver started in pane $PANE_ID"
  else
    fail "could not start stub receiver in pane $PANE_ID"
  fi

  DELIVER_MSG="SELFTEST-DELIVER-$SELFTEST_ID"
  SEND_OUT=$("$SEND" "$DELIVER_TASK" "$DELIVER_MSG" 2>&1)
  SEND_RC=$?
  assert_eq "rm-send exits 0 on successful delivery" "0" "$SEND_RC"
  assert_contains "rm-send reports the pane echo as verified" "$SEND_OUT" "verified=yes"
  assert_contains "rm-send names the delivery path" "$SEND_OUT" "delivered="

  PEEK_OUT=$("$PEEK" "$DELIVER_TASK" 400 2>&1 || true)
  assert_contains "message text appears in the pane" "$PEEK_OUT" "$DELIVER_MSG"
  assert_contains "stub process received the line (Enter was sent)" "$PEEK_OUT" "STUB-GOT:"

  OUTBOX="$RM_STATE_OVERRIDE/workers/$DELIVER_TASK.outbox"
  if [ -s "$OUTBOX" ]; then
    pass "delivery journal written"
    assert_eq "journal records a verified send" "1" \
      "$(jq -s 'map(select(.event=="sent" and .status=="verified")) | length' "$OUTBOX")"
  else
    fail "delivery journal missing ($OUTBOX)"
  fi

  # Failure path must be loud and non-zero (no silent drop).
  FAKE_TASK="${SELFTEST_ID}-nopane"
  mkdir -p "$RM_HERDR_META_DIR"
  printf 'task_id=%s\nsession=%s\nworkspace_id=w999\ntab_id=w999:t1\npane_id=w999:p999\nworktree=%s\nts=%s\n' \
    "$FAKE_TASK" "$(rm_herdr_session)" "$PROJ" "$(date +%s)" > "$RM_HERDR_META_DIR/$FAKE_TASK.meta"
  SEND_ERR=$("$SEND" "$FAKE_TASK" "this must fail" 2>&1)
  SEND_ERR_RC=$?
  assert_ne "rm-send fails when the pane does not exist" "0" "$SEND_ERR_RC"
  assert_contains "rm-send logs the herdr error" "$SEND_ERR" "pane w999:p999"
  rm -f "$RM_HERDR_META_DIR/$FAKE_TASK.meta"

  # Key delivery uses the same checked path.
  KEY_OUT=$("$SEND" "$DELIVER_TASK" --key Escape 2>&1)
  assert_eq "rm-send --key exits 0" "0" "$?"

  # Stop the stub.
  rm_herdr_pane_run "$PANE_ID" "__QUIT__" >/dev/null 2>&1 || true
else
  fail "no pane id for delivery test"
fi

# ===========================================================================
# 2. Notifications: transitions, catch-up, watches, retry/ack
# ===========================================================================
say "2. Notification queue (worker -> manager)"
NOTIF_TASK="${SELFTEST_ID}-notif"

rm_status_write "$NOTIF_TASK" spawned "launched" 2>/dev/null
rm_status_write "$NOTIF_TASK" working "step 1" 2>/dev/null
poll
assert_eq "spawned -> working is notified once" "1" "$(queue_count "$NOTIF_TASK" working)"
assert_eq "working notification records previous status" "spawned" \
  "$(jq -rs --arg t "$NOTIF_TASK" 'map(select(.task_id==$t and .status=="working"))[0].prev_status' "$RM_NOTIFY_QUEUE")"

poll
poll
assert_eq "repeated polls do not duplicate a notification" "1" "$(queue_count "$NOTIF_TASK" working)"

rm_write_blocking_question "$NOTIF_TASK" "SELFTEST-QUESTION" 2>/dev/null
rm_status_write "$NOTIF_TASK" blocked "need answer" 2>/dev/null
rm_write_last_message "$NOTIF_TASK" "selftest: last message" 2>/dev/null
rm_write_done_report "$NOTIF_TASK" "selftest: done report" 2>/dev/null
rm_status_write "$NOTIF_TASK" completed "finished" 2>/dev/null
poll
assert_eq "blocked notification queued once" "1" "$(queue_count "$NOTIF_TASK" blocked)"
assert_eq "completed notification queued once" "1" "$(queue_count "$NOTIF_TASK" completed)"
assert_eq "completion keeps previous status" "blocked" \
  "$(jq -rs --arg t "$NOTIF_TASK" 'map(select(.task_id==$t and .status=="completed"))[0].prev_status' "$RM_NOTIFY_QUEUE")"
assert_contains "completion notification carries the last message" \
  "$(jq -rs --arg t "$NOTIF_TASK" 'map(select(.task_id==$t and .status=="completed"))[0].text' "$RM_NOTIFY_QUEUE")" \
  "selftest: last message"

# Ack removes from pending without removing the queue entry.
PENDING_BEFORE=$(pending_count "$NOTIF_TASK")
FIRST_ID=$("$NOTIFY" pending --json | jq -r --arg t "$NOTIF_TASK" 'select(.task_id==$t) | .id' | head -1)
"$NOTIFY" ack "$FIRST_ID" >/dev/null 2>&1
assert_eq "ack removes exactly one pending notification" "$((PENDING_BEFORE - 1))" "$(pending_count "$NOTIF_TASK")"
poll
assert_eq "acked notification is not re-delivered" "$((PENDING_BEFORE - 1))" "$(pending_count "$NOTIF_TASK")"

# Catch-up: terminal status written while the manager is "down" (no poll).
CATCHUP_TASK="${SELFTEST_ID}-catchup"
rm_status_write "$CATCHUP_TASK" working "go" 2>/dev/null
rm_status_write "$CATCHUP_TASK" completed "done before poll" 2>/dev/null
assert_eq "no notifications before the manager polls" "0" "$(queue_count "$CATCHUP_TASK")"
poll
assert_eq "completion written before the first poll is still notified" "1" "$(queue_count "$CATCHUP_TASK" completed)"

# Several writes inside one poll interval must not collapse.
BURST_TASK="${SELFTEST_ID}-burst"
rm_status_write "$BURST_TASK" working "a" 2>/dev/null
rm_status_write "$BURST_TASK" blocked "b" 2>/dev/null
rm_status_write "$BURST_TASK" working "c" 2>/dev/null
rm_status_write "$BURST_TASK" blocked "d" 2>/dev/null
rm_status_write "$BURST_TASK" completed "e" 2>/dev/null
poll
assert_eq "two blocked transitions inside one interval are both queued" "2" "$(queue_count "$BURST_TASK" blocked)"
assert_eq "the final completion is queued" "1" "$(queue_count "$BURST_TASK" completed)"

# Watch registered while already at target: no stale early return, no duplicate,
# and the next transition still reaches the manager.
WATCH_TASK="${SELFTEST_ID}-watch"
rm_status_write "$WATCH_TASK" working "start" 2>/dev/null
rm_status_write "$WATCH_TASK" completed "first completion" 2>/dev/null
poll   # manager has now seen the first completion
"$NOTIFY" watch "$WATCH_TASK" completed 120 >/dev/null 2>&1
assert_eq "watch file exists for an already-at-target status" "1" \
  "$(ls "$RM_NOTIFY_DIR/watches" 2>/dev/null | grep -c "^$WATCH_TASK.json$" || true)"
poll
assert_eq "already-at-target watch does not duplicate the old completion" "1" "$(queue_count "$WATCH_TASK" completed)"
rm_status_write "$WATCH_TASK" working "second round" 2>/dev/null
poll
rm_status_write "$WATCH_TASK" completed "second completion" 2>/dev/null
poll
assert_eq "the next completion after the stale watch is notified" "2" "$(queue_count "$WATCH_TASK" completed)"
if [ -f "$RM_NOTIFY_DIR/watches/$WATCH_TASK.json" ]; then
  fail "non-rearm watch removed after firing"
else
  pass "non-rearm watch removed after firing"
fi

# Re-armed watch stays armed for later transitions to the same target.
REARM_TASK="${SELFTEST_ID}-rearm"
rm_status_write "$REARM_TASK" working "a" 2>/dev/null
"$NOTIFY" watch "$REARM_TASK" completed 120 --rearm >/dev/null 2>&1
rm_status_write "$REARM_TASK" completed "b" 2>/dev/null
poll
rm_status_write "$REARM_TASK" working "c" 2>/dev/null
poll
rm_status_write "$REARM_TASK" completed "d" 2>/dev/null
poll
assert_eq "re-armed watch reports both completions exactly once each" "2" "$(queue_count "$REARM_TASK" completed)"
assert_eq "re-armed watch is still armed" "1" \
  "$([ -f "$RM_NOTIFY_DIR/watches/$REARM_TASK.json" ] && echo 1 || echo 0)"

# Timeout notification, exactly once.
TIMEOUT_TASK="${SELFTEST_ID}-timeout"
rm_status_write "$TIMEOUT_TASK" working "never finishes" 2>/dev/null
"$NOTIFY" watch "$TIMEOUT_TASK" failed 1 >/dev/null 2>&1
poll
sleep 1.2
poll
poll
assert_eq "watch timeout is queued exactly once" "1" \
  "$(jq -s --arg t "$TIMEOUT_TASK" 'map(select(.task_id==$t and .kind=="timeout")) | length' "$RM_NOTIFY_QUEUE")"

# Unacked entries survive "manager restarts" (new process, same state).
RETRY_TASK="${SELFTEST_ID}-retry"
rm_status_write "$RETRY_TASK" completed "needs a retry" 2>/dev/null
poll
BEFORE_RETRY=$(pending_count "$RETRY_TASK")
poll
poll
poll
assert_ge "pending notification survives repeated polls" "$(pending_count "$RETRY_TASK")" "$BEFORE_RETRY"
assert_ge "pending notification survives a fresh poller process" "$BEFORE_RETRY" "1"
RETRY_ID=$("$NOTIFY" pending --json | jq -r --arg t "$RETRY_TASK" 'select(.task_id==$t) | .id' | head -1)
"$NOTIFY" ack "$RETRY_ID" >/dev/null 2>&1
assert_eq "ack clears the retried notification" "0" "$(pending_count "$RETRY_TASK")"

# ===========================================================================
# 2b. Artefact safety net: a file written without a status write
# ===========================================================================
say "2b. Artefact safety net (question / report / last message without a status)"

ARTEFACT_TASK="${SELFTEST_ID}-artefact"
rm_status_write "$ARTEFACT_TASK" working "step 1" 2>/dev/null
poll   # seed the task's cursor and artefact signatures
rm_write_blocking_question "$ARTEFACT_TASK" "SELFTEST-UNREPORTED-QUESTION"
poll   # first sighting: pending observation only
assert_eq "an unreported question does not fire on the poll that first sees it" "0" \
  "$(artefact_count "$ARTEFACT_TASK" unreported-question)"
poll   # stable for one interval and still uncovered -> notify
assert_eq "a question written without a status write is notified" "1" \
  "$(artefact_count "$ARTEFACT_TASK" unreported-question)"
assert_contains "the artefact notification names the task and the file" \
  "$(jq -rs --arg t "$ARTEFACT_TASK" 'map(select(.task_id==$t and .kind=="unreported-question"))[0].text' "$RM_NOTIFY_QUEUE" 2>/dev/null || true)" \
  "state/workers/$ARTEFACT_TASK.blocking-question"
assert_contains "the artefact notification carries the first lines of the file" \
  "$(jq -rs --arg t "$ARTEFACT_TASK" 'map(select(.task_id==$t and .kind=="unreported-question"))[0].text' "$RM_NOTIFY_QUEUE" 2>/dev/null || true)" \
  "SELFTEST-UNREPORTED-QUESTION"
poll
poll
assert_eq "the artefact notification is not duplicated by repeated polls" "1" \
  "$(artefact_count "$ARTEFACT_TASK" unreported-question)"
assert_contains "debug prints the artefact signature" \
  "$("$NOTIFY" debug "$ARTEFACT_TASK" 2>&1)" "artefact signatures"

# A worker that writes a report/message and then reports completion must not be
# notified twice: the completion notification already carries them.
rm_write_last_message "$ARTEFACT_TASK" "selftest: covered message" 2>/dev/null
rm_write_done_report "$ARTEFACT_TASK" "selftest: covered report" 2>/dev/null
rm_status_write "$ARTEFACT_TASK" completed "finished" 2>/dev/null
poll
poll
assert_eq "a done report covered by a completion is not notified as an artefact" "0" \
  "$(artefact_count "$ARTEFACT_TASK" unreported-report)"
assert_eq "a last message covered by a completion is not notified as an artefact" "0" \
  "$(artefact_count "$ARTEFACT_TASK" unreported-message)"

# A done report written while the worker is still "working" is a protocol error
# and must reach the manager anyway.
REPORT_TASK="${SELFTEST_ID}-report"
rm_status_write "$REPORT_TASK" working "busy" 2>/dev/null
poll
rm_write_done_report "$REPORT_TASK" "SELFTEST-ORPHAN-REPORT" 2>/dev/null
poll
poll
assert_eq "a done report written while working is notified as an artefact" "1" \
  "$(artefact_count "$REPORT_TASK" unreported-report)"
assert_contains "the artefact notification includes the report text" \
  "$(jq -rs --arg t "$REPORT_TASK" 'map(select(.task_id==$t and .kind=="unreported-report"))[0].text' "$RM_NOTIFY_QUEUE" 2>/dev/null || true)" \
  "SELFTEST-ORPHAN-REPORT"

# Old artefacts present at the first poll (manager restart / previous run) must
# not fire: the signature is seeded on first sight.
OLDART_TASK="${SELFTEST_ID}-oldartefact"
rm_status_write "$OLDART_TASK" working "old run" 2>/dev/null
rm_write_blocking_question "$OLDART_TASK" "SELFTEST-OLD-QUESTION" 2>/dev/null
poll
poll
poll
assert_eq "an old artefact present at the first poll does not fire" "0" \
  "$(artefact_count "$OLDART_TASK" unreported-question)"

# Spawn sequence: the worker extension writes a 'working' status and then the
# boilerplate last message ("Worker agent started and ready."). It races the
# manager's poll, so the artefact net used to fire 'unreported-message' for a
# perfectly normal spawn. The boilerplate is ignored outright.
SPAWNSEQ_TASK="${SELFTEST_ID}-spawnseq"
rm_status_write "$SPAWNSEQ_TASK" spawned "Worker agent launched" 2>/dev/null
rm_status_write "$SPAWNSEQ_TASK" working "Worker deployed" 2>/dev/null
poll   # the manager sees the spawn transition before the boilerplate lands
SPAWNSEQ_BASE=$(queue_count "$SPAWNSEQ_TASK")
printf 'Worker agent started and ready.\n' \
  > "$RM_STATE_OVERRIDE/workers/$SPAWNSEQ_TASK.lastmsg"
rm_status_write "$SPAWNSEQ_TASK" working "Worker pi agent started" 2>/dev/null
poll
poll
poll
assert_eq "the spawn boilerplate is not an unreported completion" "0" \
  "$(artefact_count "$SPAWNSEQ_TASK" unreported-message)"
assert_eq "the spawn sequence adds no notification (no progress ping either)" \
  "$SPAWNSEQ_BASE" "$(queue_count "$SPAWNSEQ_TASK")"

# Answer echo: rm_read_blocking_answer writes the answer into .lastmsg before it
# switches the status back to 'working'; a poll landing in between must not fire.
ECHO_TASK="${SELFTEST_ID}-echo"
rm_status_write "$ECHO_TASK" working "waiting for an answer" 2>/dev/null
poll
printf 'Received answer from main agent: SELFTEST-ANSWER-ECHO\n' \
  > "$RM_STATE_OVERRIDE/workers/$ECHO_TASK.lastmsg"
poll
poll
poll
assert_eq "the answer echo in .lastmsg is not an unreported message" "0" \
  "$(artefact_count "$ECHO_TASK" unreported-message)"

# Ordering race: the covering status write lands just before the artefact (the
# worker tools write status then the file). The grace window covers it.
RACE_TASK="${SELFTEST_ID}-race"
rm_status_write "$RACE_TASK" working "busy" 2>/dev/null
poll
rm_status_write "$RACE_TASK" completed "done" 2>/dev/null
printf 'selftest: late last message\n' \
  > "$RM_STATE_OVERRIDE/workers/$RACE_TASK.lastmsg"
poll
poll
assert_eq "an artefact inside the grace window of its covering status is covered" "0" \
  "$(artefact_count "$RACE_TASK" unreported-message)"
assert_eq "the covering completion is still notified once" "1" \
  "$(queue_count "$RACE_TASK" completed)"

# The grace window is an env knob and shows up in the debug output, so an
# operator can see (and widen/narrow) the window an artefact was judged against.
assert_contains "debug prints the artefact grace window" \
  "$(RM_ARTEFACT_GRACE_SECS=2 "$NOTIFY" debug "$RACE_TASK" 2>&1)" "artefact-grace=2s"
assert_contains "debug prints the progress and long-turn knobs" \
  "$(RM_PROGRESS_NOTIFY_SECS=7 RM_LONG_TURN_SECS=8 "$NOTIFY" debug "$RACE_TASK" 2>&1)" \
  "progress=7s (RM_PROGRESS_NOTIFY_SECS) long-turn=8s (RM_LONG_TURN_SECS)"
# ===========================================================================
# 2c. Answering a worker whose status is stale (question file gate)
# ===========================================================================
say "2c. Answer a worker with a stale (non-blocked) status"
ANS_TASK="${SELFTEST_ID}-answer"
rm_status_write "$ANS_TASK" working "never reported blocked" 2>/dev/null
rm_write_blocking_question "$ANS_TASK" "SELFTEST-STALE-QUESTION" 2>/dev/null
ANS_OUT=$("$ANSWER" "$ANS_TASK" "SELFTEST-STALE-ANSWER" 2>&1)
ANS_RC=$?
# No herdr workspace in the isolated self-test state, so the pane wake fails and
# the script must still have written the answer file (exit code 3).
assert_eq "rm-answer accepts a question with a stale status" "3" "$ANS_RC"
assert_contains "rm-answer reports the question-file gate" "$ANS_OUT" "gated=question"
assert_contains "rm-answer reports the failed pane wake instead of swallowing it" "$ANS_OUT" "wake=failed"
assert_contains "rm-answer writes the answer file" \
  "$(cat "$RM_STATE_OVERRIDE/workers/$ANS_TASK.blocking-answer" 2>/dev/null || true)" \
  "SELFTEST-STALE-ANSWER"
assert_contains "rm-answer records the answer event in the status file" \
  "$(rm_status_field "$ANS_TASK" event 2>/dev/null || true)" "answer_provided"

REFUSE_TASK="${SELFTEST_ID}-refuse"
rm_status_write "$REFUSE_TASK" working "no question at all" 2>/dev/null
"$ANSWER" "$REFUSE_TASK" "must not be accepted" >/dev/null 2>&1
assert_eq "rm-answer refuses when there is no question and the status is not blocked" "1" "$?"
assert_eq "a refused answer writes no answer file" "0" \
  "$([ -f "$RM_STATE_OVERRIDE/workers/$REFUSE_TASK.blocking-answer" ] && echo 1 || echo 0)"

# ===========================================================================
# 2d. Progress, long-turn watchdog and duplicate suppression
# ===========================================================================
say "2d. Progress throttling, long-turn watchdog, duplicate suppression"

# Progress: a working -> working write with a new message notifies once, then
# throttles inside RM_PROGRESS_NOTIFY_SECS; the same message is never re-sent.
PROG_TASK="${SELFTEST_ID}-progress"
rm_status_write "$PROG_TASK" spawned "launched" 2>/dev/null
rm_status_write "$PROG_TASK" working "step 1" 2>/dev/null
poll
assert_eq "the spawn transition is notified before progress starts" "1" \
  "$(queue_count "$PROG_TASK" working)"
sleep 2.2
rm_status_write "$PROG_TASK" working "step 2" 2>/dev/null
poll_with RM_PROGRESS_NOTIFY_SECS=2
assert_eq "a working -> working write with a new message is a progress notification" "1" \
  "$(kind_count "$PROG_TASK" progress)"
assert_contains "the progress text leads with the task and the revision" \
  "$(kind_text "$PROG_TASK" progress)" "Worker \"$PROG_TASK\" progress (rev 3, "
rm_status_write "$PROG_TASK" working "step 3 too soon" 2>/dev/null
poll_with RM_PROGRESS_NOTIFY_SECS=2
assert_eq "a second progress write inside the window is throttled" "1" \
  "$(kind_count "$PROG_TASK" progress)"
sleep 2.2
rm_status_write "$PROG_TASK" working "step 4" 2>/dev/null
poll_with RM_PROGRESS_NOTIFY_SECS=2
assert_eq "progress resumes after the window" "2" "$(kind_count "$PROG_TASK" progress)"
sleep 2.2
rm_status_write "$PROG_TASK" working "step 4" 2>/dev/null
poll_with RM_PROGRESS_NOTIFY_SECS=2
assert_eq "the same progress message is never notified twice" "2" \
  "$(kind_count "$PROG_TASK" progress)"
assert_eq "progress never counts as a status transition" "1" \
  "$(jq -rs --arg t "$PROG_TASK" 'map(select(.task_id==$t and .kind=="transition" and .status=="working")) | length' "$RM_NOTIFY_QUEUE")"

# RM_PROGRESS_NOTIFY_SECS=0 disables progress notifications entirely.
PROGOFF_TASK="${SELFTEST_ID}-progressoff"
rm_status_write "$PROGOFF_TASK" working "a" 2>/dev/null
poll_with RM_PROGRESS_NOTIFY_SECS=0
sleep 1.1
rm_status_write "$PROGOFF_TASK" working "b" 2>/dev/null
poll_with RM_PROGRESS_NOTIFY_SECS=0
assert_eq "RM_PROGRESS_NOTIFY_SECS=0 disables progress notifications" "0" \
  "$(kind_count "$PROGOFF_TASK" progress)"

# Long-turn: a working task with no new status write fires one watchdog
# notification per idle period and re-arms when a newer entry lands.
LONG_TASK="${SELFTEST_ID}-longturn"
rm_status_write "$LONG_TASK" working "working on something" 2>/dev/null
poll
rm_status_write "$LONG_TASK" working "working on something" 2>/dev/null
poll_with RM_LONG_TURN_SECS=2 RM_PROGRESS_NOTIFY_SECS=0
assert_eq "a fresh working status does not fire the long-turn watchdog" "0" \
  "$(kind_count "$LONG_TASK" long-turn)"
sleep 2.2
poll_with RM_LONG_TURN_SECS=2 RM_PROGRESS_NOTIFY_SECS=0
poll_with RM_LONG_TURN_SECS=2 RM_PROGRESS_NOTIFY_SECS=0
assert_eq "an idle working task fires one long-turn watchdog" "1" \
  "$(kind_count "$LONG_TASK" long-turn)"
assert_contains "the long-turn text carries the message and the age" \
  "$(kind_text "$LONG_TASK" long-turn)" "Last message: working on something"
rm_status_write "$LONG_TASK" working "made progress" 2>/dev/null
poll_with RM_LONG_TURN_SECS=2 RM_PROGRESS_NOTIFY_SECS=0
assert_eq "a new status write re-arms without firing immediately" "1" \
  "$(kind_count "$LONG_TASK" long-turn)"
sleep 2.2
poll_with RM_LONG_TURN_SECS=2 RM_PROGRESS_NOTIFY_SECS=0
assert_eq "the watchdog fires again for the next idle period" "2" \
  "$(kind_count "$LONG_TASK" long-turn)"

# The watchdog must not fire for a task that is not working.
IDLE_TASK="${SELFTEST_ID}-notworking"
rm_status_write "$IDLE_TASK" completed "finished" 2>/dev/null
poll
sleep 1.2
poll_with RM_LONG_TURN_SECS=1 RM_PROGRESS_NOTIFY_SECS=0
assert_eq "the long-turn watchdog ignores non-working tasks" "0" \
  "$(kind_count "$IDLE_TASK" long-turn)"

# Two concurrent polls must enqueue exactly one notification (flock).
CONC_TASK="${SELFTEST_ID}-concurrent"
rm_status_write "$CONC_TASK" working "concurrent write" 2>/dev/null
"$NOTIFY" poll --quiet >/dev/null 2>&1 &
"$NOTIFY" poll --quiet >/dev/null 2>&1 &
wait
assert_eq "two concurrent polls enqueue exactly one notification" "1" \
  "$(queue_count "$CONC_TASK" working)"

# blocked -> blocked with an unchanged question is silenced; a changed question
# notifies again.
BLOCK_TASK="${SELFTEST_ID}-blockrepeat"
rm_status_write "$BLOCK_TASK" working "busy" 2>/dev/null
poll
rm_write_blocking_question "$BLOCK_TASK" "SELFTEST-SAME-QUESTION" 2>/dev/null
rm_status_write "$BLOCK_TASK" blocked "waiting for an answer" 2>/dev/null
poll
assert_eq "the first blocked transition is notified" "1" "$(queue_count "$BLOCK_TASK" blocked)"
rm_status_write "$BLOCK_TASK" blocked "still waiting" 2>/dev/null
poll
poll
assert_eq "blocked -> blocked with an unchanged question is silenced" "1" \
  "$(queue_count "$BLOCK_TASK" blocked)"
rm_write_blocking_question "$BLOCK_TASK" "SELFTEST-CHANGED-QUESTION" 2>/dev/null
rm_status_write "$BLOCK_TASK" blocked "different question" 2>/dev/null
poll
poll
assert_eq "a changed blocking question notifies again" "2" \
  "$(queue_count "$BLOCK_TASK" blocked)"
assert_contains "the re-notification carries the new question" \
  "$(jq -rs --arg t "$BLOCK_TASK" 'map(select(.task_id==$t and .status=="blocked"))[1].text' "$RM_NOTIFY_QUEUE")" \
  "SELFTEST-CHANGED-QUESTION"
# ===========================================================================
# 3. Status view
# ===========================================================================
say "3. rm-status.sh view"
VIEW_OUT=$("$STATUS" view 2>&1)
assert_eq "rm-status view exits 0" "0" "$?"
assert_contains "view lists the notification test task" "$VIEW_OUT" "$NOTIF_TASK"
assert_contains "view shows notification delivery state" "$VIEW_OUT" "NOTIFIED"
assert_contains "view shows outbound delivery state" "$VIEW_OUT" "OUTBOUND"
assert_contains "view shows the LAST column (newest status write age)" "$VIEW_OUT" "LAST"
VIEW_JSON=$("$STATUS" view --json 2>&1 | jq -c --arg t "$NOTIF_TASK" 'select(.task_id == $t)')
assert_contains "view --json is parseable and has notification fields" "$VIEW_JSON" '"pending_notifications"'
assert_contains "view --json exposes the newest status write ts" "$VIEW_JSON" '"last_write_ts"'

# ===========================================================================
# 4. Real pi worker (unless --quick)
# ===========================================================================
if [ "$QUICK" -eq 1 ]; then
  say "4. Real pi worker — SKIPPED (--quick)"
else
  say "4. Real pi worker: working -> blocked -> completed, message consumed"
  AGENT_TASK="${SELFTEST_ID}-agent"
  BRIEF=$(cat <<EOF
You are running an automated self-test of firstmate-rm. Follow these steps
exactly, in order, and do nothing else. Do not create, read or modify any
files. Do not run bash commands except \`sleep\` as instructed below.

1. Call rm_report_status with status "working" and message "selftest: step 1".
2. Call rm_write_blocking_question with question "SELFTEST-QUESTION".
   Do NOT call rm_report_status with status "blocked" — writing the question must
   report blocked by itself. Verify the tool result says the manager was notified.
3. Call rm_read_blocking_answer. If it says no answer is available yet, run
   \`sleep 3\` with the bash tool and call rm_read_blocking_answer again.
   Repeat for up to 60 attempts until it returns an answer containing
   "SELFTEST-ANSWER".
4. Call rm_write_last_message with message "selftest: completed".
5. Call rm_write_done_report with report "selftest: done report".
6. Call rm_report_status with status "completed" and message "selftest: complete".
Then stop.
EOF
)
  info "spawning real worker '$AGENT_TASK' (model default; this can take a minute)..."
  SPAWN_OUT=$("$SPAWN" "$AGENT_TASK" "$PROJ" "$BRIEF" 2>&1)
  SPAWN_RC=$?
  if [ "$SPAWN_RC" -eq 0 ]; then
    WORKSPACES+=("$AGENT_TASK")
    pass "worker spawned ($(printf '%s' "$SPAWN_OUT" | tail -1))"
  else
    fail "worker spawn failed" "$SPAWN_OUT"
  fi

  if [ "$SPAWN_RC" -eq 0 ]; then
    if wait_for_status "$AGENT_TASK" blocked "$AGENT_TIMEOUT"; then
      pass "worker reached blocked (manager poller saw it)"
    else
      fail "worker did not reach blocked within ${AGENT_TIMEOUT}s (status: $(rm_status_read "$AGENT_TASK" 2>/dev/null || echo unknown))"
    fi
    poll   # make sure the transition is queued before inspecting it
    BLOCKED_NOTIF_ID=$("$NOTIFY" pending --json | jq -r --arg t "$AGENT_TASK" 'select(.task_id==$t and .status=="blocked") | .id' | head -1)
    manager_cycle
    assert_eq "blocked notification queued exactly once" "1" "$(queue_count "$AGENT_TASK" blocked)"
    if [ -n "${BLOCKED_NOTIF_ID:-}" ]; then
      assert_contains "blocked notification was acked by the manager stand-in" \
        "$(jq -s --arg id "$BLOCKED_NOTIF_ID" 'map(select(.id==$id and .delivered==true)) | length' "$RM_NOTIFY_ACKS" 2>/dev/null || echo 0)" \
        "1"
    fi
    assert_contains "blocked notification is a transition from working" \
      "$(jq -rs --arg t "$AGENT_TASK" 'map(select(.task_id==$t and .status=="blocked"))[0].prev_status' "$RM_NOTIFY_QUEUE")" \
      "working"
    assert_contains "worker wrote its blocking question" \
      "$(rm_read_blocking_question "$AGENT_TASK" 2>/dev/null || true)" "SELFTEST-QUESTION"

    assert_contains "the blocking question reported the blocked status itself" \
      "$(rm_status_field "$AGENT_TASK" message 2>/dev/null || true)" \
      "question written to"
    # Answer like the manager does: durable answer file + pane message.
    rm_write_blocking_answer "$AGENT_TASK" "SELFTEST-ANSWER: go ahead and finish." 2>/dev/null
    SEND_AGENT_OUT=$("$SEND" "$AGENT_TASK" "The manager answered your blocking question. Call rm_read_blocking_answer now and continue." 2>&1)
    assert_eq "manager message to the live worker was delivered" "0" "$?"
    case "$SEND_AGENT_OUT" in
      *"verified=yes"*|*"verified=submitted"*) pass "manager message verified in the worker pane" ;;
      *) fail "manager message verified in the worker pane" "$SEND_AGENT_OUT" ;;
    esac
    AGENT_MSG_ID=$(printf '%s' "$SEND_AGENT_OUT" | sed -n 's/.*msg=\([^ ]*\).*/\1/p' | head -1)

    if wait_for_status "$AGENT_TASK" completed "$AGENT_TIMEOUT"; then
      pass "worker reached completed"
    else
      fail "worker did not reach completed within ${AGENT_TIMEOUT}s (status: $(rm_status_read "$AGENT_TASK" 2>/dev/null || echo unknown))"
    fi
    poll   # the status can flip between a poll and the status check above
    COMPLETED_NOTIF_ID=$("$NOTIFY" pending --json | jq -r --arg t "$AGENT_TASK" 'select(.task_id==$t and .status=="completed") | .id' | head -1)
    manager_cycle
    assert_eq "completed notification queued exactly once" "1" "$(queue_count "$AGENT_TASK" completed)"
    if [ -n "${COMPLETED_NOTIF_ID:-}" ]; then
      assert_eq "completed notification acked exactly once" "1" \
        "$(jq -s --arg id "$COMPLETED_NOTIF_ID" 'map(select(.id==$id and .delivered==true)) | length' "$RM_NOTIFY_ACKS" 2>/dev/null || echo 0)"
      manager_cycle
      manager_cycle
      assert_eq "re-polling does not duplicate the completion ack" "1" \
        "$(jq -s --arg id "$COMPLETED_NOTIF_ID" 'map(select(.id==$id and .delivered==true)) | length' "$RM_NOTIFY_ACKS" 2>/dev/null || echo 0)"
    fi
    assert_contains "completion notification carries the done report" \
      "$(jq -rs --arg t "$AGENT_TASK" 'map(select(.task_id==$t and .status=="completed"))[0].text' "$RM_NOTIFY_QUEUE")" \
      "selftest: done report"

    # The worker must have consumed the manager's pane message: the extension
    # journals "[rm-msg:<id>]" as consumed in the outbox / inbound journals.
    if [ -n "${AGENT_MSG_ID:-}" ]; then
      CONSUMED=0
      for _ in $(seq 1 30); do
        manager_cycle
        if jq -s --arg id "$AGENT_MSG_ID" 'map(select(.id==$id and .event=="consumed")) | length' \
          "$RM_STATE_OVERRIDE/workers/$AGENT_TASK.outbox" 2>/dev/null | grep -q '^[1-9]'; then
          CONSUMED=1
          break
        fi
        sleep 1
      done
      assert_eq "worker extension recorded the manager message as consumed" "1" "$CONSUMED"
      assert_ge "worker inbound journal has an entry" \
        "$(jq -s --arg id "$AGENT_MSG_ID" 'map(select(.id==$id)) | length' \
          "$RM_STATE_OVERRIDE/workers/$AGENT_TASK.inbound" 2>/dev/null || echo 0)" "1"
    else
      fail "could not read the message id from rm-send output"
    fi

    VIEW_AGENT=$("$STATUS" view 2>&1 || true)
    assert_contains "status view shows consumed outbound message" "$VIEW_AGENT" "consumed"

    info "cleaning up the real worker workspace..."
    vrun "$CLEANUP" "$AGENT_TASK" "$PROJ" || fail "cleanup of agent task failed"
  fi
fi

# ===========================================================================
# Summary
# ===========================================================================
say "Summary"
printf '  passed: %d\n  failed: %d\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '  failing checks:\n'
  for name in "${FAILED_NAMES[@]}"; do printf '    - %s\n' "$name"; done
  echo "selftest: FAILED"
  exit 1
fi
echo "selftest: OK"
exit 0
