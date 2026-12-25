import test from "node:test";
import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { createConnection, createServer, type Socket } from "node:net";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { join } from "node:path";
import { startDaemon, type Daemon } from "../src/daemon.ts";
import piWebchatExtension from "../src/extension.ts";

type Handler = (event: unknown, ctx: unknown) => unknown;

async function waitFor(predicate: () => boolean, message: string, timeoutMs = 3000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error(message);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

function rejectAfter(timeoutMs: number, message: string): Promise<never> {
  return new Promise((_, reject) => {
    const timer = setTimeout(() => reject(new Error(message)), timeoutMs);
    timer.unref();
  });
}

function fakePi(): { handlers: Map<string, Handler>; pi: unknown } {
  const handlers = new Map<string, Handler>();
  return {
    handlers,
    pi: {
      on: (name: string, handler: Handler) => { handlers.set(name, handler); },
      registerCommand: () => {},
      registerTool: () => {},
    },
  };
}

function fakeCtx(dir: string, notifications: string[], branch?: unknown[]): unknown {
  return {
    cwd: dir,
    sessionManager: {
      getSessionId: () => "ext-session",
      getSessionName: () => "extension test",
      getBranch: () => branch ?? [{ type: "message", message: { role: "user", content: "hello" } }],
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

      daemon = await startDaemon({ port: 0, sockPath, staticDir: join(dir, "static") });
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

test("a 12 MB session connects once and retains its most recent message", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  const daemonSock = join(dir, "daemon.sock");
  const proxySock = join(dir, "proxy.sock");
  let daemon: Daemon | undefined;
  let proxy: ReturnType<typeof createServer> | undefined;
  const peers = new Set<Socket>();
  let connections = 0;
  try {
    daemon = await startDaemon({ port: 0, sockPath: daemonSock, staticDir: join(dir, "static") });
    proxy = createServer((client) => {
      connections += 1;
      const upstream = createConnection(daemonSock);
      peers.add(client);
      peers.add(upstream);
      client.on("error", () => {});
      upstream.on("error", () => {});
      client.on("close", () => { peers.delete(client); upstream.destroy(); });
      upstream.on("close", () => { peers.delete(upstream); client.destroy(); });
      client.pipe(upstream).pipe(client);
    });
    await new Promise<void>((resolve) => proxy!.listen(proxySock, resolve));
    const branch = Array.from({ length: 120 }, (_, index) => ({
      type: "message",
      message: { role: "user", content: `${index === 119 ? "final-marker:" : ""}${"x".repeat(100_000)}` },
    }));
    await withSocketEnv(proxySock, async () => {
      const { handlers, pi } = fakePi();
      const notifications: string[] = [];
      const ctx = fakeCtx(dir, notifications, branch);
      piWebchatExtension(pi as never);
      try {
        await handlers.get("session_start")!({}, ctx);
        await waitFor(
          () => daemon!.sessions.get("ext-session")?.messages.at(-1)?.content === branch[119].message.content.slice(0, 100_000),
          "the complete large history did not arrive",
          6000,
        );
        await new Promise((resolve) => setTimeout(resolve, 700));
        assert.equal(connections, 1, "the large session reconnects");
        assert.equal(daemon!.sessions.get("ext-session")?.messages.length, 120);
        assert.deepEqual(notifications, []);
      } finally {
        await handlers.get("session_shutdown")!({}, ctx);
      }
    });
  } finally {
    for (const peer of peers) peer.destroy();
    if (proxy?.listening) proxy.close();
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

      daemon = await startDaemon({ port: 0, sockPath, staticDir: join(dir, "static") });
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

test("backoff grows when each apparently successful connection drops immediately", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  const sockPath = join(dir, "agent.sock");
  const connections: number[] = [];
  const peers = new Set<Socket>();
  const server = createServer((socket) => {
    connections.push(Date.now());
    peers.add(socket);
    socket.on("error", () => {});
    socket.on("close", () => peers.delete(socket));
    setTimeout(() => socket.destroy(), 10);
  });
  try {
    await new Promise<void>((resolve) => server.listen(sockPath, resolve));
    await withSocketEnv(sockPath, async () => {
      const { handlers, pi } = fakePi();
      const notifications: string[] = [];
      const ctx = fakeCtx(dir, notifications);
      piWebchatExtension(pi as never);
      await handlers.get("session_start")!({}, ctx);
      await waitFor(() => connections.length >= 4, "immediate drops did not trigger reconnects", 8000);
      await handlers.get("session_shutdown")!({}, ctx);
    });
    const gaps = connections.slice(1).map((at, index) => at - connections[index]);
    assert.ok(gaps[0] >= 400, `first reconnect gap was ${gaps[0]} ms`);
    assert.ok(gaps[1] >= 850, `second reconnect gap did not double: ${gaps.join(", ")}`);
    assert.ok(gaps[2] >= 1700, `third reconnect gap did not double again: ${gaps.join(", ")}`);
  } finally {
    for (const peer of peers) peer.destroy();
    if (server.listening) server.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("an older daemon can ignore chunked history without causing reconnects", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  const sockPath = join(dir, "agent.sock");
  const frames: Record<string, unknown>[] = [];
  const peers = new Set<Socket>();
  let connections = 0;
  const server = createServer((socket) => {
    connections += 1;
    peers.add(socket);
    socket.setEncoding("utf8");
    let buffer = "";
    socket.on("data", (chunk: string) => {
      buffer += chunk;
      let newline = buffer.indexOf("\n");
      while (newline >= 0) {
        const line = buffer.slice(0, newline);
        buffer = buffer.slice(newline + 1);
        if (line) frames.push(JSON.parse(line) as Record<string, unknown>);
        newline = buffer.indexOf("\n");
      }
    });
    socket.on("error", () => {});
    socket.on("close", () => peers.delete(socket));
  });
  try {
    await new Promise<void>((resolve) => server.listen(sockPath, resolve));
    await withSocketEnv(sockPath, async () => {
      const { handlers, pi } = fakePi();
      const notifications: string[] = [];
      const ctx = fakeCtx(dir, notifications);
      piWebchatExtension(pi as never);
      await handlers.get("session_start")!({}, ctx);
      await waitFor(() => frames.some((frame) => frame.op === "hello"), "old daemon did not receive hello");
      await waitFor(() => frames.some((frame) => frame.op === "snapshotEnd"), "history did not finish");
      handlers.get("message_end")!({ message: { role: "user", content: "live" } }, ctx);
      await waitFor(() => frames.some((frame) => frame.op === "event" && frame.t === "message"), "live events stopped on an old daemon");
      await new Promise((resolve) => setTimeout(resolve, 600));
      assert.equal(connections, 1);
      assert.deepEqual(notifications, []);
      await handlers.get("session_shutdown")!({}, ctx);
    });
  } finally {
    for (const peer of peers) peer.destroy();
    if (server.listening) server.close();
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

test("a peer reset after session_shutdown does not become an uncaught exception", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  const extensionUrl = new URL("../src/extension.ts", import.meta.url).href;
  const script = `
    import { EventEmitter } from "node:events";
    import { mock } from "node:test";
    const socket = new EventEmitter();
    Object.assign(socket, {
      destroyed: false,
      writable: true,
      setEncoding: () => {},
      write: (_data, callback) => { queueMicrotask(() => callback?.(null)); return true; },
      end: () => {
        socket.writable = false;
        setImmediate(() => {
          const error = new Error("read ECONNRESET");
          error.code = "ECONNRESET";
          socket.emit("error", error);
        });
      },
      destroy: () => {
        socket.destroyed = true;
        socket.writable = false;
        socket.emit("close");
        return socket;
      },
    });
    mock.module("node:net", { namedExports: {
      createConnection: () => {
        setImmediate(() => socket.emit("connect"));
        return socket;
      },
    } });
    const { default: piWebchatExtension } = await import(${JSON.stringify(extensionUrl)});
    const handlers = new Map();
    const pi = {
      on: (name, handler) => handlers.set(name, handler),
      registerCommand: () => {},
      registerTool: () => {},
    };
    const ctx = {
      cwd: ${JSON.stringify(dir)},
      sessionManager: {
        getSessionId: () => "ext-session",
        getSessionName: () => "shutdown test",
        getBranch: () => [{ type: "message", message: { role: "user", content: "hello" } }],
      },
      isIdle: () => true,
    };
    piWebchatExtension(pi);
    await handlers.get("session_start")({}, ctx);
    await handlers.get("session_shutdown")({}, ctx);
    console.log("shutdown-complete");
    await new Promise((resolve) => setTimeout(resolve, 300));
  `;
  const child = spawn(process.execPath, ["--experimental-test-module-mocks", "--input-type=module", "--eval", script], {
    stdio: ["ignore", "pipe", "pipe"],
  });
  let stdout = "";
  let stderr = "";
  child.stdout.setEncoding("utf8");
  child.stdout.on("data", (chunk: string) => { stdout += chunk; });
  child.stderr.setEncoding("utf8");
  child.stderr.on("data", (chunk: string) => { stderr += chunk; });
  try {
    const result = await Promise.race([
      once(child, "exit"),
      rejectAfter(8000, "shutdown child did not exit"),
    ]);
    assert.match(stdout, /shutdown-complete/);
    assert.equal(result[0], 0, `child exited ${String(result[0])}/${String(result[1])}: ${stderr}`);
    assert.doesNotMatch(stderr, /uncaught|ECONNRESET/i);
  } finally {
    if (child.exitCode === null && child.signalCode === null) child.kill();
    await rm(dir, { recursive: true, force: true });
  }
});

test("session_shutdown finishes when the peer never reads", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  const sockPath = join(dir, "agent.sock");
  const peers = new Set<Socket>();
  const server = createServer((socket) => {
    peers.add(socket);
    socket.pause();
    socket.on("error", () => {});
    socket.on("close", () => peers.delete(socket));
  });
  try {
    await new Promise<void>((resolve) => server.listen(sockPath, resolve));
    await withSocketEnv(sockPath, async () => {
      const { handlers, pi } = fakePi();
      const notifications: string[] = [];
      const branch = Array.from({ length: 120 }, () => ({
        type: "message",
        message: { role: "user", content: "x".repeat(100_000) },
      }));
      const ctx = fakeCtx(dir, notifications, branch);
      piWebchatExtension(pi as never);
      await handlers.get("session_start")!({}, ctx);
      await waitFor(() => peers.size === 1, "extension did not connect");
      await new Promise((resolve) => setTimeout(resolve, 100));
      await Promise.race([
        handlers.get("session_shutdown")!({}, ctx),
        rejectAfter(2000, "session_shutdown hung on a non-reading peer"),
      ]);
    });
  } finally {
    for (const peer of peers) peer.destroy();
    if (server.listening) server.close();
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
        daemon = await startDaemon({ port: 0, sockPath, staticDir: join(dir, "static") });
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
