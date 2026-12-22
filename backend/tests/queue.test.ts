import test from "node:test";
import assert from "node:assert/strict";
import { createConnection, type Socket } from "node:net";
import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import { join } from "node:path";
import { createHub, startDaemon, type Daemon } from "../src/daemon.ts";
import { ExtensionCore, type PiContextLike, type PiLike } from "../src/extension-core.ts";
import {
  forgetAgentSession,
  installAgentSessionCapture,
  lookupAgentSession,
  queueSourceFromSession,
  resetAgentSessions,
  type AgentSessionLike,
  type QueueSource,
  type QueueState,
} from "../src/queue.ts";
import type { ExtensionFrame, QueueItem, ServerEvent } from "../src/protocol.ts";
import { decodeCommand, decodeExtensionFrame, decodeServerEvent, decodeSnapshot } from "../src/protocol.ts";

const LONG_FOLLOW_UP = `Follow-up: BTW through a deepseek-flash agent lets also implement task display, the task listing should be a drawer, we have tasks I cannot see:
line two of the queued follow-up
  indented detail
last line`;

function ctx(overrides: Partial<PiContextLike> = {}): PiContextLike {
  return {
    cwd: "/work",
    sessionManager: {
      getSessionId: () => "root-1",
      getSessionName: () => "root session",
      getBranch: () => [],
    },
    model: { id: "model-a", provider: "provider-a" },
    scopedModels: [],
    modelRegistry: { getAvailable: () => [] },
    isIdle: () => false,
    ...overrides,
  };
}

function fakeQueue(initial: QueueState = { steering: [], followUp: [] }): {
  source: QueueSource;
  emit(state: QueueState): void;
  cleared: number;
  listeners(): number;
} {
  let state: QueueState = { steering: [...initial.steering], followUp: [...initial.followUp] };
  const subscribers = new Set<(state: QueueState) => void>();
  let cleared = 0;
  const source: QueueSource = {
    read: () => state,
    clear: () => {
      cleared += 1;
      const result = { steering: [...state.steering], followUp: [...state.followUp] };
      state = { steering: [], followUp: [] };
      for (const listener of subscribers) listener(state);
      return result;
    },
    subscribe: (listener) => {
      subscribers.add(listener);
      return () => subscribers.delete(listener);
    },
  };
  return {
    source,
    emit(next) {
      state = { steering: [...next.steering], followUp: [...next.followUp] };
      for (const listener of subscribers) listener(state);
    },
    get cleared() { return cleared; },
    listeners: () => subscribers.size,
  };
}

async function waitFor(predicate: () => boolean, message: string): Promise<void> {
  const deadline = Date.now() + 3000;
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error(message);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

test("the queue is pi's pending arrays exactly, steering first, and empties as pi delivers", async () => {
  const queue = fakeQueue();
  const frames: ExtensionFrame[] = [];
  const core = new ExtensionCore({}, ctx(), (frame) => { frames.push(frame); }, { queueSource: queue.source });
  core.start();
  await core.whenIdle();
  const initialQueue = frames.find((frame) => frame.op === "queue");
  assert.deepEqual(initialQueue?.op === "queue" && initialQueue.queue, []);

  queue.emit({ steering: ["same", "check the queue"], followUp: ["same", LONG_FOLLOW_UP] });
  await core.whenIdle();
  assert.deepEqual(core.queueItems.map((item) => [item.mode, item.text, item.order, item.status]), [
    ["steer", "same", 0, "queued"],
    ["steer", "check the queue", 1, "queued"],
    ["followUp", "same", 2, "queued"],
    ["followUp", LONG_FOLLOW_UP, 3, "queued"],
  ]);

  // Whatever pi did with a removed item, it is no longer pending; the transcript
  // carries any message it became.
  queue.emit({ steering: [], followUp: [LONG_FOLLOW_UP] });
  core.handleEvent("message_end", { message: { role: "user", content: "<context>\nsame\n\ncheck the queue" } });
  core.handleEvent("agent_settled", {});
  await core.whenIdle();
  assert.deepEqual(core.queueItems.map((item) => [item.mode, item.text]), [["followUp", LONG_FOLLOW_UP]]);

  queue.emit({ steering: [], followUp: [] });
  await core.whenIdle();
  assert.deepEqual(core.queueItems, []);
  const last = frames.filter((frame) => frame.op === "queue").at(-1);
  assert.deepEqual(last?.op === "queue" && last.queue, []);

  // A reconnect gets the still-pending real queue, not an empty or invented one.
  const pending = fakeQueue({ steering: ["steer later"], followUp: [LONG_FOLLOW_UP] });
  const resyncFrames: ExtensionFrame[] = [];
  const reconnected = new ExtensionCore({}, ctx(), (frame) => { resyncFrames.push(frame); }, { queueSource: pending.source });
  reconnected.start();
  await reconnected.whenIdle();
  const snapshotFrame = resyncFrames.find((frame) => frame.op === "queue");
  assert.deepEqual(snapshotFrame?.op === "queue" && snapshotFrame.queue.map((item) => item.text), ["steer later", LONG_FOLLOW_UP]);
  reconnected.stop();
  assert.equal(pending.listeners(), 0);
  core.stop();
  assert.equal(queue.listeners(), 0);
});

test("clearQueue empties pi's queue and the failed sends through the public queue adapter", async () => {
  const queue = fakeQueue();
  const frames: ExtensionFrame[] = [];
  const pi: PiLike = { sendUserMessage: async () => { throw new Error("queue rejected"); } };
  const core = new ExtensionCore(pi, ctx(), (frame) => { frames.push(frame); }, { queueSource: queue.source });
  core.start();
  queue.emit({ steering: ["steer"], followUp: ["follow up"] });
  await core.dispatch({ sessionId: "root-1", action: "prompt", text: "refused", mode: "steer" });
  await core.whenIdle();
  assert.deepEqual(core.queueItems.map((item) => item.status), ["queued", "queued", "failed"]);

  await core.dispatch({ sessionId: "root-1", action: "clearQueue" });
  await core.whenIdle();
  assert.equal(queue.cleared, 1);
  assert.deepEqual(core.queueItems, []);
  const last = frames.filter((frame) => frame.op === "queue").at(-1);
  assert.deepEqual(last?.op === "queue" && last.queue, []);

  const noAdapter: ExtensionFrame[] = [];
  const noQueueCore = new ExtensionCore({}, ctx(), (frame) => { noAdapter.push(frame); });
  await noQueueCore.dispatch({ sessionId: "root-1", action: "clearQueue" });
  await noQueueCore.whenIdle();
  assert.ok(noAdapter.some((frame) => frame.op === "event" && frame.t === "notice"));
  core.stop();
});

test("prompt control routes steer and follow-up by session state and records failed queued sends", async () => {
  const calls: unknown[] = [];
  let fail = false;
  const pi: PiLike = {
    sendUserMessage: async (text, options) => {
      calls.push([text, options]);
      if (fail) throw new Error("queue rejected");
    },
  };
  let idle = false;
  const frames: ExtensionFrame[] = [];
  const core = new ExtensionCore(pi, ctx({ isIdle: () => idle }), (frame) => { frames.push(frame); });
  await core.dispatch({ sessionId: "root-1", action: "prompt", text: "guide", mode: "steer" });
  await core.dispatch({ sessionId: "root-1", action: "prompt", text: LONG_FOLLOW_UP, mode: "followUp" });
  idle = true;
  await core.dispatch({ sessionId: "root-1", action: "prompt", text: "idle prompt", mode: "followUp" });
  assert.deepEqual(calls, [
    ["guide", { deliverAs: "steer" }],
    [LONG_FOLLOW_UP, { deliverAs: "followUp" }],
    ["idle prompt", undefined],
  ]);

  idle = false;
  fail = true;
  await core.dispatch({ sessionId: "root-1", action: "prompt", text: "will fail", mode: "steer" });
  await core.whenIdle();
  const failed = core.queueItems.find((item) => item.status === "failed");
  assert.equal(failed?.text, "will fail");
  assert.equal(failed?.mode, "steer");
  assert.equal(failed?.error, "queue rejected");
  assert.ok(frames.some((frame) => frame.op === "event" && frame.t === "notice" && frame.level === "error"));
});

test("protocol decodes queue snapshots, events, commands and extension frames", () => {
  const item: QueueItem = {
    id: "q-1",
    text: LONG_FOLLOW_UP,
    mode: "followUp",
    order: 2,
    status: "queued",
  };
  const snapshot = decodeSnapshot({ meta: { id: "s" }, queue: [item] });
  assert.deepEqual(snapshot.queue, [item]);
  assert.deepEqual(decodeSnapshot({ meta: { id: "s" } }).queue, []);

  const event = decodeServerEvent({ t: "queue", sessionId: "s", seq: 4, queue: [item] });
  assert.equal(event.t, "queue");
  assert.equal(event.t === "queue" && event.queue[0].text, LONG_FOLLOW_UP);
  assert.equal(event.t === "queue" && event.seq, 4);

  const frame = decodeExtensionFrame({ op: "queue", sessionId: "s", queue: [item] });
  assert.equal(frame.op, "queue");
  assert.equal(frame.op === "queue" && frame.queue[0].mode, "followUp");

  assert.deepEqual(decodeCommand({ sessionId: "s", action: "clearQueue" }), { sessionId: "s", action: "clearQueue" });
  assert.throws(() => decodeServerEvent({ t: "queue", sessionId: "s", queue: [{ id: "q", text: "x", mode: "next" }] }), /mode/);
  assert.throws(() => decodeServerEvent({ t: "queue", sessionId: "s", queue: [{ id: "q", mode: "steer" }] }), /text/);

  // An extension from before the projection sends lifecycle states; they are dropped, never shown as pending.
  const old = decodeExtensionFrame({ op: "queue", sessionId: "s", queue: [
    { id: "q-1", text: "stale", mode: "steer", order: 1, status: "cancelled" },
    { id: "q-2", text: "done", mode: "steer", order: 2, status: "delivered" },
    { id: "q-3", text: "pending", mode: "followUp", order: 3, status: "queued" },
    { id: "q-4", text: "no status", mode: "followUp", order: 4 },
  ] });
  assert.deepEqual(old.op === "queue" && old.queue.map((entry) => [entry.text, entry.status]), [["pending", "queued"], ["no status", "queued"]]);
});

test("hub and daemon keep root and child queues distinct and route clearQueue to the owner", async () => {
  const hub = createHub();
  const events: ServerEvent[] = [];
  hub.subscribe((event) => events.push(event));
  hub.setMeta("root", { id: "root", status: "running" });
  hub.setMeta("child", { id: "child", parentId: "root", agentId: "a1", status: "running" });
  hub.setMessages("root", [{ role: "user", content: "root message" }]);
  hub.setMessages("child", [{ role: "user", content: "child message" }]);
  hub.setQueue("root", [{ id: "r1", text: "root queued", mode: "steer", order: 1, status: "queued" }]);
  hub.setQueue("child", [{ id: "c1", text: LONG_FOLLOW_UP, mode: "followUp", order: 1, status: "queued" }]);
  assert.equal(hub.snapshot("root")!.queue[0].text, "root queued");
  assert.equal(hub.snapshot("child")!.queue[0].text, LONG_FOLLOW_UP);
  assert.equal(hub.snapshot("root")!.messages.length, 1);
  const queueEvents = events.filter((event) => event.t === "queue");
  assert.equal(queueEvents.length, 2);
  assert.ok(queueEvents.every((event) => typeof event.seq === "number"));

  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-queue-"));
  const daemon: Daemon = await startDaemon({
    port: 0,
    sockPath: join(dir, "daemon.sock"),
    staticDir: join(dir, "static"),
    noToken: true,
  });
  let rootSocket: Socket | undefined;
  let childSocket: Socket | undefined;
  try {
    const connect = async (): Promise<{ socket: Socket; frames: ExtensionFrame[] }> => {
      const socket = createConnection(daemon.sockPath);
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
    };
    const send = async (socket: Socket, frame: unknown): Promise<void> => {
      await new Promise<void>((resolve, reject) => socket.write(`${JSON.stringify(frame)}\n`, (error) => error ? reject(error) : resolve()));
    };
    const root = await connect();
    rootSocket = root.socket;
    const child = await connect();
    childSocket = child.socket;
    await send(root.socket, { op: "hello", session: { id: "root", status: "running", capabilities: { steer: true, followUp: true } } });
    await send(root.socket, { op: "snapshot", sessionId: "root", messages: [{ role: "user", content: "root" }] });
    await send(root.socket, { op: "queue", sessionId: "root", queue: [{ id: "r1", text: "root queued", mode: "steer", order: 1, status: "queued" }] });
    await send(child.socket, { op: "hello", session: { id: "child", name: "Explore#abcdef12", parentId: "root", agentId: "abcdef12", status: "running", capabilities: { steer: true, followUp: true } } });
    await send(child.socket, { op: "snapshot", sessionId: "child", messages: [{ role: "user", content: "child" }] });
    await send(child.socket, { op: "queue", sessionId: "child", queue: [{ id: "c1", text: LONG_FOLLOW_UP, mode: "followUp", order: 1, status: "queued" }] });
    await waitFor(() => daemon.sessions.get("root")?.queue.length === 1 && daemon.sessions.get("child")?.queue.length === 1, "queue frames were not stored");
    const rootSnapshot = await (await fetch(`http://127.0.0.1:${daemon.port}/api/snapshot?session=root`)).json();
    const childSnapshot = await (await fetch(`http://127.0.0.1:${daemon.port}/api/snapshot?session=child`)).json();
    assert.equal(rootSnapshot.queue[0].text, "root queued");
    assert.equal(childSnapshot.queue[0].text, LONG_FOLLOW_UP);
    assert.equal(childSnapshot.queue.length, 1);

    const childClear = await fetch(`http://127.0.0.1:${daemon.port}/api/command`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ sessionId: "child", action: "clearQueue" }),
    });
    assert.deepEqual(await childClear.json(), { ok: true });
    await waitFor(() => child.frames.some((frame) => frame.op === "command" && frame.action === "clearQueue"), "clearQueue was not routed to child");
    assert.equal(root.frames.some((frame) => frame.op === "command"), false);

    await send(root.socket, { op: "queue", sessionId: "root", queue: [] });
    await send(child.socket, { op: "queue", sessionId: "child", queue: [{ id: "c1", text: LONG_FOLLOW_UP, mode: "followUp", order: 1, status: "failed", error: "rejected" }] });
    await waitFor(() => daemon.sessions.get("root")?.queue.length === 0 && daemon.sessions.get("child")?.queue[0]?.status === "failed", "queue updates were not applied");
    assert.equal(daemon.sessions.get("child")?.meta.id, "child");
  } finally {
    rootSocket?.destroy();
    childSocket?.destroy();
    await daemon.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("AgentSession capture adapts queue_update, getters and clearQueue from the public session API", () => {
  resetAgentSessions();
  class FakeAgentSession implements AgentSessionLike {
    sessionId: string;
    steering: string[] = [];
    followUp: string[] = [];
    private listeners = new Set<(event: unknown) => void>();
    bindExtensions(): void {}
    subscribe(listener: (event: unknown) => void): () => void {
      this.listeners.add(listener);
      return () => this.listeners.delete(listener);
    }
    getSteeringMessages(): readonly string[] { return this.steering; }
    getFollowUpMessages(): readonly string[] { return this.followUp; }
    clearQueue(): { steering: string[]; followUp: string[] } {
      const result = { steering: [...this.steering], followUp: [...this.followUp] };
      this.steering = [];
      this.followUp = [];
      this.emitQueue();
      return result;
    }
    emitQueue(): void {
      for (const listener of this.listeners) {
        listener({ type: "queue_update", steering: [...this.steering], followUp: [...this.followUp] });
      }
    }
  }
  installAgentSessionCapture(FakeAgentSession as unknown as { prototype: AgentSessionLike });
  const session = new FakeAgentSession();
  session.sessionId = "child-1";
  session.bindExtensions();
  assert.equal(lookupAgentSession("child-1"), session);
  const source = queueSourceFromSession(session);
  assert.ok(source);
  const updates: QueueState[] = [];
  const unsubscribe = source!.subscribe((state) => updates.push(state));
  session.steering.push("steer now");
  session.followUp.push(LONG_FOLLOW_UP);
  session.emitQueue();
  assert.deepEqual(updates.at(-1), { steering: ["steer now"], followUp: [LONG_FOLLOW_UP] });
  assert.deepEqual(source!.read(), { steering: ["steer now"], followUp: [LONG_FOLLOW_UP] });
  assert.deepEqual(source!.clear(), { steering: ["steer now"], followUp: [LONG_FOLLOW_UP] });
  assert.deepEqual(updates.at(-1), { steering: [], followUp: [] });
  unsubscribe();
  assert.equal(queueSourceFromSession({} as AgentSessionLike), undefined);
  forgetAgentSession("child-1", session);
  assert.equal(lookupAgentSession("child-1"), undefined);
});
