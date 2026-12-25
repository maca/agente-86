import test from "node:test";
import assert from "node:assert/strict";
import { ExtensionCore, encodeCoreFrame, messagesFromBranch, sessionMeta, type PiContextLike, type PiLike } from "../src/extension-core.ts";
import {
  MAX_FIELD_CHARS,
  MAX_FRAME_BYTES,
  MAX_MESSAGES_PER_SESSION,
  type ExtensionFrame,
  type TaskRecord,
  type WireMessage,
} from "../src/protocol.ts";
import type { TaskSource } from "../src/tasks.ts";

function fixture(overrides: Partial<PiContextLike> = {}): PiContextLike {
  return {
    cwd: "/work",
    sessionManager: {
      getSessionId: () => "session-1",
      getSessionName: () => "test session",
      getBranch: () => [
        { type: "message", message: { role: "user", content: "hello" } },
        { type: "compaction", summary: "summary", tokensBefore: 42, timestamp: "2026-01-01T00:00:00Z" },
      ],
    },
    model: { id: "model-a", provider: "provider-a", thinkingLevelMap: { off: "off", high: "high", max: null } },
    scopedModels: [],
    modelRegistry: { getAvailable: () => [{ id: "model-b", provider: "provider-b" }] },
    thinkingLevel: "high",
    isIdle: () => true,
    ...overrides,
  };
}

function assistant(text: string, extra: unknown[] = []): Record<string, unknown> {
  return { role: "assistant", content: [{ type: "text", text }, ...extra] };
}

test("branch snapshots include messages and compaction summaries", () => {
  const ctx = fixture();
  const messages = messagesFromBranch(ctx.sessionManager?.getBranch?.());
  assert.equal(messages[0].role, "user");
  assert.equal(messages[1].role, "compactionSummary");
  assert.equal(messages[1].tokensBefore, 42);
  const meta = sessionMeta({}, ctx);
  assert.equal(meta.model, "provider-a/model-a");
  assert.deepEqual(meta.models, ["provider-b/model-b"]);
  assert.deepEqual(meta.thinkingLevels, ["off", "high"]);
});

test("branch snapshots build only the messages the daemon retains", () => {
  const entries = Array.from({ length: MAX_MESSAGES_PER_SESSION + 5 }, (_, index) => ({
    type: "message",
    get message(): WireMessage {
      if (index < 5) throw new Error("an expired message was read");
      return { role: "user", content: String(index) };
    },
  }));
  const messages = messagesFromBranch(entries);
  assert.equal(messages.length, MAX_MESSAGES_PER_SESSION);
  assert.equal(messages[0].content, "5");
  assert.equal(messages.at(-1)?.content, String(MAX_MESSAGES_PER_SESSION + 4));
});

test("history and live messages are field-limited, chunked, and replaced before exceeding a frame", async () => {
  const oversized: WireMessage = {
    role: "toolResult",
    toolCallId: "call-large",
    toolName: "bash",
    content: Array.from({ length: 90 }, () => ({ type: "text", text: "x".repeat(MAX_FIELD_CHARS) })),
  };
  const image = { type: "image", mimeType: "image/png", data: `AAAA${"A".repeat(MAX_FIELD_CHARS)}` };
  const branch = [
    { type: "message", message: { role: "user", content: "y".repeat(MAX_FIELD_CHARS + 100) } },
    { type: "message", message: { role: "user", content: [image] } },
    ...Array.from({ length: 24 }, (_, index) => ({
      type: "message",
      message: { role: "user", content: `${index}:${"z".repeat(MAX_FIELD_CHARS)}` },
    })),
    { type: "message", message: oversized },
  ];
  const frames: ExtensionFrame[] = [];
  const core = new ExtensionCore({}, fixture({ sessionManager: { getSessionId: () => "session-1", getBranch: () => branch } }), (frame) => {
    frames.push(frame);
  });
  core.start();
  await core.whenIdle();
  const chunks = frames.filter((frame) => frame.op === "snapshotChunk");
  assert.ok(chunks.length > 1);
  assert.ok(frames.some((frame) => frame.op === "snapshotStart"));
  assert.ok(frames.some((frame) => frame.op === "snapshotEnd"));
  for (const frame of frames) assert.ok(Buffer.byteLength(encodeCoreFrame(frame)) <= MAX_FRAME_BYTES);
  const messages = chunks.flatMap((frame) => frame.messages);
  assert.equal(messages[0].content?.length, MAX_FIELD_CHARS);
  assert.equal((messages[1].content as Record<string, unknown>[])[0].type, "text");
  assert.match(String((messages[1].content as Record<string, unknown>[])[0].text), /Image omitted/);
  assert.equal(messages.at(-1)?.role, "toolResult");
  assert.equal(messages.at(-1)?.toolCallId, "call-large");
  assert.equal(messages.at(-1)?.toolName, "bash");
  assert.match(JSON.stringify(messages.at(-1)?.content), /Message omitted/);

  core.handleEvent("message_end", { message: oversized });
  await core.whenIdle();
  const live = frames.at(-1);
  assert.equal(live?.op, "event");
  assert.equal(live.t, "message");
  assert.equal(live.message.toolCallId, "call-large");
  assert.match(JSON.stringify(live.message.content), /Message omitted/);
  assert.ok(Buffer.byteLength(encodeCoreFrame(live)) <= MAX_FRAME_BYTES);
});

test("streaming updates use deltas for stable blocks and full partials for structure", async () => {
  const frames: ExtensionFrame[] = [];
  const core = new ExtensionCore({}, fixture(), (frame) => { frames.push(frame); });
  core.handleEvent("message_start", { message: assistant("a") });
  core.handleEvent("message_update", {
    message: assistant("ab"),
    assistantMessageEvent: { type: "text_delta", contentIndex: 0, delta: "b" },
  });
  core.handleEvent("message_update", {
    message: assistant("ab", [{ type: "thinking", thinking: "why" }]),
    assistantMessageEvent: { type: "thinking_start", contentIndex: 1 },
  });
  core.handleEvent("message_end", { message: assistant("ab", [{ type: "thinking", thinking: "why" }]) });
  await core.whenIdle();
  const events = frames.filter((frame) => frame.op === "event");
  assert.equal(events[0].t, "partial");
  assert.equal(events[1].t, "delta");
  assert.equal(events[1].contentIndex, 0);
  assert.equal(events[2].t, "partial");
  assert.equal(events[3].t, "message");
  assert.equal(core.partial, null);
});

test("tool lifecycle and toolResult messages update tool state", async () => {
  const frames: ExtensionFrame[] = [];
  const core = new ExtensionCore({}, fixture(), (frame) => { frames.push(frame); });
  core.handleEvent("tool_execution_start", { toolCallId: "call-1", toolName: "bash" });
  core.handleEvent("tool_execution_update", { toolCallId: "call-1", toolName: "bash", partialResult: { content: "working" } });
  core.handleEvent("tool_execution_end", { toolCallId: "call-1", toolName: "bash", isError: false, durationMs: 12 });
  assert.equal(core.tools.get("call-1")?.status, "done");
  core.handleEvent("message_end", { message: { role: "toolResult", toolCallId: "call-1", toolName: "bash", content: [] } });
  assert.equal(core.tools.has("call-1"), false);
  await core.whenIdle();
  assert.deepEqual(frames.filter((frame) => frame.op === "event").map((frame) => frame.t), ["tool", "tool", "tool", "message"]);
});

test("commands dispatch to Pi and report unavailable operations", async () => {
  const calls: unknown[] = [];
  const pi: PiLike = {
    sendUserMessage: (text, options) => { calls.push(["prompt", text, options]); },
    setModel: async (model) => { calls.push(["model", model.id]); return true; },
    setThinkingLevel: (level) => { calls.push(["thinking", level]); },
  };
  const ctx = fixture({
    isIdle: () => false,
    abort: () => { calls.push(["abort"]); },
    compact: (options) => { calls.push(["compact", options]); },
    newSession: () => { calls.push(["new"]); },
  });
  const frames: ExtensionFrame[] = [];
  const core = new ExtensionCore(pi, ctx, (frame) => { frames.push(frame); });
  await core.dispatch({ sessionId: "session-1", action: "prompt", text: "next", mode: "steer" });
  await core.dispatch({ sessionId: "session-1", action: "abort" });
  await core.dispatch({ sessionId: "session-1", action: "compact", text: "focus" });
  await core.dispatch({ sessionId: "session-1", action: "new" });
  await core.dispatch({ sessionId: "session-1", action: "model", model: "provider-b/model-b" });
  await core.dispatch({ sessionId: "session-1", action: "thinking", level: "low" });
  assert.deepEqual(calls[0], ["prompt", "next", { deliverAs: "steer" }]);
  assert.deepEqual(calls.slice(1, 4), [["abort"], ["compact", { customInstructions: "focus" }], ["new"]]);
  assert.deepEqual(calls[4], ["model", "model-b"]);
  assert.deepEqual(calls[5], ["thinking", "low"]);
  const noNew = new ExtensionCore({}, fixture({ newSession: undefined }), (frame) => { frames.push(frame); });
  await noNew.dispatch({ sessionId: "session-1", action: "new" });
  await noNew.whenIdle();
  assert.equal(frames.at(-1)?.t, "notice");
});

test("new command uses command context provider when available", async () => {
  const calls: unknown[] = [];
  const frames: ExtensionFrame[] = [];
  let commandCtx: { newSession?(): unknown | Promise<unknown> } | undefined;
  const core = new ExtensionCore({}, fixture({ newSession: undefined }), (frame) => { frames.push(frame); }, {
    commandContextProvider: () => commandCtx,
  });

  // Before provider is set: should send notice
  await core.dispatch({ sessionId: "session-1", action: "new" });
  await core.whenIdle();
  const noticeFrame = frames.find((f) => f.op === "event" && f.t === "notice");
  assert.ok(noticeFrame, "expected a notice frame");
  assert.equal(noticeFrame.text, "Run /webchat in the terminal once to enable new sessions");
  assert.equal(calls.length, 0);

  // After provider is set: should call newSession on the command context
  commandCtx = { newSession: () => { calls.push(["new"]); } };
  await core.dispatch({ sessionId: "session-1", action: "new" });
  await core.whenIdle();
  assert.deepEqual(calls, [["new"]]);
});

function task(id: string, status: TaskRecord["status"], extra: Partial<TaskRecord> = {}): TaskRecord {
  return {
    id,
    subject: `Task ${id}`,
    description: `Description ${id}`,
    status,
    blocks: [],
    blockedBy: [],
    metadata: {},
    ...extra,
  };
}

test("task snapshots load, update after task tools and watcher changes, and resync", async () => {
  let current = [task("1", "pending")];
  let watchListener: ((tasks: TaskRecord[]) => void) | undefined;
  const source: TaskSource = {
    read: async () => current,
    watch: (onChange) => {
      watchListener = onChange;
      return () => { watchListener = undefined; };
    },
  };
  const frames: ExtensionFrame[] = [];
  const core = new ExtensionCore({}, fixture(), (frame) => { frames.push(frame); }, { taskSource: source });
  core.start();
  await core.refreshTasks();
  const initial = frames.filter((frame) => frame.op === "tasks");
  assert.equal(initial.length, 1);
  assert.deepEqual(initial[0].tasks.map((item) => item.status), ["pending"]);

  current = [task("1", "in_progress", { activeForm: "Working" })];
  core.handleEvent("tool_execution_end", { toolCallId: "call-1", toolName: "TaskUpdate", isError: false });
  await core.refreshTasks();
  const afterTool = frames.filter((frame) => frame.op === "tasks");
  assert.equal(afterTool.length, 2);
  assert.equal(afterTool[1].tasks[0].status, "in_progress");

  watchListener?.([task("1", "completed"), task("2", "pending", { blockedBy: ["1"] })]);
  const afterWatch = frames.filter((frame) => frame.op === "tasks");
  assert.equal(afterWatch.length, 3);
  assert.equal(afterWatch[2].tasks[1].blockedBy[0], "1");

  watchListener?.([task("1", "completed"), task("2", "pending", { blockedBy: ["1"] })]);
  assert.equal(frames.filter((frame) => frame.op === "tasks").length, 3);
  core.stop();
  assert.equal(watchListener, undefined);
});

test("task state is included when the queue resynchronizes after overflow", async () => {
  const source: TaskSource = {
    read: async () => [task("1", "pending")],
    watch: () => () => {},
  };
  const frames: ExtensionFrame[] = [];
  let release!: () => void;
  const core = new ExtensionCore({}, fixture(), (frame) => {
    frames.push(frame);
    if (frames.length === 2) return new Promise<void>((resolve) => { release = resolve; });
  }, { maxQueue: 3, taskSource: source });
  core.start();
  await core.refreshTasks();
  core.handleEvent("agent_start", {});
  core.handleEvent("agent_start", {});
  core.handleEvent("agent_start", {});
  release();
  await core.whenIdle();
  assert.ok(frames.some((frame) => frame.op === "tasks" && frame.tasks[0]?.id === "1"));
});

test("bounded queue drops overflow and resynchronizes with a snapshot", async () => {
  const frames: ExtensionFrame[] = [];
  let release!: () => void;
  const core = new ExtensionCore({}, fixture(), (frame) => {
    frames.push(frame);
    if (frames.length === 1) return new Promise<void>((resolve) => { release = resolve; });
  }, { maxQueue: 2 });
  core.start();
  core.handleEvent("agent_start", {});
  core.handleEvent("agent_settled", {});
  assert.ok(core.queue.overflows >= 1);
  assert.ok(core.queue.dropped > 0);
  release();
  await core.whenIdle();
  assert.ok(frames.filter((frame) => frame.op === "snapshotStart").length >= 1);
  assert.ok(frames.some((frame) => frame.op === "hello"));
});
