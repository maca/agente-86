import test, { type TestContext } from "node:test";
import assert from "node:assert/strict";
import { mkdir, mkdtemp, readdir, readFile, rm, stat, symlink, utimes, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { startDaemon } from "../src/daemon.ts";
import { uploadName, UploadStore } from "../src/uploads.ts";

async function temporary(t: TestContext): Promise<string> {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  return dir;
}

async function* chunks(...values: string[]): AsyncGenerator<Uint8Array> {
  for (const value of values) yield Buffer.from(value);
}

test("names are reduced to one printable path component", () => {
  assert.equal(uploadName("../../etc/passwd"), "passwd");
  assert.equal(uploadName("C:\\photos\\me.jpg"), "me.jpg");
  assert.equal(uploadName("a`\nb\u202e.txt"), "a__b_.txt");
  assert.equal(uploadName("foto ñ.png"), "foto ñ.png");
  assert.equal(uploadName("/"), "file");
  const long = uploadName(`${"é".repeat(300)}.pdf`);
  assert.ok(Buffer.byteLength(long) <= 180 && long.endsWith(".pdf"));
});

test("files are private, deduplicated, and limited in size", async (t) => {
  const store = new UploadStore({ root: join(await temporary(t), "uploads"), maxBytes: 8 });
  const first = await store.save("s1", "a.txt", chunks("he", "llo"));
  assert.equal(await store.save("s1", "a.txt", chunks("hello")), first);
  assert.equal(await readFile(first, "utf8"), "hello");
  assert.equal((await stat(first)).mode & 0o777, 0o600);
  await assert.rejects(store.save("s1", "big", chunks("12345", "6789")), { status: 413 });
  assert.equal((await readdir(await store.directory("s1"))).length, 1);
  await assert.rejects(store.save("../s1", "a", chunks("x")), { status: 400 });
});

test("an interrupted upload leaves nothing behind", async (t) => {
  const store = new UploadStore({ root: join(await temporary(t), "uploads") });
  async function* broken(): AsyncGenerator<Uint8Array> {
    yield Buffer.from("partial");
    throw new Error("aborted");
  }
  await assert.rejects(store.save("s1", "a", broken()), /aborted/);
  assert.deepEqual(await readdir(await store.directory("s1")), []);
});

test("pruning removes only expired uploads and follows no symlink", async (t) => {
  const dir = await temporary(t);
  const root = join(dir, "uploads");
  const store = new UploadStore({ root, ttlMs: 1000 });
  await store.prune();
  const old = await store.save("s1", "old", chunks("old"));
  const fresh = await store.save("s1", "fresh", chunks("fresh"));
  const outside = join(dir, "outside");
  await mkdir(outside);
  await writeFile(join(outside, "keep"), "keep");
  await symlink(outside, join(root, "s2"));
  const past = new Date(Date.now() - 5000);
  await utimes(old, past, past);
  await utimes(join(outside, "keep"), past, past);
  await store.prune();
  assert.deepEqual(await readdir(await store.directory("s1")), [fresh.split("/").pop()]);
  assert.deepEqual(await readdir(outside), ["keep"]);
  await assert.rejects(store.save("s2", "a", chunks("x")), /not a private directory/);
});

test("the upload endpoint needs a known session and the same origin", async (t) => {
  const dir = await temporary(t);
  const daemon = await startDaemon({
    port: 0, sockPath: join(dir, "d.sock"), staticDir: join(dir, "static"), uploadDir: join(dir, "uploads"), maxUploadBytes: 8,
  });
  t.after(() => daemon.close());
  daemon.hub.setMeta("s1", { id: "s1", status: "idle", controllable: true });
  const post = (query: string, body: string, headers: Record<string, string> = {}) =>
    fetch(`http://127.0.0.1:${daemon.port}/api/upload?${query}`, { method: "POST", body, headers });
  const ok = await post("session=s1&name=a%20b.txt", "hello");
  assert.equal(ok.status, 200);
  const { path } = await ok.json() as { path: string };
  assert.match(path, /\/uploads\/s1\/[0-9a-f]{12}-a b\.txt$/);
  assert.equal(await readFile(path, "utf8"), "hello");
  assert.equal((await post("session=nope&name=a", "x")).status, 404);
  assert.equal((await post("session=s1", "x")).status, 400);
  assert.equal((await post("session=s1&name=a", "123456789")).status, 413);
  assert.equal((await post("session=s1&name=a", "x", { origin: "https://evil.example" })).status, 403);
});
