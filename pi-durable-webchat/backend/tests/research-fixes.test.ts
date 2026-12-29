import assert from "node:assert/strict";
import { createServer } from "node:http";
import { mkdtemp, rm } from "node:fs/promises";
import { request } from "node:http";
import { join } from "node:path";
import test from "node:test";
import { ResearchSocket, type ResearchLogEvent } from "../src/research.ts";

async function call(socketPath: string, path: string, payload: unknown, timeoutMs = 2000): Promise<{ status: number; body: any }> {
  return new Promise((resolve, reject) => {
    const req = request({ socketPath, path, method: "POST", headers: { "content-type": "application/json" } }, (res) => {
      const chunks: Buffer[] = [];
      res.on("data", (chunk) => chunks.push(chunk));
      res.on("end", () => resolve({ status: res.statusCode!, body: JSON.parse(Buffer.concat(chunks).toString()) }));
    });
    req.setTimeout(timeoutMs, () => req.destroy(new Error("client timeout")));
    req.on("error", reject);
    req.end(JSON.stringify(payload));
  });
}

async function fixture(t: any, options: ConstructorParameters<typeof ResearchSocket>[1]) {
  const dir = await mkdtemp(join(process.cwd(), ".t-res-"));
  const socketPath = join(dir, "r", "research.sock");
  const research = new ResearchSocket(socketPath, options);
  await research.listen();
  t.after(async () => { await research.close(); await rm(dir, { recursive: true, force: true }); });
  return { socketPath, research };
}

test("research rejects private IPv4, IPv6 and IPv4-mapped hosts including brackets", async (t) => {
  let calls = 0;
  const { socketPath } = await fixture(t, {
    fetchImpl: async () => { calls += 1; return new Response("ok", { headers: { "content-type": "text/plain" } }); },
  });
  for (const url of [
    "http://127.0.0.1/", "http://10.1.2.3/", "http://172.16.0.1/", "http://192.168.1.1/",
    "http://169.254.169.254/", "http://[::1]/", "http://[::ffff:127.0.0.1]/",
    "http://[fe80::1]/", "http://[fc00::1]/", "http://[fd00::1]/",
  ]) {
    const result = await call(socketPath, "/fetch", { url });
    assert.equal(result.status, 400, url);
    assert.match(result.body.error, /private/);
  }
  assert.equal(calls, 0);
  const ok = await call(socketPath, "/fetch", { url: "https://93.184.216.34/page" });
  assert.equal(ok.status, 200);
  assert.equal(calls, 1);
});

test("research caps response bytes while reading and cancels the stream", async (t) => {
  let pulls = 0;
  let cancelled = false;
  const { socketPath } = await fixture(t, {
    maxResponseBytes: 32,
    fetchImpl: async () => new Response(new ReadableStream({
      pull(controller) {
        pulls += 1;
        controller.enqueue(new TextEncoder().encode("x".repeat(24)));
      },
      cancel() { cancelled = true; },
    }), { headers: { "content-type": "text/plain" } }),
  });
  const result = await call(socketPath, "/fetch", { url: "https://93.184.216.34/big" });
  assert.equal(result.status, 400);
  assert.match(result.body.error, /too large/);
  assert.equal(cancelled, true);
  assert.ok(pulls < 5, `stream was read too far: ${pulls}`);
});

test("every outbound request has a timeout even when the transport ignores abort", async (t) => {
  const events: ResearchLogEvent[] = [];
  const { socketPath } = await fixture(t, {
    timeoutMs: 40,
    onEvent: (event: ResearchLogEvent) => events.push(event),
    fetchImpl: () => new Promise<Response>(() => {}),
  });
  const started = Date.now();
  const result = await call(socketPath, "/search", { query: "slow" });
  assert.equal(result.status, 400);
  assert.match(result.body.error, /timed out/);
  assert.ok(Date.now() - started < 1000);
  assert.ok(events.some((event) => event.operation === "search" && /timed out/.test(event.error ?? "")));
});

test("search, fetch and every redirect are reported through the callback", async (t) => {
  const events: ResearchLogEvent[] = [];
  const { socketPath } = await fixture(t, {
    onEvent: (event: ResearchLogEvent) => events.push(event),
    fetchImpl: async (input) => {
      const url = String(input);
      if (url.includes("/search")) {
        return new Response(JSON.stringify({ results: [{ title: "T", url: "https://93.184.216.34/a", content: "C" }] }));
      }
      if (url === "https://93.184.216.34/start") {
        return new Response(null, { status: 302, headers: { location: "https://93.184.216.35/mid" } });
      }
      if (url === "https://93.184.216.35/mid") {
        return new Response(null, { status: 301, headers: { location: "https://93.184.216.36/final" } });
      }
      return new Response("<p>Final</p>", { headers: { "content-type": "text/html" } });
    },
  });
  assert.equal((await call(socketPath, "/search", { query: "q" })).status, 200);
  const page = await call(socketPath, "/fetch", { url: "https://93.184.216.34/start" });
  assert.equal(page.status, 200);
  assert.equal(page.body.url, "https://93.184.216.36/final");
  assert.ok(events.some((event) => event.operation === "search" && event.target === "q" && event.status === 200));
  assert.equal(events.filter((event) => event.operation === "redirect").length, 2);
  const redirects = events.filter((event) => event.operation === "redirect");
  assert.equal(redirects[0]!.location, "https://93.184.216.35/mid");
  assert.equal(redirects[1]!.location, "https://93.184.216.36/final");
  assert.ok(events.some((event) => event.operation === "fetch" && event.target === "https://93.184.216.36/final" && event.status === 200));
});

test("default transport checks the resolved address it connects to", async (t) => {
  const server = createServer((_req, res) => res.end("should not be reached"));
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  assert(address && typeof address === "object");
  t.after(() => new Promise<void>((resolve) => server.close(() => resolve())));
  let closed = false;
  server.on("connection", (socket) => socket.on("close", () => { closed = true; }));
  const { socketPath } = await fixture(t, {});
  const result = await call(socketPath, "/fetch", { url: `http://localhost:${address.port}/` });
  assert.equal(result.status, 400);
  assert.match(result.body.error, /private/);
  await new Promise((resolve) => setTimeout(resolve, 30));
  assert.equal(closed, false);
});
