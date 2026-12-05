#!/usr/bin/env bash
# rm-lib.sh - shared library for firstmate-rm (remote-manager).
#
# Sourced by every rm-*.sh script. Provides:
#   - Status file management (read/write/append)
#   - Identity token generation for main/spawned agents
#   - Logging helpers
#   - Path resolution

RM_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RM_ROOT="${RM_ROOT_OVERRIDE:-$(cd "$RM_SCRIPT_DIR/.." && pwd)}"
RM_HOME="${RM_HOME:-${RM_ROOT_OVERRIDE:-$RM_ROOT}}"
RM_STATE="${RM_STATE_OVERRIDE:-$RM_HOME/state}"
RM_DATA="${RM_DATA_OVERRIDE:-$RM_HOME/data}"
RM_PROJECTS="${RM_PROJECTS_OVERRIDE:-$RM_HOME/projects}"

# Identity: each home gets a machine-local id so spawned agents can identify
# their parent. Written once; live for the life of the home.
RM_IDENTITY_FILE="$RM_STATE/.rm-identity"

# Status directories
RM_STATUS_DIR="$RM_STATE/workers"

# Status file paths
rm_task_status_file() {  # <task-id>
  printf '%s/%s.status' "$RM_STATUS_DIR" "$1"
}

rm_task_lock_file() {  # <task-id>
  printf '%s/%s.lock' "$RM_STATUS_DIR" "$1"
}

rm_task_lastmsg_file() {  # <task-id>
  printf '%s/%s.lastmsg' "$RM_STATUS_DIR" "$1"
}

# Pane id the worker was spawned into. Written by rm-spawn.sh; for older tasks
# it is resolved from the herdr meta file or the delivery journal.
rm_task_pane_file() {  # <task-id>
  printf '%s/%s.pane' "$RM_STATUS_DIR" "$1"
}
rm_task_blocking_question_file() {  # <task-id>
  printf '%s/%s.blocking-question' "$RM_STATUS_DIR" "$1"
}

rm_task_blocking_answer_file() {  # <task-id>
  printf '%s/%s.blocking-answer' "$RM_STATUS_DIR" "$1"
}

rm_task_done_report_file() {  # <task-id>
  printf '%s/%s.done-report' "$RM_STATUS_DIR" "$1"
}

# Append-only status transition log consumed by the notification poller.
rm_task_statuslog_file() {  # <task-id>
  printf '%s/%s.statuslog' "$RM_STATUS_DIR" "$1"
}

# Outbound (manager -> worker) delivery journal. Append-only JSONL events:
#   {"id":..,"event":"sent","status":"verified|unverified|failed",...}
#   {"id":..,"event":"consumed","ts":..}   (written by the worker extension)
rm_task_outbox_file() {  # <task-id>
  printf '%s/%s.outbox' "$RM_STATUS_DIR" "$1"
}

# Inbound journal written by the worker extension when pi receives user input
# (including messages typed into the pane by the manager).
rm_task_inbound_file() {  # <task-id>
  printf '%s/%s.inbound' "$RM_STATUS_DIR" "$1"
}

# --- Identity ---

rm_ensure_identity() {
  mkdir -p "$RM_STATE" "$RM_STATUS_DIR"
  if [ ! -f "$RM_IDENTITY_FILE" ]; then
    local id
    id=$(dd if=/dev/urandom bs=16 count=1 2>/dev/null \
      | base64 \
      | tr '+/' '-_' \
      | tr -d '=\r\n') || id="rm-$$-$(date +%s)"
    printf '%s\n' "$id" > "$RM_IDENTITY_FILE"
  fi
  head -1 "$RM_IDENTITY_FILE"
}

rm_main_identity() {
  rm_ensure_identity
}

rm_worker_identity() {  # <task-id>
  local task_id=$1
  printf 'worker-%s' "$task_id"
}

# --- Status file reading/writing ---

# rm_status_rev <task-id> -> current revision number (0 if none)
rm_status_rev() {
  local task=$1 file rev
  file=$(rm_task_status_file "$task")
  [ -f "$file" ] || { printf '0'; return 0; }
  rev=$(grep '^rev=' "$file" 2>/dev/null | head -1 | cut -d= -f2- || true)
  case "$rev" in
    ''|*[!0-9]*) printf '0' ;;
    *) printf '%s' "$rev" ;;
  esac
}

# rm_status_write <task-id> <status> [message...]
# Atomically writes the status (tmp file + rename) and appends an entry to the
# task's append-only status log (state/workers/<task>.statuslog). The manager's
# notification poller consumes the log, so two writes inside one poll interval
# are never collapsed and a lost poll cannot lose a transition.
rm_status_write() {
  local task=$1 status=$2
  shift 2
  local file statuslog rev ts tmp msg
  file=$(rm_task_status_file "$task")
  mkdir -p "$(dirname "$file")"
  statuslog=$(rm_task_statuslog_file "$task")
  msg="$*"
  rev=$(rm_status_rev "$task")
  rev=$((rev + 1))
  ts=$(date +%s)
  tmp=$(mktemp "$file.XXXXXX") || return 1
{
  printf 'status=%s\n' "$status"
  if [ $# -gt 0 ]; then
    printf 'message=%s\n' "$msg"
  fi
  printf 'ts=%s\n' "$ts"
  printf 'rev=%s\n' "$rev"
  printf 'worker_id=%s\n' "$(rm_worker_identity "$task")"
} > "$tmp" || { rm -f "$tmp"; return 1; }
mv -f "$tmp" "$file"
# Append-only transition log (single line, atomic for pipes/files under 4k).
if command -v jq >/dev/null 2>&1; then
  jq -cn --arg task "$task" --arg status "$status" --arg message "$msg" \
    --argjson ts "$ts" --argjson rev "$rev" \
    '{task_id:$task, status:$status, message:$message, ts:$ts, rev:$rev}' >> "$statuslog" 2>/dev/null || \
    rm_log_error "failed to append status log for $task (status=$status)"
fi
if [ $# -gt 0 ]; then
  rm_log "status: $task -> $status ($*) [rev $rev]"
else
  rm_log "status: $task -> $status [rev $rev]"
fi
}

# rm_status_append <task-id> <key>=<value>...
# Appends to the status file (for logs/events).
rm_status_append() {
  local task=$1
  shift
  local file
  file=$(rm_task_status_file "$task")
  mkdir -p "$(dirname "$file")"
  {
    printf 'ts=%s\n' "$(date +%s)"
    for line in "$@"; do
      printf '%s\n' "$line"
    done
  } >> "$file"
}

# rm_status_read <task-id> -> reads the status
rm_status_read() {
  local task=$1 file
  file=$(rm_task_status_file "$task")
  if [ ! -f "$file" ]; then
    printf 'unknown'
    return 1
  fi
  grep '^status=' "$file" 2>/dev/null | head -1 | cut -d= -f2- || printf 'unknown'
}

# rm_status_field <task-id> <field>
rm_status_field() {
  local task=$1 field=$2 file
  file=$(rm_task_status_file "$task")
  [ -f "$file" ] || return 1
  grep "^${field}=" "$file" 2>/dev/null | head -1 | cut -d= -f2-
}

# --- Last message ---

rm_write_last_message() {  # <task-id> <text>
  local task=$1 text=$2 file
  file=$(rm_task_lastmsg_file "$task")
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "$text" > "$file"
}

rm_read_last_message() {  # <task-id>
  local task=$1 file
  file=$(rm_task_lastmsg_file "$task")
  [ -f "$file" ] && cat "$file" || printf '(no message)'
}

# --- Blocking question/answer ---

rm_write_blocking_question() {  # <task-id> <question-text>
  local task=$1 question=$2 file
  file=$(rm_task_blocking_question_file "$task")
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "$question" > "$file"
}

rm_read_blocking_question() {  # <task-id>
  local task=$1 file
  file=$(rm_task_blocking_question_file "$task")
  [ -f "$file" ] && cat "$file" || printf '(no question)'
}

rm_write_blocking_answer() {  # <task-id> <answer-text>
  local task=$1 answer=$2 file
  file=$(rm_task_blocking_answer_file "$task")
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "$answer" > "$file"
  # Signal that answer is ready by writing status
  rm_status_append "$task" "event=answer_provided"
}

rm_read_blocking_answer() {  # <task-id>
  local task=$1 file
  file=$(rm_task_blocking_answer_file "$task")
  [ -f "$file" ] && cat "$file" || return 1
}

rm_clear_blocking() {
  local task=$1
  rm -f "$(rm_task_blocking_question_file "$task")" "$(rm_task_blocking_answer_file "$task")"
}

# --- Done report ---

rm_write_done_report() {  # <task-id> <report-text>
  local task=$1 report=$2 file
  file=$(rm_task_done_report_file "$task")
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "$report" > "$file"
}

rm_read_done_report() {  # <task-id>
  local task=$1 file
  file=$(rm_task_done_report_file "$task")
  [ -f "$file" ] && cat "$file" || printf '(no report)'
}

# --- PR info ---

# --- Cleanup ---

rm_cleanup_task() {  # <task-id>
  local task=$1
  rm -f "$(rm_task_status_file "$task")"
  rm -f "$(rm_task_lastmsg_file "$task")"
  rm -f "$(rm_task_blocking_question_file "$task")"
  rm -f "$(rm_task_blocking_answer_file "$task")"
  rm -f "$(rm_task_done_report_file "$task")"
  rm -f "$(rm_task_lock_file "$task")"
  rm -f "$(rm_task_statuslog_file "$task")"
  rm -f "$(rm_task_outbox_file "$task")"
  rm -f "$(rm_task_inbound_file "$task")"
  rm -f "$(rm_task_pane_file "$task")"
  rm -f "$RM_STATUS_DIR/$task.session"
  rm -rf "$RM_DATA/$task"
  rm_notify_clear_task "$task"
  rm_log "cleanup: removed all state for task $task"
}

# Drop all notification state for a task: poller cursor, watch, and any queue /
# ack entries that belong to it. Safe to call when nothing exists.
rm_notify_clear_task() {  # <task-id>
  local task=$1 file lock_fd out
  rm_notify_ensure_dirs
  rm -f "$(rm_notify_task_state_file "$task")" "$(rm_notify_watch_file "$task")"
  command -v jq >/dev/null 2>&1 || return 0
  exec {lock_fd}>"$RM_NOTIFY_LOCK" || return 0
  flock "$lock_fd" 2>/dev/null || true
  for file in "$RM_NOTIFY_QUEUE" "$RM_NOTIFY_ACKS"; do
    [ -f "$file" ] || continue
    out=$(mktemp "$file.XXXXXX") || continue
    if jq -c --arg t "$task" 'select(.task_id != $t)' "$file" > "$out" 2>/dev/null; then
      mv -f "$out" "$file"
    else
      rm -f "$out"
    fi
  done
  exec {lock_fd}>&-
  return 0
}

# --- All known tasks ---

rm_list_tasks() {
  local status_dir=$RM_STATUS_DIR
  [ -d "$status_dir" ] || return 0
  for f in "$status_dir"/*.status; do
    [ -f "$f" ] || continue
    basename "$f" .status
  done
}

rm_tasks_by_status() {  # <status>
  local want=$1 task actual
  rm_list_tasks | while IFS= read -r task; do
    actual=$(rm_status_read "$task" 2>/dev/null || true)
    [ "$actual" = "$want" ] && printf '%s\n' "$task"
  done
}

# --- Lock ---

rm_lock_acquire() {  # <task-id> -> fd
  local task=$1 file lock_fd
  file=$(rm_task_lock_file "$task")
  mkdir -p "$(dirname "$file")"
  exec {lock_fd}>"$file" || return 1
  if ! flock -n "$lock_fd"; then
    exec {lock_fd}>&-
    return 1
  fi
  printf '%s' "$lock_fd"
}

rm_lock_release() {  # <fd>
  local fd=$1
  exec {fd}>&-
}

rm_wait_lock() {  # <task-id>
  local task=$1 file lock_fd
  file=$(rm_task_lock_file "$task")
  mkdir -p "$(dirname "$file")"
  exec {lock_fd}>"$file" || return 1
  flock "$lock_fd"
  printf '%s' "$lock_fd"
}

# --- Logging ---

rm_log() {
  printf '[rm] %s\n' "$*" >&2
}

rm_log_info() {
  printf '[rm] INFO: %s\n' "$*"
}

rm_log_error() {
  printf '[rm] ERROR: %s\n' "$*" >&2
}

# --- Herdr helpers ---

rm_herdr_session() {
  printf '%s' "${HERDR_SESSION:-default}"
}

# The herdr binary is injectable (RM_HERDR_BIN) so tests can simulate agents.
rm_herdr_bin() {
  printf '%s' "${RM_HERDR_BIN:-herdr}"
}

rm_herdr_cli() {
  local session bin
  session=$(rm_herdr_session)
  bin=$(rm_herdr_bin)
  HERDR_SESSION="$session" "$bin" "$@" --session "$session"
}

# Live herdr agent list, cached for the current shell (one CLI call per poll).
# Prints a JSON array of agent objects ([] when herdr is unavailable).
rm_agent_list_json() {
  if [ -n "${RM_AGENT_LIST_CACHE+x}" ]; then
    printf '%s' "$RM_AGENT_LIST_CACHE"
    return 0
  fi
  local bin out
  bin=$(rm_herdr_bin)
  RM_AGENT_LIST_CACHE='[]'
  if command -v "$bin" >/dev/null 2>&1; then
    out=$(rm_herdr_cli agent list 2>/dev/null) || out=""
    if [ -n "$out" ]; then
      RM_AGENT_LIST_CACHE=$(printf '%s' "$out" | jq -c '.result.agents // []' 2>/dev/null || printf '[]')
    fi
  fi
  printf '%s' "$RM_AGENT_LIST_CACHE"
}

# Field of the agent running in a pane ("" when unknown). Reads the cached list.
rm_agent_field() {  # <pane> <field>
  local pane=$1 field=$2 agents
  agents=$(rm_agent_list_json)
  [ -n "$agents" ] && [ "$agents" != "[]" ] || { printf ''; return 0; }
  printf '%s' "$agents" | jq -r --arg p "$pane" --arg f "$field" \
    'map(select(.pane_id == $p)) | (.[0][$f] // "")' 2>/dev/null || printf ''
}

# Pane id of a task: the spawn-written .pane file, else the herdr meta file,
# else the pane named in the most recent delivery-journal event.
rm_resolve_task_pane() {  # <task-id>
  local task=$1 pane="" outbox
  pane=$(cat "$(rm_task_pane_file "$task")" 2>/dev/null || true)
  pane=$(printf '%s' "$pane" | head -1 | tr -d '[:space:]')
  if [ -z "$pane" ]; then
    pane=$(rm_read_herdr_meta_field "$task" pane_id 2>/dev/null || true)
  fi
  if [ -z "$pane" ]; then
    outbox=$(rm_task_outbox_file "$task")
    if [ -s "$outbox" ] && command -v jq >/dev/null 2>&1; then
      pane=$(jq -r 'select(.pane != null) | .pane' "$outbox" 2>/dev/null | tail -1)
    fi
  fi
  [ -n "$pane" ] || return 1
  printf '%s' "$pane"
}

rm_herdr_workspace_label() {  # <task-id>
  printf 'rm-%s' "$1"
}

rm_herdr_tab_label() {  # <task-id>
  printf 'fm-%s' "$1"
}

# Herdr workspace metadata directory (shared across all scripts)
RM_HERDR_META_DIR="$RM_STATE/herdr"

# Write herdr task meta for later cleanup
rm_write_herdr_meta() {  # <task-id> <session> <workspace> <tab> <pane> <worktree>
  local task=$1 session=$2 workspace=$3 tab=$4 pane=$5 worktree=$6
  mkdir -p "$RM_HERDR_META_DIR"
  {
    printf 'task_id=%s\n' "$task"
    printf 'session=%s\n' "$session"
    printf 'workspace_id=%s\n' "$workspace"
    printf 'tab_id=%s\n' "$tab"
    printf 'pane_id=%s\n' "$pane"
    printf 'worktree=%s\n' "$worktree"
    printf 'ts=%s\n' "$(date +%s)"
  } > "$RM_HERDR_META_DIR/$task.meta"
}

rm_read_herdr_meta_field() {  # <task-id> <field>
  local task=$1 field=$2 meta
  meta="$RM_HERDR_META_DIR/$task.meta"
  [ -f "$meta" ] || return 1
  grep "^${field}=" "$meta" | head -1 | cut -d= -f2-
}

# --- Project directory resolution ---

# rm_resolve_project_dir <name-or-path>
# When the argument is an absolute path or a path with a slash, use it as-is.
# When it is a bare name (no slash), treat it as a project name under ./projects/.
# Creates the projects directory if needed.
rm_resolve_project_dir() {
  local input=$1 resolved
  case "$input" in
    /*|*/*)
      resolved=$(CDPATH='' cd -- "$input" 2>/dev/null && pwd -P 2>/dev/null || echo "$input")
      ;;
    *)
      mkdir -p "$RM_PROJECTS"
      resolved="$RM_PROJECTS/$input"
      ;;
  esac
  printf '%s\n' "$resolved"
}

# rm_git_ensure <project-name-or-path> [git-url]
# Ensure a git repo exists at the resolved path.
# If it doesn't exist and git-url is provided, clone it.
rm_git_ensure() {
  local input=$1 git_url=${2:-} dir
  dir=$(rm_resolve_project_dir "$input")
  if [ -d "$dir/.git" ]; then
    rm_log "using existing project at $dir"
    printf '%s\n' "$dir"
    return 0
  fi
  if [ -d "$dir" ]; then
    rm_log_error "$dir exists but is not a git repository"
    return 1
  fi
  if [ -n "$git_url" ]; then
    rm_log "cloning $git_url into $dir..."
    mkdir -p "$RM_PROJECTS"
    git clone "$git_url" "$dir" 2>/dev/null || {
      rm_log_error "failed to clone $git_url"
      return 1
    }
    printf '%s\n' "$dir"
    return 0
  fi
  rm_log_error "$dir does not exist and no git-url provided"
  return 1
}

# --- git project detection ---

rm_git_root() {  # <dir>
  git -C "$1" rev-parse --show-toplevel 2>/dev/null || true
}

rm_current_branch() {  # <dir>
  local dir=$1 branch
  branch=$(git -C "$dir" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
  # HEAD means no commits yet — fall back to 'main'
  if [ "$branch" = "HEAD" ] || [ -z "$branch" ]; then
    printf 'main'
  else
    printf '%s' "$branch"
  fi
}

rm_default_branch() {  # <dir>
  local dir=$1 branch
  branch=$(git -C "$dir" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null \
    | sed 's|^refs/remotes/origin/||')
  if [ -n "$branch" ]; then
    printf '%s' "$branch"
    return 0
  fi
  # No remote configured — default to main (don't use current branch;
  # with worktrees the current branch is rm-task/<id>)
  printf 'main'
}

# --- git project detection (continued) ---

# --- Herdr CLI compatibility (herdr >= 0.9.5 uses positional pane arguments) ---
#
# 0.9.5 syntax:
#   herdr pane send-text <PANE_ID> <TEXT>
#   herdr pane send-keys <PANE_ID> <KEY>...
#   herdr pane run      <PANE_ID> <COMMAND...>      # text + Enter
#   herdr pane read     <PANE_ID> [--lines N]
#   herdr agent prompt  <TARGET> <TEXT>             # bracketed paste + Enter
# Legacy syntax (older herdr): pane send-text --pane <PANE_ID> <TEXT>,
# pane send-key --pane <PANE_ID> --key <KEY>, pane capture --pane ...
# The helpers below probe both styles and never swallow failures silently.

# Return 0 when a herdr response is an error/usage payload rather than a result.
rm_herdr_is_error_response() {
  local out=$1 first
  first=$(printf '%s' "$out" | sed -n '/./{p;q;}')
  case "$first" in
    '{"error"'*|'{ "error"'*|*'"error":{"code"'*) return 0 ;;
  esac
  case "$out" in
    'herdr '*" commands:"*) return 0 ;;
  esac
  return 1
}

# rm_herdr_call <args...> - like rm_herdr_cli but fails loudly.
# Prints the raw successful response on stdout; logs errors with the CLI reply.
rm_herdr_call() {
  local out rc
  rc=0
  out=$(rm_herdr_cli "$@" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ] || rm_herdr_is_error_response "$out"; then
    rm_log_error "herdr $* failed (exit $rc): $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-500)"
    return 1
  fi
  printf '%s\n' "$out"
}

# rm_herdr_pane_style -> "positional" (>=0.9.5) or "flag" (legacy --pane).
rm_herdr_pane_style() {
  if [ -n "${RM_HERDR_PANE_STYLE:-}" ]; then
    printf '%s' "$RM_HERDR_PANE_STYLE"
    return 0
  fi
  local help_out
  help_out=$(rm_herdr_cli pane send-text --help 2>&1 || true)
  case "$help_out" in
    *"send-text <PANE_ID> <TEXT>"*|*"send-text <pane_id> <text>"*) printf 'positional' ;;
    *"--pane"*) printf 'flag' ;;
    *) printf 'positional' ;;
  esac
}

# Send literal text (no Enter) to a pane, trying both argument styles.
rm_herdr_pane_send_text() {  # <pane-id> <text>
  local pane=$1 text=$2 out rc
  rc=0
  out=$(rm_herdr_cli pane send-text "$pane" "$text" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] && ! rm_herdr_is_error_response "$out"; then return 0; fi
  local err1="positional exit=$rc: $out"
  rc=0
  out=$(rm_herdr_cli pane send-text --pane "$pane" "$text" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] && ! rm_herdr_is_error_response "$out"; then return 0; fi
  rm_log_error "herdr pane send-text failed for pane $pane [$err1] [legacy exit=$rc: $out]"
  return 1
}

# Send a logical key (enter, esc, ctrl+c, ...) to a pane.
rm_herdr_pane_send_keys() {  # <pane-id> <key>
  local pane=$1 key=$2 out rc
  rc=0
  out=$(rm_herdr_cli pane send-keys "$pane" "$key" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] && ! rm_herdr_is_error_response "$out"; then return 0; fi
  local err1="positional exit=$rc: $out"
  rc=0
  out=$(rm_herdr_cli pane send-key --pane "$pane" --key "$key" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] && ! rm_herdr_is_error_response "$out"; then return 0; fi
  rm_log_error "herdr pane send-keys failed for pane $pane key '$key' [$err1] [legacy exit=$rc: $out]"
  return 1
}

# Run a command line in a shell pane (text + Enter, 0.9.5 positional form).
rm_herdr_pane_run() {  # <pane-id> <text>
  local pane=$1 text=$2 out rc
  rc=0
  out=$(rm_herdr_cli pane run "$pane" "$text" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] && ! rm_herdr_is_error_response "$out"; then
    printf '%s\n' "$out"
    return 0
  fi
  local err1="positional exit=$rc: $out"
  rc=0
  out=$(rm_herdr_cli pane run --pane "$pane" --cmd "$text" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] && ! rm_herdr_is_error_response "$out"; then
    printf '%s\n' "$out"
    return 0
  fi
  rm_log_error "herdr pane run failed for pane $pane [$err1] [legacy exit=$rc: $out]"
  return 1
}

# Submit text + Enter to a coding-agent pane. This is the preferred delivery
# path for manager -> worker messages: herdr honours the pane's bracketed paste
# mode, so multi-line text is submitted as one prompt and it rejects prompts to
# an agent that is sitting in an approval/question dialog (agent_blocked).
rm_herdr_agent_prompt() {  # <pane-id> <text>
  local pane=$1 text=$2 out rc
  rc=0
  # No --timeout here: on herdr 0.9.5 --timeout requires --wait, and --wait
  # would block until the agent settles (possibly minutes). Plain `agent prompt`
  # returns once the text and the encoded Enter were written.
  out=$(rm_herdr_cli agent prompt "$pane" "$text" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] && ! rm_herdr_is_error_response "$out"; then
    printf '%s\n' "$out"
    return 0
  fi
  rm_log_error "herdr agent prompt failed for pane $pane (exit $rc): $out"
  return 1
}

# Read pane output; 0.9.5 `pane read <id>` with legacy `pane capture` fallback.
rm_herdr_pane_read() {  # <pane-id> [lines]
  local pane=$1 lines=${2:-200} out rc
  rc=0
  out=$(rm_herdr_cli pane read "$pane" --format text --lines "$lines" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] && ! rm_herdr_is_error_response "$out"; then
    printf '%s\n' "$out"
    return 0
  fi
  local err1="positional exit=$rc: $out"
  rc=0
  out=$(rm_herdr_cli pane capture --pane "$pane" --lines "$lines" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] && ! rm_herdr_is_error_response "$out"; then
    printf '%s\n' "$out"
    return 0
  fi
  rm_log_error "herdr pane read failed for pane $pane [$err1] [legacy exit=$rc: $out]"
  return 1
}

# Return 0 when herdr recognizes a coding agent in the pane.
rm_herdr_agent_present() {  # <pane-id>
  local pane=$1 out rc
  rc=0
  out=$(rm_herdr_cli agent get "$pane" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] && ! rm_herdr_is_error_response "$out"
}

# --- Notification queue (worker -> manager) ---
#
# state/notify/queue.jsonl   append-only notifications, each with a unique id
# state/notify/acked.jsonl   append-only delivery acks written by the manager
# state/notify/tasks/*.json  per-task poller cursor + last-notified signature
# state/notify/watches/*.json pending rm_wait_for_worker watches (survive
#                             manager restarts, so a watch can be re-armed)
RM_NOTIFY_DIR="$RM_STATE/notify"
RM_NOTIFY_QUEUE="$RM_NOTIFY_DIR/queue.jsonl"
RM_NOTIFY_ACKS="$RM_NOTIFY_DIR/acked.jsonl"
RM_NOTIFY_LOCK="$RM_NOTIFY_DIR/poll.lock"

rm_notify_ensure_dirs() {
  mkdir -p "$RM_NOTIFY_DIR/tasks" "$RM_NOTIFY_DIR/watches"
}

rm_notify_task_state_file() {  # <task-id>
  printf '%s/tasks/%s.json' "$RM_NOTIFY_DIR" "$1"
}

rm_notify_watch_file() {  # <task-id>
  printf '%s/watches/%s.json' "$RM_NOTIFY_DIR" "$1"
}

# --- Outbound / inbound journals (manager -> worker delivery) ---

# Append one JSON event line to a task's outbox journal.
rm_outbox_append() {  # <task-id> <json-line>
  local task=$1 json=$2 file
  file=$(rm_task_outbox_file "$task")
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "$json" >> "$file"
}

# Append one JSON event line to a task's inbound journal.
rm_inbound_append() {  # <task-id> <json-line>
  local task=$1 json=$2 file
  file=$(rm_task_inbound_file "$task")
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "$json" >> "$file"
}

# rm_make_msg_id -> short unique id used to correlate a sent message with the
# worker's inbound journal entry ("consumed" ack).
rm_make_msg_id() {
  printf 'rm-msg-%s-%s-%s' "$(date +%s)" "$$" "$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ' || echo "$RANDOM")"
}
