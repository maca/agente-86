import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { open, truncate, mkdtemp, mkdir, rm, unlink, writeFile } from "node:fs/promises";
import type { FileHandle } from "node:fs/promises";
import { join } from "node:path";
import {
  FileService,
  registerFileSharing,
  type ShareFileTool,
  type SharedFileDetails,
} from "../src/files.ts";
import type { PiContextLike, PiEntryLike } from "../src/extension-core.ts";
import { MAX_FILE_BYTES, type ExtensionFrame } from "../src/protocol.ts";

async function waitFor(predicate: () => boolean, message: string): Promise<void> {
  const deadline = Date.now() + 2000;
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error(message);
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
}

interface Fixture {
  dir: string;
  ctx: PiContextLike;
  entries: PiEntryLike[];
  frames: ExtensionFrame[];
  service: FileService;
  tool: ShareFileTool;
  cleanup(): Promise<void>;
}

async function fixture(): Promise<Fixture> {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-files-test-"));
  const entries: PiEntryLike[] = [];
  const frames: ExtensionFrame[] = [];
  const ctx: PiContextLike = {
    cwd: dir,
    sessionManager: {
      getSessionId: () => "s",
      getBranch: () => entries,
    },
  };
  let tool: ShareFileTool | undefined;
  const service = registerFileSharing({
    registerTool: (definition) => { tool = definition; },
  }, () => ctx, (frame) => { frames.push(frame); });
  return {
    dir,
    ctx,
    entries,
    frames,
    service,
    tool: tool!,
    cleanup: async () => {
      await service.close();
      await rm(dir, { recursive: true, force: true });
    },
  };
}

async function share(f: Fixture, id: string, path: string, title?: string): Promise<SharedFileDetails> {
  const result = await f.tool.execute(id, { path, ...(title === undefined ? {} : { title }) }, undefined, undefined, f.ctx);
  f.entries.push({
    type: "message",
    message: {
      role: "toolResult",
      toolCallId: id,
      toolName: "share_file",
      isError: false,
      details: result.details,
      content: result.content,
    },
  });
  return result.details.file;
}

async function openFile(f: Fixture, requestId: string, fileId: string): Promise<Extract<ExtensionFrame, { op: "fileMeta" | "fileError" }>> {
  f.service.handleFrame({ op: "fileOpen", sessionId: "s", requestId, fileId });
  await waitFor(() => f.frames.some((frame) =>
    (frame.op === "fileMeta" || frame.op === "fileError") && frame.requestId === requestId
  ), "fileOpen did not produce a reply");
  return f.frames.find((frame) =>
    (frame.op === "fileMeta" || frame.op === "fileError") && frame.requestId === requestId
  ) as Extract<ExtensionFrame, { op: "fileMeta" | "fileError" }>;
}

async function next(f: Fixture, requestId: string): Promise<void> {
  const before = f.frames.length;
  f.service.handleFrame({ op: "fileNext", sessionId: "s", requestId });
  await waitFor(() => f.frames.length > before, "fileNext did not produce a reply");
}

test("share_file records metadata and a streaming digest without contents", async () => {
  const f = await fixture();
  try {
    const path = join(f.dir, "report.md");
    await writeFile(path, "hello\n");
    const file = await share(f, "call-1", path, "A report");
    assert.equal(file.path, path);
    assert.equal(file.name, "report.md");
    assert.equal(file.title, "A report");
    assert.equal(file.mimeType, "text/markdown");
    assert.equal(file.size, 6);
    assert.equal(file.sha256, createHash("sha256").update("hello\n").digest("hex"));
    const result = await f.tool.execute("other", { path }, undefined, undefined, f.ctx);
    assert.equal(result.content.length, 1);
    assert.equal(result.content[0].type, "text");
    assert.equal(result.content[0].text.includes("\n"), false);
    assert.equal(JSON.stringify(result).includes("aGVsbG8"), false);
  } finally {
    await f.cleanup();
  }
});

test("share_file resolves relative paths against the session cwd", async () => {
  const f = await fixture();
  try {
    await mkdir(join(f.dir, "docs"));
    await writeFile(join(f.dir, "docs", "a.txt"), "a");
    const file = await share(f, "call-1", "docs/a.txt");
    assert.equal(file.path, join(f.dir, "docs", "a.txt"));
  } finally {
    await f.cleanup();
  }
});

test("share_file rejects directories, missing files, and files over 50 MiB", async () => {
  const f = await fixture();
  try {
    await assert.rejects(f.tool.execute("dir", { path: f.dir }, undefined, undefined, f.ctx), /not a regular file/);
    await assert.rejects(f.tool.execute("missing", { path: "absent" }, undefined, undefined, f.ctx), /does not exist/);
    const large = join(f.dir, "large.bin");
    await writeFile(large, "x");
    await truncate(large, MAX_FILE_BYTES + 1);
    await assert.rejects(f.tool.execute("large", { path: large }, undefined, undefined, f.ctx), /50 MiB/);
  } finally {
    await f.cleanup();
  }
});

test("share_file opening a FIFO does not hang", async () => {
  const f = await fixture();
  try {
    const fifo = join(f.dir, "pipe");
    const made = spawnSync("mkfifo", [fifo], { encoding: "utf8" });
    assert.equal(made.status, 0, made.stderr);
    await Promise.race([
      assert.rejects(f.tool.execute("fifo", { path: fifo }, undefined, undefined, f.ctx), /not a regular file/),
      new Promise<never>((_resolve, reject) => setTimeout(() => reject(new Error("FIFO open hung")), 500)),
    ]);
  } finally {
    await f.cleanup();
  }
});

test("reads require a successful share_file result for that exact tool and id", async () => {
  const f = await fixture();
  try {
    const path = join(f.dir, "a.txt");
    await writeFile(path, "a");
    const file = await share(f, "call-1", path);
    const missing = await openFile(f, "r-unknown", "unknown");
    assert.equal(missing.op, "fileError");
    if (missing.op === "fileError") assert.equal(missing.code, "not_found");

    f.entries.push({ type: "message", message: {
      role: "toolResult", toolCallId: "other-tool", toolName: "read", isError: false, details: { file },
    } });
    const other = await openFile(f, "r-other", "other-tool");
    assert.equal(other.op, "fileError");

    f.entries.push({ type: "message", message: {
      role: "toolResult", toolCallId: "errored", toolName: "share_file", isError: true, details: { file },
    } });
    const errored = await openFile(f, "r-errored", "errored");
    assert.equal(errored.op, "fileError");
  } finally {
    await f.cleanup();
  }
});

test("serving streams chunks and flags a file changed since sharing", async () => {
  const f = await fixture();
  try {
    const path = join(f.dir, "a.bin");
    await writeFile(path, "before");
    await share(f, "call-1", path);
    await writeFile(path, "after and longer");
    const meta = await openFile(f, "r1", "call-1");
    assert.equal(meta.op, "fileMeta");
    if (meta.op !== "fileMeta") return;
    assert.equal(meta.changed, true);
    assert.equal(meta.size, 16);
    await next(f, "r1");
    const data = f.frames.find((frame) => frame.op === "fileChunk");
    assert.equal(data?.op, "fileChunk");
    if (data?.op === "fileChunk") assert.equal(Buffer.from(data.data, "base64").toString(), "after and longer");
    await next(f, "r1");
    assert.equal(f.frames.at(-1)?.op, "fileEnd");
  } finally {
    await f.cleanup();
  }
});

test("a file deleted after sharing reports gone", async () => {
  const f = await fixture();
  try {
    const path = join(f.dir, "a.txt");
    await writeFile(path, "a");
    await share(f, "call-1", path);
    await unlink(path);
    const reply = await openFile(f, "r1", "call-1");
    assert.equal(reply.op, "fileError");
    if (reply.op === "fileError") assert.equal(reply.code, "gone");
  } finally {
    await f.cleanup();
  }
});

test("fileClose closes the active handle and later pulls do nothing", async () => {
  const f = await fixture();
  let closed = false;
  let service: FileService | undefined;
  try {
    const path = join(f.dir, "a.bin");
    await writeFile(path, "a");
    const details = await share(f, "call-1", path);
    const frames: ExtensionFrame[] = [];
    const opener = async (file: string, flags: number): Promise<FileHandle> => {
      const handle = await open(file, flags);
      const close = handle.close.bind(handle);
      handle.close = async () => {
        closed = true;
        await close();
      };
      return handle;
    };
    service = new FileService(() => f.ctx, (frame) => { frames.push(frame); }, opener);
    service.handleFrame({ op: "fileOpen", sessionId: "s", requestId: "r1", fileId: "call-1" });
    await waitFor(() => frames.some((frame) => frame.op === "fileMeta"), "metadata was not sent");
    assert.equal(details.size, 1);
    service.handleFrame({ op: "fileClose", sessionId: "s", requestId: "r1" });
    await waitFor(() => closed, "fileClose did not close the file handle");
    service.handleFrame({ op: "fileNext", sessionId: "s", requestId: "r1" });
    await new Promise((resolve) => setTimeout(resolve, 20));
    assert.equal(frames.filter((frame) => frame.op === "fileChunk" || frame.op === "fileEnd").length, 0);
  } finally {
    await service?.close();
    await f.cleanup();
  }
});

test("a fresh service serves from session entries alone", async () => {
  const f = await fixture();
  let service: FileService | undefined;
  try {
    const path = join(f.dir, "persisted.txt");
    await writeFile(path, "persisted");
    const details: SharedFileDetails = {
      path,
      name: "persisted.txt",
      mimeType: "text/plain",
      size: 9,
      sha256: createHash("sha256").update("persisted").digest("hex"),
    };
    f.entries.push({ type: "message", message: {
      role: "toolResult", toolCallId: "old-call", toolName: "share_file", isError: false, details: { file: details },
    } });
    const frames: ExtensionFrame[] = [];
    service = new FileService(() => f.ctx, (frame) => { frames.push(frame); });
    service.handleFrame({ op: "fileOpen", sessionId: "s", requestId: "r1", fileId: "old-call" });
    await waitFor(() => frames.some((frame) => frame.op === "fileMeta"), "persisted result was not served");
    const meta = frames[0];
    assert.equal(meta.op, "fileMeta");
    if (meta.op === "fileMeta") assert.equal(meta.changed, false);
  } finally {
    await service?.close();
    await f.cleanup();
  }
});

test("share_file expands ~ to the home directory", async () => {
  const f = await fixture();
  const home = process.env.HOME;
  try {
    process.env.HOME = f.dir;
    await writeFile(join(f.dir, "home.txt"), "home");
    assert.equal((await share(f, "home", "~/home.txt")).path, join(f.dir, "home.txt"));
  } finally {
    process.env.HOME = home;
    await f.cleanup();
  }
});

test("a file shared with an overlong title can still be opened", async () => {
  const f = await fixture();
  try {
    await writeFile(join(f.dir, "a.txt"), "a");
    await share(f, "long", "a.txt", "x".repeat(5000));
    assert.equal((await openFile(f, "r", "long")).op, "fileMeta");
  } finally {
    await f.cleanup();
  }
});

test("a request for a session this pi no longer runs is answered, not ignored", async () => {
  const f = await fixture();
  try {
    await writeFile(join(f.dir, "a.txt"), "a");
    await share(f, "a", "a.txt");
    f.service.handleFrame({ op: "fileOpen", sessionId: "previous", requestId: "r", fileId: "a" });
    await waitFor(() => f.frames.length > 0, "no reply");
    const [reply] = f.frames;
    assert.ok(reply.op === "fileError" && reply.code === "not_found" && reply.sessionId === "previous");
  } finally {
    await f.cleanup();
  }
});

test("a file whose parent became a file is gone", async () => {
  const f = await fixture();
  try {
    await mkdir(join(f.dir, "d"));
    await writeFile(join(f.dir, "d", "a.txt"), "a");
    await share(f, "a", "d/a.txt");
    await rm(join(f.dir, "d"), { recursive: true });
    await writeFile(join(f.dir, "d"), "now a file");
    const reply = await openFile(f, "r", "a");
    assert.ok(reply.op === "fileError" && reply.code === "gone");
  } finally {
    await f.cleanup();
  }
});

for (const [change, rewrite] of [
  ["rewritten at the same size", (path: string) => writeFile(path, Buffer.alloc(600_000, 2), { flag: "r+" })],
  ["truncated", (path: string) => truncate(path, 300_000)],
] as const) {
  test(`a file ${change} during a transfer never completes`, async () => {
    const f = await fixture();
    try {
      const path = join(f.dir, "a.bin");
      await writeFile(path, Buffer.alloc(600_000, 1));
      await share(f, "a", "a.bin");
      await openFile(f, "r", "a");
      await next(f, "r");
      await rewrite(path);
      while (!f.frames.some((frame) => frame.op === "fileEnd" || frame.op === "fileError")) await next(f, "r");
      const last = f.frames.at(-1);
      assert.ok(last?.op === "fileError" && last.code === "failed");
    } finally {
      await f.cleanup();
    }
  });
}
