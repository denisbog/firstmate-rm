#!/usr/bin/env bash
# rm-notify.sh - Notification queue between workers and the manager.
#
# Two sources of truth, with disjoint jobs (see AGENTS.md):
#   * LIVENESS = herdr (`herdr agent get|list`). Whether the agent is running,
#     finished its turn or is waiting comes from herdr's agent state for the
#     worker's pane (idle|working|blocked|done|unknown) and its
#     revision/state_change_seq/completion_seq.
#   * SEMANTICS = our status record (state/workers/<task>.status, written by the
#     worker tools) and its append-only log. It carries only what herdr cannot
#     know: blocked (+question), completed (+done report), failed.
#
# This script turns those two into durable notifications (state/notify/queue.jsonl)
# that the manager extension (.pi/extensions/rm-watch.ts) delivers with
# pi.sendUserMessage() and acks per entry (state/notify/acked.jsonl). Unacked
# entries survive restarts and are retried, so a missed poll cannot lose a
# completion.
#
# Notification kinds (delivery):
#   transition   semantic blocked/completed/failed, once per status revision.
#                spawned/working writes are not notifications: the manager
#                spawned the worker and herdr shows liveness.
#   turn-ended   herdr says done/idle while the status still says working: the
#                worker finished its turn without a status write. Carries the
#                revision, the age and whatever the worker left behind (last
#                message, blocking question, done report).
#   error        named, once per cause: unreadable status record, a terminal
#                status that contradicts herdr (agent running again), and
#                degraded liveness (no pane / no herdr / no agent in the pane).
#   watch        a rm_wait_for_worker target was reached (semantic status or
#                herdr agent state) — a watch delivery, not a state change.
#   timeout      a rm_wait_for_worker watch timed out.
#
# Duplicates: the whole poll body runs under flock (one poller at a time);
# semantic transitions are deduped on (status, message, ts, rev) and herdr
# anomalies on (agent_state, revision, state_change_seq), both persisted in
# state/notify/tasks/<task>.json. A blocked -> blocked re-report with an
# unchanged .blocking-question is silenced (a changed question still notifies).
# RM_AGENT_STATE_GRACE_SECS (default 15) ignores a herdr/status disagreement
# while the status write is younger than the window.
#
# Environment knobs:
#   RM_HERDR_BIN               herdr binary (default herdr; injectable for tests)
#   RM_AGENT_STATE_GRACE_SECS  herdr/status disagreement grace (default 15, 0 off)
#
# Usage:
#   rm-notify.sh poll [--quiet]        Detect new events/watches, enqueue them
#   rm-notify.sh pending [--json]      List notifications not yet acked
#   rm-notify.sh ack <id> [--error M]  Record delivery of a notification
#   rm-notify.sh watch <task> <status> [timeout-seconds] [--rearm]
#   rm-notify.sh watches               List pending watches
#   rm-notify.sh clear <task>          Remove notification state for a task
#   rm-notify.sh debug <task>          Dump poller state for a task
#
# Exit codes: 0 ok, 1 internal error, 2 usage.

set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/rm-lib.sh
. "$SCRIPT_DIR/rm-lib.sh"

usage() {
  cat <<'USAGE'
Usage:
  rm-notify.sh poll [--quiet]        Detect new events/watches, enqueue them
  rm-notify.sh pending [--json]      List notifications not yet acked
  rm-notify.sh ack <id> [--error M]  Record delivery of a notification
  rm-notify.sh watch <task> <status> [timeout-seconds] [--rearm]
  rm-notify.sh watches               List pending watches
  rm-notify.sh clear <task>          Remove notification state for a task
  rm-notify.sh debug <task>          Dump poller/agent state for a task
  rm-notify.sh poll (kinds)          transition | turn-ended | error | watch | timeout
  rm-notify.sh poll (watch targets)  a semantic status (blocked/completed/failed)
                                     or a herdr agent state (idle/working/blocked/
                                     done/unknown)
  rm-notify.sh poll (env knobs)      RM_HERDR_BIN=herdr,
                                     RM_AGENT_STATE_GRACE_SECS=15
USAGE
}

rm_notify_ensure_dirs

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

fail() { rm_log_error "$*"; exit 1; }

now_ms() { date +%s%3N; }

# Non-negative integer knob with a default (empty/garbage falls back to default).
config_secs() {  # <env-var-name> <default>
  local val
  val=${!1:-}
  case "$val" in
    ''|*[!0-9]*) val=$2 ;;
  esac
  printf '%s' "$val"
}

# HH:MM in local time for an epoch in seconds ("?" when unusable).
epoch_to_hm() {  # <epoch-seconds>
  local ts=${1:-0}
  case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
  date -d "@$ts" +%H:%M 2>/dev/null || printf '?'
}

# Compact human age for notification texts: 42s, 7m, 2h05m, 1d03h.
format_age() {  # <seconds>
  local s=${1:-0}
  case "$s" in ''|*[!0-9]*) s=0 ;; esac
  if [ "$s" -lt 60 ]; then printf '%ss' "$s"
  elif [ "$s" -lt 3600 ]; then printf '%dm' "$((s / 60))"
  elif [ "$s" -lt 86400 ]; then printf '%dh%02dm' "$((s / 3600))" "$(((s % 3600) / 60))"
  else printf '%dd%02dh' "$((s / 86400))" "$(((s % 86400) / 3600))"; fi
}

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
  [ -n "$status" ] || return 1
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

# Decide whether a status transition is a semantic notification. Liveness is
# herdr's job, so spawned/working writes never notify.
should_notify() {  # <prev> <status>
  case "$2" in
    blocked|completed|failed) return 0 ;;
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
      if [ -n "$l" ]; then extra=$(printf '%s\n\nLast message:\n%s' "$extra" "$l"); fi
      if [ -n "$d" ]; then extra=$(printf '%s\n\nDone report:\n%s' "$extra" "$d"); fi
      ;;
    failed)
      extra=$(printf '\nMessage: %s' "$message")
      ;;
  esac
  printf 'Worker "%s" status: %s -> %s\nMessage: %s%s' "$task" "$prev" "$status" "$message" "$extra"
}

# Content-only signature of the blocking question ("" when there is none). The
# mtime is deliberately excluded: a worker that re-reports the same blocked state
# after rewriting the identical question must stay silent.
question_content_sig() {  # <task>
  local file
  file=$(rm_task_blocking_question_file "$1")
  [ -s "$file" ] || { printf ''; return 0; }
  sha1sum "$file" 2>/dev/null | cut -c1-16
}

# First lines of a file, for notification texts ("" when absent/empty).
file_head() {  # <file> [lines]
  local file=$1 lines=${2:-5}
  [ -s "$file" ] || { printf ''; return 0; }
  head -n "$lines" "$file" 2>/dev/null | sed -e 's/[[:space:]]*$//' || true
}

# Enqueue a semantic transition unless it is a duplicate. Updates the caller's
# st_* locals (dynamic scope), so process_task stays the single owner of state.
notify_transition() {  # <task> <prev> <status> <message> <sig>
  local task=$1 prev=$2 status=$3 message=$4 sig=$5
  local qsig="" suppress=0
  if [ "$status" = "blocked" ]; then
    qsig=$(question_content_sig "$task")
    # blocked -> blocked with an unchanged question: the manager already has
    # this question, so re-reporting the same blocked state is not news.
    if [ "$prev" = "blocked" ] && [ -n "$st_blocked_qsig" ] && [ "$qsig" = "$st_blocked_qsig" ]; then
      suppress=1
    fi
  fi
  if [ "$suppress" -eq 1 ]; then
    st_notified_sig=$sig
    rm_log "notify: $task blocked -> blocked with an unchanged question, silenced"
    return 0
  fi
  enqueue "$task" "transition" "$prev" "$status" "$sig" \
    "$(build_text "$task" "$prev" "$status" "$message")" >/dev/null
  st_notified_sig=$sig
  st_notified_status=$status
  st_notified_at=$(now_ms)
  if [ "$status" = "blocked" ]; then
    st_blocked_qsig=$qsig
  fi
  return 0
}

# Name a degraded liveness situation instead of staying silent. Only `working`
# tasks need liveness: for a terminal semantic status the status record is the
# whole truth. One notification per cause and task.
note_degraded() {  # <task> <status> <reason>
  local task=$1 status=$2 reason=$3 key text
  [ "$status" = "working" ] || return 0
  key="degraded:$reason"
  if [ -n "$st_error_sig" ] && [ "$st_error_sig" = "$key" ]; then
    return 0
  fi
  case "$reason" in
    no-herdr)
      text=$(printf 'Worker "%s" is in status working but herdr is unavailable, so its liveness cannot be determined (degraded mode: status record only — no turn-ended detection for this task).' "$task")
      ;;
    no-pane)
      text=$(printf 'Worker "%s" is in status working but no pane is on record (degraded mode: no pane — liveness and turn-ended detection are unavailable; its semantic status still reaches the manager).' "$task")
      ;;
    no-agent:*)
      text=$(printf 'Worker "%s" is in status working but herdr has no agent in pane %s (degraded mode: no agent — liveness and turn-ended detection are unavailable; its semantic status still reaches the manager).' \
        "$task" "${reason#no-agent:}")
      ;;
    *)
      text=$(printf 'Worker "%s" is in status working but its liveness could not be determined (%s) — degraded mode: status record only.' "$task" "$reason")
      ;;
  esac
  enqueue "$task" "error" "$status" "$status" "$key" "$text" >/dev/null
  st_error_sig=$key
  return 0
}

# herdr turn/completion events: the event-based end-of-turn detection that
# replaces every time-based heuristic.
check_agent_state() {  # <task> <status> <rev> <ts>
  local task=$1 status=$2 rev=$3 ts=$4
  local agents pane astate arev aseq acseq key grace age text lf df qf
  agents=$(rm_agent_list_json)
  if [ -z "$agents" ] || [ "$agents" = "[]" ]; then
    note_degraded "$task" "$status" "no-herdr"
    return 0
  fi
  pane=$(rm_resolve_task_pane "$task" 2>/dev/null || true)
  if [ -z "$pane" ]; then
    note_degraded "$task" "$status" "no-pane"
    return 0
  fi
  astate=$(rm_agent_field "$pane" agent_status)
  if [ -z "$astate" ]; then
    note_degraded "$task" "$status" "no-agent:$pane"
    return 0
  fi
  case "$astate" in
    done|idle)
      # The agent stopped: an anomaly only while we still think it is working.
      if [ "$status" != "working" ]; then return 0; fi
      ;;
    working)
      # The agent is busy: an anomaly only while the status says it finished.
      case "$status" in
        completed|blocked|failed) : ;;
        *) return 0 ;;
      esac
      ;;
    *) return 0 ;;
  esac
  arev=$(rm_agent_field "$pane" revision)
  aseq=$(rm_agent_field "$pane" state_change_seq)
  acseq=$(rm_agent_field "$pane" completion_seq)
  # Numeric fields must be valid JSON numbers: a missing herdr field would reach
  # jq's --argjson with a blank value, abort the state write, and make this
  # check fire on every poll (observed as an error-notification storm).
  case "$arev"  in ''|*[!0-9]*) arev=0  ;; esac
  case "$aseq"  in ''|*[!0-9]*) aseq=0  ;; esac
  case "$acseq" in ''|*[!0-9]*) acseq=0 ;; esac
  key="$astate:$arev:$aseq"
  # One notification per herdr event (persisted across restarts).
  if [ -n "$st_agent_key" ] && [ "$st_agent_key" = "$key" ]; then
    return 0
  fi
  # A status write younger than the grace window is a transition in flight: wait
  # for the next poll instead of reporting a disagreement between the sources.
  grace=$(config_secs RM_AGENT_STATE_GRACE_SECS 15)
  age=$(( $(date +%s) - ts ))
  case "$age" in ''|*[!0-9]*) age=0 ;; esac
  if [ "$age" -lt "$grace" ]; then
    return 0
  fi
  if [ "$status" = "working" ]; then
    # Turn boundary without a status write: report the event and whatever the
    # worker left behind, so the manager can act instead of guessing.
    text=$(printf 'Worker "%s" finished its turn (herdr state: %s) but its status is still working (rev %s, %s ago).\nLast message: %s' \
      "$task" "$astate" "$rev" "$(format_age "$age")" "$(file_head "$(rm_task_lastmsg_file "$task")" 3 | head -3)")
    qf=$(file_head "$(rm_task_blocking_question_file "$task")" 5)
    if [ -n "$qf" ]; then
      text=$(printf '%s\nBlocking question: %s' "$text" "$qf")
    fi
    df=$(file_head "$(rm_task_done_report_file "$task")" 5)
    if [ -n "$df" ]; then
      text=$(printf '%s\nDone report: %s' "$text" "$df")
    fi
    text=$(printf '%s\nThe pane is idle: answer/nudge it (rm_answer_worker, rm_send.sh) or treat the report as the result.' "$text")
    enqueue "$task" "turn-ended" "$status" "$status" "agent:$key" "$text" >/dev/null
  else
    text=$(printf 'Worker "%s" is running in herdr again (state: %s) but its status still says %s (rev %s, %s ago) — the semantic status is stale; peek at the pane (rm_peek.sh) before acting on it.' \
      "$task" "$astate" "$status" "$rev" "$(format_age "$age")")
    enqueue "$task" "error" "$status" "$status" "agent:$key" "$text" >/dev/null
  fi
  st_agent_pane=$pane
  st_agent_state=$astate
  st_agent_rev=$arev
  st_agent_seq=$aseq
  st_agent_cseq=$acseq
  st_agent_key=$key
  st_agent_at=$(now_ms)
  return 0
}

# ---------------------------------------------------------------------------
# transition detection
# ---------------------------------------------------------------------------

process_task() {  # <task-id>
  local task=$1
  local status_file fields status message ts rev sig state
  local st_last_seq st_last_sig st_last_status st_notified_sig st_notified_status st_notified_at
  local st_blocked_qsig st_error_sig
  local st_agent_pane st_agent_state st_agent_rev st_agent_seq st_agent_cseq st_agent_key st_agent_at

  status_file=$(rm_task_status_file "$task")
  state=$(task_state_json "$task")

  # Defaults first: a missing/corrupt state file must not leave an unset variable.
  st_last_seq=0
  st_last_sig=""
  st_last_status="unknown"
  st_notified_sig=""
  st_notified_status=""
  st_notified_at=0
  st_blocked_qsig=""
  st_error_sig=""
  st_agent_pane=""
  st_agent_state=""
  st_agent_rev=0
  st_agent_seq=0
  st_agent_cseq=0
  st_agent_key=""
  st_agent_at=0
  if [ "$state" != null ]; then
    # Empty strings must survive the tab-separated read: bash's `read` collapses
    # consecutive IFS delimiters, so empty fields are sentinelled with "~".
    IFS=$'\t' read -r st_last_seq st_last_sig st_last_status st_notified_sig st_notified_status st_notified_at \
      st_blocked_qsig st_error_sig st_agent_key st_agent_pane st_agent_state \
      st_agent_rev st_agent_seq st_agent_cseq st_agent_at < <(
      printf '%s' "$state" | jq -r '[
        (.last_log_seq // 0), (.last_sig // ""), (.last_status // "unknown"),
        (.notified_sig // ""), (.notified_status // ""), (.notified_at // 0),
        (.blocked.question_sig // ""), (.error_sig // ""),
        (.agent.key // ""), (.agent.pane // ""), (.agent.state // ""),
        (.agent.revision // 0), (.agent.state_change_seq // 0),
        (.agent.completion_seq // 0), (.agent.notified_at // 0)
      ] | map(if . == "" then "~" else tostring end) | @tsv'
    ) || true
    local v
    for v in st_last_sig st_notified_sig st_notified_status st_blocked_qsig \
             st_error_sig st_agent_key st_agent_pane st_agent_state; do
      if [ "${!v}" = "~" ]; then printf -v "$v" '%s' ""; fi
    done
    # Numeric fields must be valid JSON numbers for the state write below.
    for v in st_last_seq st_notified_at st_agent_rev st_agent_seq st_agent_cseq st_agent_at; do
      case "${!v}" in
        ''|*[!0-9]*) printf -v "$v" '%s' 0 ;;
      esac
    done
    case "$st_last_status" in '~'|'') st_last_status=unknown ;; esac
  fi

  fields=$(read_status_fields "$task") || fields=""
  IFS=$'\t' read -r status message ts rev <<<"$fields" || true

  if [ -z "$status" ]; then
    # A status record we cannot read is an error, not silence: name it once per
    # distinct content and keep going.
    local errkey errtxt content_hash
    if [ -f "$status_file" ]; then
      content_hash=$(sha1sum "$status_file" 2>/dev/null | cut -c1-16)
      errkey="status-unreadable:${content_hash:-none}"
      errtxt=$(printf 'Worker "%s" has an unreadable status record (state/workers/%s): no usable status= line.\n\nFirst lines:\n%s\n\nUse rm_check_worker or rm_peek.sh to inspect the worker.' \
        "$task" "$(basename "$status_file")" "$(file_head "$status_file" 5)")
    else
      errkey="status-missing"
      errtxt=$(printf 'Worker "%s" has no status record; its semantic status (blocked/completed/failed) is unknown.' "$task")
    fi
    if [ "$st_error_sig" != "$errkey" ]; then
      enqueue "$task" "error" "unknown" "unknown" "$errkey" "$errtxt" >/dev/null
      st_error_sig=$errkey
    fi
    state_write "$task"
    return 0
  fi
  sig=$(status_sig "$status" "$message" "$ts" "$rev")

  local log_file log_count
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
        notify_transition "$task" "$prev" "$entry_status" "$entry_message" "$entry_sig"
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
    if [ -n "$st_last_sig" ] && [ "$st_notified_sig" != "$sig" ] \
       && should_notify "$st_last_status" "$status"; then
      notify_transition "$task" "$st_last_status" "$status" "$message" "$sig"
    fi
    st_last_sig="$sig"
    st_last_status="$status"
  fi

  # Liveness: herdr's event (turn finished / agent running again / degraded).
  check_agent_state "$task" "$status" "$rev" "$ts"

  state_write "$task"
}

# Persist the poller cursor, dedupe keys and agent-state cursor for a task.
state_write() {  # <task-id>
  local task=$1
  local state new_state
  state=$(task_state_json "$task")
  new_state=$(jq -cn \
    --argjson last_log_seq "$st_last_seq" \
    --arg last_sig "$st_last_sig" --arg last_status "$st_last_status" \
    --arg notified_sig "$st_notified_sig" --arg notified_status "$st_notified_status" \
    --argjson notified_at "$st_notified_at" \
    --arg blocked_qsig "$st_blocked_qsig" --arg error_sig "$st_error_sig" \
    --arg agent_pane "$st_agent_pane" --arg agent_state "$st_agent_state" \
    --argjson agent_rev "$st_agent_rev" --argjson agent_seq "$st_agent_seq" \
    --argjson agent_cseq "$st_agent_cseq" --arg agent_key "$st_agent_key" \
    --argjson agent_at "$st_agent_at" \
    '{last_log_seq:$last_log_seq, last_sig:$last_sig, last_status:$last_status,
      notified_sig:$notified_sig, notified_status:$notified_status, notified_at:$notified_at,
      blocked:{question_sig:$blocked_qsig}, error_sig:$error_sig,
      agent:{pane:$agent_pane, state:$agent_state, revision:$agent_rev,
             state_change_seq:$agent_seq, completion_seq:$agent_cseq,
             key:$agent_key, notified_at:$agent_at}}')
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
      # empty strings collapse in a tab-separated `read` (IFS treats tab as
      # whitespace), so encode them as a sentinel and decode after the read.
      ((.last_notified_sig // "") | if . == "" then "-" else . end),
      ((.last_notified_at // 0) | if type == "number" then . else (tonumber? // 0) end)
    ] | @tsv'
  ) || true
  if [ "$done" = "true" ]; then return 0; fi
  # decode the sentinel and normalise numerics (a missing/blank field must never
  # reach jq's --argjson, which aborts the whole poll)
  [ "$last_notified_sig" = "-" ] && last_notified_sig=""
  case "${last_notified_at:-}" in
    ''|*[!0-9]*) last_notified_at=0 ;;
  esac
  case "${timed_out_at:-}" in
    ''|*[!0-9]*) timed_out_at=0 ;;
  esac
  case "${created_at:-}" in
    ''|*[!0-9]*) created_at=0 ;;
  esac
  case "${timeout_ms:-}" in
    ''|*[!0-9]*) timeout_ms=300000 ;;
  esac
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
  elif [ "$status" != "$target" ]; then
    # A watch may target a herdr agent state (done/idle/working/blocked/unknown):
    # herdr is the liveness authority, so a worker that never writes a status
    # still fires its watch.
    case "$target" in
      done|idle|working|blocked|unknown)
        local pane astate arev aseq akey
        pane=$(rm_resolve_task_pane "$task" 2>/dev/null || true)
        if [ -n "$pane" ]; then
          astate=$(rm_agent_field "$pane" agent_status)
          if [ -n "$astate" ] && [ "$astate" = "$target" ]; then
            arev=$(rm_agent_field "$pane" revision)
            aseq=$(rm_agent_field "$pane" state_change_seq)
            akey="agent:$target:$arev:$aseq"
            if [ "$akey" != "$last_notified_sig" ]; then
              enqueue "$task" "watch" "$status" "$target" "$akey" \
                "$(printf 'Worker "%s" reached herdr agent state "%s" (our status: %s, rev %s).\nThe worker did not report this itself; peek at the pane or read its last message.' \
                  "$task" "$target" "$status" "$rev")" >/dev/null
              last_notified_sig="$akey"
              last_notified_at="$now"
              if [ "$rearm" = "true" ]; then
                created_at="$now"
              else
                done="true"
              fi
            fi
          fi
        fi
        ;;
    esac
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
    && mv -f "$tmp" "$wf" && return 0
  rm -f "$tmp"
  return 1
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

  # One herdr agent list per poll (cached in this shell): the liveness signal
  # for every task.
  rm_agent_list_json >/dev/null 2>&1 || true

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
      "\(.id)\t\(.task_id)\t\(.kind)\t\(.prev_status)->\(.status)\t\(.text | split("\n")[0])"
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
  local state pane astate
  state=$(task_state_json "$task")
  printf 'state: '
  printf '%s\n' "$state"
  printf 'watch: '
  if [ -s "$(rm_notify_watch_file "$task")" ]; then cat "$(rm_notify_watch_file "$task")"; else printf 'none\n'; fi
  printf 'lock: '
  local lock_fd
  if exec {lock_fd}>"$RM_NOTIFY_LOCK"; then
    if flock -n "$lock_fd"; then printf 'free (%s)\n' "$RM_NOTIFY_LOCK"; else printf 'HELD (%s)\n' "$RM_NOTIFY_LOCK"; fi
    exec {lock_fd}>&-
  else
    printf 'unavailable (%s)\n' "$RM_NOTIFY_LOCK"
  fi
  printf 'knob: RM_AGENT_STATE_GRACE_SECS=%ss\n' "$(config_secs RM_AGENT_STATE_GRACE_SECS 15)"
  printf 'pane: '
  pane=$(rm_resolve_task_pane "$task" 2>/dev/null || true)
  if [ -n "$pane" ]; then
    printf '%s\n' "$pane"
  else
    printf 'none (degraded: no pane)\n'
  fi
  printf 'herdr: '
  printf '%s\n' "$("$SCRIPT_DIR/rm-agent-state.sh" "$task" --json 2>&1 || true)"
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
