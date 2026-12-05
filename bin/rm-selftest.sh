#!/usr/bin/env bash
# rm-selftest.sh - End-to-end self-test for firstmate-rm delivery + notifications.
#
# Proves, unattended, and exits non-zero on any silent failure:
#   1. delivery   manager -> worker pane: rm-send.sh puts the text in a real
#                 herdr pane (verified by reading the pane back), the worker
#                 process receives it with Enter, and failures are loud
#   2. notify     semantic notifications: blocked/completed/failed fire once per
#                 revision with previous -> new status, catch-up before the first
#                 poll works, watch delivery has no stale results, timeouts and
#                 re-arm work, acks remove entries without duplicates, two
#                 concurrent polls enqueue one notification, and blocked -> blocked
#                 with an unchanged question stays silent
#   2b. herdr      liveness: herdr done/idle while the status is still working
#                 fires one `turn-ended` (deduped on state_change_seq, carrying
#                 the last message), a completion covers it, herdr working after
#                 a completion is named as an `error`, an unreadable status record
#                 is an `error`, degraded liveness (no pane / no herdr) is named
#                 instead of silent, spawn produces no notification, and a watch
#                 can target a herdr agent state. herdr is simulated through
#                 RM_HERDR_BIN ($TEST_ROOT/fake-herdr/herdr)
#   2c. answer     rm-answer.sh accepts a question file even when the worker's
#                 status is stale (non-blocked), and refuses when there is none
#   3. status     rm-status.sh view reports STATUS / REV / LAST / HERDR / WATCH
#                 plus delivery facts (queued notifications, outbound state)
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

kind_count() {  # <task> <kind>
  local task=$1 kind=$2 file="$RM_NOTIFY_QUEUE"
  [ -s "$file" ] || { printf '0'; return 0; }
  jq -s --arg t "$task" --arg k "$kind" \
    'map(select(.task_id == $t and .kind == $k)) | length' "$file"
}

# Read the text of one notification kind for one task.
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
# 2. Semantic notifications: blocked/completed/failed, watches, retry/ack
# ===========================================================================
say "2. Semantic notifications (worker -> manager)"

# From here on herdr is simulated: the fake binary serves `agent list`/`agent get`
# from $FAKE_HERDR_STATE, so liveness can be driven event by event without a
# live session. RM_HERDR_BIN is injectable for exactly this reason.
FAKE_HERDR_BIN="$TEST_ROOT/fake-herdr/herdr"
mkdir -p "$(dirname "$FAKE_HERDR_BIN")"
cat > "$FAKE_HERDR_BIN" <<'FAKE'
#!/usr/bin/env bash
# Fake herdr for the firstmate-rm selftest: serves agent list/get from
# $FAKE_HERDR_STATE ({"<pane>": {"agent_status":..,"revision":..,
# "state_change_seq":..,"completion_seq":..}}). Unknown args are ignored.
set -u
state_file=${FAKE_HERDR_STATE:-}
[ -n "$state_file" ] && [ -f "$state_file" ] || { printf '{"error":"no state"}\n'; exit 1; }
agents=$(jq -c '[ to_entries[] | {
    pane_id:.key, agent:"pi", agent_status:(.value.agent_status // "unknown"),
    revision:(.value.revision // 2), state_change_seq:(.value.state_change_seq // 1),
    completion_seq:(.value.completion_seq // 0)
  } ]' "$state_file" 2>/dev/null) || { printf '{"error":"bad state"}\n'; exit 1; }
case "${1:-}" in
  agent)
    case "${2:-}" in
      list) printf '{"id":"cli:agent:list","result":{"agents":%s,"type":"agent_list"}}\n' "$agents" ;;
      get)
        one=$(printf '%s' "$agents" | jq -c --arg p "${3:-}" 'map(select(.pane_id==$p)) | (.[0] // empty)')
        [ -n "$one" ] || { printf '{"error":"no agent"}\n'; exit 1; }
        printf '{"id":"cli:agent:get","result":{"agent":%s,"type":"agent_info"}}\n' "$one"
        ;;
      *) printf '{"error":"bad subcommand"}\n'; exit 1 ;;
    esac
    ;;
  *) printf '{"error":"bad command"}\n'; exit 1 ;;
esac
FAKE
chmod +x "$FAKE_HERDR_BIN"
export FAKE_HERDR_STATE="$TEST_ROOT/herdr-agents.json"
printf '{}' > "$FAKE_HERDR_STATE"
export RM_HERDR_BIN="$FAKE_HERDR_BIN"

# Set the simulated herdr state of a task's pane:
#   fake_herdr_set <task> <agent_status> [revision] [state_change_seq] [completion_seq]
fake_herdr_set() {
  jq -c --arg p "$1:p1" --arg s "$2" --argjson r "${3:-2}" --argjson q "${4:-1}" \
    --argjson c "${5:-0}" \
    '.[$p] = {agent_status:$s, revision:$r, state_change_seq:$q, completion_seq:$c}' \
    "$FAKE_HERDR_STATE" > "$FAKE_HERDR_STATE.tmp" && mv -f "$FAKE_HERDR_STATE.tmp" "$FAKE_HERDR_STATE"
}

# Wrap the status writer so every synthetic task gets a pane the fake herdr
# serves, and herdr stays consistent with the semantic status it reports. Only
# the explicit section-2b tests create a disagreement between the two sources.
REAL_STATUS_WRITE=$(declare -f rm_status_write)
eval "rm_status_write_lib${REAL_STATUS_WRITE#rm_status_write}"
rm_status_write() {
  local task=$1 status=$2
  mkdir -p "$RM_STATE_OVERRIDE/workers"
  if [ ! -f "$(rm_task_pane_file "$task")" ]; then
    printf '%s:p1\n' "$task" > "$(rm_task_pane_file "$task")"
  fi
  rm_status_write_lib "$@"
  case "$status" in
    spawned|working)   fake_herdr_set "$task" working 2 1 ;;
    blocked)           fake_herdr_set "$task" blocked 2 1 ;;
    completed|failed)  fake_herdr_set "$task" idle 2 1 1 ;;
  esac
}

NOTIF_TASK="${SELFTEST_ID}-notif"
rm_status_write "$NOTIF_TASK" spawned "launched" 2>/dev/null
rm_status_write "$NOTIF_TASK" working "step 1" 2>/dev/null
poll
assert_eq "spawned/working writes are not notifications (liveness is herdr's job)" "0" \
  "$(queue_count "$NOTIF_TASK")"

rm_write_blocking_question "$NOTIF_TASK" "SELFTEST-QUESTION" 2>/dev/null
rm_status_write "$NOTIF_TASK" blocked "need answer" 2>/dev/null
rm_write_last_message "$NOTIF_TASK" "selftest: last message" 2>/dev/null
rm_write_done_report "$NOTIF_TASK" "selftest: done report" 2>/dev/null
rm_status_write "$NOTIF_TASK" completed "finished" 2>/dev/null
poll
assert_eq "blocked notification queued once" "1" "$(queue_count "$NOTIF_TASK" blocked)"
assert_eq "completed notification queued once" "1" "$(queue_count "$NOTIF_TASK" completed)"
assert_eq "both semantic events are transition kinds" "2" \
  "$(kind_count "$NOTIF_TASK" transition)"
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
assert_eq "completion written before the first poll is still notified" "1" \
  "$(queue_count "$CATCHUP_TASK" completed)"
assert_eq "the intermediate working write is not notified" "1" \
  "$(queue_count "$CATCHUP_TASK")"

# Several writes inside one poll interval must not collapse.
BURST_TASK="${SELFTEST_ID}-burst"
rm_status_write "$BURST_TASK" working "a" 2>/dev/null
rm_status_write "$BURST_TASK" blocked "b" 2>/dev/null
rm_status_write "$BURST_TASK" working "c" 2>/dev/null
rm_status_write "$BURST_TASK" blocked "d" 2>/dev/null
rm_status_write "$BURST_TASK" completed "e" 2>/dev/null
poll
assert_eq "two blocked transitions inside one interval are both queued" "2" \
  "$(queue_count "$BURST_TASK" blocked)"
assert_eq "the final completion is queued" "1" "$(queue_count "$BURST_TASK" completed)"

# A re-reported blocked state with an unchanged question is silent; a changed
# question notifies again.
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
assert_eq "already-at-target watch does not duplicate the old completion" "1" \
  "$(queue_count "$WATCH_TASK" completed)"
rm_status_write "$WATCH_TASK" working "second round" 2>/dev/null
poll
rm_status_write "$WATCH_TASK" completed "second completion" 2>/dev/null
poll
assert_eq "the next completion after the stale watch is notified" "2" \
  "$(queue_count "$WATCH_TASK" completed)"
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
assert_eq "re-armed watch reports both completions exactly once each" "2" \
  "$(queue_count "$REARM_TASK" completed)"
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
# 2b. Liveness = herdr: turn-ended, contradictions and degraded mode
# ===========================================================================
say "2b. herdr liveness: turn-ended, contradictions, degraded mode"

# Agent-state helper sanity: the pane resolves and herdr's view is reported.
assert_eq "the pane file resolves to the simulated pane" "$NOTIF_TASK:p1" \
  "$(rm_resolve_task_pane "$NOTIF_TASK")"
fake_herdr_set "$NOTIF_TASK" idle 2 5 1
assert_contains "rm-agent-state.sh reports the live state" \
  "$("$SCRIPT_DIR/rm-agent-state.sh" "$NOTIF_TASK" 2>&1)" "agent_status=idle"
assert_contains "rm-agent-state.sh --list returns every simulated agent" \
  "$("$SCRIPT_DIR/rm-agent-state.sh" --list --json 2>&1)" "\"pane\":\"$NOTIF_TASK:p1\""
assert_contains "rm-agent-state.sh fails soft for an unknown task" \
  "$("$SCRIPT_DIR/rm-agent-state.sh" "${SELFTEST_ID}-nosuch" 2>&1)" "no pane known for task"

# (a) turn-ended fires once on working -> herdr done while the status is working.
TE_TASK="${SELFTEST_ID}-turnended"
rm_status_write "$TE_TASK" working "busy on the task" 2>/dev/null
rm_write_last_message "$TE_TASK" "selftest: turn ended, nothing reported" 2>/dev/null
poll
assert_eq "a working status with herdr working is not an anomaly" "0" \
  "$(kind_count "$TE_TASK" turn-ended)"
fake_herdr_set "$TE_TASK" done 3 41 41
poll_with RM_AGENT_STATE_GRACE_SECS=0
poll_with RM_AGENT_STATE_GRACE_SECS=0
assert_eq "herdr done while the status is working fires one turn-ended" "1" \
  "$(kind_count "$TE_TASK" turn-ended)"
assert_contains "the turn-ended text names the revision" \
  "$(kind_text "$TE_TASK" turn-ended)" "but its status is still working (rev 1,"
assert_contains "the turn-ended text carries the last message" \
  "$(kind_text "$TE_TASK" turn-ended)" "selftest: turn ended, nothing reported"

# (b) no turn-ended when a semantic status write covers it.
COVER_TASK="${SELFTEST_ID}-covered"
rm_status_write "$COVER_TASK" working "busy" 2>/dev/null
poll
rm_status_write "$COVER_TASK" completed "finished properly" 2>/dev/null
fake_herdr_set "$COVER_TASK" done 3 51 51
poll_with RM_AGENT_STATE_GRACE_SECS=0
poll_with RM_AGENT_STATE_GRACE_SECS=0
assert_eq "a completion covers the turn-ended anomaly" "0" \
  "$(kind_count "$COVER_TASK" turn-ended)"
assert_eq "the completion itself is notified once" "1" \
  "$(queue_count "$COVER_TASK" completed)"

# (c) the same herdr event (state_change_seq) is never notified twice; a new
# event does notify again.
fake_herdr_set "$TE_TASK" done 3 41 41
poll_with RM_AGENT_STATE_GRACE_SECS=0
poll_with RM_AGENT_STATE_GRACE_SECS=0
assert_eq "the same state_change_seq is not re-notified" "1" \
  "$(kind_count "$TE_TASK" turn-ended)"
fake_herdr_set "$TE_TASK" idle 4 42 42
poll_with RM_AGENT_STATE_GRACE_SECS=0
poll_with RM_AGENT_STATE_GRACE_SECS=0
assert_eq "a new herdr event notifies again" "2" "$(kind_count "$TE_TASK" turn-ended)"

# (d) reverse anomaly: the agent runs again while the status says completed.
BACK_TASK="${SELFTEST_ID}-running-again"
rm_status_write "$BACK_TASK" completed "looks finished" 2>/dev/null
fake_herdr_set "$BACK_TASK" idle 2 60 1
poll
fake_herdr_set "$BACK_TASK" working 5 61
poll_with RM_AGENT_STATE_GRACE_SECS=0
poll_with RM_AGENT_STATE_GRACE_SECS=0
assert_eq "herdr working after a completion is named as an error" "1" \
  "$(jq -s --arg t "$BACK_TASK" 'map(select(.task_id==$t and .kind=="error")) | length' "$RM_NOTIFY_QUEUE")"
assert_contains "the contradiction text names both sources" \
  "$(jq -rs --arg t "$BACK_TASK" 'map(select(.task_id==$t and .kind=="error"))[0].text' "$RM_NOTIFY_QUEUE")" \
  "running in herdr again"
assert_contains "the contradiction text names the stale status" \
  "$(jq -rs --arg t "$BACK_TASK" 'map(select(.task_id==$t and .kind=="error"))[0].text' "$RM_NOTIFY_QUEUE")" \
  "still says completed"

# (e) degraded mode: no pane on record is named, never silent.
DEGRADED_TASK="${SELFTEST_ID}-degraded"
rm_status_write "$DEGRADED_TASK" working "no pane for this one" 2>/dev/null
rm -f "$RM_STATE_OVERRIDE/workers/$DEGRADED_TASK.pane"
rm -f "$RM_HERDR_META_DIR/$DEGRADED_TASK.meta"
poll
poll
assert_eq "a working task without a pane reports degraded mode once" "1" \
  "$(jq -s --arg t "$DEGRADED_TASK" 'map(select(.task_id==$t and .kind=="error")) | length' "$RM_NOTIFY_QUEUE")"
assert_contains "the degraded notification names the degraded mode" \
  "$(jq -rs --arg t "$DEGRADED_TASK" 'map(select(.task_id==$t and .kind=="error"))[0].text' "$RM_NOTIFY_QUEUE")" \
  "degraded mode: no pane"

# (f) fallback when herdr is absent altogether: named, no crash.
NOHERDR_TASK="${SELFTEST_ID}-noherdr"
rm_status_write "$NOHERDR_TASK" working "herdr missing" 2>/dev/null
RM_HERDR_BIN=/nonexistent "$NOTIFY" poll --quiet >/dev/null 2>&1 \
  || fail "poll crashed with a missing herdr binary"
RM_HERDR_BIN=/nonexistent "$NOTIFY" poll --quiet >/dev/null 2>&1 \
  || fail "poll crashed with a missing herdr binary"
assert_eq "a missing herdr binary reports degraded mode once" "1" \
  "$(jq -s --arg t "$NOHERDR_TASK" 'map(select(.task_id==$t and .kind=="error")) | length' "$RM_NOTIFY_QUEUE")"
assert_contains "the degraded text names the missing herdr" \
  "$(jq -rs --arg t "$NOHERDR_TASK" 'map(select(.task_id==$t and .kind=="error"))[0].text' "$RM_NOTIFY_QUEUE")" \
  "herdr is unavailable"
# The semantic statuses still flow in degraded mode.
rm_status_write "$NOHERDR_TASK" completed "reported anyway" 2>/dev/null
RM_HERDR_BIN=/nonexistent "$NOTIFY" poll --quiet >/dev/null 2>&1
assert_eq "semantic transitions still reach the manager in degraded mode" "1" \
  "$(queue_count "$NOHERDR_TASK" completed)"

# (g) an unreadable status record is an error, not silence.
BAD_TASK="${SELFTEST_ID}-badstatus"
printf 'this is not a status record\n' > "$RM_STATE_OVERRIDE/workers/$BAD_TASK.status"
poll
poll
assert_eq "an unreadable status record is reported as an error" "1" \
  "$(jq -s --arg t "$BAD_TASK" 'map(select(.task_id==$t and .kind=="error")) | length' "$RM_NOTIFY_QUEUE")"
assert_contains "the error names the file" \
  "$(jq -rs --arg t "$BAD_TASK" 'map(select(.task_id==$t and .kind=="error"))[0].text' "$RM_NOTIFY_QUEUE")" \
  "$BAD_TASK.status"

# (h) no notification at spawn: status writes plus the boilerplate last message.
SPAWNSEQ_TASK="${SELFTEST_ID}-spawnseq"
rm_status_write "$SPAWNSEQ_TASK" spawned "Worker agent launched" 2>/dev/null
rm_status_write "$SPAWNSEQ_TASK" working "Worker deployed" 2>/dev/null
poll
printf 'Worker agent started and ready.\n' \
  > "$RM_STATE_OVERRIDE/workers/$SPAWNSEQ_TASK.lastmsg"
rm_status_write "$SPAWNSEQ_TASK" working "Worker pi agent started" 2>/dev/null
poll
poll
poll
assert_eq "the spawn sequence produces zero notifications" "0" \
  "$(queue_count "$SPAWNSEQ_TASK")"

# (i) two concurrent polls enqueue exactly one notification (flock).
CONC_TASK="${SELFTEST_ID}-concurrent"
rm_status_write "$CONC_TASK" blocked "concurrent write" 2>/dev/null
"$NOTIFY" poll --quiet >/dev/null 2>&1 &
"$NOTIFY" poll --quiet >/dev/null 2>&1 &
wait
assert_eq "two concurrent polls enqueue exactly one notification" "1" \
  "$(queue_count "$CONC_TASK" blocked)"

# (j) a watch may target a herdr agent state, so a worker that never reports a
# status still fires its watch.
HWATCH_TASK="${SELFTEST_ID}-herdrwatch"
rm_status_write "$HWATCH_TASK" working "will never report" 2>/dev/null
poll
"$NOTIFY" watch "$HWATCH_TASK" done 120 >/dev/null 2>&1
poll
assert_eq "a herdr watch does not fire while the agent is working" "0" \
  "$(jq -s --arg t "$HWATCH_TASK" 'map(select(.task_id==$t and .kind=="watch")) | length' "$RM_NOTIFY_QUEUE")"
fake_herdr_set "$HWATCH_TASK" done 6 71 71
poll
poll
assert_eq "a herdr watch fires when herdr reports done" "1" \
  "$(jq -s --arg t "$HWATCH_TASK" 'map(select(.task_id==$t and .kind=="watch")) | length' "$RM_NOTIFY_QUEUE")"
assert_contains "the herdr watch text names the agent state" \
  "$(jq -rs --arg t "$HWATCH_TASK" 'map(select(.task_id==$t and .kind=="watch"))[0].text' "$RM_NOTIFY_QUEUE")" \
  'herdr agent state "done"'
assert_eq "the fired herdr watch is removed" "0" \
  "$([ -f "$RM_NOTIFY_DIR/watches/$HWATCH_TASK.json" ] && echo 1 || echo 0)"

# Observability: debug shows the dedupe state, the live herdr state, the lock and
# the grace knob, so an operator can explain any notification without guessing.
DEBUG_OUT=$("$NOTIFY" debug "$HWATCH_TASK" 2>&1)
assert_contains "debug shows the live herdr state" "$DEBUG_OUT" '"agent_status":"done"'
assert_contains "debug shows the poll lock state" "$DEBUG_OUT" "lock: "
assert_contains "debug shows the grace knob" "$DEBUG_OUT" "RM_AGENT_STATE_GRACE_SECS="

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
# 3. Status view: semantic status + herdr liveness, no derived duplication
# ===========================================================================
say "3. rm-status.sh view"
VIEW_OUT=$("$STATUS" view 2>&1)
assert_eq "rm-status view exits 0" "0" "$?"
assert_contains "view lists the notification test task" "$VIEW_OUT" "$NOTIF_TASK"
assert_contains "view shows the semantic status column" "$VIEW_OUT" "STATUS"
assert_contains "view shows the last write age" "$VIEW_OUT" "LAST"
assert_contains "view shows the live herdr state" "$VIEW_OUT" "HERDR"
assert_contains "view shows watches" "$VIEW_OUT" "WATCH"
assert_contains "view shows delivery facts" "$VIEW_OUT" "DELIVERY"
assert_not_contains "view no longer duplicates herdr state in a NOTIFIED column" \
  "$VIEW_OUT" "NOTIFIED"
assert_contains "view shows herdr done for the finished task" \
  "$("$STATUS" view 2>&1 | grep -E "^$COVER_TASK ")" "done"
assert_contains "view names the degraded liveness of a task without a pane" \
  "$("$STATUS" view --json 2>&1 | jq -r --arg t "$DEGRADED_TASK" 'select(.task_id == $t) | .liveness')" \
  "degraded: no pane"
VIEW_JSON=$("$STATUS" view --json 2>&1 | jq -c --arg t "$NOTIF_TASK" 'select(.task_id == $t)')
assert_contains "view --json is parseable and has delivery facts" "$VIEW_JSON" '"pending_notifications"'
assert_contains "view --json exposes the newest status write ts" "$VIEW_JSON" '"last_write_ts"'
assert_contains "view --json exposes the live herdr state" "$VIEW_JSON" '"herdr_state"'
assert_contains "view --json names the liveness source" "$VIEW_JSON" '"liveness":"herdr"'
# ===========================================================================
# 4. Real pi worker (unless --quick)
# ===========================================================================
if [ "$QUICK" -eq 1 ]; then
  say "4. Real pi worker — SKIPPED (--quick)"
else
  say "4. Real pi worker: working -> blocked -> completed, message consumed"
  # Back to the real herdr for the agent phase: a real worker has a real pane, so
  # its liveness (and any turn-ended anomaly) comes from the live session.
  unset RM_HERDR_BIN FAKE_HERDR_STATE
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
