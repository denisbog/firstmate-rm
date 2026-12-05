// firstmate-rm watcher extension for the main Pi agent.
//
// Two sources of truth (see AGENTS.md): liveness = herdr's agent state for the
// worker's pane (state/workers/<task>.pane -> `herdr agent get`/`list`, wrapped
// by bin/rm-agent-state.sh, injectable with RM_HERDR_BIN and fail-soft so a task
// without a pane is a named degraded mode); semantics = our status record, only
// for blocked (+question), completed (+report) and failed.
//
// Worker -> manager notifications are durable, not poller-memory:
//   - workers append every status write to state/workers/<task>.statuslog
//   - `bin/rm-notify.sh poll` turns unseen log entries + pending watches into
//     entries in state/notify/queue.jsonl (id, prev_status -> status, message,
//     full notification text)
//   - this extension polls that script, delivers pending entries through
//     pi.sendUserMessage(), and records an ack per entry in
//     state/notify/acked.jsonl
//   - unacked entries survive restarts and are retried, so a missed poll or a
//     crashed manager cannot lose a completion
//
// It also provides the manager tools: spawn status, check worker, answer
// worker (writes the answer file AND messages the worker's pane), async
// status watches (re-armed on disk), merge, and cleanup.

import {
  existsSync,
  mkdirSync,
  readFileSync,
  appendFileSync,
  readdirSync,
} from "node:fs";
import { join, resolve, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import { Box, Text, type Component } from "@earendil-works/pi-tui";

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");
// Prefer an explicit RM_HOME only when it actually contains the rm scripts.
// A manager process may inherit RM_HOME pointing at another checkout; using it
// here would mix this extension with scripts that do not match it.
const envHome = process.env.RM_HOME;
const rmHome = envHome && existsSync(join(envHome, "bin", "rm-notify.sh")) ? envHome : root;
const rmStateDir = process.env.RM_STATE_OVERRIDE || join(rmHome, "state");
const rmBin = join(rmHome, "bin");
const workersDir = join(rmStateDir, "workers");
const notifyDir = join(rmStateDir, "notify");
const queueFile = join(notifyDir, "queue.jsonl");
const acksFile = join(notifyDir, "acked.jsonl");
const watchesDir = join(notifyDir, "watches");

// Known statuses and their visual meanings
type WorkerStatus = "spawned" | "working" | "blocked" | "completed" | "failed" | "unknown";

interface QueueEntry {
  id: string;
  task_id: string;
  kind: string;
  prev_status: string;
  status: string;
  sig: string;
  text: string;
  ts: number;
  attempts?: number;
}

interface RenderState {
  shell?: Box;
  rows: Component[];
}

// ---------------------------------------------------------------------------
// status file helpers
// ---------------------------------------------------------------------------

function readStatusField(taskId: string, field: string): string | null {
  const file = join(workersDir, `${taskId}.status`);
  if (!existsSync(file)) return null;
  const content = readFileSync(file, "utf8");
  for (const line of content.split("\n")) {
    if (line.startsWith(`${field}=`)) {
      return line.slice(field.length + 1).trim();
    }
  }
  return null;
}

function readLastMessage(taskId: string): string {
  const file = join(workersDir, `${taskId}.lastmsg`);
  if (!existsSync(file)) return "(no message)";
  return readFileSync(file, "utf8").trim();
}

function readDoneReport(taskId: string): string {
  const file = join(workersDir, `${taskId}.done-report`);
  if (!existsSync(file)) return "(no report)";
  return readFileSync(file, "utf8").trim();
}

function readBlockingQuestion(taskId: string): string | null {
  const file = join(workersDir, `${taskId}.blocking-question`);
  if (!existsSync(file)) return null;
  const text = readFileSync(file, "utf8").trim();
  return text.length > 0 ? text : null;
}

function listTasks(): string[] {
  if (!existsSync(workersDir)) return [];
  return readdirSync(workersDir)
    .filter((f) => f.endsWith(".status"))
    .map((f) => f.slice(0, -7));
}

function readStatus(taskId: string): WorkerStatus {
  const raw = readStatusField(taskId, "status") as WorkerStatus | null;
  return raw || "unknown";
}

function readStatusMessage(taskId: string): string {
  return readStatusField(taskId, "message") || "";
}

// ---------------------------------------------------------------------------
// notification queue / ack helpers
// ---------------------------------------------------------------------------

function readJsonLines(file: string): any[] {
  if (!existsSync(file)) return [];
  const out: any[] = [];
  for (const line of readFileSync(file, "utf8").split("\n")) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    try {
      out.push(JSON.parse(trimmed));
    } catch {
      // Ignore a torn last line; the writer appends whole lines only.
    }
  }
  return out;
}

function readAckedIds(): Set<string> {
  return new Set<string>(readJsonLines(acksFile).map((e) => String(e.id)));
}

function readPending(): QueueEntry[] {
  const acked = readAckedIds();
  return readJsonLines(queueFile)
    .filter((e) => e && typeof e.id === "string" && !acked.has(e.id))
    .sort((a, b) => (a.ts ?? 0) - (b.ts ?? 0)) as QueueEntry[];
}

function ackNotification(entry: QueueEntry, error?: string) {
  mkdirSync(notifyDir, { recursive: true });
  appendFileSync(
    acksFile,
    `${JSON.stringify({
      id: entry.id,
      task_id: entry.task_id,
      ts: Date.now(),
      delivered: !error,
      error: error ?? null,
    })}\n`,
    "utf8",
  );
}

// Pending notifications for one task (used by rm_check_worker).
function pendingForTask(taskId: string): QueueEntry[] {
  return readPending().filter((e) => e.task_id === taskId);
}

// Last outbound (manager -> worker) delivery state for one task.
function outboundSummary(taskId: string): string {
  const file = join(workersDir, `${taskId}.outbox`);
  const events = readJsonLines(file);
  if (events.length === 0) return "no messages sent to this worker";
  const sends = events.filter((e) => e.event === "sent" || e.event === "failed");
  if (sends.length === 0) return "no messages sent to this worker";
  const last = sends[sends.length - 1];
  const consumed = events.some((e) => e.event === "consumed" && e.id === last.id);
  const state = last.event === "failed" ? "DELIVERY FAILED" : consumed ? "consumed by worker" : "delivered (not yet consumed by pi)";
  return `${state} — msg ${last.id} via ${last.via ?? "?"} at ${new Date((last.ts ?? 0) * 1000).toLocaleTimeString()}`;
}

// ---------------------------------------------------------------------------
// bin helpers
// ---------------------------------------------------------------------------

function runBin(
  script: string,
  args: string[],
): { ok: boolean; code: number | null; stdout: string; stderr: string } {
  const result = spawnSync("bash", [join(rmBin, script), ...args], {
    cwd: rmHome,
    encoding: "utf8",
    maxBuffer: 1024 * 1024,
  });
  return {
    ok: result.status === 0,
    code: result.status,
    stdout: result.stdout?.trim() ?? "",
    stderr: result.stderr?.trim() ?? "",
  };
}

// bin/rm-answer.sh owns the answer file + pane wake now (see rm_answer_worker).

// ---------------------------------------------------------------------------
// delivery of queued notifications
// ---------------------------------------------------------------------------

const ACK_TIMEOUT_MS = 20_000;
let inFlight: { id: string; startedAt: number } | null = null;
let attemptCount = 0;

function deliverPending(pi: ExtensionAPI) {
  if (typeof pi.sendUserMessage !== "function") return;

  if (inFlight) {
    if (Date.now() - inFlight.startedAt < ACK_TIMEOUT_MS) return; // still pending
    console.error(
      `[rm] warning: no delivery ack for notification ${inFlight.id} after ${ACK_TIMEOUT_MS}ms; retrying (at-least-once delivery, id is in the text)`,
    );
    inFlight = null;
  }

  const pending = readPending();
  if (pending.length === 0) return;

  const entry = pending[0];
  inFlight = { id: entry.id, startedAt: Date.now() };
  const message = `[RM-NOTIFICATION ${entry.id}] ${entry.text}`;

  const done = (error?: string) => {
    if (error) {
      attemptCount += 1;
      if (attemptCount <= 3) {
        console.error(`[rm] warning: notification ${entry.id} delivery failed (attempt ${attemptCount}): ${error}`);
      }
      inFlight = null; // leave unacked -> retried on the next poll
      return;
    }
    ackNotification(entry);
    inFlight = null;
    // Deliver the next pending entry right away (one per call to stay ordered).
    if (readPending().length > 0) setTimeout(() => deliverPending(pi), 0);
  };

  try {
    const maybePromise = (pi.sendUserMessage as any)(message, { deliverAs: "followUp" });
    if (maybePromise && typeof maybePromise.then === "function") {
      maybePromise.then(() => done(), (err: any) => done(String(err?.message ?? err)));
    } else {
      done();
    }
  } catch (e: any) {
    done(String(e?.message ?? e));
  }
}

// ---------------------------------------------------------------------------
// extension
// ---------------------------------------------------------------------------

export default function (pi: ExtensionAPI) {
  let pollTimer: ReturnType<typeof setInterval> | null = null;
  let paused = false;
  let stopped = false;

  // Debounce "Ready for new orders" so it fires at most once every 30s,
  // and only when no workers are active (all done or no tasks).
  const MIN_READY_INTERVAL = 30_000;
  let lastReadyNotification = 0;

  // Render state for status tool
  const renderState: RenderState = { rows: [] };

  // --- Polling function ---
  function pollWorkers() {
    if (paused || stopped) return;
    // Turn status transitions / watches into queued notifications. The script
    // is the single source of truth (shared with bin/rm-status.sh and the
    // self-test), so detection cannot drift between CLI and extension.
    const poll = runBin("rm-notify.sh", ["poll", "--quiet"]);
    if (!poll.ok) {
      console.error(`[rm] warning: rm-notify.sh poll failed: ${poll.stderr || poll.stdout}`);
    }
    deliverPending(pi);
  }

  function startPolling() {
    mkdirSync(workersDir, { recursive: true });
    mkdirSync(watchesDir, { recursive: true });
    // Always poll once on entry: surfaces a terminal state that was written
    // before this manager started (the old code seeded a baseline and swallowed
    // it) and retries delivery of anything still unacked. At module-load time
    // sendUserMessage may not be ready yet; session_start runs this again.
    pollWorkers();
    if (pollTimer) return;
    pollTimer = setInterval(pollWorkers, 2000);
    pollTimer.unref?.();
  }

  function stopPolling() {
    if (pollTimer) {
      clearInterval(pollTimer);
      pollTimer = null;
    }
  }

  // --- Lifecycle ---
  pi.on?.("session_start", () => {
    stopped = false;
    mkdirSync(workersDir, { recursive: true });
    startPolling();
  });

  pi.on?.("session_shutdown", () => {
    // After replacement/reload the captured pi object is stale; stop touching it.
    stopped = true;
    stopPolling();
  });

  // When the agent finishes processing and becomes truly idle with no workers
  // active, signal readiness via a passive UI notification. Debounced to 30s.
  pi.on?.("agent_settled", (_event: any, ctx: any) => {
    const now = Date.now();
    if (now - lastReadyNotification < MIN_READY_INTERVAL) return;
    if (!ctx?.isIdle?.()) return;
    const tasks = listTasks();
    if (tasks.length > 0) return;
    lastReadyNotification = now;
    ctx.ui?.notify?.("Ready for new orders", "info");
  });

  // --- Commands ---

  // /rm-status - per-task status, notification delivery, watch state
  pi.registerCommand?.("rm-status", {
    description: "Show worker status, notification delivery state, watches and outbound messages",
    handler: async (_args, ctx) => {
      const result = runBin("rm-status.sh", ["view"]);
      if (result.ok) {
        ctx.ui.notify(result.stdout || "No workers found.", "info");
      } else {
        ctx.ui.notify(`rm-status failed: ${result.stderr || result.stdout}`, "error");
      }
    },
  });

  // /rm-cleanup <task-id> - clean up a completed task
  pi.registerCommand?.("rm-cleanup", {
    description: "Clean up a completed task's workspace and status files",
    handler: async (args, ctx) => {
      const taskId = args.trim();
      if (!taskId) {
        ctx.ui.notify("Usage: /rm-cleanup <task-id>", "warning");
        return;
      }
      const herdrMeta = join(rmStateDir, "herdr", `${taskId}.meta`);
      let projectDir = "";
      if (existsSync(herdrMeta)) {
        for (const line of readFileSync(herdrMeta, "utf8").split("\n")) {
          if (line.startsWith("worktree=")) {
            projectDir = line.slice(9).trim();
            break;
          }
        }
      }

      const args_list: string[] = [taskId];
      if (projectDir) args_list.push(projectDir);

      const result = runBin("rm-cleanup.sh", args_list);
      if (result.ok) {
        ctx.ui.notify(`Cleanup complete for ${taskId}`, "info");
      } else {
        ctx.ui.notify(`Cleanup failed: ${result.stderr || result.stdout}`, "error");
      }
    },
  });

  // --- Tools ---

  pi.registerTool?.({
    name: "rm_list_workers",
    label: "List workers",
    description: "List all known worker agents and their current status.",
    promptSnippet: "List all spawned worker agents and their current status.",
    promptGuidelines: [
      "Use this to check on all workers, or before spawning a new one to avoid ID conflicts.",
    ],
    parameters: Type.Object({}),
    renderShell: "self",
    renderCall: (_args: any, theme: any, context: any) => {
      const state = context.state as RenderState;
      state.rows = [new Text(theme.fg("toolTitle", theme.bold("rm_list_workers")), 0, 0)];
      return refreshWorkersShell(state, theme, false, false);
    },
    renderResult: (result: any, _options: any, theme: any, context: any) => {
      const output = result.content
        .filter((item: any) => item.type === "text")
        .map((item: any) => item.text)
        .join("\n");
      const state = context.state as RenderState;
      state.rows = [new Text(theme.fg("toolOutput", output), 0, 0)];
      return refreshWorkersShell(state, theme, false, false);
    },
    execute: async () => {
      const tasks = listTasks();
      if (tasks.length === 0) {
        return { content: [{ type: "text", text: "No workers found." }], details: {} };
      }
      const lines: string[] = ["Workers:"];
      for (const taskId of tasks) {
        const status = readStatus(taskId);
        const msg = readStatusMessage(taskId);
        let line = `  ${taskId}: ${status}`;
        if (msg) line += ` — ${msg}`;
        lines.push(line);
      }
      return { content: [{ type: "text", text: lines.join("\n") }], details: {} };
    },
  });

  pi.registerTool?.({
    name: "rm_check_worker",
    label: "Check worker",
    description: "Check the status and last message of a specific worker agent.",
    promptSnippet:
      "Check a worker agent's current status, last message, and any details (blocking question, done report).",
    promptGuidelines: [
      "Use this when a worker reports blocked or completed to see their question or results.",
      "The response includes the status, last message, blocking question, and done report (if completed).",
    ],
    parameters: Type.Object({
      taskId: Type.String({ description: "Task identifier to check" }),
    }),
    execute: async (_toolCallId: string, params: any) => {
      const { taskId } = params;
      const status = readStatus(taskId);
      if (status === "unknown") {
        return {
          content: [{ type: "text", text: `No worker found for task "${taskId}".` }],
          details: { taskId, status: "unknown" },
          isError: true,
        };
      }
      const msg = readStatusMessage(taskId);
      const rev = readStatusField(taskId, "rev") ?? "?";
      const lastMsg = readLastMessage(taskId);
      const question = readBlockingQuestion(taskId);
      const report = readDoneReport(taskId);
      const pending = pendingForTask(taskId);

      const parts: string[] = [
        `Task: ${taskId}`,
        `Status: ${status} (rev ${rev})`,
        `Message: ${msg}`,
      ];
      if (lastMsg.length > 0 && lastMsg !== "(no message)") {
        parts.push(`Last message:\n${lastMsg}`);
      }
      if (question) {
        parts.push(`Blocking question:\n${question}`);
      }
      if (report.length > 0 && report !== "(no report)") {
        parts.push(`Done report:\n${report}`);
      }
      parts.push(`Manager notifications pending: ${pending.length}`);
      parts.push(`Last message to worker: ${outboundSummary(taskId)}`);

      if (question && status !== "blocked") {
        parts.push(
          `\nA blocking question file exists while the status says "${status}" (stale status: a question implies blocked). You can still answer it — rm_answer_worker accepts a question file even when the status is not blocked.`,
        );
      }
      if (status === "blocked" && question) {
        parts.push("\nThis worker is blocked and waiting for your answer. Use rm_answer_worker to respond.");
      }
      if (status === "completed") {
        parts.push(
          "\nThis worker has completed its task. The user should review the results and push/merge manually.",
        );
      }

      return {
        content: [{ type: "text", text: parts.join("\n") }],
        details: { taskId, status, message: msg, blocked: !!question, pendingNotifications: pending.length },
      };
    },
  });

  pi.registerTool?.({
    name: "rm_answer_worker",
    label: "Answer worker",
    description: "Answer a blocked worker's question so it can continue implementing.",
    promptSnippet: "Provide an answer to a worker agent to unblock it.",
    promptGuidelines: [
      "First use rm_check_worker to see the worker's blocking question.",
      "Provide a clear, actionable answer. The worker will read the answer file and continue.",
      "The answer is accepted while a blocking-question file exists, even if the worker's status is stale (not 'blocked'). The answer is written to state/workers/<task>.blocking-answer and also delivered to the worker's pane so an idle worker is woken up; the tool reports the delivery result.",
    ],
    parameters: Type.Object({
      taskId: Type.String({ description: "Task identifier of the blocked worker" }),
      answer: Type.String({ description: "Your answer to the worker's question" }),
    }),
    execute: async (_toolCallId: string, params: any) => {
      const { taskId, answer } = params;
      const status = readStatus(taskId);
      const question = readBlockingQuestion(taskId);

      // Acceptance is gated on the question artefact, not on the status: a
      // worker that wrote a question but never reported "blocked" (stale
      // status) is still waiting, and the old status-only gate refused those
      // answers, forcing a hand-written answer file.
      if (!question && status !== "blocked") {
        return {
          content: [
            {
              type: "text",
              text: `Worker "${taskId}" is not blocked (status: ${status}) and has no blocking question file. No answer needed.`,
            },
          ],
          details: { taskId, status, questionFile: false },
          isError: true,
        };
      }

      // bin/rm-answer.sh writes the answer file (atomically), wakes the pane,
      // and reports both results; exit 1/2 = refused, 3 = answer written but
      // the pane wake failed (the answer file still stands).
      const result = runBin("rm-answer.sh", [taskId, answer]);
      const output = result.stdout || result.stderr || "(no output)";
      const accepted = result.code === 0 || result.code === 3;
      const wakeOk = /wake=ok/.test(result.stdout);
      const staleNote =
        status === "blocked" ? "" : `\nNote: the status file said "${status}" but the question file was present — answered anyway.`;

      if (!accepted) {
        return {
          content: [
            {
              type: "text",
              text: `Could not answer worker "${taskId}" (status: ${status}).\n${output}`,
            },
          ],
          details: { taskId, status, accepted: false, code: result.code, output },
          isError: true,
        };
      }

      return {
        content: [
          {
            type: "text",
            text: `Answer sent to worker "${taskId}".${staleNote}\n${output}\n${
              wakeOk
                ? "The worker will read the answer file and continue."
                : "WARNING: the answer file is written, but the pane wake failed — the worker must poll rm_read_blocking_answer to see it."
            }`,
          },
        ],
        details: {
          taskId,
          status,
          questionFile: !!question,
          answerSent: true,
          wakeOk,
          accepted: true,
          code: result.code,
          output,
        },
        isError: !wakeOk,
      };
    },
  });

  pi.registerTool?.({
    name: "rm_cleanup_task",
    label: "Cleanup task",
    description: "Clean up a task's herdr workspace, status files, and worktree after completion.",
    promptSnippet: "Destroy the workspace and remove all status files for a finished task.",
    promptGuidelines: [
      "This destroys the herdr workspace, removes status files, and prunes the worktree.",
      "Only call this after the user confirms the changes have been dealt with.",
    ],
    parameters: Type.Object({
      taskId: Type.String({ description: "Task identifier to clean up" }),
    }),
    execute: async (_toolCallId: string, params: any) => {
      const { taskId } = params;
      const herdrMeta = join(rmStateDir, "herdr", `${taskId}.meta`);
      let projectDir = "";
      if (existsSync(herdrMeta)) {
        for (const line of readFileSync(herdrMeta, "utf8").split("\n")) {
          if (line.startsWith("worktree=")) {
            projectDir = line.slice(9).trim();
            break;
          }
        }
      }
      const args: string[] = [taskId];
      if (projectDir) args.push(projectDir);

      const result = runBin("rm-cleanup.sh", args);
      if (result.ok) {
        return {
          content: [{ type: "text", text: `Cleanup complete for task "${taskId}".` }],
          details: { taskId, cleaned: true },
        };
      }
      return {
        content: [{ type: "text", text: `Cleanup failed: ${result.stderr || result.stdout}` }],
        details: { taskId, error: result.stderr || result.stdout },
        isError: true,
      };
    },
  });

  pi.registerTool?.({
    name: "rm_wait_for_worker",
    label: "Wait for worker (async)",
    description:
      "Register a non-blocking watch for a worker to reach a semantic status ('blocked', 'completed', 'failed') or a herdr agent state ('idle', 'working', 'done', 'unknown' — liveness comes from herdr, so a worker that never writes a status still fires). Returns immediately. The watch is persisted on disk and re-armed, so registering while the worker is already at that status does not lose the next transition.",
    promptSnippet:
      "Register an async watch for when a worker reaches a target status. Non-blocking - returns immediately.",
    promptGuidelines: [
      "This is NON-BLOCKING. It returns immediately and the extension notifies you asynchronously when the status is reached.",
      "Default timeout is 300 seconds. Set a custom timeout if the task is expected to take longer.",
      "Do NOT sit and wait - just register the watch and continue with other work. You will be notified when the status arrives.",
      "If the worker is already at the target status, you still get a notification for that status (once) and the watch stays armed for the next transition.",
    ],
    parameters: Type.Object({
      taskId: Type.String({ description: "Task identifier" }),
      targetStatus: Type.String({
        description: "Status to wait for (e.g. 'completed', 'blocked', 'failed')",
      }),
      timeout: Type.Optional(Type.Number({ description: "Timeout in seconds (default 300)" })),
      rearm: Type.Optional(
        Type.Boolean({
          description:
            "Keep the watch armed after it fires so later transitions to the target are also notified (default false)",
        }),
      ),
    }),
    execute: async (_toolCallId: string, params: any) => {
      const { taskId, targetStatus, timeout, rearm } = params;

      if (!taskId || typeof taskId !== "string" || taskId === "undefined" || taskId === "null") {
        return {
          content: [
            {
              type: "text",
              text: `Invalid taskId: ${JSON.stringify(taskId)}. You passed a ${typeof taskId} instead of a string. Make sure you are INVOKING the tool with a proper parameter like taskId="fix-auth", not writing it as text.`,
            },
          ],
          details: { error: "invalid taskId", receivedParams: params },
          isError: true,
        };
      }

      const maxWait = timeout ?? 300;
      const args = ["watch", taskId, targetStatus, String(maxWait)];
      if (rearm) args.push("--rearm");
      // Registration is durable (state/notify/watches/<task>.json) and always
      // happens, even when the worker is already at the target status. The old
      // implementation returned early with a stale "already at status" string
      // and never watched the next transition.
      const watch = runBin("rm-notify.sh", args);
      if (!watch.ok) {
        return {
          content: [
            {
              type: "text",
              text: `Could not register watch for "${taskId}": ${watch.stderr || watch.stdout}`,
            },
          ],
          details: { taskId, targetStatus, error: watch.stderr || watch.stdout },
          isError: true,
        };
      }

      const status = readStatus(taskId);
      const msg = readStatusMessage(taskId);
      const already = status === targetStatus;
      const pending = pendingForTask(taskId).length;
      const hint = already
        ? `Worker "${taskId}" is currently at status "${targetStatus}" (message: ${msg}). You will be notified once about this state if it was not already delivered, and the watch stays armed for the next transition${rearm ? "" : " (non-rearm watch fires on this state)"}.`
        : status === "unknown"
          ? `Worker "${taskId}" is not visible yet (spawn may still be starting). The watch will pick up the status file within ~2s.`
          : `Worker "${taskId}" is currently "${status}". You will be notified when it reaches "${targetStatus}".`;

      return {
        content: [
          {
            type: "text",
            text: `Async watch registered (timeout: ${maxWait}s, rearm: ${!!rearm}). ${hint}${
              pending > 0 ? ` Pending manager notifications for this task: ${pending}.` : ""
            }\nContinue with other work.`,
          },
        ],
        details: {
          taskId,
          targetStatus,
          watching: true,
          timeout: maxWait,
          rearm: !!rearm,
          currentStatus: status,
          alreadyAtTarget: already,
          pendingNotifications: pending,
        },
      };
    },
  });

  pi.registerTool?.({
    name: "rm_merge_task",
    label: "Merge task branch",
    description:
      "Merge a completed task's branch into the default branch (local git merge) with a descriptive merge commit message. Only call after the user explicitly confirms they want to merge.",
    promptSnippet:
      "Merge the task branch into the default branch with a descriptive merge message, once the user confirms.",
    promptGuidelines: [
      "ALWAYS ask the user for explicit confirmation before calling this.",
      "Generate a descriptive merge message from the original request, task summary, and implementation report. The subject must state the actual change; never use only the task ID, branch name, or a generic message such as 'Merge task'.",
      "Once merged, the worktree is destroyed — the branch's commits are now in the default branch.",
      "The user still needs to push to the remote manually after the merge.",
    ],
    parameters: Type.Object({
      taskId: Type.String({ description: "Task identifier to merge" }),
      mergeMessage: Type.String({
        description: "Descriptive git merge commit message explaining the actual change",
        minLength: 1,
      }),
    }),
    async execute(_toolCallId: string, params: any) {
      const { taskId, mergeMessage } = params;
      const herdrMeta = join(rmStateDir, "herdr", `${taskId}.meta`);
      let projectDir = "";
      if (existsSync(herdrMeta)) {
        for (const line of readFileSync(herdrMeta, "utf8").split("\n")) {
          if (line.startsWith("git_root=")) {
            projectDir = line.slice(9).trim();
            break;
          }
        }
      }
      const result = runBin("rm-merge.sh", [taskId, projectDir, mergeMessage]);
      if (result.ok) {
        return {
          content: [{ type: "text", text: `Merge complete for task "${taskId}".\n\n${result.stdout}` }],
          details: { taskId, merged: true, output: result.stdout },
        };
      }
      return {
        content: [
          { type: "text", text: `Merge failed for task "${taskId}": ${result.stderr || result.stdout}` },
        ],
        details: { taskId, error: result.stderr || result.stdout },
        isError: true,
      };
    },
  });

  // --- Start polling on load ---
  mkdirSync(workersDir, { recursive: true });
  startPolling();
}

function refreshWorkersShell(
  state: RenderState,
  theme: any,
  isError: boolean,
  isPartial: boolean,
): Box {
  const background = isPartial
    ? (text: string) => theme.bg("toolPendingBg", text)
    : isError
      ? (text: string) => theme.bg("toolErrorBg", text)
      : (text: string) => theme.bg("toolSuccessBg", text);
  const shell = state.shell ?? new Box(1, 1, background);
  state.shell = shell;
  shell.setBgFn(background);
  shell.clear();
  for (const row of state.rows) {
    shell.addChild(row);
  }
  return shell;
}
