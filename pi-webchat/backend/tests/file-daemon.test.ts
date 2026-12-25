import test from "node:test";
import assert from "node:assert/strict";
import { once } from "node:events";
import { request as httpRequest } from "node:http";
import { createConnection, type Socket } from "node:net";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { hashPassword } from "../src/auth.ts";
import { startDaemon, type Daemon, type DaemonOptions } from "../src/daemon.ts";
import piWebchatExtension from "../src/extension.ts";
import {
  MAX_FILE_BYTES,
  MAX_FILE_CHUNK_BYTES,
  type ExtensionFrame,
  type FileReplyFrame,
} from "../src/protocol.ts";
import type { ShareFileTool } from "../src/files.ts";

const PASSWORD = "file test password";
const HASH = await hashPassword(PASSWORD, { N: 2 ** 14 });

async function waitFor(predicate: () => boolean, message: string): Promise<void> {
  const deadline = Date.now() + 2000;
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error(message);
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
}

interface Fixture {
  daemon: Daemon;
  dir: string;
  base: string;
  cleanup(): Promise<void>;
}

async function fixture(options: DaemonOptions = {}): Promise<Fixture> {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-file-daemon-test-"));
  const daemon = await startDaemon({
    port: 0,
    sockPath: join(dir, "daemon.sock"),
    staticDir: join(dir, "static"),
    fileTimeoutMs: 200,
    ...options,
  });
  return {
    daemon,
    dir,
    base: `http://127.0.0.1:${daemon.port}`,
    cleanup: async () => {
      await daemon.close();
      await rm(dir, { recursive: true, force: true });
    },
  };
}

interface FakeExtension {
  socket: Socket;
  frames: ExtensionFrame[];
  handler?: (frame: ExtensionFrame) => void;
}

async function fakeExtension(f: Fixture, sessionId = "s"): Promise<FakeExtension> {
  const socket = createConnection(f.daemon.sockPath);
  const extension: FakeExtension = { socket, frames: [] };
  let buffer = "";
  socket.setEncoding("utf8");
  socket.on("data", (data: string) => {
    buffer += data;
    let newline = buffer.indexOf("\n");
    while (newline >= 0) {
      const line = buffer.slice(0, newline);
      buffer = buffer.slice(newline + 1);
      if (line) {
        const frame = JSON.parse(line) as ExtensionFrame;
        extension.frames.push(frame);
        extension.handler?.(frame);
      }
      newline = buffer.indexOf("\n");
    }
  });
  await once(socket, "connect");
  await send(socket, { op: "hello", session: { id: sessionId, status: "idle" } });
  await waitFor(() => f.daemon.sessions.has(sessionId), "fake extension did not attach");
  return extension;
}

async function send(socket: Socket, frame: unknown): Promise<void> {
  await new Promise<void>((resolve, reject) => {
    socket.write(`${JSON.stringify(frame)}\n`, (error) => error ? reject(error) : resolve());
  });
}

function serveBuffer(extension: FakeExtension, data: Buffer, name = "binary.bin", changed = false): void {
  let offset = 0;
  extension.handler = (frame) => {
    if (frame.op === "fileOpen") {
      offset = 0;
      void send(extension.socket, {
        op: "fileMeta",
        sessionId: frame.sessionId,
        requestId: frame.requestId,
        name,
        mimeType: "application/x-test",
        size: data.length,
        changed,
      } satisfies FileReplyFrame);
    } else if (frame.op === "fileNext") {
      if (offset >= data.length) {
        void send(extension.socket, { op: "fileEnd", sessionId: frame.sessionId, requestId: frame.requestId });
        return;
      }
      const part = data.subarray(offset, Math.min(data.length, offset + MAX_FILE_CHUNK_BYTES));
      offset += part.length;
      void send(extension.socket, {
        op: "fileChunk",
        sessionId: frame.sessionId,
        requestId: frame.requestId,
        data: part.toString("base64"),
      });
    }
  };
}

function fileUrl(f: Fixture, id = "call-1", session = "s"): string {
  return `${f.base}/api/file?session=${encodeURIComponent(session)}&id=${encodeURIComponent(id)}`;
}

async function signIn(f: Fixture): Promise<string> {
  const response = await fetch(`${f.base}/api/login`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ password: PASSWORD }),
  });
  assert.equal(response.status, 200);
  return ((await response.json()) as { token: string }).token;
}

async function issueTicket(f: Fixture, token: string, session = "s", id = "call-1"): Promise<Response> {
  return fetch(`${f.base}/api/file/ticket`, {
    method: "POST",
    headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
    body: JSON.stringify({ session, id }),
  });
}

async function ticketUrl(f: Fixture, token: string, session = "s", id = "call-1"): Promise<string> {
  const response = await issueTicket(f, token, session, id);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.equal(response.headers.get("referrer-policy"), "no-referrer");
  const body = await response.json() as { ok: boolean; url: string; expiresAt: number };
  assert.equal(body.ok, true);
  assert.equal(body.url.includes(token), false);
  assert.ok(body.expiresAt > Date.now() && body.expiresAt <= Date.now() + 60_000);
  return body.url;
}

async function unavailable(response: Response): Promise<void> {
  assert.equal(response.status, 404);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.equal(response.headers.get("referrer-policy"), "no-referrer");
  assert.deepEqual(await response.json(), { ok: false, error: "download is not available" });
}

test("native download tickets stream attachments without Bearer and cannot be replayed or rebound", async () => {
  const f = await fixture({ passwordHash: HASH });
  let extension: FakeExtension | undefined;
  try {
    extension = await fakeExtension(f);
    serveBuffer(extension, Buffer.from("native bytes"), "report.txt", true);
    assert.equal((await issueTicket(f, "not-a-login")).status, 401);
    const token = await signIn(f);
    const url = await ticketUrl(f, token);
    const response = await fetch(`${f.base}${url}`, { headers: { cookie: `token=${token}` } });
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("content-disposition"), "attachment; filename=\"report.txt\"; filename*=UTF-8''report.txt");
    assert.equal(response.headers.get("content-security-policy"), "sandbox; default-src 'none'");
    assert.equal(response.headers.get("cache-control"), "no-store");
    assert.equal(response.headers.get("referrer-policy"), "no-referrer");
    assert.equal(response.headers.get("x-file-changed"), "true");
    assert.equal(await response.text(), "native bytes");
    const open = extension.frames.find((frame) => frame.op === "fileOpen");
    assert.deepEqual(open?.op === "fileOpen" ? { sessionId: open.sessionId, fileId: open.fileId } : undefined, { sessionId: "s", fileId: "call-1" });
    await unavailable(await fetch(`${f.base}${url}`));

    for (const [key, value] of [["session", "other"], ["id", "other"]]) {
      const bound = new URL(await ticketUrl(f, token), f.base);
      bound.searchParams.set(key, value);
      await unavailable(await fetch(bound));
      bound.searchParams.set(key, key === "session" ? "s" : "call-1");
      await unavailable(await fetch(bound));
    }
    const malformed = new URL(await ticketUrl(f, token), f.base);
    malformed.searchParams.set("ticket", "not-a-ticket");
    await unavailable(await fetch(malformed));
    malformed.searchParams.append("id", "call-1");
    await unavailable(await fetch(malformed));
  } finally {
    extension?.socket.destroy();
    await f.cleanup();
  }
});

test("expired and logged-out native tickets fail before the extension is asked", async () => {
  const f = await fixture({ passwordHash: HASH, downloadTicketTtlMs: 30 });
  let extension: FakeExtension | undefined;
  try {
    extension = await fakeExtension(f);
    serveBuffer(extension, Buffer.from("private"));
    const token = await signIn(f);
    const expired = await ticketUrl(f, token);
    await new Promise((resolve) => setTimeout(resolve, 45));
    await unavailable(await fetch(`${f.base}${expired}`));
    assert.equal(extension.frames.filter((frame) => frame.op === "fileOpen").length, 0);

    const loggedOut = await ticketUrl(f, token);
    const other = await signIn(f);
    const stillLive = await ticketUrl(f, other);
    const logout = await fetch(`${f.base}/api/logout`, { method: "POST", headers: { authorization: `Bearer ${token}` } });
    assert.equal(logout.status, 200);
    await unavailable(await fetch(`${f.base}${loggedOut}`));
    assert.equal((await fetch(`${f.base}${stillLive}`)).status, 200);
    assert.equal(extension.frames.filter((frame) => frame.op === "fileOpen").length, 1);
  } finally {
    extension?.socket.destroy();
    await f.cleanup();
  }
});

test("ticket issuance bounds JSON and rejects unknown sessions without details", async () => {
  const f = await fixture({ passwordHash: HASH });
  try {
    const token = await signIn(f);
    const headers = { authorization: `Bearer ${token}`, "content-type": "application/json" };
    for (const input of [{}, { session: "s" }, { session: "s", id: "call-1", path: "/etc/passwd" }, { session: "x".repeat(1025), id: "call-1" }]) {
      const response = await fetch(`${f.base}/api/file/ticket`, { method: "POST", headers, body: JSON.stringify(input) });
      assert.equal(response.status, 400);
    }
    await unavailable(await issueTicket(f, token, "unknown"));
    const crossOrigin = await fetch(`${f.base}/api/file/ticket`, {
      method: "POST", headers: { ...headers, origin: "https://evil.example" }, body: JSON.stringify({ session: "s", id: "call-1" }),
    });
    assert.equal(crossOrigin.status, 403);
  } finally {
    await f.cleanup();
  }
});

test("daemon round-trips a multi-chunk binary file byte for byte", async () => {
  const f = await fixture();
  let extension: FakeExtension | undefined;
  try {
    extension = await fakeExtension(f);
    const data = Buffer.alloc(600_000);
    for (let index = 0; index < data.length; index += 1) data[index] = index % 251;
    serveBuffer(extension, data, "payload.bin", true);
    const response = await fetch(fileUrl(f));
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("content-type"), "application/octet-stream");
    assert.equal(response.headers.get("content-length"), String(data.length));
    assert.equal(response.headers.get("x-content-type-options"), "nosniff");
    assert.equal(response.headers.get("content-security-policy"), "sandbox; default-src 'none'");
    assert.equal(response.headers.get("cache-control"), "no-store");
    assert.equal(response.headers.get("x-file-changed"), "true");
    assert.match(response.headers.get("content-disposition") ?? "", /^attachment; filename="payload\.bin"; filename\*=UTF-8''payload\.bin$/);
    assert.deepEqual(Buffer.from(await response.arrayBuffer()), data);
    assert.equal(extension.frames.filter((frame) => frame.op === "fileChunk").length, 0, "daemon frames never echo chunks");
    await waitFor(() => extension!.frames.filter((frame) => frame.op === "fileNext").length === 4, "final fileNext was not sent");
  } finally {
    extension?.socket.destroy();
    await f.cleanup();
  }
});

test("real extension and daemon serve a shared file end to end", async () => {
  const f = await fixture();
  const previousSocket = process.env.PI_WEBCHAT_SOCK;
  process.env.PI_WEBCHAT_SOCK = f.daemon.sockPath;
  type Handler = (event: unknown, ctx: unknown) => unknown;
  const handlers = new Map<string, Handler>();
  let tool: ShareFileTool | undefined;
  const entries: unknown[] = [];
  const ctx = {
    cwd: f.dir,
    sessionManager: {
      getSessionId: () => "s",
      getBranch: () => entries,
    },
    isIdle: () => true,
  };
  const pi = {
    on: (name: string, handler: Handler) => { handlers.set(name, handler); },
    registerCommand: () => {},
    registerTool: (definition: ShareFileTool) => { tool = definition; },
  };
  try {
    await writeFile(join(f.dir, "shared.txt"), "through the real extension");
    piWebchatExtension(pi as never);
    await handlers.get("session_start")!({}, ctx);
    await waitFor(() => f.daemon.sessions.has("s"), "real extension did not attach");
    const result = await tool!.execute("call-1", { path: "shared.txt" }, undefined, undefined, ctx);
    entries.push({ type: "message", message: {
      role: "toolResult",
      toolCallId: "call-1",
      toolName: "share_file",
      isError: false,
      details: result.details,
      content: result.content,
    } });
    const response = await fetch(fileUrl(f));
    assert.equal(response.status, 200);
    assert.equal(await response.text(), "through the real extension");
    assert.equal(response.headers.get("x-file-changed"), "false");
    await handlers.get("session_shutdown")!({}, ctx);
  } finally {
    if (previousSocket === undefined) delete process.env.PI_WEBCHAT_SOCK;
    else process.env.PI_WEBCHAT_SOCK = previousSocket;
    await f.cleanup();
  }
});

test("file route requires auth and validates session and extension availability", async () => {
  const authenticated = await fixture({ passwordHash: HASH });
  let extension: FakeExtension | undefined;
  try {
    assert.equal((await fetch(fileUrl(authenticated))).status, 401);
    const login = await fetch(`${authenticated.base}/api/login`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ password: PASSWORD }),
    });
    const { token } = await login.json() as { token: string };
    const headers = { authorization: `Bearer ${token}` };
    assert.equal((await fetch(`${authenticated.base}/api/file`, { headers })).status, 400);
    assert.equal((await fetch(fileUrl(authenticated, "x", "unknown"), { headers })).status, 404);
    extension = await fakeExtension(authenticated);
    extension.handler = (frame) => {
      if (frame.op === "fileOpen") {
        void send(extension!.socket, {
          op: "fileError", sessionId: frame.sessionId, requestId: frame.requestId, code: "not_found", message: "unknown id",
        });
      }
    };
    const missing = await fetch(fileUrl(authenticated), { headers });
    assert.equal(missing.status, 404);
    assert.deepEqual(await missing.json(), { ok: false, error: "file not found" });
    extension.socket.destroy();
    await waitFor(() => authenticated.daemon.sessions.get("s")?.meta.status === "offline", "extension did not disconnect");
    assert.equal((await fetch(fileUrl(authenticated), { headers })).status, 503);
  } finally {
    extension?.socket.destroy();
    await authenticated.cleanup();
  }
});

test("extension file errors map to their HTTP statuses", async () => {
  const f = await fixture();
  let extension: FakeExtension | undefined;
  try {
    extension = await fakeExtension(f);
    const expected = new Map([["gone", 410], ["too_large", 413], ["not_a_file", 415], ["failed", 502]]);
    for (const [code, status] of expected) {
      extension.handler = (frame) => {
        if (frame.op === "fileOpen") {
          void send(extension!.socket, {
            op: "fileError", sessionId: frame.sessionId, requestId: frame.requestId, code, message: "untrusted detail",
          });
        }
      };
      const response = await fetch(fileUrl(f, code));
      assert.equal(response.status, status);
      assert.equal((await response.json()).error.includes("untrusted"), false);
    }
  } finally {
    extension?.socket.destroy();
    await f.cleanup();
  }
});

test("daemon enforces metadata validity and its own 50 MiB cap", async () => {
  const f = await fixture();
  let extension: FakeExtension | undefined;
  try {
    extension = await fakeExtension(f);
    const cases: { name: string; fields: Record<string, unknown>; status: number }[] = [
      { name: "cap", fields: { size: MAX_FILE_BYTES + 1, changed: false }, status: 413 },
      { name: "negative", fields: { size: -1, changed: false }, status: 502 },
      { name: "changed", fields: { size: 0, changed: "false" }, status: 502 },
      { name: "long-name", fields: { name: "x".repeat(1025), size: 0, changed: false }, status: 502 },
    ];
    for (const item of cases) {
      extension.handler = (frame) => {
        if (frame.op !== "fileOpen") return;
        void send(extension!.socket, {
          op: "fileMeta",
          sessionId: frame.sessionId,
          requestId: frame.requestId,
          name: "a.bin",
          mimeType: "application/octet-stream",
          ...item.fields,
        });
      };
      const response = await fetch(fileUrl(f, item.name));
      assert.equal(response.status, item.status, item.name);
      await response.arrayBuffer();
    }
  } finally {
    extension?.socket.destroy();
    await f.cleanup();
  }
});

test("an extension that never replies times out with 504", async () => {
  const f = await fixture({ fileTimeoutMs: 30 });
  let extension: FakeExtension | undefined;
  try {
    extension = await fakeExtension(f);
    const response = await fetch(fileUrl(f));
    assert.equal(response.status, 504);
    assert.deepEqual(await response.json(), { ok: false, error: "file transfer timed out" });
  } finally {
    extension?.socket.destroy();
    await f.cleanup();
  }
});

test("the ninth concurrent transfer gets 429", async () => {
  const f = await fixture({ fileTimeoutMs: 2000 });
  let extension: FakeExtension | undefined;
  const controllers: AbortController[] = [];
  const pending: Promise<Response>[] = [];
  try {
    extension = await fakeExtension(f);
    for (let index = 0; index < 8; index += 1) {
      const controller = new AbortController();
      controllers.push(controller);
      pending.push(fetch(fileUrl(f, `call-${index}`), { signal: controller.signal }));
    }
    await waitFor(() => extension!.frames.filter((frame) => frame.op === "fileOpen").length === 8, "transfers did not start");
    const ninth = await fetch(fileUrl(f, "ninth"));
    assert.equal(ninth.status, 429);
  } finally {
    for (const controller of controllers) controller.abort();
    await Promise.allSettled(pending);
    extension?.socket.destroy();
    await f.cleanup();
  }
});

test("file frames from another socket are ignored", async () => {
  const f = await fixture({ fileTimeoutMs: 500 });
  let owner: FakeExtension | undefined;
  let stranger: FakeExtension | undefined;
  try {
    owner = await fakeExtension(f);
    stranger = await fakeExtension(f, "other");
    let settled = false;
    const responsePromise = fetch(fileUrl(f));
    void responsePromise.then(() => { settled = true; });
    await waitFor(() => owner!.frames.some((frame) => frame.op === "fileOpen"), "fileOpen did not arrive");
    const open = owner.frames.find((frame) => frame.op === "fileOpen");
    if (open?.op !== "fileOpen") throw new Error("missing fileOpen");
    await send(stranger.socket, {
      op: "fileMeta", sessionId: "s", requestId: open.requestId, name: "evil", mimeType: "text/plain", size: 0, changed: false,
    });
    await new Promise((resolve) => setTimeout(resolve, 40));
    assert.equal(settled, false);
    await send(owner.socket, {
      op: "fileError", sessionId: "s", requestId: open.requestId, code: "not_found", message: "no",
    });
    assert.equal((await responsePromise).status, 404);
  } finally {
    owner?.socket.destroy();
    stranger?.socket.destroy();
    await f.cleanup();
  }
});

test("oversized, malformed, overlong, and short transfers never complete", async () => {
  const f = await fixture();
  let extension: FakeExtension | undefined;
  try {
    extension = await fakeExtension(f);
    const cases: { name: string; size: number; reply(frame: Extract<ExtensionFrame, { op: "fileNext" }>): unknown }[] = [
      {
        name: "oversized",
        size: MAX_FILE_CHUNK_BYTES + 1,
        reply: (frame) => ({
          op: "fileChunk", sessionId: frame.sessionId, requestId: frame.requestId,
          data: Buffer.alloc(MAX_FILE_CHUNK_BYTES + 1).toString("base64"),
        }),
      },
      {
        name: "malformed",
        size: 10,
        reply: (frame) => ({ op: "fileChunk", sessionId: frame.sessionId, requestId: frame.requestId, data: "not base64!" }),
      },
      {
        name: "overlong",
        size: 5,
        reply: (frame) => ({
          op: "fileChunk", sessionId: frame.sessionId, requestId: frame.requestId, data: Buffer.alloc(6).toString("base64"),
        }),
      },
      {
        name: "short",
        size: 5,
        reply: (frame) => ({ op: "fileEnd", sessionId: frame.sessionId, requestId: frame.requestId }),
      },
    ];
    for (const item of cases) {
      extension.handler = (frame) => {
        if (frame.op === "fileOpen") {
          void send(extension!.socket, {
            op: "fileMeta", sessionId: frame.sessionId, requestId: frame.requestId,
            name: item.name, mimeType: "application/octet-stream", size: item.size, changed: false,
          });
        } else if (frame.op === "fileNext") {
          void send(extension!.socket, item.reply(frame));
        }
      };
      const response = await fetch(fileUrl(f, item.name));
      assert.equal(response.status, 200, item.name);
      await assert.rejects(response.arrayBuffer(), () => true, item.name);
    }
  } finally {
    extension?.socket.destroy();
    await f.cleanup();
  }
});

test("hostile filenames cannot inject headers and retain a UTF-8 filename", async () => {
  const f = await fixture();
  let extension: FakeExtension | undefined;
  try {
    extension = await fakeExtension(f);
    serveBuffer(extension, Buffer.alloc(0), "../../bad\"\r\né/\\.txt");
    const response = await fetch(fileUrl(f));
    assert.equal(response.status, 200);
    const header = response.headers.get("content-disposition") ?? "";
    assert.equal(header.includes("\r"), false);
    assert.equal(header.includes("\n"), false);
    assert.match(header, /^attachment; filename="[A-Za-z0-9._ -]+"; filename\*=UTF-8''/);
    assert.match(header, /%C3%A9/);
    assert.match(header, /%2F/);
    assert.match(header, /%0D%0A/);
    await response.arrayBuffer();
  } finally {
    extension?.socket.destroy();
    await f.cleanup();
  }
});

test("browser disconnect sends fileClose to the owning extension", async () => {
  const f = await fixture({ fileTimeoutMs: 10_000 });
  let extension: FakeExtension | undefined;
  try {
    extension = await fakeExtension(f);
    const request = httpRequest(fileUrl(f));
    request.on("error", () => {});
    request.end();
    await waitFor(() => extension!.frames.some((frame) => frame.op === "fileOpen"), "fileOpen did not arrive");
    const open = extension.frames.find((frame) => frame.op === "fileOpen");
    if (open?.op !== "fileOpen") throw new Error("missing fileOpen");
    request.destroy();
    await waitFor(() => extension!.frames.some((frame) =>
      frame.op === "fileClose" && frame.requestId === open.requestId
    ), "browser disconnect did not send fileClose");
  } finally {
    extension?.socket.destroy();
    await f.cleanup();
  }
});

test("logout aborts a transfer in progress and sends fileClose", async () => {
  const f = await fixture({ passwordHash: HASH, fileTimeoutMs: 10_000 });
  let extension: FakeExtension | undefined;
  try {
    extension = await fakeExtension(f);
    const login = await fetch(`${f.base}/api/login`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ password: PASSWORD }),
    });
    const { token } = await login.json() as { token: string };
    const headers = { authorization: `Bearer ${token}` };
    extension.handler = (frame) => {
      if (frame.op === "fileOpen") {
        void send(extension!.socket, {
          op: "fileMeta", sessionId: frame.sessionId, requestId: frame.requestId,
          name: "pending.bin", mimeType: "application/octet-stream", size: 10, changed: false,
        });
      }
    };
    const response = await fetch(fileUrl(f), { headers });
    assert.equal(response.status, 200);
    const open = extension.frames.find((frame) => frame.op === "fileOpen");
    if (open?.op !== "fileOpen") throw new Error("missing fileOpen");
    const logout = await fetch(`${f.base}/api/logout`, { method: "POST", headers });
    assert.equal(logout.status, 200);
    await waitFor(() => extension!.frames.some((frame) =>
      frame.op === "fileClose" && frame.requestId === open.requestId
    ), "logout did not send fileClose");
    await assert.rejects(response.arrayBuffer());
  } finally {
    extension?.socket.destroy();
    await f.cleanup();
  }
});

test("chat commands still flow while a file transfer waits", async () => {
  const f = await fixture({ fileTimeoutMs: 500 });
  let extension: FakeExtension | undefined;
  try {
    extension = await fakeExtension(f);
    const responsePromise = fetch(fileUrl(f));
    await waitFor(() => extension!.frames.some((frame) => frame.op === "fileOpen"), "fileOpen did not arrive");
    const command = await fetch(`${f.base}/api/command`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ sessionId: "s", action: "abort" }),
    });
    assert.equal(command.status, 200);
    await waitFor(() => extension!.frames.some((frame) => frame.op === "command"), "command was starved by file transfer");
    const open = extension.frames.find((frame) => frame.op === "fileOpen");
    if (open?.op !== "fileOpen") throw new Error("missing fileOpen");
    await send(extension.socket, {
      op: "fileError", sessionId: "s", requestId: open.requestId, code: "not_found", message: "done",
    });
    assert.equal((await responsePromise).status, 404);
  } finally {
    extension?.socket.destroy();
    await f.cleanup();
  }
});

test("without a live login session the extension is never asked", async () => {
  const f = await fixture({ passwordHash: HASH });
  let extension: FakeExtension | undefined;
  try {
    extension = await fakeExtension(f);
    serveBuffer(extension, Buffer.from("private"));
    const login = await fetch(`${f.base}/api/login`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ password: PASSWORD }),
    });
    const { token } = await login.json() as { token: string };
    const refused: [string, string, Record<string, string>][] = [
      ["no token", fileUrl(f), {}],
      ["wrong token", fileUrl(f), { authorization: "Bearer nope" }],
      ["password as token", fileUrl(f), { authorization: `Bearer ${PASSWORD}` }],
      ["token in the URL", `${fileUrl(f)}&token=${encodeURIComponent(token)}`, {}],
      ["token in a cookie", fileUrl(f), { cookie: `token=${token}` }],
    ];
    for (const [name, url, headers] of refused) {
      const response = await fetch(url, { headers });
      assert.equal(response.status, 401, name);
      assert.ok(!(await response.text()).includes("private"), name);
    }
    assert.equal(extension.frames.length, 0);

    const headers = { authorization: `Bearer ${token}` };
    assert.equal(await (await fetch(fileUrl(f), { headers })).text(), "private");
    await fetch(`${f.base}/api/logout`, { method: "POST", headers });
    const asked = extension.frames.length;
    assert.equal((await fetch(fileUrl(f), { headers })).status, 401);
    assert.equal(extension.frames.length, asked);
  } finally {
    extension?.socket.destroy();
    await f.cleanup();
  }
});

test("a browser that stops reading loses its transfer", async () => {
  const f = await fixture({ fileTimeoutMs: 5000, fileStallMs: 100 });
  let extension: FakeExtension | undefined;
  try {
    extension = await fakeExtension(f);
    serveBuffer(extension, Buffer.alloc(20 * 1024 * 1024));
    const request = httpRequest(fileUrl(f));
    request.on("error", () => {});
    request.on("response", (response) => {
      response.on("error", () => {});
      response.pause();
    });
    request.end();
    await waitFor(() => extension!.frames.some((frame) => frame.op === "fileClose"), "the stalled transfer kept its slot");
    request.destroy();
  } finally {
    extension?.socket.destroy();
    await f.cleanup();
  }
});
