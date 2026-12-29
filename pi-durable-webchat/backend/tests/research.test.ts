import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { request } from "node:http";
import { join } from "node:path";
import test from "node:test";
import { ResearchSocket } from "../src/research.ts";

async function call(socketPath: string, path: string, payload: unknown): Promise<{ status: number; body: any }> {
  return new Promise((resolve, reject) => {
    const req = request({ socketPath, path, method: "POST", headers: { "content-type": "application/json" } }, (res) => {
      const chunks: Buffer[] = [];
      res.on("data", (chunk) => chunks.push(chunk));
      res.on("end", () => resolve({ status: res.statusCode!, body: JSON.parse(Buffer.concat(chunks).toString()) }));
    });
    req.on("error", reject);
    req.end(JSON.stringify(payload));
  });
}

test("research search is bounded and fetch strips markup", async (t) => {
  const dir = await mkdtemp(join(process.cwd(), ".test-research-"));
  const socketPath = join(dir, "research.sock");
  const research = new ResearchSocket(socketPath, {
    fetchImpl: async (input) => {
      const url = String(input);
      if (url.includes("/search")) return new Response(JSON.stringify({ results: Array.from({ length: 20 }, (_, i) => ({ title: `r${i}`, url: `https://e.test/${i}`, content: "x" })) }));
      return new Response("<html><style>bad()</style><body><h1>Title</h1><script>evil()</script><p>Hello &amp; goodbye</p></body></html>", { headers: { "content-type": "text/html" } });
    },
  });
  await research.listen();
  t.after(async () => { await research.close(); await rm(dir, { recursive: true, force: true }); });
  const search = await call(socketPath, "/search", { query: "passport", maxResults: 100 });
  assert.equal(search.status, 200);
  assert.equal(search.body.results.length, 10);
  const page = await call(socketPath, "/fetch", { url: "https://93.184.216.34/page" });
  assert.equal(page.status, 200);
  assert.equal(page.body.text, "Title\nHello & goodbye");
  const denied = await call(socketPath, "/fetch", { url: "http://127.0.0.1:60000/admin" });
  assert.equal(denied.status, 400);
  await research.close();
  await assert.rejects(call(socketPath, "/search", { query: "offline" }));
});
