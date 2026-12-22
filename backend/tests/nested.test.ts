import test from "node:test";
import assert from "node:assert/strict";
import { createConnection, type Socket } from "node:net";
import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import { join } from "node:path";
import { createHub, startDaemon, type Daemon } from "../src/daemon.ts";
import type { ExtensionFrame, ServerEvent } from "../src/protocol.ts";

async function waitFor(predicate: () => boolean, message: string): Promise<void> {
  const deadline = Date.now() + 3000;
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error(message);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

async function daemonFixture(): Promise<{ daemon: Daemon; dir: string; base: string }> {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-nested-"));
  const daemon = await startDaemon({
    port: 0,
    sockPath: join(dir, "daemon.sock"),
    staticDir: join(dir, "static"),
    noToken: true,
    endedTtlMs: 1000,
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
  await new Promise<void>((resolve, reject) =>
    socket.write(`${JSON.stringify(frame)}\n`, (error) => error ? reject(error) : resolve())
  );
}

test("hub links a child session by name prefix and enforces final read-only metadata", () => {
  const hub = createHub();
  const events: ServerEvent[] = [];
  hub.subscribe((event) => events.push(event));
  hub.setMeta("root-1", { id: "root-1", name: "main", status: "running" });
  const agent = {
    id: "abcdef12-3456-7890-abcd-ef1234567890",
    type: "Explore",
    description: "Find things",
    status: "running" as const,
    depth: 1,
    order: 1,
    startedAt: 100,
  };
  hub.setAgents("root-1", [agent]);
  hub.setMeta("child-1", { id: "child-1", name: "Explore#abcdef12", status: "idle" });
  let child = hub.sessions.get("child-1")!;
  assert.equal(child.meta.parentId, "root-1");
  assert.equal(child.meta.agentId, agent.id);
  assert.equal(child.meta.agentType, "Explore");
  assert.equal(child.meta.agentDescription, "Find things");
  assert.equal(child.meta.agentStatus, "running");
  assert.equal(child.meta.depth, 1);
  assert.equal(child.meta.linkage, "inferred");
  assert.equal(child.meta.capabilities?.newSession, false);
  assert.equal(child.meta.capabilities?.steer, true);
  assert.equal(child.meta.capabilities?.followUp, true);

  hub.setAgents("root-1", [{ ...agent, status: "completed", completedAt: 500 }]);
  child = hub.sessions.get("child-1")!;
  assert.equal(child.meta.status, "ended");
  assert.equal(child.meta.agentStatus, "completed");
  assert.equal(child.meta.controllable, false);
  assert.equal(child.meta.capabilities?.prompt, false);
  assert.equal(child.meta.capabilities?.abort, false);
  assert.equal(child.meta.completedAt, 500);
  assert.ok(events.some((event) => event.t === "meta" && event.sessionId === "child-1" && "seq" in event && event.seq! > 0));
});

test("hub refuses ambiguous name-prefix linkage", () => {
  const hub = createHub();
  hub.setMeta("root-a", { id: "root-a", name: "A", status: "running" });
  hub.setMeta("root-b", { id: "root-b", name: "B", status: "running" });
  hub.setAgents("root-a", [{ id: "abcdef12-aaaa", type: "Explore", status: "running" }]);
  hub.setAgents("root-b", [{ id: "abcdef12-bbbb", type: "Explore", status: "running" }]);
  hub.setMeta("child", { id: "child", name: "Explore#abcdef12", status: "idle" });
  const child = hub.sessions.get("child")!;
  assert.equal(child.meta.parentId, undefined);
  assert.equal(child.meta.agentId, undefined);
});

test("hub sequence numbers are monotonic and snapshots carry the latest seq", () => {
  const hub = createHub();
  const events: ServerEvent[] = [];
  hub.subscribe((event) => events.push(event));
  hub.setMeta("s", { id: "s", status: "running" });
  hub.applyEvent("s", { t: "message", message: { role: "user", content: "one" } });
  hub.applyEvent("s", { t: "partial", message: { role: "assistant", content: [{ type: "text", text: "a" }] } });
  hub.applyEvent("s", { t: "delta", contentIndex: 0, kind: "text", delta: "b" });
  hub.applyEvent("s", { t: "tool", tool: { toolCallId: "c", toolName: "bash", status: "running" } });
  const sessionEvents = events.filter((event) => event.t !== "sessions" && event.t !== "notice");
  const seqs = sessionEvents.map((event) => "seq" in event ? event.seq : undefined);
  assert.ok(seqs.every((seq): seq is number => typeof seq === "number"));
  assert.deepEqual(seqs, [...seqs].sort((a, b) => a! - b!));
  assert.equal(new Set(seqs).size, seqs.length);
  const snapshot = hub.snapshot("s")!;
  assert.equal(snapshot.seq, seqs.at(-1));
  hub.setMessages("s", [{ role: "user", content: "fresh" }]);
  assert.ok(hub.snapshot("s")!.seq > snapshot.seq);
  const before = hub.snapshot("s")!.seq;
  hub.applyEvent("s", { t: "notice", level: "info", text: "after snapshot" });
  const last = events.at(-1);
  assert.equal(last?.t, "notice");
  assert.equal("seq" in last! && last.seq, before + 1);
});

test("child removal is retained as ended with snapshot until TTL and cap", () => {
  let now = 10_000;
  const hub = createHub({ endedTtlMs: 1000, maxEndedChildren: 2, now: () => now });
  hub.setMeta("root", { id: "root", status: "running" });
  hub.setMeta("child-1", { id: "child-1", parentId: "root", agentId: "a1", status: "running" });
  hub.setMessages("child-1", [{ role: "user", content: "keep me" }]);
  hub.applyEvent("child-1", { t: "removed" });
  assert.equal(hub.sessions.has("child-1"), true);
  assert.equal(hub.sessions.get("child-1")!.meta.status, "ended");
  assert.equal(hub.sessions.get("child-1")!.messages[0].content, "keep me");
  now += 1001;
  assert.deepEqual(hub.pruneEnded(), ["child-1"]);
  assert.equal(hub.sessions.has("child-1"), false);

  for (const id of ["c1", "c2", "c3"]) {
    now += 10;
    hub.setMeta(id, { id, parentId: "root", agentId: `a-${id}`, status: "running" });
    hub.applyEvent(id, { t: "removed" });
  }
  assert.equal(hub.sessions.has("c1"), false);
  assert.equal(hub.sessions.has("c2"), true);
  assert.equal(hub.sessions.has("c3"), true);
});

test("root removal and offline cascade to descendants", () => {
  const hub = createHub();
  hub.setMeta("root", { id: "root", status: "running" });
  hub.setMeta("child", { id: "child", parentId: "root", agentId: "a1", status: "running" });
  hub.setMessages("child", [{ role: "user", content: "child history" }]);
  hub.offline("root");
  assert.equal(hub.sessions.get("root")!.meta.status, "offline");
  assert.equal(hub.sessions.get("child")!.meta.status, "offline");

  hub.setMeta("child", { id: "child", parentId: "root", agentId: "a1", status: "running" });
  hub.remove("root");
  assert.equal(hub.sessions.has("root"), false);
  assert.equal(hub.sessions.has("child"), true);
  assert.equal(hub.sessions.get("child")!.meta.status, "ended");
  assert.equal(hub.sessions.get("child")!.messages[0].content, "child history");
});

test("daemon links root and child sockets, rejects finished commands, and retains removed children", async () => {
  const { daemon, dir, base } = await daemonFixture();
  let root: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  let child: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  let intruder: { socket: Socket; frames: ExtensionFrame[] } | undefined;
  try {
    root = await fakeExtension(daemon.sockPath);
    await send(root.socket, { op: "hello", session: { id: "root", name: "main", status: "running" } });
    await send(root.socket, { op: "snapshot", sessionId: "root", messages: [] });
    await send(root.socket, {
      op: "agents",
      sessionId: "root",
      agents: [{
        id: "abcdef12-3456-7890-abcd-ef1234567890",
        type: "Explore",
        description: "Find things",
        status: "running",
        depth: 1,
        order: 1,
        startedAt: 100,
      }],
    });

    child = await fakeExtension(daemon.sockPath);
    await send(child.socket, { op: "hello", session: { id: "child", name: "Explore#abcdef12", status: "idle", controllable: true } });
    await send(child.socket, { op: "snapshot", sessionId: "child", messages: [{ role: "user", content: "child work" }] });
    await waitFor(() => daemon.sessions.get("child")?.meta.parentId === "root", "child was not linked to root");
    const childState = daemon.sessions.get("child")!;
    assert.equal(childState.meta.linkage, "inferred");
    assert.equal(childState.meta.agentId, "abcdef12-3456-7890-abcd-ef1234567890");
    assert.equal(childState.meta.agentType, "Explore");
    assert.equal(childState.meta.agentStatus, "running");
    assert.equal(childState.meta.capabilities?.steer, true);
    assert.equal(childState.meta.capabilities?.followUp, true);

    const snapshot = await (await fetch(`${base}/api/snapshot?session=child`)).json();
    assert.equal(snapshot.messages[0].content, "child work");
    assert.ok(snapshot.seq > 0);

    for (const mode of ["steer", "followUp"]) {
      const routed = await fetch(`${base}/api/command`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ sessionId: "child", action: "prompt", text: `${mode} the child`, mode }),
      });
      assert.deepEqual(await routed.json(), { ok: true });
      await waitFor(
        () => child!.frames.some((frame) => frame.op === "command" && frame.action === "prompt" && frame.mode === mode),
        `child ${mode} prompt was not routed`,
      );
      assert.equal(root.frames.some((frame) => frame.op === "command"), false);
    }

    await send(root.socket, {
      op: "agents",
      sessionId: "root",
      agents: [{
        id: "abcdef12-3456-7890-abcd-ef1234567890",
        type: "Explore",
        description: "Find things",
        status: "completed",
        depth: 1,
        order: 1,
        startedAt: 100,
        completedAt: 500,
      }],
    });
    await waitFor(() => daemon.sessions.get("child")?.meta.agentStatus === "completed", "final status was not applied");
    assert.equal(daemon.sessions.get("child")!.meta.status, "ended");
    const refused = await fetch(`${base}/api/command`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ sessionId: "child", action: "prompt", text: "more" }),
    });
    assert.equal(refused.status, 400);
    assert.equal((await refused.json()).ok, false);

    intruder = await fakeExtension(daemon.sockPath);
    await send(intruder.socket, { op: "agents", sessionId: "root", agents: [] });
    await new Promise((resolve) => setTimeout(resolve, 50));
    assert.equal(daemon.hub.agentsForParent("root").length, 1);

    await send(child.socket, { op: "event", sessionId: "child", t: "removed" });
    await waitFor(() => daemon.sessions.get("child")?.meta.status === "ended", "removed child was not retained");
    assert.equal(daemon.sessions.get("child")?.messages[0]?.content, "child work");

    await send(root.socket, { op: "event", sessionId: "root", t: "removed" });
    await waitFor(() => !daemon.sessions.has("root"), "root was not removed");
    assert.equal(daemon.sessions.get("child")?.meta.status, "ended");
    assert.equal(daemon.sessions.get("child")?.messages[0]?.content, "child work");
  } finally {
    intruder?.socket.destroy();
    child?.socket.destroy();
    root?.socket.destroy();
    await daemon.close();
    await rm(dir, { recursive: true, force: true });
  }
});
