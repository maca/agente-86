import assert from "node:assert/strict";
import { createServer, request as httpRequest } from "node:http";
import { connect, type Socket } from "node:net";
import { once } from "node:events";
import { chmod, mkdir, mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";
import { hashPassword } from "../../../pi-webchat/backend/src/auth.ts";
import { startDaemon, type Daemon } from "../../../pi-webchat/backend/src/daemon.ts";
import type { ServerEvent } from "../../../pi-webchat/backend/src/protocol.ts";
import { ChatRegistry } from "../src/lib/registry.ts";
import { Supervisor, chatPaths } from "../src/supervisor.ts";

const PASSWORD = "supervisor test password";

interface Prepared {
  dir: string;
  state: string;
  root: string;
  launcher: string;
  keyFile: string;
  hash: string;
  countFile: string;
  payloadFile: string;
  marker: string;
}

interface StackOptions {
  mode?: string;
  idleMs?: number;
  crashBackoffMs?: number;
  crashResetMs?: number;
  searxngUrl?: string;
  researchTimeoutMs?: number;
  environment?: Record<string, string>;
}

interface Stack {
  prepared: Prepared;
  daemon: Daemon;
  supervisor: Supervisor;
  registry: ChatRegistry;
  base: string;
  token: string;
  close(removeDir?: boolean): Promise<void>;
}

async function prepare(overrides: Partial<Prepared> = {}): Promise<Prepared> {
  if (overrides.dir) {
    const dir = overrides.dir;
    return {
      dir,
      state: overrides.state ?? join(dir, "s"),
      root: overrides.root ?? join(dir, "root"),
      launcher: overrides.launcher ?? join(dir, "w"),
      keyFile: overrides.keyFile ?? join(dir, "key"),
      hash: overrides.hash!,
      countFile: overrides.countFile ?? join(dir, "count"),
      payloadFile: overrides.payloadFile ?? join(dir, "payload.json"),
      marker: overrides.marker ?? join(dir, "marker"),
    };
  }
  const dir = await mkdtemp(join(process.cwd(), ".t-"));
  const launcher = join(dir, "w");
  await writeFile(launcher, await readFile(new URL("./fake-worker.mjs", import.meta.url)), { mode: 0o700 });
  await chmod(launcher, 0o700);
  const root = join(dir, "root");
  await mkdir(root, { recursive: true });
  const keyFile = join(dir, "key");
  await writeFile(keyFile, "test-key\n", { mode: 0o600 });
  const hash = await hashPassword(PASSWORD, { N: 2 ** 14 });
  return {
    dir,
    state: join(dir, "s"),
    root,
    launcher,
    keyFile,
    hash,
    countFile: join(dir, "count"),
    payloadFile: join(dir, "payload.json"),
    marker: join(dir, "marker"),
  };
}

async function login(base: string): Promise<string> {
  const response = await fetch(`${base}/api/login`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ password: PASSWORD }),
  });
  assert.equal(response.status, 200);
  return ((await response.json()) as { token: string }).token;
}

async function launch(prepared: Prepared, options: StackOptions = {}): Promise<Stack> {
  let supervisor: Supervisor | undefined;
  const daemon = await startDaemon({
    port: 0,
    sockPath: join(prepared.state, "daemon", "agent.sock"),
    staticDir: join(prepared.dir, "static"),
    uploadDir: join(prepared.dir, "uploads"),
    passwordHash: prepared.hash,
    sessionSweepMs: 20,
    extraRoutes: (request, response, url) => {
      if (!supervisor) { response.writeHead(503); response.end(); return true; }
      return supervisor.handleHttp(request, response, url);
    },
  });
  const registry = await ChatRegistry.open(prepared.state);
  supervisor = new Supervisor({
    name: "test-instance",
    stateDir: prepared.state,
    directory: prepared.root,
    launcher: prepared.launcher,
    model: "fake-model",
    embeddingModel: "fake-embedding",
    llmBaseUrl: "http://127.0.0.1:1/v1",
    llmKeyFile: prepared.keyFile,
    searxngUrl: options.searxngUrl,
    systemPrompt: "BASE PROMPT\n\nINSTANCE PROMPT",
    environment: options.environment ?? { INSTANCE_KEY: "value" },
    registry,
    daemon,
    idleMs: options.idleMs,
    crashBackoffMs: options.crashBackoffMs,
    crashResetMs: options.crashResetMs,
    researchTimeoutMs: options.researchTimeoutMs,
    spawnEnv: {
      ...process.env,
      FAKE_MODE: options.mode ?? "normal",
      FAKE_COUNT_FILE: prepared.countFile,
      FAKE_PAYLOAD_FILE: prepared.payloadFile,
      FAKE_MARKER: prepared.marker,
    },
  });
  await supervisor.start();
  const base = `http://127.0.0.1:${daemon.port}`;
  const token = await login(base);
  return {
    prepared, daemon, supervisor, registry, base, token,
    async close(removeDir = true) {
      await supervisor!.close();
      await daemon.close();
      if (removeDir) await rm(prepared.dir, { recursive: true, force: true });
    },
  };
}

async function fixture(t: any, options: StackOptions = {}): Promise<Stack> {
  const stack = await launch(await prepare(), options);
  t.after(async () => { await stack.close(); });
  return stack;
}

async function api(stack: Stack, path: string, options: { method?: string; body?: unknown; token?: string | null } = {}): Promise<Response> {
  const token = options.token === undefined ? stack.token : options.token;
  return fetch(`${stack.base}${path}`, {
    method: options.method ?? "GET",
    headers: {
      ...(token ? { authorization: `Bearer ${token}` } : {}),
      ...(options.body !== undefined ? { "content-type": "application/json" } : {}),
    },
    body: options.body === undefined ? undefined : JSON.stringify(options.body),
  });
}

async function snapshot(stack: Stack, id: string): Promise<any> {
  const response = await api(stack, `/api/snapshot?session=${encodeURIComponent(id)}`);
  if (response.status !== 200) return { status: response.status };
  return response.json();
}

async function waitFor(predicate: () => boolean | Promise<boolean>, message: string, timeoutMs = 4000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    if (await predicate()) return;
    if (Date.now() > deadline) throw new Error(message);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

async function countLines(path: string): Promise<number> {
  try {
    const text = await readFile(path, "utf8");
    return text.trim() ? text.trim().split("\n").length : 0;
  } catch {
    return 0;
  }
}

async function createChat(stack: Stack): Promise<string> {
  const response = await api(stack, "/api/durable/chats", { method: "POST", body: {} });
  assert.equal(response.status, 201);
  return ((await response.json()) as { id: string }).id;
}

async function openChat(stack: Stack, id: string): Promise<Response> {
  return api(stack, `/api/durable/chats/${id}/open`, { method: "POST", body: {} });
}

async function prompt(stack: Stack, id: string, text: string): Promise<void> {
  const response = await api(stack, "/api/command", { method: "POST", body: { sessionId: id, action: "prompt", text } });
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { ok: true });
}

async function stream(stack: Stack): Promise<{ response: any; events: ServerEvent[] }> {
  const response = await new Promise<any>((resolve, reject) => {
    const request = httpRequest(`${stack.base}/api/stream`, { headers: { authorization: `Bearer ${stack.token}` } }, resolve);
    request.on("error", reject);
    request.end();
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
  await waitFor(() => events.some((event) => event.t === "sessions"), "initial sessions event");
  return { response, events };
}

function messageTexts(events: ServerEvent[]): string[] {
  return events
    .filter((event): event is Extract<ServerEvent, { t: "message" }> => event.t === "message")
    .flatMap((event) => Array.isArray(event.message.content) ? event.message.content : [])
    .map((block: any) => String(block.text ?? ""));
}

test("create, open and prompt round trip through HTTP and SSE; launcher payload and log are safe", async (t) => {
  const stack = await fixture(t, { environment: { FOO: "bar" } });
  const identity = await api(stack, "/api/durable");
  assert.equal(identity.status, 200);
  assert.deepEqual(await identity.json(), { durable: true, name: "test-instance" });

  const id = await createChat(stack);
  const before = await snapshot(stack, id);
  assert.equal(before.meta.id, id);
  assert.equal(before.meta.name, "New chat");
  assert.equal(before.meta.status, "offline");
  assert.equal(before.meta.research, false);
  assert.equal(before.meta.capabilities.model, false);
  assert.equal(before.meta.capabilities.research, true);
  assert.equal(before.meta.capabilities.rename, true);
  assert.equal(before.meta.capabilities.delete, true);

  const sse = await stream(stack);
  t.after(() => sse.response.destroy());
  assert.equal((await openChat(stack, id)).status, 204);
  await waitFor(async () => (await snapshot(stack, id)).meta?.status === "idle", "worker did not become idle");

  const hello = await snapshot(stack, id);
  assert.equal(hello.meta.name, "New chat");
  assert.equal(hello.meta.research, false);
  assert.equal(hello.meta.capabilities.model, false);
  assert.equal(hello.meta.capabilities.research, true);

  await waitFor(async () => {
    try { await readFile(stack.prepared.payloadFile, "utf8"); return true; } catch { return false; }
  }, "worker payload was not written");
  const payload = JSON.parse(await readFile(stack.prepared.payloadFile, "utf8"));
  assert.equal(payload.chatId, id);
  assert.equal(payload.model, "fake-model");
  assert.equal(payload.title, "New chat");
  assert.match(payload.systemPrompt, /BASE PROMPT/);
  assert.match(payload.systemPrompt, /INSTANCE PROMPT/);
  assert.deepEqual(payload.environment, { FOO: "bar" });

  const credential = stack.registry.getCredential(id)!;
  const paths = chatPaths(stack.prepared.state, id);
  await waitFor(async () => {
    try { return (await readFile(paths.logFile, "utf8")).includes("[redacted]"); } catch { return false; }
  }, "worker log was not written");
  const log = await readFile(paths.logFile, "utf8");
  assert.equal(log.includes(credential), false);
  assert.equal((await stat(paths.logFile)).mode & 0o777, 0o600);
  assert.equal((await stat(paths.stateDir)).mode & 0o777, 0o700);
  assert.equal((await stat(paths.scratchDir)).mode & 0o777, 0o700);
  assert.equal((await stat(paths.sockDir)).mode & 0o777, 0o700);
  assert.equal((await stat(paths.controlSock)).mode & 0o777, 0o600);
  assert.equal((await stat(paths.modelSock)).mode & 0o777, 0o600);

  await prompt(stack, id, "hello from browser");
  await waitFor(() => messageTexts(sse.events).includes("echo:hello from browser"), "SSE did not deliver the assistant message");
  await waitFor(async () => (await snapshot(stack, id)).meta?.name === "hello from browser", "title was not taken from first message");
  const after = await snapshot(stack, id);
  assert.equal(after.messages.length, 1);
  assert.equal(after.meta.name, "hello from browser");
  assert.equal(after.meta.research, false);
  assert.equal(after.meta.capabilities.model, false);
  assert.equal(after.meta.capabilities.research, true);
  assert.equal(after.meta.capabilities.newSession, false);

  await prompt(stack, id, "second message");
  await waitFor(() => messageTexts(sse.events).includes("echo:second message"), "second message missing");
  const later = await snapshot(stack, id);
  assert.equal(later.meta.name, "hello from browser");
  assert.equal(later.meta.research, false);
});

test("idle chat stops its worker and restarts on the next command", async (t) => {
  const stack = await fixture(t, { idleMs: 250 });
  const id = await createChat(stack);
  assert.equal((await openChat(stack, id)).status, 204);
  await waitFor(async () => (await snapshot(stack, id)).meta?.status === "idle", "worker did not start");
  const paths = chatPaths(stack.prepared.state, id);
  await waitFor(async () => {
    try { await stat(paths.controlSock); return false; } catch { return true; }
  }, "idle worker did not stop", 2500);
  await waitFor(async () => (await snapshot(stack, id)).meta?.status === "offline", "idle stop did not publish offline");
  assert.equal(await countLines(stack.prepared.countFile), 1);
  assert.equal((await stat(paths.stateDir)).isDirectory(), true);
  await prompt(stack, id, "wake up");
  await waitFor(async () => (await snapshot(stack, id)).messages.length === 1, "prompt did not restart idle chat");
  assert.equal(await countLines(stack.prepared.countFile), 2);
});

test("bad control credentials are dropped without disturbing the running worker", async (t) => {
  const stack = await fixture(t);
  const id = await createChat(stack);
  assert.equal((await openChat(stack, id)).status, 204);
  await waitFor(async () => (await snapshot(stack, id)).meta?.status === "idle", "worker did not start");
  const paths = chatPaths(stack.prepared.state, id);
  const socket: Socket = connect(paths.controlSock);
  await once(socket, "connect");
  socket.write(`${JSON.stringify({ op: "auth", chatId: id, credential: "wrong" })}\n`);
  await Promise.race([
    once(socket, "close"),
    new Promise((_, reject) => setTimeout(() => reject(new Error("bad credential connection stayed open")), 1000)),
  ]);
  socket.destroy();
  await prompt(stack, id, "still works");
  await waitFor(async () => (await snapshot(stack, id)).messages.length === 1, "worker was disrupted by bad auth");
});

test("foreign session ids and forbidden worker ops drop the connection", async (t) => {
  for (const mode of ["foreign", "forbidden"]) {
    const stack = await prepare();
    const running = await launch(stack, { mode, crashBackoffMs: 20, crashResetMs: 10_000 });
    try {
      const id = await createChat(running);
      assert.equal((await openChat(running, id)).status, 204);
      await waitFor(async () => await countLines(stack.countFile) >= 2, `${mode} worker connection was not dropped`, 2500);
      assert.equal((await snapshot(running, "other")).status, 404);
      const meta = await snapshot(running, id);
      assert.notEqual(meta.meta.name, "HACKED");
    } finally {
      await running.close();
    }
  }
});

test("research toggles on and off, cutting an open request and logging it", async (t) => {
  let seenResolve!: () => void;
  const seen = new Promise<void>((resolve) => { seenResolve = resolve; });
  const upstream = createServer((_request, _response) => { seenResolve(); });
  const upstreamSockets = new Set<Socket>();
  upstream.on("connection", (socket) => { upstreamSockets.add(socket); socket.on("close", () => upstreamSockets.delete(socket)); });
  await new Promise<void>((resolve) => upstream.listen(0, "127.0.0.1", resolve));
  const address = upstream.address();
  assert(address && typeof address === "object");
  t.after(async () => {
    for (const socket of upstreamSockets) socket.destroy();
    await new Promise<void>((resolve) => upstream.close(() => resolve()));
  });
  const stack = await fixture(t, {
    searxngUrl: `http://127.0.0.1:${address.port}/search`,
    researchTimeoutMs: 5000,
  });
  const id = await createChat(stack);
  const paths = chatPaths(stack.prepared.state, id);
  assert.equal((await api(stack, `/api/durable/chats/${id}`, { method: "PATCH", body: { research: true } })).status, 204);
  await waitFor(async () => {
    try { return (await stat(paths.researchSock)).isSocket(); } catch { return false; }
  }, "research socket was not created");
  assert.equal((await stat(paths.researchSock)).mode & 0o777, 0o600);
  await waitFor(async () => (await snapshot(stack, id)).meta.research === true, "research state was not published");

  let requestError: Error | undefined;
  const closed = new Promise<void>((resolve) => {
    const req = httpRequest({
      socketPath: paths.researchSock, path: "/search", method: "POST",
      headers: { "content-type": "application/json" },
    });
    req.on("response", (response) => { response.resume(); response.once("end", resolve); });
    req.on("error", (error) => { requestError = error; resolve(); });
    req.on("close", () => resolve());
    req.end(JSON.stringify({ query: "cut me off" }));
  });
  await seen;
  assert.equal((await api(stack, `/api/durable/chats/${id}`, { method: "PATCH", body: { research: false } })).status, 204);
  await Promise.race([closed, new Promise((_, reject) => setTimeout(() => reject(new Error("open research connection survived off")), 1500))]);
  assert.ok(requestError);
  await assert.rejects(stat(paths.researchSock), { code: "ENOENT" });
  await waitFor(async () => (await snapshot(stack, id)).meta.research === false, "research off was not published");
  await waitFor(async () => {
    try {
      const log = await readFile(paths.researchLog, "utf8");
      return log.includes("cut me off") && log.includes("research disabled");
    } catch { return false; }
  }, "research request/cancellation was not logged");
  assert.equal((await stat(paths.researchLog)).mode & 0o777, 0o600);

  assert.equal((await api(stack, `/api/durable/chats/${id}`, { method: "PATCH", body: { research: true } })).status, 204);
  await waitFor(async () => {
    try { return (await stat(paths.researchSock)).isSocket(); } catch { return false; }
  }, "research socket was not recreated");
  assert.equal((await api(stack, `/api/durable/chats/${id}`, { method: "PATCH", body: { research: false } })).status, 204);
  await assert.rejects(stat(paths.researchSock), { code: "ENOENT" });
});

test("rename survives later prompts; delete waits for exit and removes state, scratch and sockets", async (t) => {
  const stack = await fixture(t);
  const id = await createChat(stack);
  assert.equal((await openChat(stack, id)).status, 204);
  await waitFor(async () => (await snapshot(stack, id)).meta?.status === "idle", "worker did not start");
  await prompt(stack, id, "first title");
  await waitFor(async () => (await snapshot(stack, id)).meta?.name === "first title", "first message title missing");
  assert.equal((await api(stack, `/api/durable/chats/${id}`, { method: "PATCH", body: { title: "Custom Title" } })).status, 204);
  await waitFor(async () => (await snapshot(stack, id)).meta?.name === "Custom Title", "rename was not published");
  await prompt(stack, id, "another");
  await waitFor(async () => (await snapshot(stack, id)).messages.length === 2, "second prompt missing");
  assert.equal((await snapshot(stack, id)).meta.name, "Custom Title");

  const marker = join(stack.prepared.state, "marker");
  await writeFile(marker, "keep");
  assert.equal((await api(stack, `/api/durable/chats/${encodeURIComponent("../marker")}`, { method: "DELETE" })).status, 404);
  assert.equal(await readFile(marker, "utf8"), "keep");
  await rm(marker);

  const before = await snapshot(stack, id);
  const pid = before.meta.pid as number;
  assert.ok(Number.isInteger(pid) && pid > 0);
  const paths = chatPaths(stack.prepared.state, id);
  assert.equal((await stat(paths.controlSock)).isSocket(), true);
  assert.equal((await stat(paths.modelSock)).isSocket(), true);
  assert.equal((await stat(paths.stateDir)).isDirectory(), true);
  assert.equal((await stat(paths.scratchDir)).isDirectory(), true);
  const lines = await countLines(stack.prepared.countFile);

  assert.equal((await api(stack, `/api/durable/chats/${id}`, { method: "DELETE" })).status, 204);
  assert.equal((await snapshot(stack, id)).status, 404);
  assert.equal(stack.registry.get(id), undefined);
  assert.equal(stack.daemon.sessions.has(id), false);
  for (const path of [paths.stateDir, paths.scratchDir, paths.sockDir, paths.controlSock, paths.modelSock]) {
    await assert.rejects(stat(path), { code: "ENOENT" });
  }
  assert.throws(() => process.kill(pid, 0));
  await new Promise((resolve) => setTimeout(resolve, 150));
  assert.equal(await countLines(stack.prepared.countFile), lines);
  assert.equal((await api(stack, "/api/durable/chats/missing", { method: "DELETE" })).status, 404);
});

test("crashes restart with backoff and after five crashes wait for the user", async (t) => {
  const onceStack = await prepare();
  const once = await launch(onceStack, { mode: "crash-once", crashBackoffMs: 30, crashResetMs: 10_000 });
  try {
    const id = await createChat(once);
    assert.equal((await openChat(once, id)).status, 204);
    await waitFor(async () => await countLines(onceStack.countFile) >= 2, "crashed worker was not restarted");
    await waitFor(async () => (await snapshot(once, id)).meta?.status === "idle", "restarted worker did not become ready");
    await prompt(once, id, "after crash");
    await waitFor(async () => (await snapshot(once, id)).messages.length === 1, "restarted worker did not handle a prompt");
  } finally {
    await once.close();
  }

  const crashStack = await prepare();
  const crash = await launch(crashStack, { mode: "crash", crashBackoffMs: 20, crashResetMs: 10_000 });
  try {
    const id = await createChat(crash);
    const sse = await stream(crash);
    t.after(() => sse.response.destroy());
    const started = Date.now();
    assert.equal((await openChat(crash, id)).status, 204);
    await waitFor(() => sse.events.some((event) => event.t === "notice" && event.level === "error" && /5 times/.test(event.text)), "no crash error notice", 4000);
    assert.ok(Date.now() - started >= 100, "restart backoff was not applied");
    assert.equal(await countLines(crashStack.countFile), 5);
    await new Promise((resolve) => setTimeout(resolve, 150));
    assert.equal(await countLines(crashStack.countFile), 5);
    assert.equal((await openChat(crash, id)).status, 204);
    await waitFor(async () => await countLines(crashStack.countFile) >= 6, "opening the chat did not restart after the crash limit");
  } finally {
    await crash.close();
  }
});

test("daemon restart keeps chats, research state and restarts only unfinished work", async (t) => {
  const prepared = await prepare();
  const first = await launch(prepared, { mode: "no-idle" });
  let id1: string;
  let id2: string;
  try {
    id1 = await createChat(first);
    id2 = await createChat(first);
    assert.equal((await openChat(first, id1)).status, 204);
    await waitFor(async () => (await snapshot(first, id1)).meta?.status === "idle", "first worker did not start");
    await prompt(first, id1, "persist me");
    await waitFor(async () => (await snapshot(first, id1)).meta?.name === "persist me", "title not set before restart");
    assert.equal((await api(first, `/api/durable/chats/${id1}`, { method: "PATCH", body: { research: true } })).status, 204);
    await waitFor(async () => await countLines(prepared.countFile) === 1, "expected one worker before restart");
  } finally {
    await first.close(false);
  }
  const second = await launch(prepared, { mode: "no-idle" });
  t.after(async () => { await second.close(); });
  const s1 = await snapshot(second, id1);
  const s2 = await snapshot(second, id2);
  assert.equal(s1.meta.id, id1);
  assert.equal(s2.meta.id, id2);
  assert.equal(s1.meta.name, "persist me");
  assert.equal(s1.meta.research, true);
  assert.equal(s2.meta.name, "New chat");
  assert.equal(s2.meta.research, false);
  await waitFor(async () => await countLines(prepared.countFile) === 2, "unfinished chat was not restarted at startup");
  const paths1 = chatPaths(prepared.state, id1);
  const paths2 = chatPaths(prepared.state, id2);
  await waitFor(async () => {
    try { return (await stat(paths1.researchSock)).isSocket(); } catch { return false; }
  }, "research socket was not restored at startup");
  await assert.rejects(stat(paths2.researchSock), { code: "ENOENT" });
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.equal(await countLines(prepared.countFile), 2);
});

test("every durable route refuses unauthenticated requests", async (t) => {
  const stack = await fixture(t);
  const routes: Array<{ method: string; path: string; body?: unknown }> = [
    { method: "GET", path: "/api/durable" },
    { method: "POST", path: "/api/durable/chats", body: {} },
    { method: "POST", path: "/api/durable/chats/x/open", body: {} },
    { method: "PATCH", path: "/api/durable/chats/x", body: { title: "x" } },
    { method: "DELETE", path: "/api/durable/chats/x" },
  ];
  for (const route of routes) {
    for (const token of [null, "not-a-token"]) {
      const response = await api(stack, route.path, { method: route.method, body: route.body, token });
      assert.equal(response.status, 401, `${route.method} ${route.path}`);
      assert.equal(response.headers.get("www-authenticate"), "Bearer");
    }
  }
  const badBody = await api(stack, "/api/durable/chats", { method: "POST", body: [] });
  assert.equal(badBody.status, 400);
  assert.equal((await api(stack, "/api/durable/chats/missing/open", { method: "POST", body: {} })).status, 404);
  assert.equal((await api(stack, "/api/durable/chats/missing", { method: "PATCH", body: { title: "x" } })).status, 404);
});
