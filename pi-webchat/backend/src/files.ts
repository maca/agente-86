import { createHash, type Hash } from "node:crypto";
import { constants } from "node:fs";
import { open, type FileHandle } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, extname, isAbsolute, join, resolve } from "node:path";
import {
  MAX_FILE_BYTES,
  MAX_FILE_CHUNK_BYTES,
  type ExtensionFrame,
  type FileErrorCode,
} from "./protocol.ts";
import type { FrameWriter, PiContextLike, PiEntryLike } from "./extension-core.ts";

const MAX_TITLE_CHARS = 1024;

export interface SharedFileDetails {
  path: string;
  name: string;
  title?: string;
  mimeType: string;
  size: number;
  sha256: string;
}

export interface ShareFileParams {
  path: string;
  title?: string;
}

export interface ShareFileTool {
  name: "share_file";
  label: string;
  description: string;
  parameters: Record<string, unknown>;
  execute(
    toolCallId: string,
    params: ShareFileParams,
    signal: AbortSignal | undefined,
    onUpdate: unknown,
    ctx: { cwd?: string },
  ): Promise<{
    content: [{ type: "text"; text: string }];
    details: { file: SharedFileDetails };
  }>;
}

export interface FilePiLike {
  registerTool(tool: ShareFileTool): void;
}

interface Transfer {
  sessionId: string;
  requestId: string;
  record: SharedFileDetails;
  handle?: FileHandle;
  size: number;
  sha256: string;
  sent: Hash;
  offset: number;
  cancelled: boolean;
  reading: boolean;
  ready: Promise<void>;
}

class FileFailure extends Error {
  readonly code: FileErrorCode;

  constructor(code: FileErrorCode, message: string) {
    super(message);
    this.code = code;
  }
}

const mimeTypes: Record<string, string> = {
  ".css": "text/css",
  ".csv": "text/csv",
  ".gif": "image/gif",
  ".gz": "application/gzip",
  ".htm": "text/html",
  ".html": "text/html",
  ".jpeg": "image/jpeg",
  ".jpg": "image/jpeg",
  ".js": "text/javascript",
  ".json": "application/json",
  ".md": "text/markdown",
  ".mp3": "audio/mpeg",
  ".mp4": "video/mp4",
  ".pdf": "application/pdf",
  ".png": "image/png",
  ".svg": "image/svg+xml",
  ".ts": "text/typescript",
  ".txt": "text/plain",
  ".wasm": "application/wasm",
  ".webm": "video/webm",
  ".xml": "application/xml",
  ".zip": "application/zip",
};

function record(value: unknown): Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};
}

function validSharedFile(value: unknown): SharedFileDetails | undefined {
  const file = record(value);
  const path = file.path;
  const name = file.name;
  const title = file.title;
  const mimeType = file.mimeType;
  const size = file.size;
  const sha256 = file.sha256;
  if (typeof path !== "string" || !isAbsolute(path) || path.length > 4096) return undefined;
  if (typeof name !== "string" || name.length === 0 || name.length > 1024) return undefined;
  if (title !== undefined && (typeof title !== "string" || title.length > MAX_TITLE_CHARS)) return undefined;
  if (typeof mimeType !== "string" || mimeType.length === 0 || mimeType.length > 255) return undefined;
  if (typeof size !== "number" || !Number.isSafeInteger(size) || size < 0 || size > MAX_FILE_BYTES) return undefined;
  if (typeof sha256 !== "string" || !/^[0-9a-f]{64}$/.test(sha256)) return undefined;
  return {
    path,
    name,
    ...(title === undefined ? {} : { title }),
    mimeType,
    size,
    sha256,
  };
}

/** Only a successful result on the live branch authorizes a read. */
export function sharedFileFor(entries: readonly PiEntryLike[] | undefined, fileId: string): SharedFileDetails | undefined {
  for (let index = (entries?.length ?? 0) - 1; index >= 0; index -= 1) {
    const entry = entries![index];
    if (entry.type !== "message") continue;
    const message = record(entry.message);
    if (message.role !== "toolResult" || message.toolCallId !== fileId || message.toolName !== "share_file") continue;
    if (message.isError !== false) return undefined;
    return validSharedFile(record(message.details).file);
  }
  return undefined;
}

async function checkedStats(handle: FileHandle): Promise<{ size: number }> {
  const stats = await handle.stat();
  if (!stats.isFile()) throw new FileFailure("not_a_file", "The shared path is not a regular file");
  if (stats.size > MAX_FILE_BYTES) throw new FileFailure("too_large", "The file exceeds the 50 MiB limit");
  return { size: stats.size };
}

async function hashFile(handle: FileHandle): Promise<string> {
  const hash = createHash("sha256");
  const buffer = Buffer.allocUnsafe(MAX_FILE_CHUNK_BYTES);
  let offset = 0;
  while (true) {
    const { bytesRead } = await handle.read(buffer, 0, buffer.length, offset);
    if (bytesRead === 0) break;
    offset += bytesRead;
    if (offset > MAX_FILE_BYTES) throw new FileFailure("too_large", "The file exceeds the 50 MiB limit");
    hash.update(buffer.subarray(0, bytesRead));
  }
  return hash.digest("hex");
}

function resolvePath(path: string, cwd: string): string {
  if (path === "~") return homedir();
  return path.startsWith("~/") ? join(homedir(), path.slice(2)) : resolve(cwd, path);
}

async function openExisting(
  path: string,
  opener: (path: string, flags: number) => Promise<FileHandle>,
): Promise<FileHandle> {
  try {
    return await opener(path, constants.O_RDONLY | constants.O_NONBLOCK);
  } catch (error) {
    const code = (error as NodeJS.ErrnoException).code;
    if (code === "ENOENT" || code === "ENOTDIR") throw new FileFailure("gone", "The file does not exist");
    throw error;
  }
}

function failure(error: unknown): { code: FileErrorCode; message: string } {
  if (error instanceof FileFailure) return { code: error.code, message: error.message };
  return { code: "failed", message: error instanceof Error ? error.message : String(error) };
}

export class FileService {
  private readonly transfers = new Map<string, Transfer>();
  private readonly context: () => PiContextLike | undefined;
  private readonly write: FrameWriter;
  private readonly openFile: (path: string, flags: number) => Promise<FileHandle>;

  constructor(
    context: () => PiContextLike | undefined,
    write: FrameWriter,
    openFile: (path: string, flags: number) => Promise<FileHandle> = open,
  ) {
    this.context = context;
    this.write = write;
    this.openFile = openFile;
  }

  async share(params: ShareFileParams, cwd: string | undefined): Promise<{
    content: [{ type: "text"; text: string }];
    details: { file: SharedFileDetails };
  }> {
    const path = resolvePath(params.path, cwd ?? process.cwd());
    let handle: FileHandle | undefined;
    try {
      handle = await openExisting(path, this.openFile);
      const { size } = await checkedStats(handle);
      const sha256 = await hashFile(handle);
      const name = basename(path);
      const file: SharedFileDetails = {
        path,
        name,
        ...(params.title === undefined ? {} : { title: params.title.slice(0, MAX_TITLE_CHARS) }),
        mimeType: mimeTypes[extname(name).toLowerCase()] ?? "application/octet-stream",
        size,
        sha256,
      };
      return {
        content: [{ type: "text", text: `Offered ${name} to the user in the web chat for viewing or download.` }],
        details: { file },
      };
    } catch (error) {
      const problem = failure(error);
      throw new Error(`share_file: ${problem.message}`);
    } finally {
      await handle?.close();
    }
  }

  handleFrame(frame: ExtensionFrame): void {
    if (frame.op !== "fileOpen" && frame.op !== "fileNext" && frame.op !== "fileClose") return;
    if (frame.op === "fileClose") {
      const transfer = this.transfers.get(frame.requestId);
      if (transfer?.sessionId === frame.sessionId) void this.closeTransfer(transfer);
    } else if (frame.op === "fileOpen") {
      void this.open(frame.sessionId, frame.requestId, frame.fileId);
    } else {
      void this.next(frame.sessionId, frame.requestId);
    }
  }

  private async open(sessionId: string, requestId: string, fileId: string): Promise<void> {
    const previous = this.transfers.get(requestId);
    if (previous) await this.closeTransfer(previous);
    const manager = this.context()?.sessionManager;
    const record = manager?.getSessionId?.() === sessionId ? sharedFileFor(manager.getBranch?.(), fileId) : undefined;
    if (!record) {
      await Promise.resolve(this.write({
        op: "fileError",
        sessionId,
        requestId,
        code: "not_found",
        message: "No successful share_file result has this id on the current branch",
      })).catch(() => {});
      return;
    }
    const transfer: Transfer = {
      sessionId,
      requestId,
      record,
      size: 0,
      sha256: "",
      sent: createHash("sha256"),
      offset: 0,
      cancelled: false,
      reading: false,
      ready: Promise.resolve(),
    };
    this.transfers.set(requestId, transfer);
    transfer.ready = this.prepare(transfer);
    await transfer.ready;
  }

  private async prepare(transfer: Transfer): Promise<void> {
    try {
      const handle = await openExisting(transfer.record.path, this.openFile);
      if (this.transfers.get(transfer.requestId) !== transfer) {
        await handle.close();
        return;
      }
      transfer.handle = handle;
      const { size } = await checkedStats(handle);
      const sha256 = await hashFile(handle);
      if (this.transfers.get(transfer.requestId) !== transfer || transfer.cancelled) return;
      transfer.size = size;
      transfer.sha256 = sha256;
      await this.write({
        op: "fileMeta",
        sessionId: transfer.sessionId,
        requestId: transfer.requestId,
        name: transfer.record.name,
        mimeType: transfer.record.mimeType,
        size,
        changed: sha256 !== transfer.record.sha256,
      });
    } catch (error) {
      await this.fail(transfer, failure(error));
    }
  }

  private async next(sessionId: string, requestId: string): Promise<void> {
    const transfer = this.transfers.get(requestId);
    if (!transfer || transfer.sessionId !== sessionId || transfer.reading || transfer.cancelled) return;
    transfer.reading = true;
    try {
      await transfer.ready;
      if (this.transfers.get(requestId) !== transfer || transfer.cancelled || !transfer.handle) return;
      const remaining = transfer.size - transfer.offset;
      if (remaining <= 0) {
        if (transfer.sent.digest("hex") !== transfer.sha256) {
          throw new FileFailure("failed", "The file changed while it was being read");
        }
        await this.write({ op: "fileEnd", sessionId, requestId });
        await this.closeTransfer(transfer);
        return;
      }
      const buffer = Buffer.allocUnsafe(Math.min(MAX_FILE_CHUNK_BYTES, remaining));
      const { bytesRead } = await transfer.handle.read(buffer, 0, buffer.length, transfer.offset);
      if (this.transfers.get(requestId) !== transfer || transfer.cancelled) return;
      transfer.offset += bytesRead;
      if (bytesRead === 0) throw new FileFailure("failed", "The file changed while it was being read");
      const part = buffer.subarray(0, bytesRead);
      transfer.sent.update(part);
      await this.write({ op: "fileChunk", sessionId, requestId, data: part.toString("base64") });
    } catch (error) {
      await this.fail(transfer, failure(error));
    } finally {
      transfer.reading = false;
    }
  }

  private async fail(transfer: Transfer, problem: { code: FileErrorCode; message: string }): Promise<void> {
    const current = this.transfers.get(transfer.requestId) === transfer && !transfer.cancelled;
    await this.closeTransfer(transfer);
    if (!current) return;
    await Promise.resolve(this.write({
      op: "fileError",
      sessionId: transfer.sessionId,
      requestId: transfer.requestId,
      code: problem.code,
      message: problem.message,
    })).catch(() => {});
  }

  private async closeTransfer(transfer: Transfer): Promise<void> {
    if (this.transfers.get(transfer.requestId) === transfer) this.transfers.delete(transfer.requestId);
    transfer.cancelled = true;
    const handle = transfer.handle;
    transfer.handle = undefined;
    if (handle) await handle.close().catch(() => {});
  }

  async close(): Promise<void> {
    await Promise.all([...this.transfers.values()].map((transfer) => this.closeTransfer(transfer)));
  }
}

export function registerFileSharing(
  pi: FilePiLike,
  context: () => PiContextLike | undefined,
  write: FrameWriter,
): FileService {
  const service = new FileService(context, write);
  pi.registerTool({
    name: "share_file",
    label: "Share file",
    description: "Offer a file to the user in the web chat to view or download. The file must stay in place because it is read when opened.",
    parameters: {
      type: "object",
      properties: {
        path: { type: "string", minLength: 1, description: "File path, relative to the session cwd unless absolute" },
        title: { type: "string", minLength: 1, maxLength: MAX_TITLE_CHARS, description: "Optional display title" },
      },
      required: ["path"],
      additionalProperties: false,
    },
    execute: (_toolCallId, params, _signal, _onUpdate, ctx) => service.share(params, ctx.cwd),
  });
  return service;
}
