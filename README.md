# firstmate-rm (Remote Manager)

Spawn and monitor worker pi agents that implement changes in git projects, each in their own herdr workspace, creating merge requests and reporting status via filesystem files.

## Requirements

- **pi** — The pi coding agent CLI (`npm install -g @earendil-works/pi-coding-agent`)
- **herdr** — Terminal multiplexer (https://herdr.dev), tested with **0.9.5**
- `jq`, `flock`, `bash` 4.1+ (checked by `bin/rm-selftest.sh`)

> **herdr 0.9.5 pane syntax** (positional args; older releases used `--pane` flags):
>
> ```bash
> herdr pane send-text <PANE_ID> <TEXT>
> herdr pane send-keys <PANE_ID> <KEY>...        # e.g. enter, esc, ctrl+c
> herdr pane run      <PANE_ID> <COMMAND...>     # text AND Enter
> herdr pane read     <PANE_ID> --lines N
> herdr agent prompt  <TARGET> <TEXT>            # bracketed paste + Enter (preferred for pi panes)
> ```
>
> `bin/rm-send.sh` feature-probes both the positional and the legacy `--pane`
> forms and never swallows a herdr error.

## Quick Start

```bash
# Run the main pi agent with the watch extension
pi -e /path/to/firstmate-rm/.pi/extensions/rm-watch.ts

# Inside pi, spawn a worker referencing a local project by absolute path:
#   bash bin/rm-spawn.sh add-logging /home/user/my-project "Add structured logging"
```

## Two ways to reference a project

| Mode | Syntax | Example | Description |
|------|--------|---------|-------------|
| **Managed** (projects dir) | Bare name (no slash) | `my-app` | Resolves to `./projects/<name>`. Clone or init there first. |
| **Local file path** | Absolute or relative path (with slash) | `/home/user/code/my-app` or `../other-project` | Used as-is. The project must already exist at that path. |

## How It Works

```
┌─────────────────┐     status files      ┌──────────────────┐
│  Main Pi Agent  │◄───────watch─────────►│  Worker Pi Agent │
│  (with rm-watch │     state/workers/    │  (with rm-worker │
│   extension)    │       *.status        │   extension)     │
│                 │       *.lastmsg       │                  │
│                 │       *.blocking-*    │  herdr workspace │
│                 │       *.done-report   │  rm-<task-id>    │
└────────┬────────┘                       └──────────────────┘
         │                                        │
         │  spawns / monitors                     │  commits changes
         ▼                                        ▼
   User interaction                        Task branch
```

## Files

| Path | Purpose |
|------|---------|
| `AGENTS.md` | Agent instructions for main pi |
| `bin/rm-lib.sh` | Shared library (status files, identity, helpers, path resolution) |
| `bin/rm-spawn.sh` | Spawn a worker pi agent in a herdr workspace |
| `bin/rm-herdr-workspace.sh` | Create/manage herdr workspaces and git worktrees |
| `bin/rm-status.sh` | Read/write status files |
| `bin/rm-send.sh` | Send a message/key to a worker pane (verified, journaled, loud on failure) |
| `bin/rm-peek.sh` | Read output from a worker pane |
| `bin/rm-notify.sh` | Notification poller/queue (semantic transitions, herdr turn-ended/error events, watches, acks) |
| `bin/rm-agent-state.sh` | Ask herdr for a worker's live agent state (liveness; fails soft) |
| `bin/rm-answer.sh` | Answer a worker (question-file gate, answer file + pane wake) |
| `bin/rm-selftest.sh` | End-to-end self-test (delivery + notifications + real worker) |
| `bin/rm-pr.sh` | Show branch info for completed tasks |
| `bin/rm-git-ensure.sh` | Ensure a git project exists (clone or reference local path) |
| `bin/rm-cleanup.sh` | Clean up workspace after task completion |
| `.pi/extensions/rm-watch.ts` | Main agent extension (status watcher) |
| `lib/rm-worker-ext.ts` | Worker agent extension (status reporting, loaded explicitly) |

## Local file path usage

If you have a project already on disk (e.g. `/home/user/repos/my-app`), just pass that path directly:

```bash
# Spawn a worker on a local project
bash bin/rm-spawn.sh fix-login /home/user/repos/my-app "Fix login redirect bug"

# Or use a relative path
bash bin/rm-spawn.sh add-api ../../adjacent-project "Add REST API endpoints"
```

The system creates an isolated git worktree in a herdr workspace — the original project is untouched.

## Managed projects usage

For repos you want to store centrally under firstmate-rm:

```bash
# Clone a repo into ./projects/
bash bin/rm-git-ensure.sh my-app https://github.com/user/my-app.git

# Or reference an existing local path (creates a symlink reference)
bash bin/rm-git-ensure.sh my-app /home/user/existing/my-app

# Then spawn using the bare name:
bash bin/rm-spawn.sh fix-login my-app "Fix login redirect bug"
```

## Messaging a worker (manager → worker)

```bash
# Send a message (text + Enter) and verify it reached the pane
bash bin/rm-send.sh <task-id> "Please also update the changelog"

# Special keys
bash bin/rm-send.sh <task-id> --key Escape
bash bin/rm-send.sh <task-id> --key C-c

# Inspect what the worker pane shows
bash bin/rm-peek.sh <task-id> 80
```

`rm-send.sh` tries, in order: `herdr agent prompt` (best for pi panes — bracketed
paste, rejects prompts to a blocked dialog), `herdr pane run`, then
`pane send-text` + `pane send-keys`. Every attempt is checked for herdr error
payloads. On success it reads the pane back and prints one of:

- `verified=yes` — the pane shows the message text
- `verified=submitted` — herdr acknowledged text + Enter to the agent, but the
  pane preview did not show it yet
- `verified=no` — only a raw pane primitive worked; check `rm-peek.sh`

It exits non-zero with the herdr response when delivery fails.

Each message carries an invisible `[rm-msg:<id>]` marker. The worker extension
strips it before the model sees the prompt and journals `consumed` in
`state/workers/<task>.outbox`. That distinguishes:

- **typed into the pane** (delivered) from
- **pi actually received it** (consumed) — pi queues input typed while it is
  busy until the current turn ends, which previously looked like silence.

`bash bin/rm-status.sh view` shows the last outbound message as
`sent:verified consumed` or `sent:verified NOT-consumed` so a queued message is
never mistaken for a delivered one.

## Notifications (worker → manager)

Workers append every status write to `state/workers/<task>.statuslog`
(atomic status file + append-only log, both written by the worker extension and
by `bin/rm-status.sh write`). The manager's `rm-watch` extension runs
`bin/rm-notify.sh poll` every 2 s, which:

1. replays unseen statuslog entries (so two writes inside one poll interval are
   not collapsed and a missed poll cannot lose a transition);
2. emits one notification per meaningful transition with
   `previous -> new` status and the message, blocking question, last message and
   done report when available;
3. writes it to `state/notify/queue.jsonl`;
4. processes persisted watches from `state/notify/watches/` (registered by
   `rm_wait_for_worker`) — a watch registered while the worker is already at the
   target status no longer returns a stale "already at status"; it reports the
   current state once if it was never delivered and stays armed for the next
   transition;
5. the extension delivers pending entries via `pi.sendUserMessage()` and
   appends an ack to `state/notify/acked.jsonl`. Unacked entries survive
   manager restarts and are retried with the notification id in the text
   (at-least-once delivery, deduplicated for delivery by id).

Two failure modes were fixed after task `tr-m2c`, where a worker wrote a
blocking question, never wrote a status, and slept:

- **Writing a question implies `blocked`.** `rm_write_blocking_question` writes
  the question file *and* reports the blocked status
  (`Blocked: question written to state/workers/<task>.blocking-question`). A
  `rm_report_status("blocked")` in the same turn is collapsed into that same
  transition, so one blocking event is one notification. `rm_read_blocking_answer`
  consumes the files and puts the status back to `working`, so the next block is
  a fresh event.
- **Two sources of truth: liveness vs semantics.** herdr's agent state for the
  worker's pane (`state/workers/<task>.pane`) is the *only* liveness signal —
  running, finished its turn, waiting — read with `bin/rm-agent-state.sh`
  (`herdr agent get`/`list`, injectable via `RM_HERDR_BIN`, fail-soft). Our
  status record carries only what herdr cannot know: `blocked` (+question),
  `completed` (+done report), `failed`. Notifications therefore have three
  kinds: `transition` (blocked/completed/failed, once per revision),
  `turn-ended` (herdr done/idle while the status is still `working`, deduped on
  `state_change_seq`, carrying the last message/question/report) and `error`
  (unreadable status record, a terminal status that herdr contradicts, or
  degraded liveness named as `degraded: no pane` / `degraded: no herdr`).
  There are no time-based heuristics: a long turn is simply herdr `working`.
- **Answering gated on the artefact.** `rm_answer_worker` (and
  `bin/rm-answer.sh` behind it) accepts an answer while
  `state/workers/<task>.blocking-question` exists, even when the status is stale
  (`working`) — the old status-only gate refused those with "Worker is not
  blocked". The answer file is written even when the pane wake fails (exit code
  3), and the wake result is reported instead of swallowed.

Inspect everything with:

```bash
bash bin/rm-status.sh view        # table: semantic status/rev, last write age, herdr state, watch, delivery
bash bin/rm-status.sh view --json # machine-readable per task
bash bin/rm-notify.sh pending     # notifications not yet delivered to the manager
bash bin/rm-notify.sh debug <id>  # poller cursor, dedupe keys, herdr state, lock holder, pending
bash bin/rm-agent-state.sh <id>   # live herdr agent state (liveness) for one task
```

## Self-test

```bash
bash bin/rm-selftest.sh            # full: delivery + notifications + a real pi worker
bash bin/rm-selftest.sh --quick    # fast: same checks, no model calls
bash bin/rm-selftest.sh --verbose  # show each command
```

The self-test uses its own temporary `RM_STATE_OVERRIDE` and its own herdr
workspace ids (it never touches a running manager or other tasks) and exits
non-zero on any silent failure. It proves: a message reaches a real pane and the
foreground process receives Enter; every status transition is queued exactly
once with previous → new, while spawned/working writes never notify; catch-up,
missed-poll and burst writes are not lost; watches (semantic and herdr targets)
do not return stale results and re-arm; timeouts fire once; pending
notifications survive restarts; acks deduplicate; two concurrent polls enqueue
exactly one notification; a herdr turn-ended event fires once (deduped on
`state_change_seq`), a completion covers it, a herdr/status contradiction is
named as an error, and degraded liveness (no pane / no herdr) is named instead
of silent; an answer is accepted with a stale status and the answer file
survives a failed pane wake; and a real spawned pi worker reports
`working → blocked → completed` (the blocked status written by the question tool
itself) while the manager stand-in receives (and acks) each notification exactly
once and the worker records the manager's message as consumed.

## Workflow

1. **Spawn**: User asks for a change → main agent spawns a worker with `bash bin/rm-spawn.sh`
2. **Implement**: Worker pi agent works in a herdr workspace, reports status
3. **Block**: If worker needs input → writes a blocking question (which reports `blocked`) → main agent presents question to user → relays answer with `rm_answer_worker`
4. **Complete**: Worker finishes → commits changes to the task branch → reports `completed` with summary
5. **Push/Merge**: User inspects the worktree, pushes the branch, and merges manually (standard git)
6. **Cleanup**: Main agent destroys the herdr workspace, removes status files, and prunes the worktree

## Troubleshooting

| Symptom | Check |
|---------|-------|
| Worker does not react to a message | `bin/rm-status.sh view` — `NOT-consumed` means pi has it queued until its current turn ends; `sent:failed`/`undelivered` means herdr rejected it (see the error printed by `rm-send.sh`) |
| Manager did not notice a completion | `bin/rm-notify.sh pending` and `bin/rm-notify.sh debug <task>`; the queue is durable, so a restart re-delivers unacked entries. A `turn-ended` notification means the worker finished a turn without writing a status |
| Worker wrote a question but the manager was never told | the blocked status write is the notification; `bin/rm-notify.sh debug <task>` shows the dedupe keys and the live herdr state, and `rm_answer_worker` accepts the answer while the question file exists |
| `rm_answer_worker` says the worker is not blocked | It now accepts a `blocking-question` file even with a stale status; if it still refuses, check `state/workers/<task>.blocking-question` and `rm-status.sh view` |
| Watch seems ignored | `bin/rm-notify.sh watches`; watches are persisted and re-armed (a semantic status or a herdr agent state), a timeout notification fires once when the deadline passes |
| herdr command errors | `herdr pane --help` — 0.9.5 uses positional arguments; `rm-send.sh`/`rm-peek.sh` support both styles |
