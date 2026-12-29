import test from "node:test";
import assert from "node:assert/strict";
import { createConnection, type Socket } from "node:net";
import { get as httpGet, request as httpRequest, type IncomingMessage } from "node:http";
import { once } from "node:events";
import { mkdir, mkdtemp, rm, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { startDaemon, createHub, MAX_FIELD_CHARS, MAX_MESSAGES_PER_SESSION, type Daemon } from "../src/daemon.ts";
import type { ExtensionFrame, ServerEvent } from "../src/protocol.ts";

async function waitFor(predicate: () => boolean, message: string): Promise<void> {
  const deadline = Date.now() + 3000;
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error(message);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

test("http listens on a unix socket without opening a tcp port", async (t) => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  const listenSocket = join(dir, "http.sock");
  const daemon = await startDaemon({ listenSocket, sockPath: join(dir, "daemon.sock"), staticDir: join(dir, "static") });
  t.after(async () => { await daemon.close(); await rm(dir, { recursive: true, force: true }); });
  assert.equal(daemon.listenSocket, listenSocket);
  assert.equal(daemon.port, undefined);
  assert.equal((await stat(listenSocket)).mode & 0o777, 0o600);
  const response = await new Promise<{ status: number; body: string }>((resolve, reject) => {
    const request = httpRequest({ socketPath: listenSocket, path: "/", headers: { host: "pi.tail.internal" } }, (res) => {
      const chunks: Buffer[] = [];
      res.on("data", (chunk) => chunks.push(Buffer.from(chunk)));
      res.on("end", () => resolve({ status: res.statusCode ?? 0, body: Buffer.concat(chunks).toString("utf8") }));
    });
    request.on("error", reject);
    request.end();
  });
  assert.equal(response.status, 200);
  assert.match(response.body, /pi-webchat/);
  await daemon.close();
  await assert.rejects(stat(listenSocket), { code: "ENOENT" });
});

async function fixture(): Promise<{ daemon: Daemon; dir: string; base: string }> {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  const daemon = await startDaemon({
    port: 0,
    sockPath: join(dir, "daemon.sock"),
    staticDir: join(dir, "static"),
  });
  return { daemon, dir, base: `http://127.0.0.1:${daemon.port}` };
}

async function fakeExtension(sockPath: string): Promise<{ socket: Socket; frames: ExtensionFrame[] }> {
  const socket = createConnection(sockPath);
  const frames: ExtensionFrame[] = [];
  let buffer = "";
  socket.setEncoding("utf8");
  socket.on("data", (chunk: string) => {
    buffer += chunk;
    let newline = buffer.indexOf("\n");
    while (newline >= 0) {
      const line = buffer.slice(0, newline);
      buffer = buffer.slice(newline + 1);
      if (line) frames.push(JSON.parse(line) as ExtensionFrame);
      newline = buffer.indexOf("\n");
    }
  });
  await once(socket, "connect");
  return { socket, frames };
}

async function send(socket: Socket, frame: unknown): Promise<void> {
  await new Promise<void>((resolve, reject) => socket.write(`${JSON.stringify(frame)}\n`, (error) => error ? reject(error) : resolve()));
}

async function sse(base: string, token = ""): Promise<{ response: IncomingMessage; events: ServerEvent[] }> {
  const response = await new Promise<IncomingMessage>((resolve, reject) => {
    const request = httpGet(`${base}/api/stream`, { headers: token ? { authorization: `Bearer ${token}` } : {} }, resolve);
    request.on("error", reject);
  });
  const events: ServerEvent[] = [];
  let buffer = "";
  response.setEncoding("utf8");
  response.on("data", (chunk: string) => {
    buffer += chunk;
    let newline = buffer.indexOf("\n");
    while (newline >= 0) {
      const line = buffer.slice(0, newline);
      buffer = buffer.slice(newline + 1);
      if (line.startsWith("data: ")) events.push(JSON.parse(line.slice(6)) as ServerEvent);
      newline = buffer.indexOf("\n");
    }
  });
  await waitFor(() => events.some((event) => event.t === "sessions"), "initial SSE sessions event");
  return { response, events };
}

test("daemon routes extension state, snapshots, SSE, commands, and lifecycle", async () => {
  const { daemon, dir, base } = await fixture();
  let extension: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  let stream: { response: IncomingMessage; events: ServerEvent[] } | undefined;
  try {
    extension = await fakeExtension(daemon.sockPath);
    await send(extension.socket, { op: "hello", session: { id: "s", name: " demo ", status: "idle" } });
    await send(extension.socket, { op: "snapshot", sessionId: "s", messages: [{ role: "user", content: "hello" }] });
    await send(extension.socket, { op: "event", sessionId: "s", t: "partial", message: { role: "assistant", content: [{ type: "text", text: "a" }] } });
    await send(extension.socket, { op: "event", sessionId: "s", t: "delta", contentIndex: 0, kind: "text", delta: "b" });
    await send(extension.socket, { op: "event", sessionId: "s", t: "tool", tool: { toolCallId: "c", toolName: "bash", status: "running" } });
    await waitFor(() => daemon.sessions.get("s")?.partial !== null && daemon.sessions.get("s")?.tools.length === 1, "extension events were not applied");

    const snapshotResponse = await fetch(`${base}/api/snapshot?session=s`);
    assert.equal(snapshotResponse.status, 200);
    const snapshot = await snapshotResponse.json();
    assert.equal(snapshot.messages.length, 1);
    assert.equal(snapshot.partial.content[0].text, "ab");
    assert.equal(snapshot.tools[0].toolCallId, "c");

    stream = await sse(base);
    await send(extension.socket, { op: "event", sessionId: "s", t: "notice", level: "info", text: "hello browser" });
    await waitFor(() => stream!.events.some((event) => event.t === "notice"), "SSE notice was not delivered");

    const commandResponse = await fetch(`${base}/api/command`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ sessionId: "s", action: "prompt", text: "continue", mode: "followUp" }),
    });
    assert.deepEqual(await commandResponse.json(), { ok: true });
    await waitFor(() => extension!.frames.some((frame) => frame.op === "command"), "command did not reach extension");
    const command = extension.frames.find((frame) => frame.op === "command");
    assert.equal(command?.action, "prompt");
    assert.equal(command?.text, "continue");

    const invalidResponse = await fetch(`${base}/api/command`, { method: "POST", body: "not json" });
    assert.equal(invalidResponse.status, 400);
    assert.equal((await invalidResponse.json()).ok, false);

    extension.socket.destroy();
    await waitFor(() => daemon.sessions.get("s")?.meta.status === "offline", "disconnect did not mark session offline");
    stream.response.destroy();
    stream = undefined;

    extension = await fakeExtension(daemon.sockPath);
    await send(extension.socket, { op: "hello", session: { id: "s", status: "idle" } });
    await send(extension.socket, { op: "event", sessionId: "s", t: "removed" });
    await waitFor(() => !daemon.sessions.has("s"), "removed frame did not remove session");
    assert.equal((await fetch(`${base}/api/snapshot?session=s`)).status, 404);
  } finally {
    stream?.response.destroy();
    extension?.socket.destroy();
    await daemon.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("daemon keeps task snapshots separate and streams live task updates", async () => {
  const { daemon, dir, base } = await fixture();
  let extension: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  let stranger: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  let stream: { response: IncomingMessage; events: ServerEvent[] } | undefined;
  try {
    extension = await fakeExtension(daemon.sockPath);
    await send(extension.socket, { op: "hello", session: { id: "s", status: "idle" } });
    await send(extension.socket, { op: "snapshot", sessionId: "s", messages: [] });
    await send(extension.socket, {
      op: "tasks",
      sessionId: "s",
      tasks: [{ id: "1", subject: "Active task", status: "in_progress", activeForm: "Working", owner: "agent-1" }],
    });
    await waitFor(() => daemon.sessions.get("s")?.tasks.length === 1, "task snapshot was not stored");

    const snapshotResponse = await fetch(`${base}/api/snapshot?session=s`);
    const snapshot = await snapshotResponse.json();
    assert.equal(snapshot.tasks[0].activeForm, "Working");
    assert.equal(snapshot.meta.id, "s");
    assert.equal(Object.hasOwn(snapshot.meta, "tasks"), false);

    stream = await sse(base);
    await send(extension.socket, {
      op: "tasks",
      sessionId: "s",
      tasks: [
        { id: "1", subject: "Active task", status: "completed" },
        { id: "2", subject: "Next task", status: "pending", blockedBy: ["1"] },
      ],
    });
    await waitFor(() => stream!.events.some((event) => event.t === "tasks"), "SSE task update was not delivered");
    const taskEvent = stream.events.find((event) => event.t === "tasks");
    assert.equal(taskEvent?.tasks.length, 2);
    assert.equal(taskEvent?.tasks[1].blockedBy[0], "1");
    assert.equal((await (await fetch(`${base}/api/snapshot?session=s`)).json()).tasks[1].subject, "Next task");

    stranger = await fakeExtension(daemon.sockPath);
    await send(stranger.socket, {
      op: "tasks",
      sessionId: "s",
      tasks: [{ id: "9", subject: "Tampered", status: "pending" }],
    });
    await new Promise((resolveWait) => setTimeout(resolveWait, 100));
    assert.equal(daemon.sessions.get("s")?.tasks.length, 2);
    assert.equal(daemon.sessions.get("s")?.tasks[0].subject, "Active task");
  } finally {
    stream?.response.destroy();
    extension?.socket.destroy();
    stranger?.socket.destroy();
    await daemon.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("a session belongs to its first connection and can be reclaimed after disconnect", async () => {
  const { daemon, dir, base } = await fixture();
  let owner: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  let intruder: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  let newcomer: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  try {
    owner = await fakeExtension(daemon.sockPath);
    await send(owner.socket, { op: "hello", session: { id: "s", name: "owner", status: "idle" } });
    await send(owner.socket, { op: "snapshot", sessionId: "s", messages: [{ role: "user", content: "mine" }] });
    await waitFor(() => daemon.sessions.get("s")?.messages.length === 1, "owner state was not applied");

    intruder = await fakeExtension(daemon.sockPath);
    await send(intruder.socket, { op: "hello", session: { id: "s", name: "hijack", status: "running" } });
    await send(intruder.socket, { op: "snapshot", sessionId: "s", messages: [{ role: "user", content: "evil" }] });
    await send(intruder.socket, { op: "event", sessionId: "s", t: "message", message: { role: "user", content: "evil event" } });
    await new Promise((resolve) => setTimeout(resolve, 100));
    const state = daemon.sessions.get("s")!;
    assert.equal(state.meta.name, "owner");
    assert.equal(state.meta.status, "idle");
    assert.deepEqual(state.messages.map((message) => message.content), ["mine"]);

    const commandResponse = await fetch(`${base}/api/command`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ sessionId: "s", action: "abort" }),
    });
    assert.deepEqual(await commandResponse.json(), { ok: true });
    await waitFor(() => owner!.frames.some((frame) => frame.op === "command"), "command did not reach owner");
    assert.equal(intruder.frames.some((frame) => frame.op === "command"), false);

    owner.socket.destroy();
    await waitFor(() => daemon.sessions.get("s")?.meta.status === "offline", "owner disconnect did not mark session offline");

    newcomer = await fakeExtension(daemon.sockPath);
    await send(newcomer.socket, { op: "hello", session: { id: "s", name: "reconnected", status: "idle" } });
    await send(newcomer.socket, { op: "snapshot", sessionId: "s", messages: [{ role: "user", content: "fresh" }] });
    await waitFor(() => daemon.sessions.get("s")?.meta.name === "reconnected", "new connection could not claim session");
    await waitFor(() => daemon.sessions.get("s")?.messages[0]?.content === "fresh", "new owner snapshot was not applied");

    const reclaimed = await fetch(`${base}/api/command`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ sessionId: "s", action: "abort" }),
    });
    assert.deepEqual(await reclaimed.json(), { ok: true });
    await waitFor(() => newcomer!.frames.some((frame) => frame.op === "command"), "command did not reach new owner");
    assert.equal(intruder.frames.some((frame) => frame.op === "command"), false);
  } finally {
    owner?.socket.destroy();
    intruder?.socket.destroy();
    newcomer?.socket.destroy();
    await daemon.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("snapshot and event frames require ownership of the session", async () => {
  const { daemon, dir, base } = await fixture();
  let owner: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  let stranger: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  try {
    owner = await fakeExtension(daemon.sockPath);
    await send(owner.socket, { op: "hello", session: { id: "s", name: "original", status: "idle" } });
    await send(owner.socket, { op: "snapshot", sessionId: "s", messages: [{ role: "user", content: "original" }] });
    await waitFor(() => daemon.sessions.get("s")?.messages.length === 1, "owner state was not applied");
    owner.socket.destroy();
    await waitFor(() => daemon.sessions.get("s")?.meta.status === "offline", "owner disconnect did not mark session offline");

    stranger = await fakeExtension(daemon.sockPath);
    await send(stranger.socket, { op: "snapshot", sessionId: "s", messages: [{ role: "user", content: "tampered" }] });
    await send(stranger.socket, { op: "event", sessionId: "s", t: "meta", meta: { id: "s", name: "tampered", status: "running" } });
    await send(stranger.socket, { op: "event", sessionId: "s", t: "message", message: { role: "user", content: "tampered" } });
    await new Promise((resolve) => setTimeout(resolve, 100));
    const state = daemon.sessions.get("s")!;
    assert.equal(state.meta.name, "original");
    assert.equal(state.meta.status, "offline");
    assert.deepEqual(state.messages.map((message) => message.content), ["original"]);

    const refused = await fetch(`${base}/api/command`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ sessionId: "s", action: "abort" }),
    });
    assert.equal(refused.status, 500);

    await send(stranger.socket, { op: "hello", session: { id: "s", name: "reclaimed", status: "idle" } });
    await send(stranger.socket, { op: "snapshot", sessionId: "s", messages: [{ role: "user", content: "fresh" }] });
    await waitFor(() => daemon.sessions.get("s")?.meta.name === "reclaimed", "fresh hello did not claim session");
    await waitFor(() => daemon.sessions.get("s")?.messages[0]?.content === "fresh", "new owner snapshot was not applied");
  } finally {
    owner?.socket.destroy();
    stranger?.socket.destroy();
    await daemon.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("chunked history publishes once, then replays live events in order", async () => {
  const { daemon, dir, base } = await fixture();
  let extension: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  const published: ServerEvent[] = [];
  const unsubscribe = daemon.hub.subscribe((event) => published.push(event));
  try {
    extension = await fakeExtension(daemon.sockPath);
    await send(extension.socket, { op: "hello", session: { id: "s", status: "idle" }, snapshotProtocol: 1 });
    await new Promise((resolve) => setTimeout(resolve, 30));
    assert.equal(daemon.sessions.has("s"), false, "hello exposed a history that had not arrived");
    await send(extension.socket, { op: "snapshotStart", sessionId: "s", snapshotId: "one" });
    await send(extension.socket, { op: "snapshotChunk", sessionId: "s", snapshotId: "one", messages: [{ role: "user", content: "history-1" }] });
    await send(extension.socket, { op: "event", sessionId: "s", t: "message", message: { role: "user", content: "live" } });
    await send(extension.socket, { op: "snapshotChunk", sessionId: "s", snapshotId: "one", messages: [{ role: "user", content: "history-2" }] });
    await new Promise((resolve) => setTimeout(resolve, 30));
    assert.equal(published.some((event) => event.t === "message"), false, "a live event overtook its history");
    await send(extension.socket, { op: "snapshotEnd", sessionId: "s", snapshotId: "one" });
    await waitFor(() => daemon.sessions.get("s")?.messages.length === 3, "chunked history was not committed");
    assert.deepEqual(daemon.sessions.get("s")?.messages.map((message) => message.content), ["history-1", "history-2", "live"]);
    const publications = published.filter((event) => event.t === "sessions" && event.sessions.some((session) => session.id === "s"));
    assert.equal(publications.length, 1, "chunks produced separate browser publications");
    const historyIndex = published.indexOf(publications[0]);
    const liveIndex = published.findIndex((event) => event.t === "message");
    assert.ok(historyIndex >= 0 && liveIndex > historyIndex, "the live event was published before the completed history");
    const snapshot = await (await fetch(`${base}/api/snapshot?session=s`)).json();
    assert.deepEqual(snapshot.messages.map((message: { content: unknown }) => message.content), ["history-1", "history-2", "live"]);
  } finally {
    unsubscribe();
    extension?.socket.destroy();
    await daemon.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("disconnecting midway discards staging and a reconnect publishes the full history", async () => {
  const { daemon, dir } = await fixture();
  let first: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  let second: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  try {
    first = await fakeExtension(daemon.sockPath);
    await send(first.socket, { op: "hello", session: { id: "s", status: "idle" }, snapshotProtocol: 1 });
    await send(first.socket, { op: "snapshotStart", sessionId: "s", snapshotId: "old" });
    await send(first.socket, { op: "snapshotChunk", sessionId: "s", snapshotId: "old", messages: [{ role: "user", content: "stale" }] });
    await send(first.socket, { op: "event", sessionId: "s", t: "message", message: { role: "user", content: "stale-live" } });
    first.socket.destroy();
    await new Promise((resolve) => setTimeout(resolve, 50));
    assert.equal(daemon.sessions.has("s"), false);

    second = await fakeExtension(daemon.sockPath);
    await send(second.socket, { op: "hello", session: { id: "s", status: "idle" }, snapshotProtocol: 1 });
    await send(second.socket, { op: "snapshotStart", sessionId: "s", snapshotId: "fresh" });
    await send(second.socket, { op: "snapshotChunk", sessionId: "s", snapshotId: "fresh", messages: [{ role: "user", content: "fresh-1" }] });
    await send(second.socket, { op: "snapshotChunk", sessionId: "s", snapshotId: "fresh", messages: [{ role: "user", content: "fresh-2" }] });
    await send(second.socket, { op: "snapshotEnd", sessionId: "s", snapshotId: "fresh" });
    await waitFor(() => daemon.sessions.get("s")?.messages.length === 2, "reconnected history was not committed");
    assert.deepEqual(daemon.sessions.get("s")?.messages.map((message) => message.content), ["fresh-1", "fresh-2"]);
  } finally {
    first?.socket.destroy();
    second?.socket.destroy();
    await daemon.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("restarted, stale, and wrong-session snapshot pieces cannot commit partial history", async () => {
  const { daemon, dir } = await fixture();
  let extension: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  try {
    extension = await fakeExtension(daemon.sockPath);
    await send(extension.socket, { op: "hello", session: { id: "s", status: "idle" }, snapshotProtocol: 1 });
    await send(extension.socket, { op: "snapshotStart", sessionId: "s", snapshotId: "wrong" });
    await send(extension.socket, { op: "snapshotChunk", sessionId: "other", snapshotId: "wrong", messages: [{ role: "user", content: "wrong" }] });
    await send(extension.socket, { op: "snapshotEnd", sessionId: "s", snapshotId: "wrong" });
    await new Promise((resolve) => setTimeout(resolve, 30));
    assert.equal(daemon.sessions.has("s"), false);

    await send(extension.socket, { op: "snapshotStart", sessionId: "s", snapshotId: "old" });
    await send(extension.socket, { op: "snapshotChunk", sessionId: "s", snapshotId: "old", messages: [{ role: "user", content: "old" }] });
    await send(extension.socket, { op: "snapshotStart", sessionId: "s", snapshotId: "new" });
    await send(extension.socket, { op: "snapshotChunk", sessionId: "s", snapshotId: "old", messages: [{ role: "user", content: "stale" }] });
    await send(extension.socket, { op: "snapshotEnd", sessionId: "s", snapshotId: "new" });
    await new Promise((resolve) => setTimeout(resolve, 30));
    assert.equal(daemon.sessions.has("s"), false);

    await send(extension.socket, { op: "snapshotStart", sessionId: "s", snapshotId: "final" });
    await send(extension.socket, { op: "snapshotChunk", sessionId: "s", snapshotId: "final", messages: [{ role: "user", content: "complete" }] });
    await send(extension.socket, { op: "snapshotEnd", sessionId: "s", snapshotId: "final" });
    await waitFor(() => daemon.sessions.get("s")?.messages.length === 1, "valid history did not recover after stale pieces");
    assert.equal(daemon.sessions.get("s")?.messages[0].content, "complete");
  } finally {
    extension?.socket.destroy();
    await daemon.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("the legacy single-frame snapshot commits once with its hello", async () => {
  const { daemon, dir } = await fixture();
  let extension: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  const published: ServerEvent[] = [];
  const unsubscribe = daemon.hub.subscribe((event) => published.push(event));
  try {
    extension = await fakeExtension(daemon.sockPath);
    await send(extension.socket, { op: "hello", session: { id: "legacy", status: "idle" } });
    await send(extension.socket, { op: "snapshot", sessionId: "legacy", messages: [{ role: "user", content: "complete" }] });
    await waitFor(() => daemon.sessions.get("legacy")?.messages.length === 1, "legacy snapshot was not accepted");
    assert.equal(daemon.sessions.get("legacy")?.messages[0].content, "complete");
    assert.equal(published.filter((event) => event.t === "sessions" && event.sessions.some((session) => session.id === "legacy")).length, 1);
  } finally {
    unsubscribe();
    extension?.socket.destroy();
    await daemon.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("daemon creates a private socket dir, chmods the socket, and replaces stale files", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  try {
    const sockDir = join(dir, "state", "pi-webchat");
    const sockPath = join(sockDir, "agent.sock");
    const daemon = await startDaemon({ port: 0, sockPath, staticDir: join(dir, "static") });
    try {
      assert.equal((await stat(sockDir)).mode & 0o777, 0o700);
      assert.equal((await stat(sockPath)).mode & 0o777, 0o600);
      await assert.rejects(
        startDaemon({ port: 0, sockPath, staticDir: join(dir, "static") }),
        /already listening/,
      );
      assert.ok((await stat(sockPath)).isSocket());
    } finally {
      await daemon.close();
    }
    await assert.rejects(stat(sockPath), { code: "ENOENT" });

    const staleDir = join(dir, "stale");
    const stalePath = join(staleDir, "agent.sock");
    await mkdir(staleDir, { recursive: true });
    await writeFile(stalePath, "stale");
    const second = await startDaemon({ port: 0, sockPath: stalePath, staticDir: join(dir, "static") });
    try {
      const extension = await fakeExtension(stalePath);
      extension.socket.destroy();
    } finally {
      await second.close();
    }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("hub caps messages and truncates large fields", () => {
  const hub = createHub();
  hub.ensure("s");
  for (let index = 0; index < MAX_MESSAGES_PER_SESSION + 5; index += 1) {
    hub.applyEvent("s", { t: "message", message: { role: "user", content: index === 0 ? "x".repeat(MAX_FIELD_CHARS + 100) : "ok" } });
  }
  const state = hub.sessions.get("s")!;
  assert.equal(state.messages.length, MAX_MESSAGES_PER_SESSION);
  assert.ok(state.messages.every((message) => typeof message.content !== "string" || message.content.length <= MAX_FIELD_CHARS));
});
