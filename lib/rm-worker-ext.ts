// firstmate-rm worker extension for spawned Pi agents.
//
// Provides:
//   - rm_report_status - report working, blocked, completed status
//   - rm_read_answer - read blocking answer from main agent
//   - rm_write_done_report - write a done report with summary
//
// The worker commits changes to the task branch and reports completion.
// Pushing, PR creation, and merging are done manually by the user.
//
// Communicates with the main agent exclusively via filesystem files under
// state/workers/<task-id>.*  The main agent's rm-watch extension polls
// these files asynchronously — no pane output is captured.
//
// Additionally fires a herdr notification as immediate UI feedback.

import {
  existsSync,
  readFileSync,
  writeFileSync,
  appendFileSync,
  mkdirSync,
  renameSync,
  unlinkSync,
} from "node:fs";
import { join, resolve, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { execSync } from "node:child_process";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { StringEnum } from "@earendil-works/pi-ai";
import { Type } from "typebox";

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");

const rmHome = process.env.RM_HOME || root;
const rmTaskId = process.env.RM_TASK_ID || "unknown";
const rmStateDir = process.env.RM_STATE_OVERRIDE || join(rmHome, "state");
const workersDir = join(rmStateDir, "workers");

// Ensure workers dir exists
mkdirSync(workersDir, { recursive: true });

// File helpers
const statusFile = () => join(workersDir, `${rmTaskId}.status`);
const lastMsgFile = () => join(workersDir, `${rmTaskId}.lastmsg`);
const blockingQuestionFile = () => join(workersDir, `${rmTaskId}.blocking-question`);
const blockingAnswerFile = () => join(workersDir, `${rmTaskId}.blocking-answer`);
const doneReportFile = () => join(workersDir, `${rmTaskId}.done-report`);
const sessionInfoFile = () => join(workersDir, `${rmTaskId}.session`);
const statusLogFile = () => join(workersDir, `${rmTaskId}.statuslog`);
const outboxFile = () => join(workersDir, `${rmTaskId}.outbox`);
const inboundFile = () => join(workersDir, `${rmTaskId}.inbound`);

// Current status revision. Written into the status file and the append-only
// status log so the manager's poller can tell two writes apart even when they
// land in the same second.
function currentRev(): number {
  try {
    const content = readFileSync(statusFile(), "utf8");
    const match = content.match(/^rev=(\d+)$/m);
    return match ? Number.parseInt(match[1], 10) : 0;
  } catch {
    return 0;
  }
}

// Atomic status write (tmp file + rename) plus one line in the status log.
// The log is the durable notification queue: no transition is lost if the
// manager polls late or misses a poll entirely.
function writeStatus(status: string, message: string) {
  const ts = Math.floor(Date.now() / 1000);
  const rev = currentRev() + 1;
  const content =
    [
      `status=${status}`,
      `message=${message}`,
      `ts=${ts}`,
      `rev=${rev}`,
      `worker_id=worker-${rmTaskId}`,
    ].join("\n") + "\n";
  const file = statusFile();
  const tmp = `${file}.${process.pid}.${Date.now()}.tmp`;
  writeFileSync(tmp, content, "utf8");
  renameSync(tmp, file);
  try {
    appendFileSync(
      statusLogFile(),
      `${JSON.stringify({ task_id: rmTaskId, status, message, ts, rev })}\n`,
      "utf8",
    );
  } catch {
    // The status file itself is still authoritative; the poller falls back to
    // comparing the full status file content when no log entry exists.
  }
}

// Note: the status file is overwritten atomically by writeStatus(); appending
// free-form event lines into it (the old appendStatus) left stale keys behind
// and made the status file disagree with the status log. Events go to the
// status log instead.

function writeFileStr(path: string, content: string) {
  writeFileSync(path, `${content}\n`, "utf8");
}

function readFileStr(path: string): string | null {
  if (!existsSync(path)) return null;
  return readFileSync(path, "utf8").trim();
}

function runBash(command: string): { ok: boolean; stdout: string; stderr: string } {
  try {
    const stdout = execSync(command, { encoding: "utf8", maxBuffer: 10 * 1024 * 1024 }).trim();
    return { ok: true, stdout, stderr: "" };
  } catch (e: any) {
    return { ok: false, stdout: e.stdout?.trim() ?? "", stderr: e.stderr?.trim() ?? e.message ?? "" };
  }
}

// Fire a herdr notification for immediate UI feedback.
// The main agent's watch extension also picks this up via filesystem polling.
function sendHerdrNotification(title: string, body: string, sound?: string) {
  const soundFlag = sound ? ` --sound ${sound}` : "";
  try {
    execSync(
      `herdr notification show ${JSON.stringify(title)} --body ${JSON.stringify(body)}${soundFlag}`,
      { encoding: "utf8", stdio: "ignore", timeout: 3000 },
    );
  } catch (e: any) {
    // Best-effort UI cue only: the filesystem status/statuslog is the durable
    // channel. Say so out loud instead of failing silently.
    console.error(`[rm] note: herdr notification failed: ${e?.message ?? e}`);
  }
}

// Status-to-notification mapping
type StatusSound = "none" | "done" | "request" | undefined;
const statusSounds: Record<string, StatusSound> = {
  blocked: "request",
  completed: "done",
  failed: "request",
};

function notifyMain(status: string, message: string) {
  // 1) Write status to filesystem (primary channel — consumed by rm-watch)
  writeStatus(status, message);

  // 2) Fire a herdr notification (secondary channel — immediate UI cue)
  const sound = statusSounds[status];
  sendHerdrNotification(
    `Worker ${rmTaskId}: ${status}`,
    message,
    sound,
  );
}

// --- status reporting with same-turn idempotency ---------------------------
//
// Writing a blocking question implies "blocked". rm_write_blocking_question
// therefore performs the status write itself, so a question can never exist
// without the manager being notified (previously a worker that wrote a question
// and then slept left the manager uninformed). A worker that also calls
// rm_report_status("blocked") in the same turn is collapsed into the same
// transition: one blocking event, one notification.
let turnCounter = 0;
let blockedTurn = -1;

function readStatusValue(): string {
  try {
    const content = readFileSync(statusFile(), "utf8");
    const match = content.match(/^status=(.*)$/m);
    return match ? match[1].trim() : "unknown";
  } catch {
    return "unknown";
  }
}

// Writes a transition unless it would duplicate a 'blocked' already reported in
// this turn. Returns whether the status was written.
function reportStatus(status: string, message: string): boolean {
  if (status === "blocked" && blockedTurn === turnCounter) return false;
  notifyMain(status, message);
  if (status === "blocked") blockedTurn = turnCounter;
  return true;
}

const blockingQuestionRel = () => `state/workers/${rmTaskId}.blocking-question`;

// Persist the pi session ID so the main agent can resume this session.
// The session-id was set at launch via --session-id rm-<task-id>,
// so the main agent can resume it with `pi --session rm-<task-id>`.
function persistSessionInfo() {
  const sessionId = process.env.PI_SESSION_ID;
  if (sessionId) {
    writeFileStr(sessionInfoFile(), `session_id=${sessionId}\n`);
  }
}

export default function (pi: ExtensionAPI) {
  pi.on?.("session_start", () => {
    mkdirSync(workersDir, { recursive: true });
    notifyMain("working", "Worker pi agent started");
    writeFileStr(lastMsgFile(), "Worker agent started and ready.");
  });

  // A turn boundary resets the "blocked already reported" dedupe: a worker that
  // blocks again in a later turn must notify the manager again.
  pi.on?.("turn_start", (() => {
    turnCounter += 1;
  }) as any);

  pi.on?.("session_shutdown", () => {
    // Persist session info on shutdown so the main agent can find it
    persistSessionInfo();
  });

  // Record every inbound user message (including messages the manager types
  // into this pane). rm-send.sh appends "[rm-msg:<id>]" to each message; we
  // strip it before the model sees it and journal "consumed" in the outbox so
  // the manager can distinguish "typed into the pane" from "pi received it"
  // (pi queues input typed while it is busy until the current turn ends).
  const RM_MSG_MARKER = /\[rm-msg:([A-Za-z0-9._-]+)\]/;
  pi.on?.("input", ((event: any) => {
    try {
      const text = String(event?.text ?? "");
      if (!text) return undefined;
      const match = text.match(RM_MSG_MARKER);
      const id = match ? match[1] : null;
      const ts = Date.now();
      appendFileSync(
        inboundFile(),
        `${JSON.stringify({
          task_id: rmTaskId,
          id,
          ts,
          source: event?.source ?? "unknown",
          streaming: event?.streamingBehavior ?? null,
          chars: text.length,
          preview: text.slice(0, 160),
        })}\n`,
        "utf8",
      );
      if (id) {
        appendFileSync(
          outboxFile(),
          `${JSON.stringify({ id, task_id: rmTaskId, ts, event: "consumed" })}\n`,
          "utf8",
        );
        const cleaned = text.replace(RM_MSG_MARKER, "").replace(/\n{3,}/g, "\n\n").trimEnd();
        return { action: "transform", text: cleaned };
      }
    } catch (e: any) {
      console.error(`[rm] note: could not record inbound message: ${e?.message ?? e}`);
    }
    return undefined;
  }) as any);

  // --- Tools ---

  pi.registerTool?.({
    name: "rm_report_status",
    label: "Report status",
    description: "Report your current status back to the main pi agent. Use 'blocked' when you need user input, 'completed' when finished implementing, or 'working' for progress updates.",
    promptSnippet: "Report your current work status to the main pi agent.",
    promptGuidelines: [
      "Use status 'working' for progress updates (e.g., 'working on X module').",
      "Use status 'blocked' when you need user input or guidance. Prefer rm_write_blocking_question: writing a question implies blocked and reports it for you. If you call both in one turn, the duplicate is collapsed (one notification).",
      "Status is the only channel the manager polls — a question file alone is not enough. Always end a blocking turn with a status write (rm_write_blocking_question does it for you).",
      "Use status 'completed' when you have finished implementing and committed your changes. Also call rm_write_done_report and rm_write_last_message before reporting completed. The user will push and merge manually.",
      "Use status 'failed' if the task cannot be completed.",
    ],
    parameters: Type.Object({
      status: StringEnum(["working", "blocked", "completed", "failed"] as const, { description: "Your current status" }),
      message: Type.String({ description: "A brief message describing your status" }),
    }),
    async execute(_toolCallId, params) {
      const { status, message } = params;
      const notified = reportStatus(status, message);
      // Persist session info on final statuses so the main agent can resume
      if (status === "completed" || status === "failed") {
        persistSessionInfo();
      }
      // A duplicate 'blocked' in the same turn is intentional: the blocking
      // question already reported it.
      const text = notified
        ? `Status reported: ${status} — ${message}`
        : `Status '${status}' was already reported in this turn by rm_write_blocking_question; no duplicate notification was sent.`;
      return {
        content: [{ type: "text", text }],
        details: { status, message, notified },
      };
    },
  });

  pi.registerTool?.({
    name: "rm_write_blocking_question",
    label: "Write blocking question",
    description: "Write a blocking question for the main pi agent. Writing a question implies 'blocked': this tool also reports the blocked status (with a message naming the question file), so the manager is notified. The main agent reads the question and answers via rm_answer_worker.",
    promptSnippet: "Write a question to the main pi agent when you need guidance or input to continue.",
    promptGuidelines: [
      "Writing a question implies 'blocked': this tool reports the blocked status for you (one notification, no duplicate if you also call rm_report_status with status=blocked in the same turn).",
      "Describe clearly what you need: what decision or information is blocking you.",
      "After the main pi agent provides the answer, call rm_read_blocking_answer to read it.",
      "Status is the only channel the manager polls — never write a question and then just wait/sleep without a status write.",
    ],
    parameters: Type.Object({
      question: Type.String({ description: "Your question or what you need from the user" }),
    }),
    async execute(_toolCallId, params) {
      const { question } = params;
      writeFileStr(blockingQuestionFile(), question);
      // A question without a status write used to leave the manager blind.
      // Writing the question *is* the blocked event, so perform that write here
      // (idempotent inside one turn).
      const rel = blockingQuestionRel();
      const notified = reportStatus("blocked", `Blocked: question written to ${rel}`);
      const text = notified
        ? `Blocking question written to ${rel}. The manager was notified (status blocked). Wait for the answer, then call rm_read_blocking_answer.`
        : `Blocking question written to ${rel}. Status was already reported as blocked in this turn, so no duplicate notification was sent. Wait for the answer, then call rm_read_blocking_answer.`;
      return {
        content: [{ type: "text", text }],
        details: { question, notified, questionFile: rel },
      };
    },
  });

  pi.registerTool?.({
    name: "rm_read_blocking_answer",
    label: "Read blocking answer",
    description: "Read the answer from the main pi agent. Call this after writing a blocking question. On success the question/answer files are consumed and the status returns to 'working'. If no answer is available yet, it will say so.",
    promptSnippet: "Check if the main pi agent has provided an answer to your blocking question.",
    promptGuidelines: [
      "If no answer is available yet, wait a bit and try again.",
      "Once you have the answer, continue implementing the task (the status is set back to 'working' automatically).",
    ],
    parameters: Type.Object({}),
    async execute() {
      const answer = readFileStr(blockingAnswerFile());
      if (answer) {
        // Consume the answer once (unlink so an empty file cannot be mistaken
        // for a real, empty answer).
        try { unlinkSync(blockingAnswerFile()); } catch {}
        try { unlinkSync(blockingQuestionFile()); } catch {}
        // The blocking event is over: drop the stale 'blocked' status so the
        // next question is a fresh event (otherwise a leftover 'blocked' would
        // swallow the notification for the next block). The last message is
        // written before the status so the status file stays the newest
        // artefact — the manager's safety net treats anything newer than the
        // status write as an unreported artefact.
        writeFileStr(lastMsgFile(), `Received answer from main agent: ${answer}`);
        writeStatus("working", "Received answer from main agent; resuming");
        return {
          content: [{ type: "text", text: `Answer from main agent:\n\n${answer}\n\nContinue implementing the task. When done, commit your changes and report 'completed'.` }],
          details: { answer },
        };
      }
      return {
        content: [{ type: "text", text: "No answer available yet. The main agent may still be reviewing your question. Try again shortly." }],
        details: {},
      };
    },
  });

  pi.registerTool?.({
    name: "rm_write_last_message",
    label: "Write last message",
    description: "Write the last message that summarizes what you did. Call this before reporting 'completed' status.",
    promptSnippet: "Write a summary of what was accomplished for the main pi agent to present to the user.",
    promptGuidelines: [
      "Provide a clear, concise summary of what was implemented.",
      "Include what changes were made, key decisions, and any important details.",
      "Call this BEFORE rm_report_status with status=completed.",
    ],
    parameters: Type.Object({
      message: Type.String({ description: "The summary message to send to the main agent" }),
    }),
    async execute(_toolCallId, params) {
      const { message } = params;
      writeFileStr(lastMsgFile(), message);
      return {
        content: [{ type: "text", text: `Last message written.` }],
        details: { message },
      };
    },
  });

  pi.registerTool?.({
    name: "rm_write_done_report",
    label: "Write done report",
    description: "Write a done report describing the implementation approach. Call this before reporting 'completed' status. Writing it while the status is 'blocked' or unknown is a protocol error: the report is written with a warning line and the manager is not told the task finished (the status write is what notifies the manager).",
    promptSnippet: "Write a detailed report of what was accomplished, to be persisted for the main agent.",
    promptGuidelines: [
      "Describe the implementation approach, key changes made, and any challenges.",
      "This is saved for the main agent to read when you report 'completed'.",
      "The user will push and merge manually after you report completed.",
    ],
    parameters: Type.Object({
      report: Type.String({ description: "The implementation report" }),
    }),
    async execute(_toolCallId, params) {
      const { report } = params;
      const status = readStatusValue();
      let body = report;
      let warning: string | null = null;
      // A done report is expected while the worker is "working" (report first,
      // then report 'completed'). Writing one while the status is blocked or
      // unknown means the manager may never learn the work finished, so record
      // the protocol error in the report and say it out loud. Do not
      // auto-complete: the worker may still be mid-task. The manager's artefact
      // safety net surfaces such a report even without a status write.
      const suspicious = status !== "working" && status !== "completed" && status !== "failed";
      if (suspicious) {
        warning = `[rm-warning] rm_write_done_report was called while status was "${status}" (expected "working", then a completed/failed status). This write does not notify the manager by itself — report a final status when the work is done.`;
        body = `${warning}\n\n${report}`;
        console.error(`[rm] warning: done report written for ${rmTaskId} while status was "${status}"`);
      }
      writeFileStr(doneReportFile(), body);
      return {
        content: [
          {
            type: "text",
            text: warning
              ? `Done report written, but the status was "${status}", not completed/failed.\n${warning}`
              : `Done report written.`,
          },
        ],
        details: { report: body, statusAtWrite: status, protocolWarning: !!warning },
      };
    },
  });


}
