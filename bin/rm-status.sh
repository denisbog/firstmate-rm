#!/usr/bin/env bash
# rm-status.sh - Read/write status files for worker agents.
#
# Usage:
#   rm-status.sh write <task-id> <status> [message...]
#   rm-status.sh read <task-id>
#   rm-status.sh field <task-id> <field>
#   rm-status.sh write-lastmsg <task-id> <text>
#   rm-status.sh read-lastmsg <task-id>
#   rm-status.sh write-blocking-question <task-id> <text>
#   rm-status.sh read-blocking-question <task-id>
#   rm-status.sh write-blocking-answer <task-id> <text>
#   rm-status.sh read-blocking-answer <task-id>
#   rm-status.sh clear-blocking <task-id>
#   rm-status.sh write-done-report <task-id> <text>
#   rm-status.sh read-done-report <task-id>
#   rm-status.sh write-pr-info <task-id> <url> [description...]
#   rm-status.sh read-pr-url <task-id>
#   rm-status.sh list [<status>]
#   rm-status.sh view [--json]               Dashboard: semantic status/rev, last write age, live herdr state, watch, delivery facts
#   rm-status.sh cleanup <task-id>

set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/rm-lib.sh
. "$SCRIPT_DIR/rm-lib.sh"

usage() {
  echo "Usage: $0 <command> [args...]"
  echo ""
  echo "Commands:"
  echo "  write <task-id> <status> [message...]   Write status (overwrites)"
  echo "  read <task-id>                           Read current status"
  echo "  field <task-id> <field>                  Read a specific field from status"
  echo "  write-lastmsg <task-id> <text>           Write last message"
  echo "  read-lastmsg <task-id>                   Read last message"
  echo "  write-blocking-question <task-id> <text> Write blocking question"
  echo "  read-blocking-question <task-id>         Read blocking question"
  echo "  write-blocking-answer <task-id> <text>   Write blocking answer"
  echo "  read-blocking-answer <task-id>           Read blocking answer"
  echo "  clear-blocking <task-id>                 Clear blocking state"
  echo "  write-done-report <task-id> <text>       Write done report"
  echo "  read-done-report <task-id>               Read done report"
  echo "  write-pr-info <task-id> <url> [desc]     Write PR info"
  echo "  read-pr-url <task-id>                    Read PR URL"
  echo "  list [<status>]                          List tasks (optionally filtered by status)"
  echo "  view [--json]                            Dashboard: status/rev, last write age, herdr agent state, watch, queued/outbound delivery"
  echo "  cleanup <task-id>                        Remove all state for a task"
}


# --- view: per-task semantics (status) + liveness (herdr) + delivery facts ---
rm_view_epoch_to_hm() {  # <epoch-seconds> -> HH:MM:SS (local)
  local ts=$1
  case "$ts" in
    ''|*[!0-9]*) printf '-' ;;
    *) date -d "@$ts" +%H:%M:%S 2>/dev/null || printf '%s' "$ts" ;;
  esac
}

rm_view_age() {  # <epoch-seconds> -> human age
  local ts=$1 now age
  case "$ts" in
    ''|*[!0-9]*) printf '-'; return 0 ;;
  esac
  now=$(date +%s)
  age=$((now - ts))
  [ "$age" -lt 0 ] && age=0
  if [ "$age" -lt 60 ]; then printf '%ss' "$age"
  elif [ "$age" -lt 3600 ]; then printf '%sm' "$((age / 60))"
  elif [ "$age" -lt 86400 ]; then printf '%sh' "$((age / 3600))"
  else printf '%sd' "$((age / 86400))"
  fi
}

# Fold a task's outbox journal into one human summary of the last message.
rm_view_outbound() {  # <task-id>
  local task=$1 file
  file=$(rm_task_outbox_file "$task")
  [ -s "$file" ] || { printf -- '-'; return 0; }
  jq -rs '
    (map(select(.event == "sent" or .event == "failed")) | last) as $last
    | if $last == null then "-"
      else
        (map(select(.event == "consumed" and .id == $last.id)) | length) as $consumed
        | [
            ($last.event + ":" + ($last.status // "?")),
            (if $last.event == "sent" then (if $consumed > 0 then "consumed" else "NOT-consumed" end) else "undelivered" end),
            ("ts=" + (($last.ts // 0) | tostring)),
            ("id=" + ($last.id // "?"))
          ] | join(" ")
      end
  ' "$file" 2>/dev/null || printf 'journal-unreadable'
}

# Fold the worker's inbound journal to show whether it saw the last message.
rm_view_inbound_last() {  # <task-id>
  local task=$1 file
  file=$(rm_task_inbound_file "$task")
  [ -s "$file" ] || { printf -- '-'; return 0; }
  jq -rs '(last) | if . == null then "-" else ((.ts // 0) | tostring) end' "$file" 2>/dev/null || printf '-'
}

cmd_view() {
  local json=0
  [ "${1:-}" = "--json" ] && json=1
  local tasks task
  tasks=$(rm_list_tasks)
  if [ -z "$tasks" ]; then
    [ "$json" -eq 1 ] && printf '{}\n' || echo "No workers found."
    return 0
  fi

  local acked_map="{}"
  [ -s "$RM_NOTIFY_ACKS" ] && acked_map=$(jq -s 'map({key: .id, value: true}) | from_entries' "$RM_NOTIFY_ACKS" 2>/dev/null || printf '{}')

  # One herdr agent list for all tasks (liveness), not one CLI call per task.
  local agents_json="[]"
  agents_json=$("$SCRIPT_DIR/rm-agent-state.sh" --list --json 2>/dev/null || printf '[]')

  if [ "$json" -eq 0 ]; then
    printf '%-22s %-10s %-4s %-5s %-9s %-16s %s\n' TASK STATUS REV LAST HERDR WATCH DELIVERY
  fi

  while IFS= read -r task; do
    [ -n "$task" ] || continue
    local status message ts rev watch pending outbound inbound
    local log_file last_ts herdr_state herdr_pane herdr_rev herdr_seq liveness delivery
    status=$(rm_status_field "$task" status 2>/dev/null || printf 'unknown')
    message=$(rm_status_field "$task" message 2>/dev/null || printf '')
    ts=$(rm_status_field "$task" ts 2>/dev/null || printf '0')
    rev=$(rm_status_field "$task" rev 2>/dev/null || printf '0')
    # Defaults for an unreadable status record (the grep pipeline hides failures).
    [ -n "$status" ] || status="unknown"
    case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
    case "$rev" in ''|*[!0-9]*) rev=0 ;; esac
    # LAST: age of the newest status write (the status-log entry the poller uses).
    last_ts=$ts
    log_file=$(rm_task_statuslog_file "$task")
    if [ -s "$log_file" ]; then
      local logged_ts
      logged_ts=$(tail -n 1 "$log_file" 2>/dev/null | jq -r '.ts // empty' 2>/dev/null || true)
      case "$logged_ts" in
        ''|*[!0-9]*) : ;;
        *) last_ts=$logged_ts ;;
      esac
    fi
    # HERDR: the live agent state for the task's pane (liveness authority).
    herdr_state=""
    herdr_pane=$(rm_resolve_task_pane "$task" 2>/dev/null || true)
    herdr_rev=0
    herdr_seq=0
    if [ -z "$herdr_pane" ]; then
      liveness="degraded: no pane"
    elif [ "$agents_json" = "[]" ] || [ -z "$agents_json" ]; then
      liveness="degraded: no herdr"
    else
      IFS=$'\t' read -r herdr_state herdr_rev herdr_seq < <(
        printf '%s' "$agents_json" | jq -r --arg p "$herdr_pane" '
          map(select(.pane == $p)) | (.[0] // {}) |
          [(.agent_status // ""), (.revision // 0), (.state_change_seq // 0)] | @tsv' 2>/dev/null
      ) || true
      case "$herdr_state" in
        ''|'~') herdr_state="?"; liveness="degraded: no agent" ;;
        *) liveness="herdr" ;;
      esac
    fi
    [ -n "$herdr_state" ] || herdr_state="-"
    pending=0
    if [ -s "$RM_NOTIFY_QUEUE" ]; then
      pending=$(jq -r --argjson acked "$acked_map" --arg t "$task" \
        'select(.task_id == $t and $acked[.id] != true) | .id' "$RM_NOTIFY_QUEUE" 2>/dev/null | wc -l | tr -d ' ')
    fi
    watch="-"
    local wf
    wf=$(rm_notify_watch_file "$task")
    if [ -s "$wf" ]; then
      local wt wc_at wdone
      IFS=$'\t' read -r wt wc_at wdone < <(jq -r '[(.target // "?"), (.created_at // 0), ((.done // false) | tostring)] | @tsv' "$wf" 2>/dev/null) || true
      [ "$wdone" = "true" ] || watch="$wt ($(rm_view_age "$((wc_at / 1000))"))"
    fi
    outbound=$(rm_view_outbound "$task")
    inbound=$(rm_view_inbound_last "$task")
    # DELIVERY carries delivery facts only: notifications still queued for this
    # task (not acked yet) and the last outbound message state.
    delivery=""
    [ "$pending" -gt 0 ] && delivery="queued=$pending"
    if [ -n "$outbound" ] && [ "$outbound" != "-" ]; then
      delivery="${delivery:+$delivery }out:$outbound"
    fi
    [ -n "$delivery" ] || delivery="-"

    if [ "$json" -eq 1 ]; then
      jq -cn --arg task "$task" --arg status "$status" --arg message "$message" \
        --argjson last_write_ts "$last_ts" \
        --argjson ts "${ts:-0}" --argjson rev "${rev:-0}" \
        --arg herdr_state "$herdr_state" --arg herdr_pane "$herdr_pane" \
        --argjson herdr_rev "${herdr_rev:-0}" --argjson herdr_seq "${herdr_seq:-0}" \
        --arg liveness "$liveness" \
        --argjson pending "$pending" --arg watch "$watch" --arg outbound "$outbound" \
        --arg inbound "$inbound" \
        '{task_id:$task, status:$status, message:$message, ts:$ts, rev:$rev,
          last_write_ts:$last_write_ts,
          herdr_state:$herdr_state, herdr_pane:(if $herdr_pane == "" then null else $herdr_pane end),
          herdr_revision:$herdr_rev, herdr_state_change_seq:$herdr_seq,
          liveness:$liveness, pending_notifications:$pending,
          watch:(if $watch == "-" then null else $watch end),
          outbound:$outbound, worker_inbound_last_ts:$inbound}'
    else
      printf '%-22s %-10s %-4s %-5s %-9s %-16s %s\n' \
        "$task" "$status" "$rev" "$(rm_view_age "$last_ts")" "$herdr_state" "$watch" "$delivery"
    fi
  done <<<"$tasks"

  if [ "$json" -eq 0 ]; then
    local pend
    pend=$("$SCRIPT_DIR/rm-notify.sh" pending 2>/dev/null || true)
    if [ -n "$pend" ]; then
      echo ""
      echo "Pending notifications (not yet delivered to the manager):"
      printf '%s\n' "$pend" | sed 's/^/  /'
    fi
  fi
}

case "${1:-help}" in
  write)
    [ $# -ge 3 ] || { usage >&2; exit 2; }
    shift 1
    rm_status_write "$@"
    ;;
  read)
    [ $# -ge 2 ] || { usage >&2; exit 2; }
    rm_status_read "$2"
    ;;
  field)
    [ $# -ge 3 ] || { usage >&2; exit 2; }
    rm_status_field "$2" "$3" || exit 1
    ;;
  write-lastmsg)
    [ $# -ge 3 ] || { usage >&2; exit 2; }
    shift 1
    rm_write_last_message "$@"
    ;;
  read-lastmsg)
    [ $# -ge 2 ] || { usage >&2; exit 2; }
    rm_read_last_message "$2"
    ;;
  write-blocking-question)
    [ $# -ge 3 ] || { usage >&2; exit 2; }
    shift 1
    rm_write_blocking_question "$@"
    ;;
  read-blocking-question)
    [ $# -ge 2 ] || { usage >&2; exit 2; }
    rm_read_blocking_question "$2"
    ;;
  write-blocking-answer)
    [ $# -ge 3 ] || { usage >&2; exit 2; }
    shift 1
    rm_write_blocking_answer "$@"
    ;;
  read-blocking-answer)
    [ $# -ge 2 ] || { usage >&2; exit 2; }
    rm_read_blocking_answer "$2" || exit 1
    ;;
  clear-blocking)
    [ $# -ge 2 ] || { usage >&2; exit 2; }
    rm_clear_blocking "$2"
    ;;
  write-done-report)
    [ $# -ge 3 ] || { usage >&2; exit 2; }
    shift 1
    rm_write_done_report "$@"
    ;;
  read-done-report)
    [ $# -ge 2 ] || { usage >&2; exit 2; }
    rm_read_done_report "$2"
    ;;
  write-pr-info)
    [ $# -ge 3 ] || { usage >&2; exit 2; }
    rm_write_pr_info "$2" "$3" "${4:-}"
    ;;
  read-pr-url)
    [ $# -ge 2 ] || { usage >&2; exit 2; }
    rm_read_pr_url "$2" || exit 1
    ;;
  list)
    if [ $# -ge 2 ]; then
      rm_tasks_by_status "$2"
    else
      rm_list_tasks
    fi
    ;;
  view)
    shift || true
    cmd_view "$@"
    ;;
  # wait-for is intentionally absent. Use the extension's async polling
  # (rm-watch.ts) instead of blocking the agent. The extension registers a
  # watch via the status poll loop and notifies you when the target status
  # is reached — non-blocking.
  cleanup)
    [ $# -ge 2 ] || { usage >&2; exit 2; }
    rm_cleanup_task "$2"
    ;;
  help|--help|-h)
    usage
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
