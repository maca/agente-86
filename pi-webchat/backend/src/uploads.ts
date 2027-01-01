import { createHash, randomUUID } from "node:crypto";
import { lstat, mkdir, open, readdir, realpath, rename, rm, rmdir } from "node:fs/promises";
import { join } from "node:path";
import { MAX_FILE_BYTES } from "./protocol.ts";

// Agent sandboxes are denied writes here (sandbox/seatbelt-sandbox.nix): the
// daemon is unsandboxed and would follow a symlink planted in this tree.
export const DEFAULT_UPLOAD_DIR = "/tmp/pi-webchat-uploads";
export const DEFAULT_UPLOAD_TTL_MS = 7 * 24 * 60 * 60_000;
const MAX_NAME_BYTES = 180;

export class UploadError extends Error {
  readonly status: number;

  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

/** A single path component that is safe to quote in a prompt. */
export function uploadName(value: string): string {
  const base = value.split(/[\\/]/).pop() ?? "";
  let name = base.normalize("NFC").replace(/[\p{C}\p{Zl}\p{Zp}`]/gu, "_").trim();
  while (Buffer.byteLength(name) > MAX_NAME_BYTES) name = [...name].slice(1).join("");
  return name === "" ? "file" : name;
}

async function privateDirectory(path: string): Promise<void> {
  await mkdir(path, { mode: 0o700 }).catch((error: NodeJS.ErrnoException) => {
    if (error.code !== "EEXIST") throw error;
  });
  const info = await lstat(path);
  if (!info.isDirectory() || info.uid !== process.getuid?.() || (info.mode & 0o077) !== 0) {
    throw new Error(`upload directory ${path} is not a private directory`);
  }
}

export class UploadStore {
  private readonly root: string;
  private readonly ttlMs: number;
  private readonly maxBytes: number;

  constructor(options: { root?: string; ttlMs?: number; maxBytes?: number } = {}) {
    this.root = options.root ?? DEFAULT_UPLOAD_DIR;
    this.ttlMs = options.ttlMs ?? DEFAULT_UPLOAD_TTL_MS;
    this.maxBytes = options.maxBytes ?? MAX_FILE_BYTES;
  }

  /** The session's directory with symlinks resolved, as sandbox rules need it. */
  async directory(sessionId: string): Promise<string> {
    const path = this.sessionPath(sessionId);
    await privateDirectory(this.root);
    await privateDirectory(path);
    return realpath(path);
  }

  async save(sessionId: string, name: string, content: AsyncIterable<Uint8Array>): Promise<string> {
    const directory = await this.directory(sessionId);
    const partial = join(directory, `.${randomUUID()}.part`);
    const hash = createHash("sha256");
    let size = 0;
    try {
      const file = await open(partial, "wx", 0o600);
      try {
        for await (const chunk of content) {
          size += chunk.length;
          if (size > this.maxBytes) throw new UploadError(413, "file is too large");
          hash.update(chunk);
          await file.writeFile(chunk);
        }
      } finally {
        await file.close();
      }
      const path = join(directory, `${hash.digest("hex").slice(0, 12)}-${uploadName(name)}`);
      await rename(partial, path);
      return path;
    } catch (error) {
      await rm(partial, { force: true });
      throw error;
    }
  }

  async remove(sessionId: string): Promise<void> {
    await rm(this.sessionPath(sessionId), { recursive: true, force: true });
  }

  /** Delete files older than the time to live and the directories they leave empty. */
  async prune(now = Date.now()): Promise<void> {
    const exists = await lstat(this.root).then(() => true, () => false);
    if (!exists) return;
    await privateDirectory(this.root);
    for (const session of await readdir(this.root, { withFileTypes: true })) {
      if (!session.isDirectory()) continue;
      const directory = join(this.root, session.name);
      const before = (await lstat(directory)).mtimeMs;
      for (const name of await readdir(directory)) {
        const path = join(directory, name);
        const info = await lstat(path).catch(() => undefined);
        if (info && !info.isDirectory() && now - info.mtimeMs > this.ttlMs) await rm(path, { force: true });
      }
      if (now - before > this.ttlMs) await rmdir(directory).catch(() => {});
    }
  }

  private sessionPath(sessionId: string): string {
    if (!/^[A-Za-z0-9_-]{1,128}$/.test(sessionId)) throw new UploadError(400, "invalid session id");
    return join(this.root, sessionId);
  }
}
