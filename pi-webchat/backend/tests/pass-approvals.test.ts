import test from "node:test";
import assert from "node:assert/strict";
import { createConnection, createServer, type Server, type Socket } from "node:net";
import { once } from "node:events";
import { get as httpGet, type IncomingMessage } from "node:http";
import { mkdtemp, realpath, rm } from "node:fs/promises";
import { join } from "node:path";
import { startDaemon, type Daemon } from "../src/daemon.ts";
import { hashPassword } from "../src/auth.ts";
import { pidNamespace } from "../src/approval-links.ts";
import {
  decodeGateEvent,
  encodeGateResponse,
  GateResponseReader,
  scopeKey,
  type Approval,
} from "../src/pass-approvals.ts";

const PASSWORD = "approval-test-password";
const PASSWORD_HASH = await hashPassword(PASSWORD, { N: 2 ** 14 });
// The bearer of the fixture's login; each fixture signs in afresh.
let TOKEN = "";

async function login(base: string): Promise<string> {
  const response = await fetch(`${base}/api/login`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ password: PASSWORD }),
  });
  assert.equal(response.status, 200);
  return ((await response.json()) as { token: string }).token;
}
const HOST = "coatlicue.tail.internal";

async function waitFor(predicate: () => boolean, message: string): Promise<void> {
  const deadline = Date.now() + 3000;
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error(message);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

function promptId(n: number): string {
  return n.toString(16).padStart(32, "0");
}

interface GateCall {
  op: string;
  args: string[];
}

/** The management socket side of the gate: weblisten subscriptions and webdecide. */
class FakeGate {
  readonly calls: GateCall[] = [];
  readonly listeners = new Map<string, Set<Socket>>();
  readonly prompts = new Map<string, Record<string, string>>();
  knownScopes = new Set<string>();
  readonly sockPath: string;
  private server: Server;

  constructor(sockPath: string) {
    this.sockPath = sockPath;
    this.server = createServer((socket) => this.accept(socket));
  }

  listen(): Promise<void> {
    return new Promise((resolve) => this.server.listen(this.sockPath, resolve));
  }

  close(): Promise<void> {
    for (const sockets of this.listeners.values()) for (const socket of sockets) socket.destroy();
    return new Promise((resolve) => this.server.close(() => resolve()));
  }

  listening(scope: string): number {
    return this.listeners.get(scope)?.size ?? 0;
  }

  prompt(fields: Record<string, string>): void {
    this.prompts.set(fields.id, fields);
    this.broadcast(fields.scope, { ...fields, event: "prompt", result: "" });
  }

  resolve(id: string, result: string): void {
    const fields = this.prompts.get(id);
    if (!fields) return;
    this.prompts.delete(id);
    this.broadcast(fields.scope, { ...fields, event: "resolved", result });
  }

  dropListeners(scope: string): void {
    for (const socket of this.listeners.get(scope) ?? []) socket.destroy();
  }

  private broadcast(scope: string, fields: Record<string, string>): void {
    for (const socket of this.listeners.get(scope) ?? []) socket.write(encodeGateResponse({ ok: true, fields }));
  }

  private accept(socket: Socket): void {
    let buffer = Buffer.alloc(0);
    const frames: Buffer[] = [];
    socket.on("error", () => socket.destroy());
    socket.on("data", (chunk: Buffer) => {
      buffer = Buffer.concat([buffer, chunk]);
      while (buffer.length >= 4 && buffer.length >= 4 + buffer.readUInt32BE(0)) {
        const size = buffer.readUInt32BE(0);
        frames.push(buffer.subarray(4, 4 + size));
        buffer = buffer.subarray(4 + size);
        if (frames.length === 2) this.handle(socket, JSON.parse(frames[0].toString("utf8")) as GateCall);
      }
    });
  }

  private handle(socket: Socket, request: GateCall): void {
    this.calls.push(request);
    const args = request.args ?? [];
    if (request.op === "weblisten") {
      const [scope] = args;
      if (!this.knownScopes.has(scope)) {
        socket.end(encodeGateResponse({ ok: false, error: "weblisten: unknown scope" }));
        return;
      }
      let sockets = this.listeners.get(scope);
      if (!sockets) this.listeners.set(scope, sockets = new Set());
      sockets.add(socket);
      socket.on("close", () => sockets!.delete(socket));
      for (const fields of this.prompts.values()) {
        if (fields.scope === scope) socket.write(encodeGateResponse({ ok: true, fields: { ...fields, event: "prompt", result: "" } }));
      }
      return;
    }
    if (request.op === "webdecide") {
      const [scope, id, decision] = args;
      const fields = this.prompts.get(id);
      if (!fields || fields.scope !== scope) {
        socket.end(encodeGateResponse({ ok: false, error: "webdecide: prompt is gone or already decided" }));
        return;
      }
      if (fields.kind === "cold" && decision === "allow") {
        socket.end(encodeGateResponse({ ok: false, error: "webdecide: a cold-cache notice cannot be approved" }));
        return;
      }
      this.resolve(id, decision);
      socket.end(encodeGateResponse({ ok: true }));
      return;
    }
    socket.end(encodeGateResponse({ ok: false, error: `unknown management op: ${request.op}` }));
  }
}

interface ApprovalEvent {
  t: string;
  approvals?: Approval[];
}

async function sse(base: string): Promise<{ response: IncomingMessage; events: ApprovalEvent[]; latest(): Approval[] | undefined }> {
  const response = await new Promise<IncomingMessage>((resolve, reject) => {
    const request = httpGet(`${base}/api/stream`, { headers: { authorization: `Bearer ${TOKEN}` } }, resolve);
    request.on("error", reject);
  });
  const events: ApprovalEvent[] = [];
  let buffer = "";
  response.setEncoding("utf8");
  response.on("data", (chunk: string) => {
    buffer += chunk;
    let newline = buffer.indexOf("\n");
    while (newline >= 0) {
      const line = buffer.slice(0, newline);
      buffer = buffer.slice(newline + 1);
      if (line.startsWith("data: ")) events.push(JSON.parse(line.slice(6)) as ApprovalEvent);
      newline = buffer.indexOf("\n");
    }
  });
  await waitFor(() => events.some((event) => event.t === "sessions"), "initial SSE sessions event");
  const latest = () => events.filter((event) => event.t === "approvals").at(-1)?.approvals;
  return { response, events, latest };
}

interface Fixture {
  daemon: Daemon;
  gate: FakeGate;
  dir: string;
  scopeDir: string;
  key: string;
  base: string;
  cleanup(): Promise<void>;
}

async function fixture(known = true): Promise<Fixture> {
  const dir = await realpath(await mkdtemp(join(process.cwd(), ".pi-approvals-test-")));
  const scopeDir = dir;
  const key = scopeKey(scopeDir);
  const gate = new FakeGate(join(dir, "gate.sock"));
  if (known) gate.knownScopes.add(key);
  await gate.listen();
  const daemon = await startDaemon({
    port: 0,
    sockPath: join(dir, "daemon.sock"),
    staticDir: join(dir, "static"),
    passwordHash: PASSWORD_HASH,
    passScopes: [scopeDir],
    passSshHost: HOST,
    passGateSock: gate.sockPath,
    passRetryMs: 20,
  });
  TOKEN = await login(`http://127.0.0.1:${daemon.port}`);
  return {
    daemon,
    gate,
    dir,
    scopeDir,
    key,
    base: `http://127.0.0.1:${daemon.port}`,
    async cleanup() {
      await daemon.close();
      await gate.close();
      await rm(dir, { recursive: true, force: true });
    },
  };
}

function gatePrompt(f: Fixture, n: number, kind: "approval" | "cold", entry = "pi/rc-agent-token"): Record<string, string> {
  return {
    id: promptId(n),
    kind,
    scope: f.key,
    dir: f.scopeDir,
    entry,
    params: JSON.stringify([
      { label: "command", value: "bash -c 'pass-sandbox show pi/rc-agent-token'" },
      { label: "action", value: `decrypt ${entry}` },
      { label: "because", value: "deploy" },
    ]),
    expires: String(Math.floor(Date.now() / 1000) + 300),
  };
}

async function decide(base: string, body: unknown, headers: Record<string, string> = {}): Promise<{ status: number; body: { ok: boolean; error?: string } }> {
  const response = await fetch(`${base}/api/approval`, {
    method: "POST",
    headers: { authorization: `Bearer ${TOKEN}`, "content-type": "application/json", ...headers },
    body: typeof body === "string" ? body : JSON.stringify(body),
  });
  return { status: response.status, body: await response.json() };
}

function webdecides(gate: FakeGate): GateCall[] {
  return gate.calls.filter((call) => call.op === "webdecide");
}

test("scope keys match pass-sandbox: sha256(dir NUL salt), first 12 hex", () => {
  assert.equal(scopeKey("/Users/maca/nix"), "34fdcbbf04dc");
  assert.equal(scopeKey("/Users/maca/nix", "alt"), "17c272e79896");
});

test("the gate response reader reassembles split frames and rejects oversized ones", () => {
  const bytes = Buffer.concat([
    encodeGateResponse({ ok: true, fields: { event: "prompt", id: promptId(1) } }),
    encodeGateResponse({ ok: false, error: "nope" }),
  ]);
  const reader = new GateResponseReader();
  const responses = [];
  for (let i = 0; i < bytes.length; i += 3) responses.push(...reader.push(bytes.subarray(i, i + 3)));
  assert.deepEqual(responses, [
    { ok: true, fields: { event: "prompt", id: promptId(1) } },
    { ok: false, error: "nope", fields: {} },
  ]);
  const huge = Buffer.alloc(4);
  huge.writeUInt32BE(64 * 1024 * 1024);
  assert.throws(() => new GateResponseReader().push(huge));
});

test("gate events outside the subscribed scope or contract are dropped", () => {
  const scope = { dir: "/Users/maca/nix", key: scopeKey("/Users/maca/nix") };
  const valid = {
    event: "prompt",
    id: promptId(7),
    kind: "cold",
    scope: scope.key,
    dir: scope.dir,
    entry: "pi/rc-agent-token",
    params: JSON.stringify([{ label: "action", value: "read entry pi/rc-agent-token" }]),
    expires: "1900000000",
  };
  const decoded = decodeGateEvent(valid, scope, HOST);
  assert.equal(decoded?.event, "prompt");
  assert.equal(
    decoded?.event === "prompt" ? decoded.approval.command : undefined,
    "ssh -t coatlicue.tail.internal 'cd /Users/maca/nix && pass-sandbox unlock pi/rc-agent-token -t 900'",
  );
  for (const fields of [
    { ...valid, id: "short" },
    { ...valid, id: promptId(7).toUpperCase().replace(/0/g, "G") },
    { ...valid, scope: "000000000000" },
    { ...valid, dir: "/somewhere/else" },
    { ...valid, kind: "exec" },
    { ...valid, event: "other" },
    { ...valid, entry: "../vault" },
    { ...valid, entry: "-t" },
    { ...valid, entry: "" },
    { ...valid, expires: "soon" },
    { ...valid, params: "not json" },
    { ...valid, params: "[]" },
    { ...valid, params: JSON.stringify([{ label: "unknown", value: "x" }]) },
  ]) {
    assert.equal(decodeGateEvent(fields, scope, HOST), undefined, JSON.stringify(fields));
  }
  assert.equal(decodeGateEvent({ ...valid, kind: "approval", entry: "" }, scope, HOST)?.event, "prompt");
  const salted = { dir: scope.dir, key: scopeKey(scope.dir, "alt") };
  const saltedEvent = decodeGateEvent({ ...valid, scope: salted.key }, salted, HOST, "alt");
  assert.equal(
    saltedEvent?.event === "prompt" ? saltedEvent.approval.command : undefined,
    "ssh -t coatlicue.tail.internal 'cd /Users/maca/nix && PASS_SANDBOX_SCOPE=alt pass-sandbox unlock pi/rc-agent-token -t 900'",
  );
});

test("structured params are decoded, stripped of ANSI and strictly validated", () => {
  const scope = { dir: "/Users/maca/nix", key: scopeKey("/Users/maca/nix") };
  const valid = {
    event: "prompt",
    id: promptId(11),
    kind: "approval",
    scope: scope.key,
    dir: scope.dir,
    entry: "pi/rc-agent-token",
    params: JSON.stringify([
      { label: "action", value: "\x1b[1;32mread entry pi/rc-agent-token\x1b[0m" },
      { label: "because", value: "[2magent claim[0m" },
      { label: "command", value: "bash\u0000\u0007 -c echo" },
    ]),
    expires: "1900000000",
  };
  const decoded = decodeGateEvent(valid, scope, HOST);
  assert.deepEqual(decoded?.event === "prompt" ? decoded.approval.params : undefined, [
    { label: "action", value: "read entry pi/rc-agent-token" },
    { label: "because", value: "agent claim" },
    { label: "command", value: "bash -c echo" },
  ]);

  const withoutParams = { ...valid } as Record<string, string>;
  delete withoutParams.params;
  const tooMany = JSON.stringify(Array.from({ length: 17 }, () => ({ label: "action", value: "x" })));
  for (const fields of [
    { ...valid, params: "not json" },
    { ...valid, params: "{}" },
    { ...valid, params: "[]" },
    { ...valid, params: JSON.stringify([{ label: "action" }]) },
    { ...valid, params: JSON.stringify([{ label: "action", value: 1 }]) },
    { ...valid, params: JSON.stringify([{ label: "action", value: "\u0000\u001f" }]) },
    { ...valid, params: JSON.stringify([{ label: "unknown", value: "x" }]) },
    { ...valid, params: JSON.stringify([{ label: "Action", value: "x" }]) },
    { ...valid, params: JSON.stringify([{ label: "action", value: "x", extra: true }]) },
    { ...valid, params: tooMany },
    withoutParams,
  ]) {
    assert.equal(decodeGateEvent(fields, scope, HOST), undefined, JSON.stringify(fields));
  }
});

test("warm-cache prompts are relayed and allowed or denied exactly once", async () => {
  const f = await fixture();
  const stream = await sse(f.base);
  try {
    await waitFor(() => f.gate.listening(f.key) === 1, "daemon did not subscribe");
    assert.deepEqual(stream.latest(), []);

    f.gate.prompt(gatePrompt(f, 1, "approval"));
    f.gate.prompt(gatePrompt(f, 2, "approval", ""));
    await waitFor(() => stream.latest()?.length === 2, "prompts were not relayed");
    const [first] = stream.latest()!;
    assert.deepEqual(Object.keys(first).sort(), ["createdAt", "dir", "entry", "expiresAt", "id", "kind", "params", "scope", "targets"]);
    assert.deepEqual((first as unknown as { targets: unknown[] }).targets, []);
    assert.equal(first.kind, "approval");
    assert.equal(first.dir, f.scopeDir);
    assert.equal(first.command, undefined);
    assert.deepEqual(first.params.map((param) => param.label), ["command", "action", "because"]);
    assert.equal(first.params[1].value, "decrypt pi/rc-agent-token");
    assert.equal(JSON.stringify(stream.latest()).includes("\x1b"), false);

    assert.deepEqual(await decide(f.base, { scope: f.key, id: promptId(1), decision: "allow" }), { status: 200, body: { ok: true } });
    assert.deepEqual(webdecides(f.gate).at(-1)?.args, [f.key, promptId(1), "allow"]);
    const again = await decide(f.base, { scope: f.key, id: promptId(1), decision: "allow" });
    assert.equal(again.status, 409);
    assert.equal(webdecides(f.gate).length, 1, "a consumed prompt must not reach the gate again");

    assert.deepEqual(await decide(f.base, { scope: f.key, id: promptId(2), decision: "deny" }), { status: 200, body: { ok: true } });
    assert.deepEqual(webdecides(f.gate).at(-1)?.args, [f.key, promptId(2), "deny"]);
    await waitFor(() => stream.latest()?.length === 0, "decided prompts were not cleared");
  } finally {
    stream.response.destroy();
    await f.cleanup();
  }
});

test("concurrent decisions on one prompt reach the gate once", async () => {
  const f = await fixture();
  const stream = await sse(f.base);
  try {
    await waitFor(() => f.gate.listening(f.key) === 1, "daemon did not subscribe");
    f.gate.prompt(gatePrompt(f, 3, "approval"));
    await waitFor(() => f.daemon.approvals!.list().length === 1, "prompt was not relayed");
    const results = await Promise.all([
      decide(f.base, { scope: f.key, id: promptId(3), decision: "allow" }),
      decide(f.base, { scope: f.key, id: promptId(3), decision: "deny" }),
    ]);
    assert.deepEqual(results.map((result) => result.status).sort(), [200, 409]);
    assert.equal(webdecides(f.gate).length, 1);
  } finally {
    stream.response.destroy();
    await f.cleanup();
  }
});

test("a cold cache yields a fixed SSH command and can only be dismissed", async () => {
  const f = await fixture();
  const stream = await sse(f.base);
  try {
    await waitFor(() => f.gate.listening(f.key) === 1, "daemon did not subscribe");
    f.gate.prompt(gatePrompt(f, 4, "cold"));
    await waitFor(() => stream.latest()?.length === 1, "cold notice was not relayed");
    const [notice] = stream.latest()!;
    assert.equal(notice.kind, "cold");
    assert.equal(notice.command, `ssh -t ${HOST} 'cd ${f.scopeDir} && pass-sandbox unlock pi/rc-agent-token -t 900'`);

    const approve = await decide(f.base, { scope: f.key, id: promptId(4), decision: "allow" });
    assert.equal(approve.status, 400);
    assert.equal(webdecides(f.gate).length, 0, "approving a cold notice must not reach the gate");

    assert.deepEqual(await decide(f.base, { scope: f.key, id: promptId(4), decision: "deny" }), { status: 200, body: { ok: true } });
    assert.deepEqual(webdecides(f.gate).at(-1)?.args, [f.key, promptId(4), "deny"]);
    await waitFor(() => stream.latest()?.length === 0, "dismissed notice was not cleared");
  } finally {
    stream.response.destroy();
    await f.cleanup();
  }
});

test("stale decisions are refused and drop the prompt", async () => {
  const f = await fixture();
  const stream = await sse(f.base);
  try {
    await waitFor(() => f.gate.listening(f.key) === 1, "daemon did not subscribe");
    f.gate.prompt(gatePrompt(f, 5, "approval"));
    await waitFor(() => f.daemon.approvals!.list().length === 1, "prompt was not relayed");
    // The gate forgets the prompt without telling us, as after an expiry race.
    f.gate.prompts.delete(promptId(5));
    const stale = await decide(f.base, { scope: f.key, id: promptId(5), decision: "allow" });
    assert.equal(stale.status, 409);
    assert.match(stale.body.error ?? "", /gone or already decided/);
    assert.equal(f.daemon.approvals!.list().length, 0);

    f.gate.prompt(gatePrompt(f, 6, "approval"));
    await waitFor(() => f.daemon.approvals!.list().length === 1, "prompt was not relayed");
    f.gate.resolve(promptId(6), "expired");
    await waitFor(() => f.daemon.approvals!.list().length === 0, "expiry was not applied");
    assert.equal((await decide(f.base, { scope: f.key, id: promptId(6), decision: "allow" })).status, 409);
  } finally {
    stream.response.destroy();
    await f.cleanup();
  }
});

test("decisions are authenticated and strictly validated", async () => {
  const f = await fixture();
  const stream = await sse(f.base);
  try {
    await waitFor(() => f.gate.listening(f.key) === 1, "daemon did not subscribe");
    f.gate.prompt(gatePrompt(f, 8, "approval"));
    await waitFor(() => f.daemon.approvals!.list().length === 1, "prompt was not relayed");
    const valid = { scope: f.key, id: promptId(8), decision: "allow" };

    const anonymous = await fetch(`${f.base}/api/approval`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(valid),
    });
    assert.equal(anonymous.status, 401);
    const wrongToken = await fetch(`${f.base}/api/approval`, {
      method: "POST",
      headers: { authorization: "Bearer nope", "content-type": "application/json" },
      body: JSON.stringify(valid),
    });
    assert.equal(wrongToken.status, 401);
    const anonymousStream = await fetch(`${f.base}/api/stream`);
    assert.equal(anonymousStream.status, 401);

    assert.equal((await decide(f.base, { ...valid, scope: scopeKey("/elsewhere") })).status, 404);
    assert.equal((await decide(f.base, { ...valid, id: "../../etc" })).status, 400);
    assert.equal((await decide(f.base, { ...valid, decision: "ALLOW" })).status, 400);
    assert.equal((await decide(f.base, { ...valid, decision: "passphrase" })).status, 400);
    assert.equal((await decide(f.base, { ...valid, passphrase: "hunter2" })).status, 400);
    assert.equal((await decide(f.base, [valid])).status, 400);
    assert.equal((await decide(f.base, "{not json")).status, 400);
    assert.equal((await decide(f.base, valid, { "content-type": "text/plain" })).status, 403);
    assert.equal((await decide(f.base, valid, { origin: "http://evil.example" })).status, 403);
    assert.equal(webdecides(f.gate).length, 0, "no invalid decision may reach the gate");

    assert.equal((await decide(f.base, valid, { origin: f.base })).status, 200);
    assert.equal(webdecides(f.gate).length, 1);
  } finally {
    stream.response.destroy();
    await f.cleanup();
  }
});

test("a session extension cannot forge approval prompts", async () => {
  const f = await fixture();
  const stream = await sse(f.base);
  const extension = createConnection(f.daemon.sockPath);
  try {
    await once(extension, "connect");
    const forged = { id: promptId(10), kind: "approval", scope: f.key, dir: f.scopeDir, entry: "pi/x", text: "t", note: "", expiresAt: 0 };
    extension.write(`${JSON.stringify({ op: "hello", session: { id: "s", status: "idle" } })}\n`);
    extension.write(`${JSON.stringify({ op: "event", sessionId: "s", t: "approvals", approvals: [forged] })}\n`);
    extension.write(`${JSON.stringify({ op: "event", sessionId: "s", t: "notice", level: "info", text: "after" })}\n`);
    await waitFor(() => stream.events.some((event) => event.t === "notice"), "extension frames were not processed");
    assert.equal(stream.events.filter((event) => event.t === "approvals" && event.approvals?.length).length, 0);
    assert.equal((await decide(f.base, { scope: f.key, id: promptId(10), decision: "allow" })).status, 409);
  } finally {
    extension.destroy();
    stream.response.destroy();
    await f.cleanup();
  }
});

test("subscriptions retry until the scope exists and replay prompts after a reconnect", async () => {
  const f = await fixture(false);
  const stream = await sse(f.base);
  try {
    await waitFor(() => f.gate.calls.filter((call) => call.op === "weblisten").length >= 2, "daemon did not retry an unknown scope");
    f.gate.knownScopes.add(f.key);
    await waitFor(() => f.gate.listening(f.key) === 1, "daemon did not subscribe once the scope existed");

    f.gate.prompt(gatePrompt(f, 9, "approval"));
    await waitFor(() => f.daemon.approvals!.list().length === 1, "prompt was not relayed");
    f.gate.dropListeners(f.key);
    await waitFor(() => f.daemon.approvals!.list().length === 0, "a lost subscription must drop its prompts");
    await waitFor(() => f.daemon.approvals!.list().length === 1, "pending prompts were not replayed on reconnect");
    assert.equal(f.gate.listening(f.key), 1);
  } finally {
    stream.response.destroy();
    await f.cleanup();
  }
});

test("gate subscriptions follow browser connections and release pending prompts on the last disconnect", async () => {
  const f = await fixture();
  const streams: IncomingMessage[] = [];
  const open = async () => {
    const stream = await sse(f.base);
    streams.push(stream.response);
    return stream;
  };
  try {
    await new Promise((resolve) => setTimeout(resolve, 80));
    assert.equal(f.gate.calls.filter((call) => call.op === "weblisten").length, 0, "daemon subscribed before any browser connected");
    assert.equal(f.gate.listening(f.key), 0);

    const first = await open();
    await waitFor(() => f.gate.listening(f.key) === 1, "daemon did not subscribe for the first browser");
    const second = await open();
    assert.equal(f.gate.calls.filter((call) => call.op === "weblisten").length, 1, "a second browser duplicated the subscription");

    f.gate.prompt(gatePrompt(f, 30, "approval"));
    await waitFor(() => second.latest()?.length === 1, "prompt was not relayed");
    first.response.destroy();
    await new Promise((resolve) => setTimeout(resolve, 80));
    assert.equal(f.gate.listening(f.key), 1, "closing one of two browsers dropped the subscription");
    assert.equal(second.latest()?.length, 1, "closing one browser dropped the pending prompt");

    second.response.destroy();
    await waitFor(() => f.gate.listening(f.key) === 0, "the last browser disconnect did not release the gate");
    await waitFor(() => f.daemon.approvals!.list().length === 0, "pending prompt remained after the last browser left");

    const third = await open();
    await waitFor(() => f.gate.listening(f.key) === 1, "reconnecting did not resubscribe");
    assert.equal(f.gate.calls.filter((call) => call.op === "weblisten").length, 2, "reconnect duplicated the subscription");
    await waitFor(() => third.latest()?.length === 1, "pending prompt was not replayed after reconnect");
    assert.equal(f.gate.listening(f.key), 1);
  } finally {
    for (const response of streams) response.destroy();
    await f.cleanup();
  }
});

interface Linked {
  id: string;
  targets: { session: string; link: string; shared?: number }[];
  command?: string;
}

/** A pi extension connection: says hello with a pid and collects what the daemon sends back. */
async function piSession(f: Fixture, session: Record<string, unknown>): Promise<{ socket: Socket; records: Record<string, unknown>[] }> {
  const socket = createConnection(f.daemon.sockPath);
  const records: Record<string, unknown>[] = [];
  let buffer = "";
  socket.setEncoding("utf8");
  socket.on("data", (chunk: string) => {
    buffer += chunk;
    let newline = buffer.indexOf("\n");
    while (newline >= 0) {
      const frame = JSON.parse(buffer.slice(0, newline)) as { op: string; sessionId: string; record: Record<string, unknown> };
      buffer = buffer.slice(newline + 1);
      if (frame.op === "approval") records.push({ sessionId: frame.sessionId, ...frame.record });
      newline = buffer.indexOf("\n");
    }
  });
  await once(socket, "connect");
  socket.write(`${JSON.stringify({ op: "hello", session: { status: "idle", pidns: pidNamespace(), ...session } })}\n`);
  await waitFor(() => f.daemon.sessions.has(String(session.id)), "hello was not processed");
  return { socket, records };
}

function linked(stream: { latest(): Approval[] | undefined }): Linked[] {
  return (stream.latest() ?? []) as unknown as Linked[];
}

test("a prompt links to the pi process in its requester's chain and its history goes to that session", async () => {
  const f = await fixture();
  const stream = await sse(f.base);
  const sessions: Socket[] = [];
  try {
    await waitFor(() => f.gate.listening(f.key) === 1, "daemon did not subscribe");
    const asker = await piSession(f, { id: "asker", pid: 4100, cwd: f.scopeDir });
    const bystander = await piSession(f, { id: "bystander", pid: 4200, cwd: f.scopeDir });
    sessions.push(asker.socket, bystander.socket);

    f.gate.prompt({ ...gatePrompt(f, 20, "approval"), pids: "4300,4101,4100,4000,77" });
    await waitFor(() => linked(stream).length === 1, "prompt was not relayed");
    assert.deepEqual(linked(stream)[0].targets, [{ session: "asker", link: "process" }]);
    assert.equal(JSON.stringify(stream.latest()).includes("4100"), false, "the process chain must not reach the browser");
    await waitFor(() => asker.records.length === 1, "the asking session was not given the prompt");
    assert.deepEqual(asker.records[0], {
      sessionId: "asker",
      phase: "pending",
      id: promptId(20),
      scope: f.key,
      kind: "approval",
      entry: "pi/rc-agent-token",
      dir: f.scopeDir,
      action: "decrypt pi/rc-agent-token",
      link: "process",
    });

    assert.equal((await decide(f.base, { scope: f.key, id: promptId(20), decision: "allow" })).status, 200);
    await waitFor(() => asker.records.length === 2, "the outcome was not recorded");
    assert.deepEqual(asker.records[1], { sessionId: "asker", phase: "resolved", id: promptId(20), scope: f.key, outcome: "allowed" });
    assert.deepEqual(bystander.records, [], "a session that did not ask keeps no history of it");
    await waitFor(() => linked(stream).length === 0, "the resolved prompt stayed pending");
  } finally {
    for (const socket of sessions) socket.destroy();
    stream.response.destroy();
    await f.cleanup();
  }
});

test("a cold notice's record carries no unlock command, and an unlock is its outcome", async () => {
  const f = await fixture();
  const stream = await sse(f.base);
  const asker = await piSession(f, { id: "asker", pid: 4100, cwd: "/elsewhere" });
  try {
    await waitFor(() => f.gate.listening(f.key) === 1, "daemon did not subscribe");
    f.gate.prompt({ ...gatePrompt(f, 21, "cold"), pids: "4101,4100" });
    await waitFor(() => asker.records.length === 1, "the cold notice was not recorded");
    assert.match(linked(stream)[0].command ?? "", /^ssh -t /);
    assert.equal(JSON.stringify(asker.records).includes("ssh"), false);
    f.gate.resolve(promptId(21), "unlocked");
    await waitFor(() => asker.records.length === 2, "the unlock was not recorded");
    assert.equal(asker.records[1].outcome, "unlocked");
  } finally {
    asker.socket.destroy();
    stream.response.destroy();
    await f.cleanup();
  }
});

test("sessions that share a pi process, outer pi processes and claimed pids only ever add a card", async () => {
  const f = await fixture();
  const stream = await sse(f.base);
  const sessions: Socket[] = [];
  try {
    await waitFor(() => f.gate.listening(f.key) === 1, "daemon did not subscribe");
    for (const session of [
      { id: "parent", pid: 4100 },
      { id: "subagent", pid: 4100, parentId: "parent" },
      { id: "outer", pid: 3900 },
      { id: "claims-parent", pid: 4100 },
    ]) sessions.push((await piSession(f, session)).socket);

    f.gate.prompt({ ...gatePrompt(f, 22, "approval"), pids: "4101,4100,3901,3900" });
    await waitFor(() => linked(stream).length === 1, "prompt was not relayed");
    assert.deepEqual(linked(stream)[0].targets, [
      { session: "parent", link: "process", shared: 3 },
      { session: "claims-parent", link: "process", shared: 3 },
      { session: "outer", link: "ancestor" },
    ]);
  } finally {
    for (const socket of sessions) socket.destroy();
    stream.response.destroy();
    await f.cleanup();
  }
});

test("with no pi process in the chain, sessions in the scope are offered the prompt unrecorded", async () => {
  const f = await fixture();
  const stream = await sse(f.base);
  const sessions: Awaited<ReturnType<typeof piSession>>[] = [];
  try {
    await waitFor(() => f.gate.listening(f.key) === 1, "daemon did not subscribe");
    f.gate.prompt({ ...gatePrompt(f, 23, "approval"), pids: "4101,4100" });
    await waitFor(() => linked(stream).length === 1, "prompt was not relayed");
    assert.deepEqual(linked(stream)[0].targets, [], "with no session at all the prompt is global");

    sessions.push(await piSession(f, { id: "inside", pid: 5000, cwd: join(f.scopeDir, "sub") }));
    sessions.push(await piSession(f, { id: "outside", pid: 5001, cwd: `${f.scopeDir}-other` }));
    sessions.push(await piSession(f, { id: "other-ns", pid: 4100, pidns: "pid:[4026532999]", cwd: "/elsewhere" }));
    await waitFor(() => linked(stream)[0]?.targets.length === 1, "a session joining did not relink the prompt");
    assert.deepEqual(linked(stream)[0].targets, [{ session: "inside", link: "scope" }]);

    sessions.push(await piSession(f, { id: "asker", pid: 4100 }));
    await waitFor(() => linked(stream)[0]?.targets[0]?.session === "asker", "the asking session did not take the prompt");
    assert.deepEqual(linked(stream)[0].targets, [{ session: "asker", link: "process" }]);
    await waitFor(() => sessions[3].records.length === 1, "the late session was not given the prompt");
    assert.deepEqual(sessions.slice(0, 3).map((session) => session.records.length), [0, 0, 0]);

    sessions[3].socket.destroy();
    await waitFor(() => linked(stream)[0]?.targets[0]?.session === "inside", "a departed session kept the prompt");
  } finally {
    for (const session of sessions) session.socket.destroy();
    stream.response.destroy();
    await f.cleanup();
  }
});

test("an extension cannot hand the daemon an approval record", async () => {
  const f = await fixture();
  const stream = await sse(f.base);
  const asker = await piSession(f, { id: "asker", pid: 4100 });
  try {
    const record = { phase: "resolved", id: promptId(24), scope: f.key, outcome: "allowed" };
    asker.socket.write(`${JSON.stringify({ op: "approval", sessionId: "asker", record })}\n`);
    asker.socket.write(`${JSON.stringify({ op: "event", sessionId: "asker", t: "notice", level: "info", text: "after" })}\n`);
    await waitFor(() => stream.events.some((event) => event.t === "notice"), "extension frames were not processed");
    assert.equal(stream.events.filter((event) => event.t === "approvals" && event.approvals?.length).length, 0);
    assert.deepEqual(asker.records, []);
  } finally {
    asker.socket.destroy();
    stream.response.destroy();
    await f.cleanup();
  }
});

test("approvals stay off unless configured, and refuse to run without a password", async () => {
  const dir = await realpath(await mkdtemp(join(process.cwd(), ".pi-approvals-test-")));
  try {
    const daemon = await startDaemon({ port: 0, sockPath: join(dir, "d.sock"), staticDir: dir, passwordHash: PASSWORD_HASH });
    try {
      TOKEN = await login(`http://127.0.0.1:${daemon.port}`);
      assert.equal(daemon.approvals, undefined);
      const response = await fetch(`http://127.0.0.1:${daemon.port}/api/approval`, {
        method: "POST",
        headers: { authorization: `Bearer ${TOKEN}`, "content-type": "application/json" },
        body: JSON.stringify({ scope: scopeKey(dir), id: promptId(1), decision: "allow" }),
      });
      assert.equal(response.status, 404);
    } finally {
      await daemon.close();
    }
    const base = { port: 0, sockPath: join(dir, "e.sock"), staticDir: dir };
    await assert.rejects(startDaemon({ ...base, passwordHash: PASSWORD_HASH, passScopes: [dir] }), /--pass-ssh-host/);
    await assert.rejects(startDaemon({ ...base, passwordHash: PASSWORD_HASH, passSshHost: HOST }), /--pass-scope/);
    await assert.rejects(startDaemon({ ...base, passScopes: [dir], passSshHost: HOST }), /password file/);
    await assert.rejects(startDaemon({ ...base, passwordHash: PASSWORD_HASH, passScopes: ["relative"], passSshHost: HOST }), /absolute/);
    await assert.rejects(startDaemon({ ...base, passwordHash: PASSWORD_HASH, passScopes: [join(dir, "missing")], passSshHost: HOST }));
    await assert.rejects(startDaemon({ ...base, passwordHash: PASSWORD_HASH, passScopes: [dir], passSshHost: "host; reboot" }), /SSH host/);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
