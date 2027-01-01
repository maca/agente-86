import assert from "node:assert/strict";
import { chmod, mkdir, mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";
import { hashPassword } from "../../../pi-webchat/backend/src/auth.ts";
import { startDurableDaemon } from "../src/daemon.ts";
import { requestUnixSocket } from "../src/lib/sockets.ts";

const PASSWORD = "daemon test password";

async function waitFor(predicate: () => boolean | Promise<boolean>, message: string, timeoutMs = 3000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    if (await predicate()) return;
    if (Date.now() > deadline) throw new Error(message);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

async function unixRequest(
  socketPath: string,
  path: string,
  init: { method?: string; headers?: Record<string, string>; body?: string } = {},
): Promise<{ status: number; text: string; json: () => any }> {
  const response = await requestUnixSocket({ socketPath, path, method: init.method, headers: init.headers, body: init.body });
  const chunks: Buffer[] = [];
  for await (const chunk of response.body) chunks.push(Buffer.from(chunk));
  const text = Buffer.concat(chunks).toString("utf8");
  return { status: response.statusCode, text, json: () => JSON.parse(text) };
}

test("durable daemon listens on a unix socket and wires the classic daemon, password, prompts and env", async (t) => {
  const dir = await mkdtemp(join(process.cwd(), ".t-"));
  const state = join(dir, "s");
  const root = join(dir, "root");
  const staticDir = join(dir, "static");
  await mkdir(root, { recursive: true });
  await mkdir(staticDir, { recursive: true });
  await writeFile(join(staticDir, "index.html"), "<h1>shared elm</h1>");
  const launcher = join(dir, "w");
  await writeFile(launcher, await readFile(new URL("./fake-worker.mjs", import.meta.url)), { mode: 0o700 });
  await chmod(launcher, 0o700);
  const keyFile = join(dir, "key");
  await writeFile(keyFile, "key\n", { mode: 0o600 });
  const passwordFile = join(dir, "pw");
  await writeFile(passwordFile, `${await hashPassword(PASSWORD, { N: 2 ** 14 })}\n`, { mode: 0o600 });
  const promptFile = join(dir, "prompt.md");
  await writeFile(promptFile, "INSTANCE PROMPT TEXT");
  const envFile = join(dir, "env.json");
  await writeFile(envFile, JSON.stringify({ FROM_FILE: "yes" }));
  const payloadFile = join(dir, "payload.json");

  const previousMode = process.env.FAKE_MODE;
  const previousPayload = process.env.FAKE_PAYLOAD_FILE;
  process.env.FAKE_MODE = "normal";
  process.env.FAKE_PAYLOAD_FILE = payloadFile;
  t.after(async () => {
    if (previousMode === undefined) delete process.env.FAKE_MODE; else process.env.FAKE_MODE = previousMode;
    if (previousPayload === undefined) delete process.env.FAKE_PAYLOAD_FILE; else process.env.FAKE_PAYLOAD_FILE = previousPayload;
  });

  const listenSocket = join(state, "daemon", "web.sock");
  const running = await startDurableDaemon({
    name: "documents",
    listenSocket,
    state,
    directory: root,
    prompt: promptFile,
    model: "fake-model",
    embeddingModel: "fake-embedding",
    llmBaseUrl: "http://127.0.0.1:1/v1",
    llmKeyFile: keyFile,
    passwordFile,
    readOnly: [],
    checkout: dir,
    launcher,
    staticDir,
    searxngUrl: "http://127.0.0.1:8880/search",
    chatEnvFile: envFile,
  }, { uploadDir: join(dir, "uploads") });
  t.after(async () => { await running.close(); await rm(dir, { recursive: true, force: true }); });
  assert.equal(running.daemon.listenSocket, listenSocket);
  assert.equal(running.daemon.port, undefined);
  assert.equal(running.daemon.sockPath, join(state, "daemon", "agent.sock"));
  assert.equal((await stat(running.daemon.sockPath)).mode & 0o777, 0o600);
  assert.equal((await stat(listenSocket)).mode & 0o777, 0o600);
  assert.equal((await unixRequest(listenSocket, "/")).text, "<h1>shared elm</h1>");

  const login = await unixRequest(listenSocket, "/api/login", {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ password: PASSWORD }),
  });
  assert.equal(login.status, 200);
  const token = (login.json() as { token: string }).token;
  const headers = { authorization: `Bearer ${token}`, "content-type": "application/json" };
  const identity = (await unixRequest(listenSocket, "/api/durable", { headers })).json();
  assert.deepEqual(identity, { durable: true, name: "documents" });
  const created = (await unixRequest(listenSocket, "/api/durable/chats", { method: "POST", headers, body: "{}" })).json() as { id: string };
  assert.equal((await unixRequest(listenSocket, `/api/durable/chats/${created.id}/open`, { method: "POST", headers, body: "{}" })).status, 204);
  await waitFor(async () => {
    try { return JSON.parse(await readFile(payloadFile, "utf8")).chatId === created.id; } catch { return false; }
  }, "worker did not receive the payload");
  const payload = JSON.parse(await readFile(payloadFile, "utf8"));
  assert.match(payload.systemPrompt, /INSTANCE PROMPT TEXT/);
  assert.match(payload.systemPrompt, /Your working directory is read-only/);
  assert.deepEqual(payload.environment, { FROM_FILE: "yes" });
});
