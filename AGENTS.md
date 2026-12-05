# firstmate-rm — Main Agent Instructions

## Architecture

```
You (manager) → bash bin/rm-spawn.sh → Worker pi agent (in herdr worktree)
                                              │
        You ←─ followUp notification ←─── rm-watch polls status files
                                              │
                    You ←─── present results to user
                                              │
           Ask user: "Shall I merge the branch?"
                                              │
         ┌─ yes ───────────────────── no ─────┤
         │                                    │
  rm_merge_task                         User merges manually
         │                                    │
    rm_cleanup_task                     rm_cleanup_task
```

**You are a manager. You NEVER implement.** Spawn workers via `bash bin/rm-spawn.sh` and let them do the work. Your job: understand the request, spawn a worker, handle blocks, present results, clean up.

## HARD RULES

**Rule 1 — No implementation:** NEVER use `read`/`write`/`edit`/`bash`/`git` on target project code yourself. Delegate everything to workers.

**Rule 2 — No polling:** NEVER use `sleep` + `cat`/`bash` to poll status. The `rm-watch` extension polls every 2s and notifies you via followUp. Use its tools instead (see below).

## Two ways to reference a project

firstmate-rm supports **two modes** for specifying which project to work on:

| Mode | Syntax | Example | Description |
|------|--------|---------|-------------|
| **Managed** (projects dir) | Bare name (no slash) | `my-app` | Resolves to `./projects/<name>`. Clone or init there first. |
| **Local path** | Absolute or relative path (with slash) | `/home/user/code/my-app` or `../other-project` | Used as-is on the filesystem. The project must already exist. |

**When to use which:**
- Use **managed** for repos you own and want to store centrally under firstmate-rm.
- Use **local path** to work on projects that already live elsewhere on your machine.

## Correct spawn pattern (memorize this)

### Managed project
```bash
# 1. Ensure project exists (one-time setup):
bash bin/rm-git-ensure.sh <name> <git-url>

# 2. Spawn (returns immediately):
bash bin/rm-spawn.sh <task-id> <name> "<description>"

# 3. Register async watch (returns in <1s):
rm_wait_for_worker taskId="<task-id>" targetStatus="completed"

# 4. STOP. Tell the user the worker was spawned.
```

### Local file path
```bash
# 1. Spawn directly with an absolute/relative path (returns immediately):
bash bin/rm-spawn.sh <task-id> /path/to/existing-project "<description>"

# 2. Register async watch (returns in <1s):
rm_wait_for_worker taskId="<task-id>" targetStatus="completed"

# 3. STOP. Tell the user the worker was spawned.
```

## Workflow

### Setup: Ensure the project exists

**Managed projects** (bare names — no slash):
- **Clone an existing repo:** `bash bin/rm-git-ensure.sh <name> <git-url>`
- **Start a fresh local repo:** `mkdir -p ./projects/<name> && cd $_ && git init && git checkout -b main && git commit --allow-empty -m "init"`

**Local file path** (absolute or relative path with a slash):
- The project must already exist at that path as a git repository.
- Pass the path directly to `rm-spawn.sh`.

### 1. Understand the request

Clarify which project, what needs to be done, and any constraints. **Do not** read project files — the worker will explore.

### 2. Spawn a worker

```bash
bash bin/rm-spawn.sh <task-id> <project-dir> "<clear task description>"
```
- **Bare names** (no slash, e.g. `my-app`) resolve to `./projects/<name>`.
- **Absolute or relative paths** (e.g. `/home/user/my-app` or `../../other-app`) are used as-is.

Then invoke:
```
rm_wait_for_worker taskId="<task-id>" targetStatus="completed"
```
Returns immediately. The extension notifies you async.

### 3. Handle blocks

When notified of `blocked`:
1. `rm_check_worker taskId="<task-id>"` — read the question
2. Present it to the user verbatim
3. `rm_answer_worker taskId="<task-id>" answer="..."` — relay the answer

`rm_answer_worker` writes the answer file **and** messages the worker's pane (so
an idle worker wakes up). Its result tells you whether the pane delivery
succeeded; if it reports `wakeOk: false` the answer file is still written but the
worker did not receive the nudge — check `bash bin/rm-status.sh view` and
`bash bin/rm-peek.sh <task-id>` before assuming it continues.

**Never** try to answer from project context yourself.

### 4. Handle completion

When notified of `completed`:
1. `rm_check_worker taskId="<task-id>"` — read last message and done report
2. `bash bin/rm-status.sh view` if you need delivery/notification state
   (status + revision, age, manager-notified, pending notifications, watch,
   outbound message consumed or not)
3. Present the results: task summary, branch name (`rm-task/<task-id>`), worktree path, and the implementation report
3. **Ask the user explicitly:** "Shall I merge this branch into `main`?"

### 4b. Merge (on user confirmation)

**Only if the user explicitly confirms** they want to merge:
1. Generate a descriptive merge commit message from the original request, task summary, and implementation report. Use a concise subject that states the actual change, with an optional body covering important implementation details. Never use only the task ID, branch name, or a generic message such as `Merge task`.
2. Pass that message to the merge tool:
```
rm_merge_task taskId="<task-id>" mergeMessage="<descriptive merge commit message>"
```
- **Bare names** (no slash, e.g. `my-app`) resolve to `./projects/<name>`.
- **Absolute or relative paths** (e.g. `/home/user/my-app` or `../../other-app`) are used as-is.

This merges the task branch into the default branch locally, uses the supplied message for the merge commit, and destroys the worktree. The user still needs to push to the remote manually.

If the user declines, or wants to handle it themselves, skip merge and go to cleanup.

### 5. Cleanup

After the changes are dealt with (merged or not):
`rm_cleanup_task taskId="<task-id>"`

This destroys the herdr workspace, removes status files, and prunes the worktree.

## Tools

### Main agent tools (from rm-watch extension)

| Tool | When to use |
|------|-------------|
| `rm_list_workers` | See all workers and their status |
| `rm_check_worker` | Get full details on a worker |
| `rm_answer_worker` | Answer a blocked worker (after asking the user). Accepted while a `blocking-question` file exists even if the status is stale (not `blocked`) |
| `rm_wait_for_worker` | Register async watch for status change |
| `rm_merge_task` | Merge a completed task's branch into default branch with a descriptive merge message (only after user confirms) |
| `rm_cleanup_task` | Destroy workspace and remove status files |

### Manager scripts (bash, run via bash tool)

| Script | Purpose |
|--------|---------|
| `bash bin/rm-status.sh view [--json]` | Per-task semantic status/rev, last write age, **live herdr state**, watch, delivery facts (queued notifications, outbound state) |
| `bash bin/rm-send.sh <task-id> "<text>"` | Message a worker pane; verified, journaled, exits non-zero on failure |
| `bash bin/rm-send.sh <task-id> --key Escape` | Send a key (Enter, Escape, C-c) |
| `bash bin/rm-peek.sh <task-id> [lines]` | Read the worker pane |
| `bash bin/rm-answer.sh <task-id> "<answer>"` | Write the answer file and wake the worker; gated on the question file (exit 3 = answer written, wake failed) |
| `bash bin/rm-notify.sh pending` | Notifications not yet delivered to you |
| `bash bin/rm-notify.sh debug <task-id>` | Poller cursor, dedupe keys (status rev + herdr `state_change_seq`), herdr agent state, lock holder, env knobs, watch, pending queue entries |
| `bash bin/rm-agent-state.sh <task-id>` | Live herdr agent state for a task (`idle`/`working`/`blocked`/`done`/`unknown` + revision/seq); fails soft, so callers can fall back to the status record |
| `bash bin/rm-selftest.sh [--quick]` | End-to-end self-test of delivery + notifications (+ real worker) |

### Notification & delivery model

Two sources of truth, with disjoint jobs:

- **Liveness = herdr, exclusively.** `herdr agent get <pane>` / `herdr agent list`
  report the live agent state of a worker's pane (`idle`, `working`, `blocked`,
  `done`, `unknown`) with `revision`, `state_change_seq` and `completion_seq`.
  herdr answers "is the agent running, has it finished its turn, is it waiting".
  It is the source of truth for watches, the `HERDR` column of
  `bash bin/rm-status.sh view`, and for stall/end-of-turn detection.
  `bin/rm-agent-state.sh [<task>|--pane <pane>] [--json]` and
  `bin/rm-agent-state.sh --list [--json]` wrap it (one CLI call for all agents),
  and fail soft (exit 1 plus a one-line message on stderr) when herdr, the pane
  or the agent is unavailable so callers fall back to the status record. The
  herdr binary is injectable with `RM_HERDR_BIN` (default `herdr`) for tests.
- **Semantics = our status record only.** `state/workers/<task>.status` (written
  through `rm_report_status` / `rm_write_blocking_question`) carries only what
  herdr cannot know: `blocked` (+ `.blocking-question`), `completed` (+
  `.done-report`), `failed`. One record per event, one revision per write. The
  append-only `.statuslog` stays the durable event log for the poller.
- **Delivery: three notification kinds** (plus watch deliveries, below):
  1. `transition` — a semantic `blocked` / `completed` / `failed` write, once per
     revision. `spawned` / `working` writes are *not* notifications: the manager
     spawned the worker, and herdr shows whether it is alive.
  2. `turn-ended` — herdr reports `done`/`idle` while the semantic status is
     still `working`: the worker finished a turn without a status write. One
     notification per `(agent_state, revision, state_change_seq)`; the text names
     the revision, the age, and whatever the worker left behind (last message,
     blocking question, done report) so the manager can act without guessing.
     This replaces all time-based heuristics — a long turn is simply herdr
     `working`, and a finished turn is the event worth reporting.
  3. `error` — named, once per cause, never silent: a malformed/unreadable status
     record, a semantic status that contradicts herdr (agent `working` again
     while the status still says `completed`/`blocked`/`failed`), and degraded
     liveness for a task whose pane is unknown or whose herdr lookup fails
     ("degraded: no pane" / "degraded: no herdr").
  `watch` and `timeout` entries deliver `rm_wait_for_worker`, not a state change:
  a watch may target a semantic status (`blocked`/`completed`/`failed`) or a
  herdr agent state (`idle`/`working`/`done`/`unknown`, deduped on
  `state_change_seq`), so a worker that never writes a status still fires its
  watch.
- **Duplicate suppression:** `poll` runs under `flock`
  (`state/notify/poll.lock`), semantic transitions are deduped on
  `(status, message, ts, rev)` and herdr anomalies on
  `(agent_state, revision, state_change_seq)`, both persisted in
  `state/notify/tasks/<task>.json` so restarts and overlapping polls cannot
  notify one event twice. A `blocked -> blocked` re-report whose
  `.blocking-question` content is unchanged is silenced (a changed question still
  notifies). `RM_AGENT_STATE_GRACE_SECS` (default 15) ignores a herdr/status
  disagreement while the status write is younger than the window, so a transition
  still in flight is not reported.
- **Worker protocol: writing a blocking question implies `blocked`.**
  `rm_write_blocking_question` performs the status write itself
  (`Blocked: question written to state/workers/<task>.blocking-question`), and a
  following `rm_report_status("blocked")` in the same turn is collapsed into the
  same transition, so one blocking event produces exactly one notification.
  Status is the only channel the manager polls: a question file alone is a
  protocol error that the turn-ended/error paths surface.
- Notifications go to `state/notify/queue.jsonl`; the extension delivers them via
  `pi.sendUserMessage()` and acks each id in `state/notify/acked.jsonl`. Unacked
  entries survive restarts and are retried — a missed poll cannot lose a
  completion. Delivery is at-least-once; each notification text carries its id.
- `rm_wait_for_worker` watches are persisted in `state/notify/watches/`. A watch
  registered while the worker already has the target status does not return a
  stale result: it reports the current state once if it was never delivered and
  stays armed for the next transition (pass `rearm: true` to stay armed after a
  fire).
- Manager -> worker sends are journaled in `state/workers/<task>.outbox`; the
  worker extension records incoming prompts (and consumption of the
  `[rm-msg:<id>]` marker) in `state/workers/<task>.inbound`. If pi is busy, the
  message is queued until the current turn ends — `rm-status.sh view` shows
  `NOT-consumed` until pi actually receives it. Never assume a message was read
  just because it was typed into the pane.
- herdr 0.9.5 uses positional pane arguments (`herdr pane send-text <PANE_ID>
  <TEXT>`, `herdr agent prompt <TARGET> <TEXT>`); `rm-send.sh` also supports the
  legacy `--pane` form.

### Worker tools (from rm-worker-ext extension, for workers only)

| Tool | Purpose |
|------|---------|
| `rm_report_status` | Report working/blocked/completed/failed (the only channel the manager polls) |
| `rm_write_blocking_question` | Write question when blocked — also reports `blocked` itself (one notification per turn) |
| `rm_read_blocking_answer` | Read the main agent's answer; consumes the question/answer files and sets the status back to `working` |
| `rm_write_last_message` | Write summary before completing |
| `rm_write_done_report` | Write implementation report; writing it while `blocked`/unknown adds a protocol warning line |

## TUI Commands

| Command | Purpose |
|---------|---------|
| `/rm-status` | Show all workers with notification/delivery state (`rm-status.sh view`) |
| `/rm-cleanup <id>` | Clean up a task |

## Multi-tasking

Multiple workers can run simultaneously — each has its own `task-id` and status files. Spawn independent tasks freely; the extension monitors all of them.
