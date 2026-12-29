import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";
import { hashPassword } from "../src/auth.ts";
import { startDaemon } from "../src/daemon.ts";
import { normalizeSessionMeta } from "../src/protocol.ts";

const PASSWORD = "durable hook password";
const HASH = await hashPassword(PASSWORD, { N: 2 ** 14 });

async function signIn(base: string): Promise<string> {
  const response = await fetch(`${base}/api/login`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ password: PASSWORD }),
  });
  assert.equal(response.status, 200);
  return ((await response.json()) as { token: string }).token;
}

test("durable hook runs only under /api/durable after auth and origin checks", async (t) => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-durable-test-"));
  let hookCalls = 0;
  const daemon = await startDaemon({
    port: 0,
    sockPath: join(dir, "daemon.sock"),
    staticDir: join(dir, "static"),
    passwordHash: HASH,
    extraRoutes: async (request, response, url) => {
      hookCalls += 1;
      assert.match(url.pathname, /^\/api\/durable(?:\/|$)/);
      if (url.pathname === "/api/durable/decline") return false;
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ path: url.pathname, method: request.method }));
      return true;
    },
  });
  t.after(async () => { await daemon.close(); await rm(dir, { recursive: true, force: true }); });
  const base = `http://127.0.0.1:${daemon.port}`;

  const unauthenticated = await fetch(`${base}/api/durable`);
  assert.equal(unauthenticated.status, 401);
  assert.equal(unauthenticated.headers.get("www-authenticate"), "Bearer");
  assert.equal(hookCalls, 0);

  const token = await signIn(base);
  const headers = { authorization: `Bearer ${token}`, "content-type": "application/json" };
  const ok = await fetch(`${base}/api/durable/chats`, { method: "POST", headers, body: "{}" });
  assert.equal(ok.status, 200);
  assert.deepEqual(await ok.json(), { path: "/api/durable/chats", method: "POST" });
  assert.equal(hookCalls, 1);

  const declined = await fetch(`${base}/api/durable/decline`, { headers });
  assert.equal(declined.status, 404);
  assert.equal(hookCalls, 2);

  const other = await fetch(`${base}/api/snapshot?session=x`, { headers });
  assert.equal(other.status, 404);
  assert.equal(hookCalls, 2);

  const crossOrigin = await fetch(`${base}/api/durable`, {
    headers: { ...headers, origin: "http://evil.example" },
  });
  assert.equal(crossOrigin.status, 403);
  assert.equal(hookCalls, 2);
});

test("classic server without the hook still returns 404 for durable paths", async (t) => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-durable-test-"));
  const daemon = await startDaemon({ port: 0, sockPath: join(dir, "daemon.sock"), staticDir: join(dir, "static") });
  t.after(async () => { await daemon.close(); await rm(dir, { recursive: true, force: true }); });
  const response = await fetch(`http://127.0.0.1:${daemon.port}/api/durable`);
  assert.equal(response.status, 404);
});

test("durable optional metadata survives normalization while classic leaves it absent", () => {
  const classic = normalizeSessionMeta({ id: "classic", capabilities: { model: true } });
  assert.equal(classic.research, undefined);
  assert.equal(Object.hasOwn(classic, "research"), false);
  assert.equal(Object.hasOwn(classic.capabilities!, "research"), false);
  assert.equal(Object.hasOwn(classic.capabilities!, "rename"), false);
  assert.equal(Object.hasOwn(classic.capabilities!, "delete"), false);

  const durable = normalizeSessionMeta({
    id: "durable",
    research: true,
    capabilities: { prompt: true, model: false, research: true, rename: true, delete: false },
  });
  assert.equal(durable.research, true);
  assert.equal(durable.capabilities?.research, true);
  assert.equal(durable.capabilities?.rename, true);
  assert.equal(durable.capabilities?.delete, false);
  assert.equal(durable.capabilities?.model, false);
  assert.equal(normalizeSessionMeta({ id: "bad", research: "yes" }).research, undefined);
  assert.equal(Object.hasOwn(normalizeSessionMeta({ id: "bad", capabilities: { research: "yes" } }).capabilities!, "research"), false);
});
