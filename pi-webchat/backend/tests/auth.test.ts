import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { request as httpRequest } from "node:http";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { cliOptions, startDaemon, type Daemon, type DaemonOptions } from "../src/daemon.ts";
import {
  DEFAULT_IDLE_MS,
  DEFAULT_MAX_AGE_MS,
  hashPassword,
  LoginLimiter,
  parsePasswordHash,
  SessionTable,
  verifyPassword,
} from "../src/auth.ts";

const PASSWORD = "correct horse battery staple";
const HASH = await hashPassword(PASSWORD, { N: 2 ** 14 });
const cookies: string[] = [];

async function call(url: string, init: RequestInit = {}): Promise<Response> {
  const response = await fetch(url, init);
  const cookie = response.headers.get("set-cookie");
  if (cookie !== null) cookies.push(`${init.method ?? "GET"} ${url}: ${cookie}`);
  return response;
}

async function fixture(options: DaemonOptions = {}): Promise<{ daemon: Daemon; base: string; cleanup(): Promise<void> }> {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-auth-test-"));
  const daemon = await startDaemon({
    port: 0,
    sockPath: join(dir, "daemon.sock"),
    staticDir: join(dir, "static"),
    passwordHash: HASH,
    sessionSweepMs: 20,
    ...options,
  });
  return {
    daemon,
    base: `http://127.0.0.1:${daemon.port}`,
    async cleanup() {
      await daemon.close();
      await rm(dir, { recursive: true, force: true });
    },
  };
}

async function login(base: string, password = PASSWORD): Promise<Response> {
  return call(`${base}/api/login`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ password }),
  });
}

async function signIn(base: string): Promise<string> {
  const response = await login(base);
  assert.equal(response.status, 200);
  return ((await response.json()) as { token: string }).token;
}

function bearer(token: string): Record<string, string> {
  return { authorization: `Bearer ${token}` };
}

async function snapshotStatus(base: string, token: string): Promise<number> {
  return (await call(`${base}/api/snapshot?session=missing`, { headers: bearer(token) })).status;
}

async function touch(base: string, token: string): Promise<Response> {
  return call(`${base}/api/session/touch`, { method: "POST", headers: bearer(token) });
}

/** Opens the stream and resolves `ended` when the daemon closes it. */
async function openStream(base: string, token: string): Promise<{ status: number; ended: Promise<void>; destroy(): void }> {
  return new Promise((resolveStream, reject) => {
    const request = httpRequest(`${base}/api/stream`, { headers: bearer(token) }, (response) => {
      if (response.headers["set-cookie"]) cookies.push(`stream: ${response.headers["set-cookie"]}`);
      response.resume();
      const ended = new Promise<void>((resolveEnd) => {
        response.on("end", () => resolveEnd());
        response.on("close", () => resolveEnd());
      });
      resolveStream({ status: response.statusCode ?? 0, ended, destroy: () => request.destroy() });
    });
    request.on("error", reject);
    request.end();
  });
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolveSleep) => setTimeout(resolveSleep, ms));
}

test("password hashes are self-describing scrypt lines and verify in constant time", async () => {
  const parsed = parsePasswordHash(HASH);
  assert.match(HASH, /^scrypt\$16384\$8\$1\$[A-Za-z0-9+/=]+\$[A-Za-z0-9+/=]+$/);
  assert.equal(parsed.hash.length, 32);
  assert.equal(await verifyPassword(PASSWORD, parsed), true);
  assert.equal(await verifyPassword("wrong", parsed), false);
  assert.match(await hashPassword("x"), /^scrypt\$131072\$8\$1\$/);
  assert.throws(() => parsePasswordHash("plaintext"), /scrypt/);
  assert.throws(() => parsePasswordHash(HASH.replace("$16384$", "$1000$")), /N/);
});

test("login issues an opaque token for the right password only, and no cookie ever", async () => {
  const f = await fixture();
  try {
    const page = await call(`${f.base}/`);
    assert.equal(page.status, 200, "the shell is public so it can show the login form");
    const bad = await login(f.base, "nope");
    assert.equal(bad.status, 401);
    assert.equal((await bad.json()).ok, false);
    await sleep(1100);
    const before = Date.now();
    const good = await login(f.base);
    assert.equal(good.status, 200);
    assert.equal(good.headers.get("cache-control"), "no-store");
    const { token, expiresAt } = (await good.json()) as { token: string; expiresAt: number };
    assert.match(token, /^[A-Za-z0-9_-]{43}$/);
    assert.ok(expiresAt >= before + DEFAULT_IDLE_MS && expiresAt <= Date.now() + DEFAULT_IDLE_MS);
    assert.equal(await snapshotStatus(f.base, token), 404);
    const other = await signIn(f.base);
    assert.notEqual(other, token);

    const crossOrigin = await call(`${f.base}/api/login`, {
      method: "POST",
      headers: { "content-type": "application/json", origin: "http://evil.example" },
      body: JSON.stringify({ password: PASSWORD }),
    });
    assert.equal(crossOrigin.status, 403);
    const form = await call(`${f.base}/api/login`, { method: "POST", body: `password=${PASSWORD}` });
    assert.equal(form.status, 403);
    assert.deepEqual(cookies, []);
  } finally {
    await f.cleanup();
  }
});

test("failed logins back off exponentially for the whole daemon", async () => {
  const f = await fixture({ loginBackoffMs: 150 });
  try {
    assert.equal((await login(f.base, "nope")).status, 401);
    const locked = await login(f.base);
    assert.equal(locked.status, 429, "even the right password waits out the lock");
    assert.equal(locked.headers.get("retry-after"), "1");
    await sleep(200);
    assert.equal((await login(f.base, "nope")).status, 401);
    await sleep(200);
    assert.equal((await login(f.base)).status, 429, "the second failure doubles the lock");
    await sleep(150);
    assert.equal((await login(f.base)).status, 200);
    assert.equal((await login(f.base, "nope")).status, 401, "a success resets the count");
    await sleep(200);
    assert.equal((await login(f.base)).status, 200);
  } finally {
    await f.cleanup();
  }
});

test("login limiter doubles, caps, and forgets after a quiet window", () => {
  let now = 0;
  const limiter = new LoginLimiter({ baseDelayMs: 1000, maxDelayMs: 5000, windowMs: 60_000, now: () => now });
  assert.equal(limiter.retryAfter(), 0);
  limiter.failed();
  assert.equal(limiter.retryAfter(), 1000);
  now = 1000;
  limiter.failed();
  assert.equal(limiter.retryAfter(), 2000);
  now = 3000;
  limiter.failed();
  limiter.failed();
  limiter.failed();
  assert.equal(limiter.retryAfter(), 5000);
  now = 3000 + 60_000;
  assert.equal(limiter.retryAfter(), 0);
  limiter.failed();
  assert.equal(limiter.retryAfter(), 1000);
});

test("every API route and the stream need a live bearer token", async () => {
  const f = await fixture();
  try {
    const routes: [string, string][] = [
      ["GET", "/api/stream"],
      ["GET", "/api/snapshot?session=s"],
      ["GET", "/api/file?session=s&id=call-1"],
      ["POST", "/api/file/ticket"],
      ["POST", "/api/command"],
      ["POST", "/api/approval"],
      ["POST", "/api/logout"],
      ["POST", "/api/session/touch"],
      ["GET", "/api/unknown"],
    ];
    for (const [method, path] of routes) {
      for (const headers of [{}, bearer("not-a-session"), { authorization: "Basic abc" }]) {
        const response = await call(`${f.base}${path}`, { method, headers: { "content-type": "application/json", ...headers } });
        assert.equal(response.status, 401, `${method} ${path} with ${JSON.stringify(headers)}`);
        assert.equal(response.headers.get("www-authenticate"), "Bearer");
      }
    }
    const token = await signIn(f.base);
    const stream = await openStream(f.base, token);
    assert.equal(stream.status, 200);
    stream.destroy();
    assert.equal((await call(`${f.base}/api/unknown`, { headers: bearer(token) })).status, 404);
    assert.deepEqual(cookies, []);
  } finally {
    await f.cleanup();
  }
});

test("the stream does not keep a session alive: idle expiry closes it", async () => {
  const f = await fixture({ sessionIdleMs: 300, sessionMaxAgeMs: 10_000 });
  try {
    const token = await signIn(f.base);
    const stream = await openStream(f.base, token);
    assert.equal(stream.status, 200);
    const started = Date.now();
    await stream.ended;
    const elapsed = Date.now() - started;
    assert.ok(elapsed >= 250 && elapsed < 1000, `stream closed after ${elapsed} ms`);
    assert.equal(await snapshotStatus(f.base, token), 401);
    assert.equal((await openStream(f.base, token)).status, 401);
  } finally {
    await f.cleanup();
  }
});

test("touch and real requests extend the idle timeout", async () => {
  const f = await fixture({ sessionIdleMs: 300, sessionMaxAgeMs: 10_000 });
  try {
    const token = await signIn(f.base);
    const stream = await openStream(f.base, token);
    let closed = false;
    void stream.ended.then(() => { closed = true; });
    for (let round = 0; round < 4; round += 1) {
      await sleep(150);
      const touched = await touch(f.base, token);
      assert.equal(touched.status, 200);
      const { expiresAt } = (await touched.json()) as { expiresAt: number };
      assert.ok(expiresAt > Date.now() + 200);
    }
    for (let round = 0; round < 4; round += 1) {
      await sleep(150);
      assert.equal(await snapshotStatus(f.base, token), 404);
      const command = await call(`${f.base}/api/command`, { method: "POST", headers: bearer(token), body: "{}" });
      assert.equal(command.status, 400, "a rejected command still counts as use");
    }
    assert.equal(closed, false, "the stream outlived several idle timeouts");
    stream.destroy();
  } finally {
    await f.cleanup();
  }
});

test("the absolute cap ends a session however busy it is", async () => {
  const f = await fixture({ sessionIdleMs: 200, sessionMaxAgeMs: 600 });
  try {
    const token = await signIn(f.base);
    const stream = await openStream(f.base, token);
    const started = Date.now();
    while (Date.now() - started < 500) {
      assert.equal((await touch(f.base, token)).status, 200);
      await sleep(50);
    }
    await stream.ended;
    assert.ok(Date.now() - started < 1200);
    assert.equal((await touch(f.base, token)).status, 401);
  } finally {
    await f.cleanup();
  }
});

test("session table: idle timeout, absolute cap, no extension by checks", () => {
  let now = 0;
  const sessions = new SessionTable({ idleMs: 100, maxAgeMs: 250, now: () => now });
  const { token, expiresAt } = sessions.create();
  assert.equal(expiresAt, 100);
  now = 90;
  assert.equal(sessions.check(token), 100);
  assert.equal(sessions.touch(token), 190);
  now = 180;
  assert.equal(sessions.touch(token), 250, "the cap wins over the idle clock");
  now = 250;
  assert.equal(sessions.check(token), undefined);
  assert.equal(sessions.size, 0);
  const second = sessions.create();
  assert.equal(sessions.delete(second.token), true);
  assert.equal(sessions.check(second.token), undefined);
  assert.throws(() => new SessionTable({ idleMs: 2, maxAgeMs: 1 }), /idle/);
  assert.equal(new SessionTable().maxAgeMs, 48 * 60 * 60_000);
  assert.equal(DEFAULT_MAX_AGE_MS, 48 * 60 * 60_000);
  assert.equal(DEFAULT_IDLE_MS, 15 * 60_000);
});

test("logout drops the session and closes its stream only", async () => {
  const f = await fixture();
  try {
    const token = await signIn(f.base);
    const other = await signIn(f.base);
    const stream = await openStream(f.base, token);
    const otherStream = await openStream(f.base, other);
    let otherClosed = false;
    void otherStream.ended.then(() => { otherClosed = true; });
    const out = await call(`${f.base}/api/logout`, { method: "POST", headers: bearer(token) });
    assert.equal(out.status, 200);
    await stream.ended;
    assert.equal(await snapshotStatus(f.base, token), 401);
    assert.equal((await call(`${f.base}/api/logout`, { method: "POST", headers: bearer(token) })).status, 401);
    assert.equal(await snapshotStatus(f.base, other), 404);
    assert.equal(otherClosed, false);
    otherStream.destroy();
    assert.deepEqual(cookies, []);
  } finally {
    await f.cleanup();
  }
});

test("the password file holds the hash; a bad or missing file stops startup", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-auth-test-"));
  try {
    const path = join(dir, "password");
    await writeFile(path, `${HASH}\n`);
    const f = await fixture({ passwordHash: undefined, passwordFile: path });
    try {
      await signIn(f.base);
    } finally {
      await f.cleanup();
    }
    const base = { port: 0, sockPath: join(dir, "x.sock"), staticDir: dir };
    await writeFile(path, PASSWORD);
    await assert.rejects(startDaemon({ ...base, passwordFile: path }), /password file .*scrypt/);
    await assert.rejects(startDaemon({ ...base, passwordFile: join(dir, "absent") }), /cannot read password file/);
    await assert.rejects(startDaemon({ ...base, passwordHash: HASH, sessionIdleMs: 2000, sessionMaxAgeMs: 1000 }), /idle/);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("the command line needs a password choice and takes session timeouts in seconds", async () => {
  assert.throws(() => cliOptions([]), /--password-file PATH or --no-password/);
  assert.throws(() => cliOptions(["--no-password", "--password-file", "/p"]), /exactly one/);
  assert.equal(cliOptions(["--no-password"]).passwordFile, undefined);
  const options = cliOptions(["--password-file", "/p", "--session-idle", "900", "--session-max-age", "172800", "--port", "1"]);
  assert.equal(options.passwordFile, "/p");
  assert.equal(options.sessionIdleMs, 900_000);
  assert.equal(options.sessionMaxAgeMs, 172_800_000);
  assert.equal(options.port, 1);
  assert.equal(cliOptions(["--no-password", "--listen-socket", "/x/http.sock"]).listenSocket, "/x/http.sock");
  assert.throws(() => cliOptions(["--no-password", "--listen-socket", "/x/http.sock", "--port", "1"]), /--listen-socket PATH or --host\/--port/);
  assert.throws(() => cliOptions(["--no-password", "--session-idle", "0"]), /positive/);
  assert.throws(() => cliOptions(["--no-password", "--session-idle", "1.5"]), /positive/);

  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-auth-test-"));
  try {
    const path = join(dir, "password");
    await writeFile(path, HASH);
    const parsed = cliOptions(["--password-file", path, "--session-idle", "1", "--session-max-age", "2"]);
    const f = await fixture({ ...parsed, passwordHash: undefined });
    try {
      const before = Date.now();
      const response = await login(f.base);
      const { token, expiresAt } = (await response.json()) as { token: string; expiresAt: number };
      assert.ok(expiresAt >= before + 1000 && expiresAt <= Date.now() + 1000, "the idle flag sets the expiry");
      await sleep(1200);
      assert.equal(await snapshotStatus(f.base, token), 401);
    } finally {
      await f.cleanup();
    }
    const bad = cliOptions(["--password-file", path, "--session-idle", "3", "--session-max-age", "2"]);
    await assert.rejects(startDaemon({ ...bad, port: 0, sockPath: join(dir, "y.sock"), staticDir: dir }), /idle/);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("without a password the UI stays open, and login says so", async () => {
  const f = await fixture({ passwordHash: undefined });
  try {
    assert.equal((await call(`${f.base}/api/snapshot?session=missing`)).status, 404);
    assert.equal((await login(f.base)).status, 404);
    const stream = await openStream(f.base, "");
    assert.equal(stream.status, 200);
    stream.destroy();
  } finally {
    await f.cleanup();
  }
});

test("pi-webchat-hash-password prints a hash line for a password given twice", async () => {
  const script = fileURLToPath(new URL("../src/hash-password.ts", import.meta.url));
  const ok = spawnSync(process.execPath, [script], { input: "s3cret pass\ns3cret pass\n", encoding: "utf8" });
  assert.equal(ok.status, 0, ok.stderr);
  assert.equal(await verifyPassword("s3cret pass", parsePasswordHash(ok.stdout)), true);
  const mismatch = spawnSync(process.execPath, [script], { input: "a\nb\n", encoding: "utf8" });
  assert.equal(mismatch.status, 1);
  assert.match(mismatch.stderr, /do not match/);
  assert.equal(mismatch.stdout, "");
});
