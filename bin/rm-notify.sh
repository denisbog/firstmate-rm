#!/usr/bin/env bash
# rm-notify.sh - Notification queue between workers and the manager.
#
# The worker extension (lib/rm-worker-ext.ts) and bin/rm-status.sh append status
# transitions to state/workers/<task>.statuslog. This script turns those
# transitions (and pending rm_wait_for_worker watches) into durable notification
# entries in state/notify/queue.jsonl. The manager extension
# (.pi/extensions/rm-watch.ts) polls with `rm-notify.sh poll`, delivers the
# pending entries through pi.sendUserMessage(), and writes an ack per entry to
# state/notify/acked.jsonl. Unacked entries survive restarts and are retried, so
# a missed poll cannot lose a completion.
#
# Safety net: poll also tracks a signature over the worker artefacts that matter
# (state/workers/<task>.blocking-question, .done-report, .lastmsg). A change
# that no status write covers becomes an `unreported-question` /
# `unreported-report` / `unreported-message` notification, so a worker that
# writes a file and never reports status cannot leave the manager uninformed.
# Artefact signatures are seeded on a task's first poll (old files never fire),
# persisted with the status cursor, and deduplicated per signature.
#
# Usage:
#   rm-notify.sh poll [--quiet]        Detect new transitions/watches, enqueue them
#   rm-notify.sh pending [--json]      List notifications not yet acked
#   rm-notify.sh ack <id> [--error M]  Record delivery of a notification
#   rm-notify.sh watch <task> <status> [timeout-seconds] [--rearm]
#   rm-notify.sh watches               List pending watches
#   rm-notify.sh clear <task>          Remove notification state for a task
#   rm-notify.sh debug <task>          Dump poller state for a task (JSON)
#
# Exit codes: 0 ok, 1 internal error, 2 usage.

set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/rm-lib.sh
. "$SCRIPT_DIR/rm-lib.sh"

usage() {
  cat <<'USAGE'
Usage:
  rm-notify.sh poll [--quiet]        Detect new transitions/watches, enqueue them
  rm-notify.sh pending [--json]      List notifications not yet acked
  rm-notify.sh ack <id> [--error M]  Record delivery of a notification
  rm-notify.sh watch <task> <status> [timeout-seconds] [--rearm]
  rm-notify.sh watches               List pending watches
  rm-notify.sh clear <task>          Remove notification state for a task
  rm-notify.sh debug <task>          Dump poller state + artefact signatures for a task (JSON)
  rm-notify.sh poll (safety net)     tracks .blocking-question/.done-report/.lastmsg
                                     signatures and enqueues unreported-* notices
USAGE
}

rm_notify_ensure_dirs

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

fail() { rm_log_error "$*"; exit 1; }

now_ms() { date +%s%3N; }

# Signature for one status observation. Includes message + ts + rev so two
# writes in the same second are distinguishable and an unchanged file is not
# re-notified after a manager restart.
status_sig() {  # <status> <message> <ts> <rev>
  printf '%s|%s|%s|%s' "$1" "$2" "$3" "$4" | sha1sum | cut -c1-16
}

read_status_fields() {  # <task-id> -> tab separated status message ts rev
  local task=$1 file status message ts rev
  file=$(rm_task_status_file "$task")
  [ -f "$file" ] || return 1
  status=$(rm_status_field "$task" status || true)
  message=$(rm_status_field "$task" message || true)
  ts=$(rm_status_field "$task" ts || true)
  rev=$(rm_status_field "$task" rev || true)
  printf '%s\t%s\t%s\t%s\n' "$status" "$message" "$ts" "$rev"
}

task_state_json() {  # <task-id>
  local f
  f=$(rm_notify_task_state_file "$1")
  if [ -s "$f" ]; then cat "$f"; else printf 'null'; fi
}

write_task_state() {  # <task-id> <json>
  local task=$1 json=$2 f tmp
  f=$(rm_notify_task_state_file "$task")
  mkdir -p "$(dirname "$f")"
  tmp=$(mktemp "$f.XXXXXX") || return 1
  printf '%s\n' "$json" > "$tmp" && mv -f "$tmp" "$f"
}

# append a notification to the queue, print it
enqueue() {  # <task> <kind> <prev> <status> <sig> <text>
  local task=$1 kind=$2 prev=$3 status=$4 sig=$5 text=$6
  local id ts entry
  id="n-$(date +%s%N)-$RANDOM"
  ts=$(now_ms)
  entry=$(jq -cn \
    --arg id "$id" --arg task "$task" --arg kind "$kind" \
    --arg prev "$prev" --arg status "$status" --arg sig "$sig" \
    --arg text "$text" --argjson ts "$ts" \
    '{id:$id, task_id:$task, kind:$kind, prev_status:$prev, status:$status,
      sig:$sig, text:$text, ts:$ts, attempts:0}')
  mkdir -p "$(dirname "$RM_NOTIFY_QUEUE")"
  printf '%s\n' "$entry" >> "$RM_NOTIFY_QUEUE"
  rm_log "notify: enqueued [$kind] $task ${prev} -> ${status} ($id)"
  printf '%s\n' "$entry"
}

# Decide whether a transition is worth waking the manager up for.
should_notify() {  # <prev> <status>
  case "$2" in
    blocked|completed|failed) return 0 ;;
    working) [ "$1" = spawned ] || [ "$1" = unknown ] ;;
    *) return 1 ;;
  esac
}

build_text() {  # <task> <prev> <status> <message>
  local task=$1 prev=$2 status=$3 message=$4
  local extra=""
  case "$status" in
    blocked)
      local qf q=""
      qf=$(rm_task_blocking_question_file "$task")
      if [ -s "$qf" ]; then q=$(cat "$qf"); fi
      if [ -n "$q" ]; then
        extra=$(printf '\nQuestion: %s' "$q")
      else
        extra=$'\n(No blocking question file yet — use rm_check_worker to read it.)'
      fi
      ;;
    completed)
      local lf df l="" d=""
      lf=$(rm_task_lastmsg_file "$task"); if [ -s "$lf" ]; then l=$(cat "$lf"); fi
      df=$(rm_task_done_report_file "$task"); if [ -s "$df" ]; then d=$(cat "$df"); fi
      [ -n "$l" ] && extra=$(printf '%s\n\nLast message:\n%s' "$extra" "$l")
      [ -n "$d" ] && extra=$(printf '%s\n\nDone report:\n%s' "$extra" "$d")
      ;;
    failed)
      extra=$(printf '\nMessage: %s' "$message")
      ;;
  esac
  printf 'Worker "%s" status: %s -> %s\nMessage: %s%s' "$task" "$prev" "$status" "$message" "$extra"
}

# ---------------------------------------------------------------------------
# artefact safety net (a file written without a status write)
#
# A worker that writes a blocking question, a done report or a last message and
# never writes a status used to be invisible: the manager only polls the status
# log. Track a signature over those files (content hash + size + mtime), persist
# it with the status cursor, and enqueue one notification when a signature
# changes and no status write covers it. First poll of a task seeds the
# signatures, so an old question from a previous run never fires.
# ---------------------------------------------------------------------------

# Artefact table: <name>|<path helper>|<notification kind>|<statuses that cover it>
ARTEFACT_SPECS=(
  "question|rm_task_blocking_question_file|unreported-question|blocked"
  "report|rm_task_done_report_file|unreported-report|completed failed"
  "message|rm_task_lastmsg_file|unreported-message|completed failed"
)

# mtime in nanoseconds (falls back to whole seconds when stat has no %N style).
file_mtime_ns() {  # <file>
  local ns
  ns=$(stat -c %.9Y "$1" 2>/dev/null || true)
  case "$ns" in
    ''|*[!0-9.]*) ns=$(stat -c %Y "$1" 2>/dev/null || true); ns="${ns:-0}000000000" ;;
  esac
  printf '%s' "$ns" | tr -d '.'
}

# Signature of one artefact: content hash + size + mtime. Empty when absent.
artefact_sig() {  # <file>
  local file=$1 hash size mtime
  [ -f "$file" ] || { printf ''; return 0; }
  hash=$(sha1sum "$file" 2>/dev/null | cut -c1-16)
  size=$(stat -c %s "$file" 2>/dev/null || printf '0')
  mtime=$(file_mtime_ns "$file")
  printf '%s|%s|%s' "${hash:-nohash}" "$size" "$mtime"
}

# Read one field of a persisted artefact entry ("" when the entry is absent).
artefact_field() {  # <state-json> <name> <field>
  printf '%s' "$1" | jq -r --arg n "$2" --arg f "$3" '(.artefacts[$n][$f]) // ""' 2>/dev/null \
    || printf ''
}

# Has this artefact ever been seeded/persisted for the task?
artefact_seen() {  # <state-json> <name>
  printf '%s' "$1" | jq -r --arg n "$2" \
    'if ((.artefacts // {}) | has($n)) then "1" else "0" end' 2>/dev/null || printf '0'
}

build_artefact_text() {  # <task> <name> <relpath> <status> <head>
  local task=$1 name=$2 rel=$3 status=$4 headtext=$5 hint=""
  case "$name" in
    question)
      hint=$'\n\nThe worker is probably waiting for an answer: use rm_answer_worker (or rm_check_worker) to read and answer it.' ;;
    report)
      hint=$'\n\nThe worker may have finished without reporting completion: use rm_check_worker to read the full report.' ;;
    *)
      hint=$'\n\nUse rm_check_worker to read it in full.' ;;
  esac
  printf 'Worker "%s" wrote %s without a matching status write (current status: %s).\nUnreported %s: %s\n\nFirst lines:\n%s%s' \
    "$task" "$rel" "$status" "$name" "$rel" "${headtext:-(empty file)}" "$hint"
}

# Update the per-artefact cursor for one task. Prints the new artefact JSON.
process_artefacts() {  # <task> <state-json> <status> <status-sig> <notified-status> <notified-sig>
  local task=$1 state=$2 status=$3 sig=$4 st_notified_status=$5 st_notified_sig=$6
  local spec name pathfn kind covering file asig amtime status_mtime out='{}'
  local a_sig a_notified a_pending a_notified_at seen covered headtext rel
  status_mtime=$(file_mtime_ns "$(rm_task_status_file "$task")")

  for spec in "${ARTEFACT_SPECS[@]}"; do
    IFS='|' read -r name pathfn kind covering <<<"$spec"
    file=$($pathfn "$task")
    asig=$(artefact_sig "$file")
    a_notified=$(artefact_field "$state" "$name" notified_sig)
    a_pending=$(artefact_field "$state" "$name" pending_sig)
    a_notified_at=$(artefact_field "$state" "$name" notified_at)
    case "$a_notified_at" in ''|*[!0-9]*) a_notified_at=0 ;; esac

    if [ -z "$asig" ]; then
      # Nothing on disk: forget any old signature so a later write fires.
      out=$(printf '%s' "$out" | jq -c --arg n "$name" \
        '.[$n] = {sig:"", notified_sig:"", pending_sig:"", notified_at:0}')
      continue
    fi

    amtime=${asig##*|}
    # Covered = the artefact is not newer than the current status write, or the
    # status that covers it has already been delivered to the manager. Both
    # suppress the duplicate for a normal blocked/completed notification.
    covered=0
    if [ "$amtime" -le "$status_mtime" ] 2>/dev/null; then
      covered=1
    elif [ "$st_notified_sig" = "$sig" ]; then
      case " $covering " in
        *" $st_notified_status "*) covered=1 ;;
      esac
    fi
    # A_sig (previous observation) is unused for decisions, but persisting it
    # keeps debug output honest about what the last poll actually saw.
    a_sig=$asig

    seen=$(artefact_seen "$state" "$name")
    if [ "$seen" = "0" ]; then
      # First poll for this task: seed silently (old files must not fire).
      a_notified=$a_sig
      a_pending=""
    elif [ "$a_sig" = "$a_notified" ]; then
      : # already reported (or covered) — nothing to do
    elif [ "$covered" -eq 1 ]; then
      a_notified=$a_sig
      a_pending=""
    elif [ "$a_sig" = "$a_pending" ]; then
      # Stable for a full poll interval and still uncovered: it is unreported.
      rel="state/workers/$(basename "$file")"
      headtext=$(head -n 5 "$file" 2>/dev/null | sed -e 's/[[:space:]]*$//' || true)
      enqueue "$task" "$kind" "$status" "$status" "artefact:$name:$a_sig" \
        "$(build_artefact_text "$task" "$name" "$rel" "$status" "$headtext")" >/dev/null
      a_notified=$a_sig
      a_pending=""
      a_notified_at=$(now_ms)
    else
      # Give the status write that usually follows an artefact one poll
      # interval to land, so a single blocking event cannot notify twice.
      a_pending=$a_sig
    fi

    out=$(printf '%s' "$out" | jq -c --arg n "$name" --arg sig "$a_sig" \
      --arg notified "$a_notified" --arg pending "$a_pending" \
      --argjson notified_at "$a_notified_at" \
      '.[$n] = {sig:$sig, notified_sig:$notified, pending_sig:$pending, notified_at:$notified_at}')
  done
  printf '%s' "$out"
}
# ---------------------------------------------------------------------------
# transition detection
# ---------------------------------------------------------------------------

process_task() {  # <task-id>
  local task=$1
  local fields status message ts rev sig state
  local st_last_seq st_last_sig st_last_status st_notified_sig st_notified_status st_notified_at

  fields=$(read_status_fields "$task") || return 0
  IFS=$'\t' read -r status message ts rev <<<"$fields" || true
  [ -n "$status" ] || return 0
  sig=$(status_sig "$status" "$message" "$ts" "$rev")
  state=$(task_state_json "$task")

  if [ "$state" = null ]; then
    st_last_seq=0
    st_last_sig=""
    st_last_status="unknown"
    st_notified_sig=""
    st_notified_status=""
    st_notified_at=0
  else
    IFS=$'\t' read -r st_last_seq st_last_sig st_last_status st_notified_sig st_notified_status st_notified_at < <(
      printf '%s' "$state" | jq -r '[
        (.last_log_seq // 0), (.last_sig // ""), (.last_status // "unknown"),
        (.notified_sig // ""), (.notified_status // ""), (.notified_at // 0)
      ] | @tsv'
    ) || true
  fi

  local log_file log_count entry
  log_file=$(rm_task_statuslog_file "$task")
  log_count=0
  if [ -s "$log_file" ]; then
    log_count=$(wc -l < "$log_file" | tr -d ' ')
  fi

  if [ "$log_count" -gt "$st_last_seq" ]; then
    # Replay every log entry we have not consumed yet: two writes inside one poll
    # interval are never collapsed. A corrupt line is skipped (with a warning)
    # so it cannot block later transitions; the final content check below still
    # surfaces the latest status in that case.
    local idx prev cur entry_sig entry_status entry_message entry_ts entry_rev
    local prev_entry_sig=""
    prev="$st_last_status"
    idx=$((st_last_seq + 1))
    while [ "$idx" -le "$log_count" ]; do
      cur=$idx
      entry=$(sed -n "${cur}p" "$log_file")
      idx=$((idx + 1))
      if [ -z "$entry" ]; then
        st_last_seq=$cur
        continue
      fi
      IFS=$'\t' read -r entry_status entry_message entry_ts entry_rev <<<"$(
        printf '%s' "$entry" | jq -r '[.status // "", .message // "", (.ts // 0), (.rev // 0)] | @tsv'
      )" || true
      if [ -z "$entry_status" ]; then
        rm_log "notify: warning: skipping unreadable status-log line $cur for task $task"
        st_last_seq=$cur
        continue
      fi
      entry_sig=$(status_sig "$entry_status" "$entry_message" "$entry_ts" "$entry_rev")
      if [ "$st_notified_sig" != "$entry_sig" ] && should_notify "$prev" "$entry_status"; then
        enqueue "$task" "transition" "$prev" "$entry_status" "$entry_sig" \
          "$(build_text "$task" "$prev" "$entry_status" "$entry_message")" >/dev/null
        st_notified_sig="$entry_sig"
        st_notified_status="$entry_status"
        st_notified_at=$(now_ms)
      fi
      prev="$entry_status"
      prev_entry_sig="$entry_sig"
      st_last_seq=$cur
    done
    st_last_status="$prev"
    # The signature of the last replayed entry (not the live file) is the
    # baseline for the content check below; a write whose log append was lost
    # still differs and gets surfaced.
    if [ -n "$prev_entry_sig" ]; then
      st_last_sig="$prev_entry_sig"
    fi
  fi

  # Content check (not mtime): covers workers without a status log, a crash
  # between the atomic status rename and the log append, and skipped log lines.
  if [ "$sig" != "$st_last_sig" ]; then
    if [ -z "$st_last_sig" ]; then
      # First sight of this task. Do not spam for historical "working" writes,
      # but surface a terminal state the manager may have missed.
      if should_notify "unknown" "$status"; then
        enqueue "$task" "transition" "unknown" "$status" "$sig" \
          "$(build_text "$task" "unknown" "$status" "$message")" >/dev/null
        st_notified_sig="$sig"
        st_notified_status="$status"
        st_notified_at=$(now_ms)
      fi
    elif [ "$st_notified_sig" != "$sig" ] && should_notify "$st_last_status" "$status"; then
      enqueue "$task" "transition" "$st_last_status" "$status" "$sig" \
        "$(build_text "$task" "$st_last_status" "$status" "$message")" >/dev/null
      st_notified_sig="$sig"
      st_notified_status="$status"
      st_notified_at=$(now_ms)
    fi
    st_last_sig="$sig"
    st_last_status="$status"
  fi

  # Artefact safety net: a question/report/last message written without a
  # status write is surfaced here (after the transitions above, so a status
  # notification that covers it suppresses the duplicate).
  local artefacts
  artefacts=$(process_artefacts "$task" "$state" "$status" "$sig" \
    "$st_notified_status" "$st_notified_sig")

  local new_state
  new_state=$(jq -cn \
    --argjson last_log_seq "$st_last_seq" \
    --arg last_sig "$st_last_sig" --arg last_status "$st_last_status" \
    --arg notified_sig "$st_notified_sig" --arg notified_status "$st_notified_status" \
    --argjson notified_at "$st_notified_at" --argjson artefacts "$artefacts" \
    '{last_log_seq:$last_log_seq, last_sig:$last_sig, last_status:$last_status,
      notified_sig:$notified_sig, notified_status:$notified_status, notified_at:$notified_at,
      artefacts:$artefacts}')
  if [ "$state" != "$new_state" ]; then
    write_task_state "$task" "$new_state"
  fi
}

# ---------------------------------------------------------------------------
# watches (rm_wait_for_worker)
# ---------------------------------------------------------------------------

process_watch() {  # <watch-file>
  local wf=$1 task state target timeout_ms created_at rearm done timed_out_at
  local last_notified_sig last_notified_at
  state=$(cat "$wf")
  IFS=$'\t' read -r task target timeout_ms created_at rearm done timed_out_at last_notified_sig last_notified_at < <(
    printf '%s' "$state" | jq -r '[
      (.task_id // ""), (.target // ""), (.timeout_ms // 300000), (.created_at // 0),
      ((.rearm // false) | tostring), ((.done // false) | tostring), (.timed_out_at // 0),
      (.last_notified_sig // ""), (.last_notified_at // 0)
    ] | @tsv'
  ) || true
  if [ "$done" = "true" ]; then return 0; fi
  [ -n "$task" ] || return 0
  if [ ! -f "$(rm_task_status_file "$task")" ]; then
    rm_log "notify: dropping watch for unknown task '$task'"
    rm -f "$wf"
    return 0
  fi

  local fields status message ts rev sig tstate tsig now
  now=$(now_ms)
  fields=$(read_status_fields "$task") || return 0
  IFS=$'\t' read -r status message ts rev <<<"$fields" || true
  sig=$(status_sig "$status" "$message" "$ts" "$rev")
  tstate=$(task_state_json "$task")
  tsig=$(printf '%s' "$tstate" | jq -r '.notified_sig // ""' 2>/dev/null || printf '')

  if [ "${timed_out_at:-0}" = "0" ] && [ "$((now - created_at))" -gt "$timeout_ms" ]; then
    enqueue "$task" "timeout" "$status" "timeout" "$sig" \
      "$(printf 'Watch timeout: worker "%s" did not reach status "%s" within %ss (last status: %s, message: %s).' \
        "$task" "$target" "$((timeout_ms / 1000))" "$status" "$message")" >/dev/null
    rm -f "$wf"
    return 0
  fi

  if [ "$status" = "$target" ] && [ "$sig" != "$last_notified_sig" ]; then
    if [ "$sig" != "$tsig" ]; then
      # Transition detection has not surfaced this status yet: enqueue it now.
      local prev
      prev=$(printf '%s' "$tstate" | jq -r '.last_status // "unknown"' 2>/dev/null || printf 'unknown')
      enqueue "$task" "watch" "$prev" "$target" "$sig" \
        "$(printf 'Worker "%s" reached status "%s" (previous: %s).\nMessage: %s' "$task" "$target" "$prev" "$message")" >/dev/null
    fi
    last_notified_sig="$sig"
    last_notified_at="$now"
    if [ "$rearm" = "true" ]; then
      # Re-armed watch: keep watching, restart the timeout for the next event.
      created_at="$now"
    else
      done="true"
    fi
  fi

  if [ "$done" = "true" ]; then
    rm -f "$wf"
    rm_log "notify: watch for '$task' -> '$target' completed"
    return 0
  fi

  local tmp
  tmp=$(mktemp "$wf.XXXXXX") || return 1
  jq -cn --arg task "$task" --arg target "$target" \
    --argjson timeout_ms "$timeout_ms" --argjson created_at "$created_at" \
    --argjson rearm "$rearm" --argjson done "$done" \
    --argjson timed_out_at "$timed_out_at" \
    --arg last_notified_sig "$last_notified_sig" --argjson last_notified_at "$last_notified_at" \
    '{task_id:$task, target:$target, timeout_ms:$timeout_ms, created_at:$created_at,
      rearm:$rearm, done:$done, timed_out_at:$timed_out_at,
      last_notified_sig:$last_notified_sig, last_notified_at:$last_notified_at}' > "$tmp" \
    && mv -f "$tmp" "$wf"
}

# ---------------------------------------------------------------------------
# commands
# ---------------------------------------------------------------------------

cmd_poll() {
  local quiet=0
  if [ "${1:-}" = "--quiet" ]; then quiet=1; fi
  rm_notify_ensure_dirs

  # One poller at a time: the manager extension and rm-selftest may both poll.
  local lock_fd
  exec {lock_fd}>"$RM_NOTIFY_LOCK" || fail "cannot open poll lock $RM_NOTIFY_LOCK"
  if ! flock -n "$lock_fd"; then
    [ "$quiet" -eq 1 ] || rm_log "notify: another poll is running, skipping"
    exec {lock_fd}>&-
    return 0
  fi

  local task
  while IFS= read -r task; do
    [ -n "$task" ] || continue
    process_task "$task"
  done <<<"$(rm_list_tasks)"

  local wf
  for wf in "$RM_NOTIFY_DIR"/watches/*.json; do
    [ -f "$wf" ] || continue
    process_watch "$wf"
  done

  exec {lock_fd}>&-
  return 0
}

acked_json() {
  if [ -s "$RM_NOTIFY_ACKS" ]; then
    jq -s 'map({key: .id, value: true}) | from_entries' "$RM_NOTIFY_ACKS" 2>/dev/null || printf '{}'
  else
    printf '{}'
  fi
}

cmd_pending() {
  [ -s "$RM_NOTIFY_QUEUE" ] || return 0
  local acked
  acked=$(acked_json)
  if [ "${1:-}" = "--json" ]; then
    jq -c --argjson acked "$acked" 'select($acked[.id] != true)' "$RM_NOTIFY_QUEUE"
  else
    jq -r --argjson acked "$acked" '
      select($acked[.id] != true) |
      "\(.id)\t\(.task_id)\t\(.prev_status)->\(.status)\t\(.text | split("\n")[0])"
    ' "$RM_NOTIFY_QUEUE"
  fi
}

cmd_ack() {
  local id=${1:-} error=""
  [ -n "$id" ] || { usage >&2; exit 2; }
  shift || true
  if [ "${1:-}" = "--error" ]; then
    error=${2:-}
  fi
  [ -s "$RM_NOTIFY_QUEUE" ] || fail "no notifications in queue to ack '$id'"
  local entry task
  entry=$(jq -c --arg id "$id" 'select(.id == $id)' "$RM_NOTIFY_QUEUE" | head -1)
  [ -n "$entry" ] || fail "unknown notification id '$id'"
  task=$(printf '%s' "$entry" | jq -r '.task_id')
  mkdir -p "$(dirname "$RM_NOTIFY_ACKS")"
  jq -cn --arg id "$id" --arg task "$task" --argjson ts "$(now_ms)" --arg error "$error" \
    '{id:$id, task_id:$task, ts:$ts, delivered:($error == ""), error:(if $error == "" then null else $error end)}' \
    >> "$RM_NOTIFY_ACKS"
  rm_log "notify: acked $id (task $task)${error:+ error: $error}"
}

cmd_watch() {
  local task=${1:-} target=${2:-} timeout_s=${3:-300} rearm=false
  [ -n "$task" ] && [ -n "$target" ] || { usage >&2; exit 2; }
  shift 3 2>/dev/null || true
  for a in "$@"; do
    case "$a" in
      --rearm) rearm=true ;;
      --no-rearm) rearm=false ;;
      *) fail "unknown watch option '$a'" ;;
    esac
  done
  rm_notify_ensure_dirs
  local wf tmp state_sig now
  wf=$(rm_notify_watch_file "$task")
  now=$(now_ms)
  # Start from the status already notified to the manager, so an "already at
  # target" registration does not duplicate an old notification, but a status
  # that was never surfaced is still delivered by the next poll.
  state_sig=$(task_state_json "$task" | jq -r '.notified_sig // ""' 2>/dev/null || printf '')
  tmp=$(mktemp "$wf.XXXXXX") || fail "cannot write watch file $wf"
  jq -cn --arg task "$task" --arg target "$target" \
    --argjson timeout_ms "$((timeout_s * 1000))" --argjson created_at "$now" \
    --argjson rearm "$rearm" --arg sig "$state_sig" \
    '{task_id:$task, target:$target, timeout_ms:$timeout_ms, created_at:$created_at,
      rearm:$rearm, done:false, timed_out_at:0,
      last_notified_sig:$sig, last_notified_at:0}' > "$tmp" && mv -f "$tmp" "$wf"
  cat "$wf"
}

cmd_watches() {
  local wf
  for wf in "$RM_NOTIFY_DIR"/watches/*.json; do
    [ -f "$wf" ] || continue
    jq -c '.' "$wf"
  done
}

cmd_clear() {
  local task=${1:-}
  [ -n "$task" ] || { usage >&2; exit 2; }
  rm_notify_clear_task "$task"
  rm_log "notify: cleared notification state for '$task'"
}

cmd_debug() {
  local task=${1:-}
  [ -n "$task" ] || { usage >&2; exit 2; }
  printf 'state: '
  task_state_json "$task"
  printf 'watch: '
  if [ -s "$(rm_notify_watch_file "$task")" ]; then cat "$(rm_notify_watch_file "$task")"; else printf 'none\n'; fi
  printf 'artefacts: '
  task_state_json "$task" | jq -c '.artefacts // {}' 2>/dev/null || printf '{}\n'
  printf 'artefact signatures (live):\n'
  local spec name pathfn kind covering file
  for spec in "${ARTEFACT_SPECS[@]}"; do
    IFS='|' read -r name pathfn kind covering <<<"$spec"
    file=$($pathfn "$task")
    printf '  %-9s %s  (%s)\n' "$name" "$(artefact_sig "$file")" "$file"
  done
  printf 'pending:\n'
  cmd_pending --json | jq -c --arg t "$task" 'select(.task_id == $t)'
}

case "${1:-help}" in
  poll)     shift; cmd_poll "$@" ;;
  pending)  shift; cmd_pending "$@" ;;
  ack)      shift; cmd_ack "$@" ;;
  watch)    shift; cmd_watch "$@" ;;
  watches)  shift; cmd_watches ;;
  clear)    shift; cmd_clear "$@" ;;
  debug)    shift; cmd_debug "$@" ;;
  help|--help|-h) usage ;;
  *) usage >&2; exit 2 ;;
esac
