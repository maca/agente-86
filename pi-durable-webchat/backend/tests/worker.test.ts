import assert from "node:assert/strict";
import { spawn, type ChildProcess } from "node:child_process";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createServer as createHttpServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import { createServer as createNetServer, type Socket } from "node:net";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { DEFAULT_CONTEXT_WINDOW, fetchContextWindow } from "../src/worker/model.ts";

const packageDir = fileURLToPath(new URL("../../", import.meta.url));
const workerPath = fileURLToPath(new URL("../src/worker.ts", import.meta.url));
const MODEL = "test-model";

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function readBody(request: IncomingMessage): Promise<string> {
  const chunks: Buffer[] = [];
  for await (const chunk of request) chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
  return Buffer.concat(chunks).toString("utf8");
}

function listenServer(server: Server | ReturnType<typeof createNetServer>, path: string): Promise<void> {
  return new Promise((resolve, reject) => {
    server.once("error", reject);
    (server.listen as (path: string, callback: () => void) => void)(path, () => {
      server.off("error", reject);
      resolve();
    });
  });
}

function closeServer(server: Server | ReturnType<typeof createNetServer>): Promise<void> {
  if ("closeAllConnections" in server) server.closeAllConnections();
  return new Promise((resolve) => server.close(() => resolve()));
}

interface ModelRequest {
  body: any;
}

type ModelHandler = (body: any, response: ServerResponse, requestIndex: number) => void | Promise<void>;

class FakeModelServer {
  readonly socketPath: string;
  readonly requests: ModelRequest[] = [];
  private readonly server: Server;
  private readonly handler: ModelHandler;

  constructor(socketPath: string, handler: ModelHandler) {
    this.socketPath = socketPath;
    this.handler = handler;
    this.server = createHttpServer((request, response) => {
      void this.handle(request, response).catch((error: unknown) => {
        if (!response.headersSent) response.writeHead(500, { "content-type": "application/json" });
        response.end(JSON.stringify({ error: { message: error instanceof Error ? error.message : String(error) } }));
      });
    });
  }

  async listen(): Promise<void> {
    await listenServer(this.server, this.socketPath);
  }

  async close(): Promise<void> {
    await closeServer(this.server);
    await rm(this.socketPath, { force: true });
  }

  private async handle(request: IncomingMessage, response: ServerResponse): Promise<void> {
    if (request.method === "GET" && request.url === "/v1/models") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [{ id: MODEL, object: "model", context_window: 32768 }] }));
      return;
    }
    if (request.method !== "POST" || request.url !== "/v1/chat/completions") {
      response.writeHead(404, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: { message: "not found" } }));
      return;
    }
    const body = JSON.parse(await readBody(request));
    this.requests.push({ body });
    await this.handler(body, response, this.requests.length - 1);
  }
}

function chunk(model: string, delta: Record<string, unknown>, finish: string | null = null, usage?: unknown): string {
  const payload: Record<string, unknown> = {
    id: "chatcmpl-test",
    object: "chat.completion.chunk",
    created: 1,
    model,
    choices: [{ index: 0, delta, finish_reason: finish }],
  };
  if (usage !== undefined) payload.usage = usage;
  return `data: ${JSON.stringify(payload)}\n\n`;
}

async function sendText(response: ServerResponse, text: string, pieces?: string[], delayMs = 0): Promise<void> {
  response.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-store" });
  const parts = pieces ?? [text];
  for (let index = 0; index < parts.length; index += 1) {
    const delta = { ...(index === 0 ? { role: "assistant" } : {}), content: parts[index] };
    response.write(chunk(MODEL, delta));
    if (delayMs > 0) await sleep(delayMs);
  }
  response.write(chunk(MODEL, {}, "stop", { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 }));
  response.end("data: [DONE]\n\n");
}

function sendToolCall(response: ServerResponse, callId: string, name: string, args: unknown): void {
  response.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-store" });
  response.write(chunk(MODEL, {
    role: "assistant",
    tool_calls: [{ index: 0, id: callId, type: "function", function: { name, arguments: JSON.stringify(args) } }],
  }));
  response.write(chunk(MODEL, {}, "tool_calls", { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 }));
  response.end("data: [DONE]\n\n");
}

interface ControlConnection {
  socket: Socket;
  auth?: any;
  lines: any[];
  buffer: string;
}

interface Waiter {
  check: () => any | undefined;
  resolve: (value: any) => void;
  reject: (error: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

class FakeControl {
  readonly socketPath: string;
  readonly connections: ControlConnection[] = [];
  private readonly server: ReturnType<typeof createNetServer>;
  private readonly waiters: Waiter[] = [];

  constructor(socketPath: string) {
    this.socketPath = socketPath;
    this.server = createNetServer((socket) => {
      socket.setEncoding("utf8");
      const connection: ControlConnection = { socket, lines: [], buffer: "" };
      this.connections.push(connection);
      socket.on("data", (data: string) => {
        connection.buffer += data;
        let newline = connection.buffer.indexOf("\n");
        while (newline >= 0) {
          const line = connection.buffer.slice(0, newline);
          connection.buffer = connection.buffer.slice(newline + 1);
          if (line.trim()) {
            const value = JSON.parse(line);
            if (value.op === "auth") connection.auth = value;
            else connection.lines.push(value);
          }
          newline = connection.buffer.indexOf("\n");
        }
        this.notify();
      });
      socket.on("error", () => {});
    });
  }

  async listen(): Promise<void> {
    await listenServer(this.server, this.socketPath);
  }

  async close(): Promise<void> {
    for (const connection of this.connections) connection.socket.destroy();
    await closeServer(this.server);
    await rm(this.socketPath, { force: true });
  }

  send(frame: unknown, connection = this.connections.at(-1)): void {
    assert(connection, "no control connection");
    connection.socket.write(`${JSON.stringify(frame)}\n`);
  }

  waitFor(check: () => any | undefined, timeout = 6_000): Promise<any> {
    const found = check();
    if (found !== undefined) return Promise.resolve(found);
    return new Promise((resolve, reject) => {
      const waiter: Waiter = {
        check,
        resolve,
        reject,
        timer: setTimeout(() => {
          const index = this.waiters.indexOf(waiter);
          if (index >= 0) this.waiters.splice(index, 1);
          reject(new Error("timed out waiting for control frame"));
        }, timeout),
      };
      this.waiters.push(waiter);
    });
  }

  private notify(): void {
    for (let index = this.waiters.length - 1; index >= 0; index -= 1) {
      const waiter = this.waiters[index]!;
      const found = waiter.check();
      if (found === undefined) continue;
      clearTimeout(waiter.timer);
      this.waiters.splice(index, 1);
      waiter.resolve(found);
    }
  }
}

function messageText(message: any): string {
  if (typeof message?.content === "string") return message.content;
  if (!Array.isArray(message?.content)) return "";
  return message.content.filter((block: any) => block?.type === "text").map((block: any) => block.text).join("");
}

interface WorkerOptions {
  root: string;
  state: string;
  scratch: string;
  sockDir: string;
  tmp: string;
  home: string;
  input: unknown;
}

async function startWorker(options: WorkerOptions): Promise<{ child: ChildProcess; stderr: () => string }> {
  const child = spawn(process.execPath, [
    "--experimental-strip-types",
    workerPath,
    "--root", options.root,
    "--state", options.state,
    "--scratch", options.scratch,
    "--sock-dir", options.sockDir,
  ], {
    env: {
      HOME: options.home,
      TMPDIR: options.tmp,
      SCRATCH: options.scratch,
      PATH: process.env.PATH ?? "/usr/bin:/bin",
      LANG: "C.UTF-8",
    },
    stdio: ["pipe", "pipe", "pipe"],
  });
  let stderr = "";
  child.stderr?.on("data", (data: Buffer) => { stderr += data.toString("utf8"); });
  child.stdout?.resume();
  child.stdin?.end(`${JSON.stringify(options.input)}\n`);
  return { child, stderr: () => stderr };
}

async function stopWorker(child: ChildProcess | undefined): Promise<void> {
  if (!child || child.exitCode !== null || child.signalCode !== null) return;
  await new Promise<void>((resolve) => {
    const timer = setTimeout(() => {
      child.kill("SIGKILL");
      resolve();
    }, 3_000);
    child.once("exit", () => {
      clearTimeout(timer);
      resolve();
    });
    child.kill("SIGTERM");
  });
}

interface Fixture {
  dir: string;
  root: string;
  state: string;
  scratch: string;
  sockDir: string;
  tmp: string;
  home: string;
  control: FakeControl;
  model: FakeModelServer;
  spawn(input?: Record<string, unknown>): Promise<{ child: ChildProcess; stderr: () => string }>;
}

async function setupFixture(t: { after(fn: () => void | Promise<void>): void }, handler: ModelHandler): Promise<Fixture> {
  const dir = await mkdtemp(join(packageDir, ".tw-"));
  const root = join(dir, "root");
  const state = join(dir, "state");
  const scratch = join(dir, "scratch");
  const sockDir = join(dir, "s");
  const tmp = join(dir, "tmp");
  const home = state;
  await Promise.all([root, state, scratch, sockDir, tmp].map((path) => mkdir(path, { recursive: true })));
  const control = new FakeControl(join(sockDir, "control.sock"));
  const model = new FakeModelServer(join(sockDir, "model.sock"), handler);
  await control.listen();
  await model.listen();
  const workers: ChildProcess[] = [];
  t.after(async () => {
    for (const worker of workers) await stopWorker(worker);
    await control.close();
    await model.close();
    await rm(dir, { recursive: true, force: true });
  });
  const fixture: Fixture = {
    dir, root, state, scratch, sockDir, tmp, home, control, model,
    async spawn(overrides = {}) {
      const worker = await startWorker({
        root, state, scratch, sockDir, tmp, home,
        input: {
          chatId: "chat-1",
          credential: "cred-secret-token",
          title: "Test chat",
          model: MODEL,
          systemPrompt: "Now is {now}. Scratch is {scratch}.",
          environment: { INSTANCE_FLAG: "yes" },
          ...overrides,
        },
      });
      workers.push(worker.child);
      return worker;
    },
  };
  return fixture;
}

function frames(fixture: Fixture, connectionIndex = 0): any[] {
  return fixture.control.connections[connectionIndex]?.lines ?? [];
}

async function waitForFrame(fixture: Fixture, check: () => any | undefined, timeout = 6_000): Promise<any> {
  return fixture.control.waitFor(check, timeout);
}

test("auth line, hello and chunked snapshot", async (t) => {
  const fixture = await setupFixture(t, async (_body, response) => { await sendText(response, "unused"); });
  await fixture.spawn();
  await waitForFrame(fixture, () => {
    const connection = fixture.control.connections[0];
    if (!connection?.auth || !connection.lines.some((line) => line.op === "snapshotEnd")) return undefined;
    return connection;
  });
  const connection = fixture.control.connections[0]!;
  assert.equal(connection.auth.op, "auth");
  assert.equal(connection.auth.chatId, "chat-1");
  assert.equal(connection.auth.credential, "cred-secret-token");
  assert.equal(connection.lines[0].op, "hello");
  assert.equal(connection.lines[0].session.id, "chat-1");
  assert.equal(connection.lines[0].snapshotProtocol, 1);
  assert.equal(connection.lines[1].op, "snapshotStart");
  assert.ok(connection.lines.some((line) => line.op === "snapshotEnd"));
});

test("prompt streams deltas and a final message", async (t) => {
  const fixture = await setupFixture(t, async (body, response) => {
    await sendText(response, "Hello world", ["Hel", "lo ", "world"], 90);
  });
  await fixture.spawn();
  await waitForFrame(fixture, () => frames(fixture).some((line) => line.op === "snapshotEnd") ? true : undefined);
  fixture.control.send({ op: "command", sessionId: "chat-1", action: "prompt", text: "say hello" });
  const final = await waitForFrame(fixture, () => frames(fixture).find(
    (line) => line.op === "event" && line.t === "message"
      && line.message?.role === "assistant" && messageText(line.message) === "Hello world",
  ));
  assert.equal(messageText(final.message), "Hello world");
  const deltas = frames(fixture).filter((line) => line.op === "event" && line.t === "delta");
  assert.ok(deltas.length >= 1, `expected streamed deltas, got ${JSON.stringify(frames(fixture))}`);
  const firstPartial = frames(fixture).find(
    (line) => line.op === "event" && line.t === "partial" && line.message?.role === "assistant",
  );
  assert.ok(firstPartial, "expected a partial assistant message");
  assert.equal(messageText(firstPartial.message) + deltas.map((line) => line.delta).join(""), "Hello world");
  assert.equal(fixture.model.requests.length, 1);
  assert.equal(fixture.model.requests[0]!.body.model, MODEL);
  assert.equal(fixture.model.requests[0]!.body.stream, true);
});

test("tool call runs bash with explicit environment and re-reads AGENTS.md", async (t) => {
  const fixture = await setupFixture(t, async (body, response, index) => {
    const last = body.messages.at(-1);
    if (last?.role === "user") {
      await writeFile(join(fixture.root, "AGENTS.md"), "AGENT_RULE_V2\n");
      sendToolCall(response, "call_bash", "bash", {
        command: "printf 'BASH_OK\\n%s\\n%s\\n%s\\n' \"$OPENAI_BASE_URL\" \"$SCRATCH\" \"$XDG_CACHE_HOME\"; env",
      });
    } else {
      await sendText(response, "TOOL_DONE");
    }
    assert(index >= 0);
  });
  await writeFile(join(fixture.root, "AGENTS.md"), "AGENT_RULE_V1\n");
  await fixture.spawn();
  await waitForFrame(fixture, () => frames(fixture).some((line) => line.op === "snapshotEnd") ? true : undefined);
  fixture.control.send({ op: "command", sessionId: "chat-1", action: "prompt", text: "run bash" });
  const result = await waitForFrame(fixture, () => frames(fixture).find(
    (line) => line.op === "event" && line.t === "message"
      && line.message?.role === "toolResult" && line.message?.toolName === "bash",
  ));
  const text = messageText(result.message);
  assert.match(text, /BASH_OK/);
  assert.match(text, new RegExp(`unix://${fixture.sockDir}/model.sock`));
  assert.ok(text.includes(fixture.scratch));
  assert.ok(text.includes(join(fixture.scratch, ".cache")));
  assert.ok(!text.includes("cred-secret-token"));
  assert.ok(text.includes("INSTANCE_FLAG=yes"));
  assert.ok(result.message.isError === false);
  await waitForFrame(fixture, () => frames(fixture).find(
    (line) => line.op === "event" && line.t === "message"
      && line.message?.role === "assistant" && messageText(line.message) === "TOOL_DONE",
  ));
  assert.equal(fixture.model.requests.length, 2);
  const toolNames = (fixture.model.requests[0]!.body.tools ?? []).map((tool: any) => tool.function?.name).sort();
  assert.deepEqual(toolNames, ["bash", "edit", "read", "share_file", "web_fetch", "web_search", "write"]);
  const firstSystem = fixture.model.requests[0]!.body.messages[0].content;
  assert.match(firstSystem, /Now is \d{4}-\d{2}-\d{2} \d{2}:\d{2} \(.+, UTC(?:\+|-)\d{2}:\d{2}\)/);
  assert.ok(firstSystem.includes(fixture.scratch));
  assert.ok(firstSystem.includes("AGENT_RULE_V1"));
  assert.ok(!firstSystem.includes("AGENT_RULE_V2"));
  const secondSystem = JSON.stringify(fixture.model.requests[1]!.body.messages);
  assert.ok(secondSystem.includes("AGENT_RULE_V2"));
});

test("web_search reports research is off when research.sock is absent", async (t) => {
  const fixture = await setupFixture(t, async (body, response) => {
    const last = body.messages.at(-1);
    if (last?.role === "user") sendToolCall(response, "call_search", "web_search", { query: "passport" });
    else await sendText(response, "SAID_OFF");
  });
  await fixture.spawn();
  await waitForFrame(fixture, () => frames(fixture).some((line) => line.op === "snapshotEnd") ? true : undefined);
  fixture.control.send({ op: "command", sessionId: "chat-1", action: "prompt", text: "search" });
  const result = await waitForFrame(fixture, () => frames(fixture).find(
    (line) => line.op === "event" && line.t === "message"
      && line.message?.role === "toolResult" && line.message?.toolName === "web_search",
  ));
  const text = messageText(result.message);
  assert.match(text, /Research is off/);
  assert.match(text, /switch it on beside the message box/);
  assert.equal(result.message.isError, false);
  await waitForFrame(fixture, () => frames(fixture).find(
    (line) => line.op === "event" && line.t === "message"
      && line.message?.role === "assistant" && messageText(line.message) === "SAID_OFF",
  ));
});

test("share_file returns a classic download card and serves fileOpen/fileNext", async (t) => {
  const content = "shared file content\n";
  const fixture = await setupFixture(t, async (body, response) => {
    const last = body.messages.at(-1);
    if (last?.role === "user") sendToolCall(response, "call_share", "share_file", { path: "note.txt" });
    else await sendText(response, "FILE_SHARED");
  });
  await writeFile(join(fixture.root, "note.txt"), content);
  await fixture.spawn();
  await waitForFrame(fixture, () => frames(fixture).some((line) => line.op === "snapshotEnd") ? true : undefined);
  fixture.control.send({ op: "command", sessionId: "chat-1", action: "prompt", text: "share it" });
  const result = await waitForFrame(fixture, () => frames(fixture).find(
    (line) => line.op === "event" && line.t === "message"
      && line.message?.role === "toolResult" && line.message?.toolName === "share_file",
  ));
  assert.equal(result.message.isError, false);
  assert.equal(result.message.toolCallId, "call_share");
  assert.equal(result.message.details.file.name, "note.txt");
  assert.equal(result.message.details.file.size, Buffer.byteLength(content));
  await waitForFrame(fixture, () => frames(fixture).find(
    (line) => line.op === "event" && line.t === "message"
      && line.message?.role === "assistant" && messageText(line.message) === "FILE_SHARED",
  ));

  fixture.control.send({ op: "fileOpen", sessionId: "chat-1", requestId: "r1", fileId: "call_share" });
  const meta = await waitForFrame(fixture, () => frames(fixture).find(
    (line) => line.op === "fileMeta" && line.requestId === "r1",
  ));
  assert.equal(meta.name, "note.txt");
  assert.equal(meta.mimeType, "text/plain");
  assert.equal(meta.size, Buffer.byteLength(content));
  assert.equal(meta.changed, false);
  fixture.control.send({ op: "fileNext", sessionId: "chat-1", requestId: "r1" });
  const chunkFrame = await waitForFrame(fixture, () => frames(fixture).find(
    (line) => line.op === "fileChunk" && line.requestId === "r1",
  ));
  assert.equal(Buffer.from(chunkFrame.data, "base64").toString("utf8"), content);
  fixture.control.send({ op: "fileNext", sessionId: "chat-1", requestId: "r1" });
  await waitForFrame(fixture, () => frames(fixture).find(
    (line) => line.op === "fileEnd" && line.requestId === "r1",
  ));
  fixture.control.send({ op: "fileClose", sessionId: "chat-1", requestId: "r1" });
});

test("restart restores conversation history", async (t) => {
  const fixture = await setupFixture(t, async (body, response) => {
    const last = body.messages.at(-1);
    if (last?.role === "user") await sendText(response, "FIRST_ANSWER");
    else await sendText(response, "SECOND_ANSWER");
  });
  const first = await fixture.spawn();
  await waitForFrame(fixture, () => frames(fixture, 0).some((line) => line.op === "snapshotEnd") ? true : undefined);
  fixture.control.send({ op: "command", sessionId: "chat-1", action: "prompt", text: "first prompt" });
  await waitForFrame(fixture, () => frames(fixture, 0).find(
    (line) => line.op === "event" && line.t === "message"
      && line.message?.role === "assistant" && messageText(line.message) === "FIRST_ANSWER",
  ));
  await stopWorker(first.child);

  await fixture.spawn();
  await waitForFrame(fixture, () => {
    const connection = fixture.control.connections[1];
    if (!connection?.auth || !connection.lines.some((line) => line.op === "snapshotEnd")) return undefined;
    return connection;
  });
  const connection = fixture.control.connections[1]!;
  const chunks = connection.lines.filter((line) => line.op === "snapshotChunk").flatMap((line) => line.messages);
  const texts = chunks.map((message: any) => ({ role: message.role, text: messageText(message) }));
  assert.ok(texts.some((item: any) => item.role === "user" && item.text === "first prompt"));
  assert.ok(texts.some((item: any) => item.role === "assistant" && item.text === "FIRST_ANSWER"));
});

test("abort stops a streaming run", async (t) => {
  const fixture = await setupFixture(t, async (body, response) => {
    response.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-store" });
    response.write(chunk(MODEL, { role: "assistant", content: "slow " }));
    await new Promise<void>((resolve) => {
      const timer = setTimeout(resolve, 10_000);
      response.once("close", () => {
        clearTimeout(timer);
        resolve();
      });
    });
    if (!response.destroyed && !response.writableEnded) {
      response.write(chunk(MODEL, { content: "never" }));
      response.write(chunk(MODEL, {}, "stop"));
      response.end("data: [DONE]\n\n");
    }
    assert(body);
  });
  await fixture.spawn();
  await waitForFrame(fixture, () => frames(fixture).some((line) => line.op === "snapshotEnd") ? true : undefined);
  fixture.control.send({ op: "command", sessionId: "chat-1", action: "prompt", text: "go slowly" });
  await waitForFrame(fixture, () => frames(fixture).find(
    (line) => line.op === "event" && line.t === "meta" && line.meta?.status === "running",
  ));
  await waitForFrame(fixture, () => frames(fixture).find(
    (line) => (line.op === "event" && (line.t === "delta" || line.t === "partial")),
  ));
  const before = frames(fixture).length;
  fixture.control.send({ op: "command", sessionId: "chat-1", action: "abort" });
  await waitForFrame(fixture, () => frames(fixture).slice(before).find(
    (line) => line.op === "event" && line.t === "meta" && line.meta?.status === "idle",
  ), 8_000);
});

test("reconnect resends hello and snapshot", async (t) => {
  const fixture = await setupFixture(t, async (_body, response) => { await sendText(response, "RECONNECTED"); });
  await fixture.spawn();
  await waitForFrame(fixture, () => frames(fixture, 0).some((line) => line.op === "snapshotEnd") ? true : undefined);
  fixture.control.connections[0]!.socket.destroy();
  await waitForFrame(fixture, () => {
    const connection = fixture.control.connections[1];
    if (!connection?.auth || !connection.lines.some((line) => line.op === "snapshotEnd")) return undefined;
    return connection;
  }, 4_000);
  const reconnected = fixture.control.connections[1]!;
  assert.equal(reconnected.lines[0].op, "hello");
  assert.equal(reconnected.lines[0].session.id, "chat-1");
  assert.ok(reconnected.lines.some((line) => line.op === "snapshotStart"));
  fixture.control.send({ op: "command", sessionId: "chat-1", action: "prompt", text: "hello again" }, reconnected);
  await waitForFrame(fixture, () => frames(fixture, 1).find(
    (line) => line.op === "event" && line.t === "message"
      && line.message?.role === "assistant" && messageText(line.message) === "RECONNECTED",
  ));
});

test("context window comes from /v1/models and falls back to the constant", async (t) => {
  const dir = await mkdtemp(join(packageDir, ".tw-"));
  const sock = join(dir, "model.sock");
  const server = new FakeModelServer(sock, async () => {});
  await server.listen();
  t.after(async () => {
    await server.close();
    await rm(dir, { recursive: true, force: true });
  });
  assert.equal(await fetchContextWindow(sock, MODEL), 32768);
  assert.equal(await fetchContextWindow(join(dir, "missing.sock"), MODEL), DEFAULT_CONTEXT_WINDOW);
});
