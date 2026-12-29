import assert from "node:assert/strict";
import { chmod, mkdir, mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { createServer as createNetServer, connect } from "node:net";
import { once } from "node:events";
import { join } from "node:path";
import test from "node:test";
import { ArgsError, parseDaemonArgs, parseWorkerArgs } from "../src/lib/args.ts";
import { createJsonlReader, decodeJsonl, encodeJsonl, JsonlError, writeJsonl } from "../src/lib/jsonl.ts";
import { ChatRegistry } from "../src/lib/registry.ts";
import { listenUnixHttpServer, requestUnixSocket } from "../src/lib/sockets.ts";

const daemonBaseArgv = [
  "--name", "documents",
  "--state", "/x/state", "--directory", "/x/dir", "--prompt", "/x/prompt.md",
  "--model", "chat-model", "--embedding-model", "embed-model",
  "--llm-base-url", "http://127.0.0.1:60000/v1", "--llm-key-file", "/x/key",
  "--password-file", "/x/password", "--checkout", "/x/checkout",
  "--launcher", "/x/launcher", "--static-dir", "/x/static",
  "--searxng-url", "http://127.0.0.1:8880/search", "--chat-env-file", "/x/env.json",
];
const daemonArgv = [...daemonBaseArgv, "--listen-socket", "/x/state/daemon/web.sock"];
const tcpArgv = [...daemonBaseArgv, "--host", "127.0.0.1", "--port", "8788"];

test("daemon args parse required flags and validate every field", () => {
  const parsed = parseDaemonArgs([...daemonArgv, "--read-only", "/x/a", "--read-only", "/x/b"]);
  assert.equal(parsed.name, "documents");
  assert.equal(parsed.listenSocket, "/x/state/daemon/web.sock");
  assert.equal(parsed.host, undefined);
  assert.equal(parsed.port, undefined);
  assert.equal(parsed.launcher, "/x/launcher");
  assert.equal(parsed.staticDir, "/x/static");
  assert.equal(parsed.searxngUrl, "http://127.0.0.1:8880/search");
  assert.equal(parsed.chatEnvFile, "/x/env.json");
  assert.deepEqual(parsed.readOnly, ["/x/a", "/x/b"]);
  assert.throws(() => parseDaemonArgs(daemonArgv.slice(0, -2)), ArgsError);
  assert.throws(() => parseDaemonArgs([...daemonArgv, "--unknown", "x"]), /unknown argument/);
  assert.throws(() => parseDaemonArgs([...daemonArgv, "--listen-socket", "/x/other.sock"]), /duplicate/);
  assert.throws(() => parseDaemonArgs(daemonBaseArgv), /missing required arguments/);
  assert.throws(() => parseDaemonArgs([...daemonArgv, "--port", "8788"]), /not both/);
  const without = (flag: string, value: string) => {
    const copy = [...daemonArgv];
    copy.splice(copy.indexOf(flag), 2);
    return copy;
  };
  assert.throws(() => parseDaemonArgs(without("--launcher", "/x/launcher")), /missing required/);
  assert.throws(() => parseDaemonArgs(without("--static-dir", "/x/static").map((v) => v === "--checkout" ? "--checkout" : v)), /missing required/);
  const withValue = (flag: string, value: string) => {
    const copy = [...daemonArgv];
    copy[copy.indexOf(flag) + 1] = value;
    return copy;
  };
  assert.throws(() => parseDaemonArgs(withValue("--launcher", "relative")), /absolute path/);
  assert.throws(() => parseDaemonArgs(withValue("--directory", "/x/state/sub")), /must not overlap/);
  assert.throws(() => parseDaemonArgs(withValue("--searxng-url", "file:///x")), /HTTP/);
  assert.throws(() => parseDaemonArgs(withValue("--searxng-url", "http://u:p@host/search")), /credentials/);
  assert.throws(() => parseDaemonArgs(withValue("--listen-socket", "relative")), /absolute path/);
  assert.throws(() => parseDaemonArgs(withValue("--listen-socket", "/" + "a".repeat(110))), /too long/);
  assert.throws(() => parseDaemonArgs(withValue("--listen-socket", "/x/dir/http.sock")), /inside --directory/);

  const tcp = parseDaemonArgs(tcpArgv);
  assert.equal(tcp.host, "127.0.0.1");
  assert.equal(tcp.port, 8788);
  assert.equal(tcp.listenSocket, undefined);
  assert.throws(() => parseDaemonArgs(tcpArgv.map((v) => v === "8788" ? "70000" : v)), /between 1 and 65535/);
  assert.throws(() => parseDaemonArgs(tcpArgv.map((v) => v === "127.0.0.1" ? "0.0.0.0" : v)), /127.0.0.1/);
});

test("worker args parse four directories and bound the socket directory", () => {
  const parsed = parseWorkerArgs(["--root", "/x/root", "--state", "/x/state", "--scratch", "/x/scratch", "--sock-dir", "/x/sock"]);
  assert.equal(parsed.sockDir, "/x/sock");
  assert.throws(() => parseWorkerArgs(["--root", "/x/root", "--state", "/x/state", "--scratch", "/x/scratch", "--sock-dir", `/${"a".repeat(110)}`]), /too long/);
});

test("jsonl frames are bounded, support larger configured limits, and detect truncation", async () => {
  const big = encodeJsonl({ value: "x".repeat(1024 * 1024 + 10) }, 2 * 1024 * 1024);
  assert.equal((decodeJsonl(big, 2 * 1024 * 1024) as { value: string }).value.length, 1024 * 1024 + 10);
  assert.throws(() => encodeJsonl({ value: "x".repeat(200) }, 100), JsonlError);
  assert.throws(() => decodeJsonl(big), /1 MiB|1048576/);

  const server = createNetServer();
  const received: unknown[] = [];
  let readerError = "";
  server.on("connection", (socket) => {
    createJsonlReader(socket, (value) => received.push(value), {
      maxFrameBytes: 4096,
      onError: (error) => { readerError = error.message; },
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  assert(address && typeof address === "object");
  const client = connect(address.port, "127.0.0.1");
  await once(client, "connect");
  await writeJsonl(client, { a: 1 }, 4096);
  await writeJsonl(client, { b: 2 }, 4096);
  await writeJsonl(client, { big: "x".repeat(5000) }, 8000);
  await new Promise((resolve) => setTimeout(resolve, 50));
  assert.deepEqual(received, [{ a: 1 }, { b: 2 }]);
  assert.match(readerError, /exceeds 4096/);
  client.destroy();

  const client2 = connect(address.port, "127.0.0.1");
  await once(client2, "connect");
  client2.write('{"truncated":true');
  client2.end();
  await new Promise((resolve) => setTimeout(resolve, 50));
  assert.match(readerError, /truncated/);
  await new Promise<void>((resolve) => server.close(() => resolve()));
});

test("registry stores only contract fields with private files and directories", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".t-reg-"));
  try {
    const state = join(dir, "state");
    const registry = await ChatRegistry.open(state);
    assert.equal((await stat(state)).mode & 0o777, 0o700);
    assert.equal((await stat(join(state, "daemon"))).mode & 0o777, 0o700);
    const created = await registry.create();
    assert.equal(created.record.title, "");
    assert.equal(created.record.research, false);
    assert.equal(created.record.resumeRequired, false);
    assert.equal((await stat(registry.registryPath)).mode & 0o777, 0o600);
    const raw = JSON.parse(await readFile(registry.registryPath, "utf8"));
    assert.deepEqual(Object.keys(raw.chats[0]).sort(), ["credential", "id", "research", "resumeRequired", "title"]);
    assert.equal(registry.authenticate(created.record.id, created.credential), true);
    assert.equal(registry.authenticate(created.record.id, `${created.credential}x`), false);
    assert.equal(registry.getCredential(created.record.id), created.credential);
    await registry.rename(created.record.id, "Renamed");
    await registry.setResearch(created.record.id, true);
    await registry.setResumeRequired(created.record.id, true);
    const reopened = await ChatRegistry.open(state);
    assert.deepEqual(reopened.get(created.record.id), { id: created.record.id, title: "Renamed", research: true, resumeRequired: true });
    assert.equal(reopened.getCredential(created.record.id), created.credential);
    assert.equal(await reopened.delete(created.record.id), true);
    assert.equal((await ChatRegistry.open(state)).get(created.record.id), undefined);
    await assert.rejects(reopened.rename("missing", "x"), /not found/);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("unix HTTP server is private and removes only socket files", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".t-sock-"));
  try {
    const socketPath = join(dir, "sub", "s.sock");
    const server = await listenUnixHttpServer(socketPath, async (request, response) => {
      const chunks: Buffer[] = [];
      for await (const chunk of request) chunks.push(Buffer.from(chunk));
      const body = Buffer.concat(chunks).toString();
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ method: request.method, url: request.url, body }));
    });
    assert.equal((await stat(join(dir, "sub"))).mode & 0o777, 0o700);
    assert.equal((await stat(socketPath)).mode & 0o777, 0o600);
    const response = await requestUnixSocket({ socketPath, path: "/x?q=1", method: "POST", body: "hello" });
    const chunks: Buffer[] = [];
    for await (const chunk of response.body) chunks.push(Buffer.from(chunk));
    assert.equal(response.statusCode, 200);
    assert.deepEqual(JSON.parse(Buffer.concat(chunks).toString()), { method: "POST", url: "/x?q=1", body: "hello" });
    await server.close();
    await assert.rejects(stat(socketPath), { code: "ENOENT" });

    const regular = join(dir, "regular");
    await writeFile(regular, "not a socket");
    await assert.rejects(listenUnixHttpServer(regular, (_req, res) => res.end()), /non-socket/);

    const abort = new AbortController();
    abort.abort(new Error("stop"));
    await assert.rejects(requestUnixSocket({ socketPath: join(dir, "none.sock"), path: "/", signal: abort.signal }), /stop/);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
