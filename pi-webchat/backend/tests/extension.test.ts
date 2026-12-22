import test from "node:test";
import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:net";
import { join } from "node:path";
import { startDaemon, type Daemon } from "../src/daemon.ts";
import piWebchatExtension from "../src/extension.ts";

type Handler = (event: unknown, ctx: unknown) => unknown;

async function waitFor(predicate: () => boolean, message: string): Promise<void> {
  const deadline = Date.now() + 3000;
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error(message);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

function fakePi(): { handlers: Map<string, Handler>; pi: unknown } {
  const handlers = new Map<string, Handler>();
  return {
    handlers,
    pi: {
      on: (name: string, handler: Handler) => { handlers.set(name, handler); },
      registerCommand: () => {},
    },
  };
}

function fakeCtx(dir: string, notifications: string[]): unknown {
  return {
    cwd: dir,
    sessionManager: {
      getSessionId: () => "ext-session",
      getSessionName: () => "extension test",
      getBranch: () => [{ type: "message", message: { role: "user", content: "hello" } }],
    },
    isIdle: () => true,
    ui: { notify: (message: string) => { notifications.push(message); } },
  };
}

async function withSocketEnv<T>(sockPath: string, run: () => Promise<T>): Promise<T> {
  const previous = process.env.PI_WEBCHAT_SOCK;
  process.env.PI_WEBCHAT_SOCK = sockPath;
  try {
    return await run();
  } finally {
    if (previous === undefined) delete process.env.PI_WEBCHAT_SOCK;
    else process.env.PI_WEBCHAT_SOCK = previous;
  }
}

test("extension reconnects quietly while the daemon is absent and attaches when it appears", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  const sockPath = join(dir, "agent.sock");
  let daemon: Daemon | undefined;
  try {
    const tasksDir = join(dir, ".pi", "tasks");
    const tasksFile = join(tasksDir, "tasks-ext-session.json");
    await mkdir(tasksDir, { recursive: true });
    await writeFile(tasksFile, JSON.stringify({
      nextId: 2,
      tasks: [{ id: "1", subject: "Inspect tasks", description: "Read the store", status: "pending", blocks: [], blockedBy: [], metadata: {} }],
    }));
    await withSocketEnv(sockPath, async () => {
      const { handlers, pi } = fakePi();
      const notifications: string[] = [];
      const ctx = fakeCtx(dir, notifications);
      piWebchatExtension(pi as never);
      await handlers.get("session_start")!({}, ctx);
      assert.deepEqual(notifications, []);

      daemon = await startDaemon({ port: 0, sockPath, staticDir: join(dir, "static"), noToken: true });
      await waitFor(() => daemon!.sessions.has("ext-session"), "extension did not reconnect");
      await waitFor(() => daemon!.sessions.get("ext-session")?.messages.length === 1, "snapshot was not sent");
      await waitFor(() => daemon!.sessions.get("ext-session")?.tasks.length === 1, "task snapshot was not sent");
      assert.equal(daemon!.sessions.get("ext-session")?.tasks[0].subject, "Inspect tasks");
      assert.deepEqual(notifications, []);

      await writeFile(tasksFile, JSON.stringify({
        nextId: 2,
        tasks: [{ id: "1", subject: "Inspect tasks", description: "Read the store", status: "in_progress", activeForm: "Inspecting", blocks: [], blockedBy: [], metadata: {} }],
      }));
      handlers.get("tool_execution_end")!({ toolCallId: "call-1", toolName: "TaskUpdate", isError: false }, ctx);
      await waitFor(() => daemon!.sessions.get("ext-session")?.tasks[0]?.status === "in_progress", "task update was not sent");
      assert.equal(daemon!.sessions.get("ext-session")?.tasks[0].activeForm, "Inspecting");

      await handlers.get("session_shutdown")!({}, ctx);
    });
  } finally {
    await daemon?.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("extension reconnects quietly when the daemon closes the socket mid-write", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  const sockPath = join(dir, "agent.sock");
  let daemon: Daemon | undefined;
  let trigger: (() => void) | undefined;
  let wrote = false;
  const server = createServer((socket) => {
    socket.on("error", () => {});
    socket.once("data", () => {
      socket.destroy();
      server.close();
      wrote = true;
      trigger?.();
    });
  });
  try {
    await new Promise<void>((resolve) => server.listen(sockPath, resolve));
    await withSocketEnv(sockPath, async () => {
      const { handlers, pi } = fakePi();
      const notifications: string[] = [];
      const ctx = fakeCtx(dir, notifications);
      trigger = () => {
        for (let i = 0; i < 20; i += 1) handlers.get("agent_start")!({}, ctx);
      };
      piWebchatExtension(pi as never);
      await handlers.get("session_start")!({}, ctx);
      await waitFor(() => wrote, "extension did not connect to the test socket");
      await new Promise((resolve) => setTimeout(resolve, 150));
      assert.deepEqual(notifications, [], "a closed connection surfaced as a pi notification");

      daemon = await startDaemon({ port: 0, sockPath, staticDir: join(dir, "static"), noToken: true });
      await waitFor(() => daemon!.sessions.has("ext-session"), "extension did not reconnect after the socket closed");
      assert.deepEqual(notifications, []);
      await handlers.get("session_shutdown")!({}, ctx);
    });
  } finally {
    if (server.listening) server.close();
    await daemon?.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("extension notifies once for a connection error other than an absent daemon", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  const blocker = join(dir, "blocker");
  await writeFile(blocker, "not a directory");
  try {
    await withSocketEnv(join(blocker, "agent.sock"), async () => {
      const { handlers, pi } = fakePi();
      const notifications: string[] = [];
      const ctx = fakeCtx(dir, notifications);
      piWebchatExtension(pi as never);
      await handlers.get("session_start")!({}, ctx);
      assert.equal(notifications.length, 1);
      assert.match(notifications[0], /^pi-webchat: /);
      await new Promise((resolve) => setTimeout(resolve, 700));
      assert.equal(notifications.length, 1);
      await handlers.get("session_shutdown")!({}, ctx);
    });
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("extension wires AgentSession queue updates and clearQueue through the queue adapter", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  const sockPath = join(dir, "agent.sock");
  let daemon: Daemon | undefined;
  try {
    class FakeAgentSession {
      sessionId: string;
      steering: string[] = [];
      followUp: string[] = [];
      cleared = 0;
      private listeners = new Set<(event: unknown) => void>();
      constructor(id: string) { this.sessionId = id; }
      bindExtensions(): void {}
      subscribe(listener: (event: unknown) => void): () => void {
        this.listeners.add(listener);
        return () => this.listeners.delete(listener);
      }
      getSteeringMessages(): readonly string[] { return this.steering; }
      getFollowUpMessages(): readonly string[] { return this.followUp; }
      clearQueue(): { steering: string[]; followUp: string[] } {
        this.cleared += 1;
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
    await withSocketEnv(sockPath, async () => {
      const { handlers, pi } = fakePi();
      (pi as Record<string, unknown>).sendUserMessage = () => {};
      const notifications: string[] = [];
      const ctx = fakeCtx(dir, notifications);
      piWebchatExtension(pi as never, { AgentSession: FakeAgentSession as never });
      const session = new FakeAgentSession("ext-session");
      session.bindExtensions();
      try {
        await handlers.get("session_start")!({}, ctx);
        daemon = await startDaemon({ port: 0, sockPath, staticDir: join(dir, "static"), noToken: true });
        await waitFor(() => daemon!.sessions.has("ext-session"), "extension did not attach");

        const long = "Follow-up: first line\nsecond line\n  indented";
        session.steering.push("guide now");
        session.followUp.push(long);
        session.emitQueue();
        await waitFor(() => daemon!.sessions.get("ext-session")?.queue.length === 2, "queue update was not forwarded");
        const state = daemon!.sessions.get("ext-session")!;
        assert.equal(state.queue[0].mode, "steer");
        assert.equal(state.queue[0].status, "queued");
        assert.equal(state.queue[1].mode, "followUp");
        assert.equal(state.queue[1].text, long);

        const response = await fetch(`http://127.0.0.1:${daemon.port}/api/command`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ sessionId: "ext-session", action: "clearQueue" }),
        });
        assert.deepEqual(await response.json(), { ok: true });
        await waitFor(() => session.cleared === 1, "clearQueue did not reach AgentSession");
        await waitFor(
          () => daemon!.sessions.get("ext-session")?.queue.length === 0,
          "the cleared queue was not forwarded",
        );
      } finally {
        await handlers.get("session_shutdown")!({}, ctx);
      }
    });
  } finally {
    await daemon?.close();
    await rm(dir, { recursive: true, force: true });
  }
});
