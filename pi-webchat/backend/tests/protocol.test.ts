import test from "node:test";
import assert from "node:assert/strict";
import { homedir } from "node:os";
import { join } from "node:path";
import {
  decodeCommand,
  defaultSocketPath,
  decodeExtensionFrame,
  decodeServerEvent,
  decodeSnapshot,
  decodeTaskRecord,
  encodeCommand,
  encodeExtensionFrame,
  normalizeSessionMeta,
  truncateFields,
} from "../src/protocol.ts";

test("default socket path is fixed under the home directory", () => {
  const state = process.env.XDG_STATE_HOME;
  const runtime = process.env.XDG_RUNTIME_DIR;
  process.env.XDG_STATE_HOME = "/xdg-state";
  process.env.XDG_RUNTIME_DIR = "/xdg-runtime";
  try {
    assert.equal(defaultSocketPath(), join(homedir(), ".local", "state", "pi-webchat", "agent.sock"));
  } finally {
    if (state === undefined) delete process.env.XDG_STATE_HOME;
    else process.env.XDG_STATE_HOME = state;
    if (runtime === undefined) delete process.env.XDG_RUNTIME_DIR;
    else process.env.XDG_RUNTIME_DIR = runtime;
  }
});

test("session metadata has protocol defaults", () => {
  const meta = normalizeSessionMeta({ id: "session-1", usage: { cost: { total: 1.25 } } });
  assert.equal(meta.id, "session-1");
  assert.equal(meta.status, "offline");
  assert.equal(meta.controllable, true);
  assert.equal(meta.updatedAt, 0);
  assert.deepEqual(meta.models, []);
  assert.equal(meta.usage?.cost, 1.25);
  assert.throws(() => normalizeSessionMeta({}), /id/);
});

test("commands validate actions and encode without a wrapper", () => {
  const command = decodeCommand({ sessionId: "s", action: "prompt", text: "hello", mode: "steer" });
  assert.deepEqual(command, { sessionId: "s", action: "prompt", text: "hello", mode: "steer" });
  assert.equal(encodeCommand(command), JSON.stringify(command));
  assert.throws(() => decodeCommand({ sessionId: "s", action: "prompt", text: "x", mode: "next" }), /mode/);
  assert.throws(() => decodeCommand({ sessionId: "s", action: "unknown" }), /action/);
});

test("snapshot and server event decoding preserve wire messages", () => {
  const snapshot = decodeSnapshot({
    meta: { id: "s" },
    messages: [{ role: "user", content: "hello" }, { role: "future", value: 1 }],
    partial: null,
    tools: [{ toolCallId: "c", toolName: "bash", status: "running" }],
  });
  assert.equal(snapshot.messages[1].role, "future");
  assert.equal(snapshot.tools[0].startedAt, 0);
  assert.deepEqual(snapshot.tasks, []);
  const delta = decodeServerEvent({ t: "delta", sessionId: "s", contentIndex: 2, kind: "thinking", delta: "" });
  assert.deepEqual(delta, { t: "delta", sessionId: "s", contentIndex: 2, kind: "thinking", delta: "" });
  assert.throws(() => decodeServerEvent({ t: "not-an-event" }), /unknown/);
});

test("task records decode with defaults and stay separate from session metadata", () => {
  const task = decodeTaskRecord({
    id: "1",
    subject: "Build the task drawer",
    status: "in_progress",
    activeForm: "Building the task drawer",
    owner: "agent-1",
    blockedBy: ["0"],
    metadata: { agentId: "agent-1" },
  });
  assert.deepEqual(task, {
    id: "1",
    subject: "Build the task drawer",
    description: "",
    status: "in_progress",
    activeForm: "Building the task drawer",
    owner: "agent-1",
    blocks: [],
    blockedBy: ["0"],
    metadata: { agentId: "agent-1" },
  });
  assert.throws(() => decodeTaskRecord({ subject: "missing id" }), /task id/);
  assert.deepEqual(
    decodeSnapshot({ meta: { id: "s" }, tasks: [{ id: "1", subject: "Done", status: "completed" }] }).tasks,
    [{ id: "1", subject: "Done", description: "", status: "completed", blocks: [], blockedBy: [], metadata: {} }],
  );
  assert.deepEqual(
    decodeServerEvent({ t: "tasks", sessionId: "s", tasks: [{ id: "1", subject: "Pending", status: "pending" }] }),
    { t: "tasks", sessionId: "s", tasks: [{ id: "1", subject: "Pending", description: "", status: "pending", blocks: [], blockedBy: [], metadata: {} }] },
  );
  const frame = decodeExtensionFrame({ op: "tasks", sessionId: "s", tasks: [{ id: "2", subject: "Next" }] });
  assert.equal(frame.op, "tasks");
  assert.equal(frame.tasks[0].subject, "Next");
});

test("chunked snapshot frames retain their sequence identity", () => {
  assert.deepEqual(
    decodeExtensionFrame({ op: "snapshotStart", sessionId: "s", snapshotId: "7" }),
    { op: "snapshotStart", sessionId: "s", snapshotId: "7" },
  );
  assert.deepEqual(
    decodeExtensionFrame({ op: "snapshotChunk", sessionId: "s", snapshotId: "7", messages: [{ role: "user", content: "hello" }] }),
    { op: "snapshotChunk", sessionId: "s", snapshotId: "7", messages: [{ role: "user", content: "hello" }] },
  );
  assert.deepEqual(
    decodeExtensionFrame({ op: "snapshotEnd", sessionId: "s", snapshotId: "7" }),
    { op: "snapshotEnd", sessionId: "s", snapshotId: "7" },
  );
  assert.throws(() => decodeExtensionFrame({ op: "snapshotEnd", sessionId: "s" }), /snapshotId/);
});

test("field truncation replaces oversized image data instead of corrupting base64", () => {
  const value = truncateFields({
    content: [
      { type: "image", mimeType: "image/png", data: "AAAA" },
      { type: "image", mimeType: "image/png", data: "A".repeat(100_001) },
    ],
  }) as { content: Record<string, unknown>[] };
  assert.equal(value.content[0].type, "image");
  assert.equal(value.content[1].type, "text");
  assert.match(String(value.content[1].text), /Image omitted/);
});

test("file frames decode strictly in both directions", () => {
  assert.deepEqual(
    decodeExtensionFrame({ op: "fileOpen", sessionId: "s", requestId: "r", fileId: "call-1" }),
    { op: "fileOpen", sessionId: "s", requestId: "r", fileId: "call-1" },
  );
  assert.deepEqual(
    decodeExtensionFrame({ op: "fileNext", sessionId: "s", requestId: "r" }),
    { op: "fileNext", sessionId: "s", requestId: "r" },
  );
  const meta = decodeExtensionFrame({
    op: "fileMeta", sessionId: "s", requestId: "r", name: "a.txt", mimeType: "text/plain", size: 0, changed: false,
  });
  assert.equal(meta.op, "fileMeta");
  assert.equal(meta.size, 0);
  assert.throws(() => decodeExtensionFrame({
    op: "fileMeta", sessionId: "s", requestId: "r", name: "a", mimeType: "x", size: -1, changed: false,
  }), /size/);
  assert.throws(() => decodeExtensionFrame({
    op: "fileMeta", sessionId: "s", requestId: "r", name: "a", mimeType: "x", size: 0, changed: "no",
  }), /changed/);
  assert.throws(() => decodeExtensionFrame({ op: "fileChunk", sessionId: "s", requestId: "r" }), /data/);
  assert.throws(() => decodeExtensionFrame({
    op: "fileError", sessionId: "s", requestId: "r", code: "other", message: "x",
  }), /code/);
});

test("extension frames are newline JSON in both directions", () => {
  const frame = decodeExtensionFrame({ op: "event", sessionId: "s", t: "notice", level: "info", text: "done" });
  assert.equal(frame.op, "event");
  assert.equal(encodeExtensionFrame(frame), '{"op":"event","sessionId":"s","t":"notice","level":"info","text":"done"}\n');
  const command = decodeExtensionFrame({ op: "command", sessionId: "s", action: "abort" });
  assert.deepEqual(command, { op: "command", sessionId: "s", action: "abort" });
});
