import assert from "node:assert/strict";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { request } from "node:http";
import { join } from "node:path";
import test from "node:test";
import { ModelRelay } from "../src/model-relay.ts";

async function call(socketPath: string, method: string, path: string, payload?: unknown): Promise<{ status: number; body: string }> {
  return new Promise((resolve, reject) => {
    const req = request({ socketPath, method, path, headers: { "content-type": "application/json" } }, (res) => {
      const chunks: Buffer[] = [];
      res.on("data", (chunk) => chunks.push(chunk));
      res.on("end", () => resolve({ status: res.statusCode!, body: Buffer.concat(chunks).toString() }));
    });
    req.on("error", reject);
    if (payload !== undefined) req.write(JSON.stringify(payload));
    req.end();
  });
}

test("model relay filters routes and models and forwards credentials", async (t) => {
  const dir = await mkdtemp(join(process.cwd(), ".test-model-relay-"));
  const keyFile = join(dir, "key");
  await writeFile(keyFile, "upstream-secret\n", { mode: 0o600 });
  let authorization = "";
  const upstreamPaths: string[] = [];
  const upstream = createServer((req, res) => {
    authorization = req.headers.authorization ?? "";
    upstreamPaths.push(req.url ?? "");
    if (req.url?.startsWith("/v1/v1/")) {
      res.writeHead(404, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: { message: "doubled v1 prefix", type: "not_found_error" } }));
      return;
    }
    req.resume();
    req.on("end", () => {
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write("data: first\n\n");
      res.end("data: [DONE]\n\n");
    });
  });
  await new Promise<void>((resolve) => upstream.listen(0, "127.0.0.1", resolve));
  const address = upstream.address();
  assert(address && typeof address === "object");
  const relay = new ModelRelay({
    socketPath: join(dir, "model.sock"),
    baseUrl: `http://127.0.0.1:${address.port}/v1`,
    apiKeyFile: keyFile,
    chatModel: "chat-only",
    embeddingModel: "embed-only",
  });
  await relay.listen();
  t.after(async () => {
    await relay.close();
    await new Promise<void>((resolve) => upstream.close(() => resolve()));
    await rm(dir, { recursive: true, force: true });
  });

  const models = await call(relay.options.socketPath, "GET", "/v1/models");
  assert.equal(models.status, 200);
  assert.deepEqual(JSON.parse(models.body).data.map((model: { id: string }) => model.id), ["chat-only", "embed-only"]);
  assert.equal((await call(relay.options.socketPath, "GET", "/admin/api/models")).status, 404);
  assert.equal((await call(relay.options.socketPath, "POST", "/v1/chat/completions", { model: "other" })).status, 403);
  assert.equal((await call(relay.options.socketPath, "POST", "/v1/embeddings", { model: "chat-only" })).status, 403);
  const streamed = await call(relay.options.socketPath, "POST", "/v1/chat/completions", { model: "chat-only", messages: [] });
  assert.equal(streamed.status, 200);
  assert.equal(streamed.body, "data: first\n\ndata: [DONE]\n\n");
  assert.equal(authorization, "Bearer upstream-secret");
  assert.deepEqual(upstreamPaths, ["/v1/chat/completions"]);
});
