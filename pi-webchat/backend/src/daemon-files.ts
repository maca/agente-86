import { randomBytes } from "node:crypto";
import type { ServerResponse } from "node:http";
import type { Socket } from "node:net";
import {
  encodeExtensionFrame,
  MAX_FILE_BYTES,
  MAX_FILE_CHUNK_BYTES,
  type FileErrorCode,
  type FileReplyFrame,
} from "./protocol.ts";

const MAX_ENCODED_CHUNK = 4 * Math.ceil(MAX_FILE_CHUNK_BYTES / 3);
const DEFAULT_FILE_TIMEOUT_MS = 15_000;
const DEFAULT_STALL_MS = 60_000;
const DEFAULT_MAX_TRANSFERS = 8;

interface Transfer {
  requestId: string;
  sessionId: string;
  socket: Socket;
  response: ServerResponse;
  token?: string;
  stage: "open" | "body";
  waiting: boolean;
  declaredSize: number;
  received: number;
  timer?: ReturnType<typeof setTimeout>;
  drain?: () => void;
}

export interface FileTransfersOptions {
  timeoutMs?: number;
  /** Time a browser may leave a chunk unread before it loses its transfer slot. */
  stallMs?: number;
  maxConcurrent?: number;
}

function errorJson(response: ServerResponse, status: number, message: string): void {
  if (response.headersSent || response.destroyed || response.writableEnded) return;
  const body = JSON.stringify({ ok: false, error: message });
  response.writeHead(status, {
    "content-type": "application/json; charset=utf-8",
    "content-length": Buffer.byteLength(body),
    "cache-control": "no-store",
    "referrer-policy": "no-referrer",
  });
  response.end(body);
}

function encodedFilename(name: string): string {
  const wellFormed = Array.from(Buffer.from(name, "utf8").toString("utf8")).slice(0, 256).join("");
  return encodeURIComponent(wellFormed).replace(/['()*]/g, (character) => `%${character.charCodeAt(0).toString(16).toUpperCase()}`);
}

function disposition(name: string): string {
  const ascii = name.replace(/[^A-Za-z0-9._ -]/g, "_").slice(0, 150);
  const fallback = ascii.length === 0 || /^\.+$/.test(ascii) ? "download" : ascii;
  return `attachment; filename="${fallback}"; filename*=UTF-8''${encodedFilename(name)}`;
}

function chunk(data: string): Buffer | undefined {
  if (data.length === 0 || data.length > MAX_ENCODED_CHUNK || data.length % 4 !== 0) return undefined;
  if (!/^[A-Za-z0-9+/]*={0,2}$/.test(data)) return undefined;
  const buffer = Buffer.from(data, "base64");
  if (buffer.length === 0 || buffer.length > MAX_FILE_CHUNK_BYTES || buffer.toString("base64") !== data) return undefined;
  return buffer;
}

const errorStatuses: Record<FileErrorCode, number> = {
  not_found: 404,
  gone: 410,
  too_large: 413,
  not_a_file: 415,
  failed: 502,
};

const errorMessages: Record<FileErrorCode, string> = {
  not_found: "file not found",
  gone: "file is no longer available",
  too_large: "file exceeds the 50 MiB limit",
  not_a_file: "shared path is not a regular file",
  failed: "extension could not read the file",
};

export class FileTransfers {
  private readonly transfers = new Map<string, Transfer>();
  private readonly timeoutMs: number;
  private readonly stallMs: number;
  private readonly maxConcurrent: number;

  constructor(options: FileTransfersOptions = {}) {
    this.timeoutMs = options.timeoutMs ?? DEFAULT_FILE_TIMEOUT_MS;
    this.stallMs = options.stallMs ?? DEFAULT_STALL_MS;
    this.maxConcurrent = options.maxConcurrent ?? DEFAULT_MAX_TRANSFERS;
  }

  get size(): number {
    return this.transfers.size;
  }

  start(
    response: ServerResponse,
    sessionId: string,
    fileId: string,
    socket: Socket,
    token: string | undefined,
  ): void {
    if (this.transfers.size >= this.maxConcurrent) {
      errorJson(response, 429, "too many concurrent file transfers");
      return;
    }
    let requestId = randomBytes(16).toString("hex");
    while (this.transfers.has(requestId)) requestId = randomBytes(16).toString("hex");
    const transfer: Transfer = {
      requestId,
      sessionId,
      socket,
      response,
      token,
      stage: "open",
      waiting: false,
      declaredSize: 0,
      received: 0,
    };
    this.transfers.set(requestId, transfer);
    response.on("close", () => {
      if (this.transfers.get(requestId) === transfer) this.abort(transfer, 499, "browser disconnected");
    });
    this.arm(transfer, this.timeoutMs);
    try {
      socket.write(encodeExtensionFrame({ op: "fileOpen", sessionId, requestId, fileId }), (error) => {
        if (error && this.transfers.get(requestId) === transfer) this.abort(transfer, 503, "session extension is not connected");
      });
    } catch {
      this.abort(transfer, 503, "session extension is not connected");
    }
  }

  rejectMalformed(socket: Socket, line: string): void {
    let value: unknown;
    try {
      value = JSON.parse(line);
    } catch {
      return;
    }
    if (value === null || typeof value !== "object" || Array.isArray(value)) return;
    const frame = value as Record<string, unknown>;
    if (frame.op !== "fileMeta" && frame.op !== "fileChunk" && frame.op !== "fileEnd" && frame.op !== "fileError") return;
    if (typeof frame.requestId !== "string" || typeof frame.sessionId !== "string") return;
    const transfer = this.transfers.get(frame.requestId);
    if (transfer?.socket === socket && transfer.sessionId === frame.sessionId) {
      this.abort(transfer, 502, "invalid file reply");
    }
  }

  handle(socket: Socket, frame: FileReplyFrame): void {
    const transfer = this.transfers.get(frame.requestId);
    if (!transfer || transfer.socket !== socket || transfer.sessionId !== frame.sessionId) return;
    if (frame.op === "fileError") {
      if (frame.message.length > 2048) {
        this.abort(transfer, 502, "invalid file reply");
        return;
      }
      this.abort(transfer, errorStatuses[frame.code], errorMessages[frame.code], false);
      return;
    }
    if (frame.op === "fileMeta") {
      this.metadata(transfer, frame);
      return;
    }
    if (transfer.stage !== "body" || !transfer.waiting) {
      this.abort(transfer, 502, "invalid file reply");
      return;
    }
    this.clearTimer(transfer);
    transfer.waiting = false;
    if (frame.op === "fileEnd") {
      if (transfer.received !== transfer.declaredSize) {
        this.abort(transfer, 502, "file ended at an unexpected size");
        return;
      }
      this.cleanup(transfer);
      transfer.response.end();
      return;
    }
    const buffer = chunk(frame.data);
    if (!buffer || transfer.received + buffer.length > transfer.declaredSize || transfer.received + buffer.length > MAX_FILE_BYTES) {
      this.abort(transfer, 502, "invalid or oversized file chunk");
      return;
    }
    transfer.received += buffer.length;
    try {
      if (transfer.response.write(buffer)) {
        this.next(transfer);
      } else {
        const drain = () => {
          transfer.drain = undefined;
          if (this.transfers.get(transfer.requestId) === transfer) this.next(transfer);
        };
        transfer.drain = drain;
        this.arm(transfer, this.stallMs);
        transfer.response.once("drain", drain);
      }
    } catch {
      this.abort(transfer, 502, "file response failed");
    }
  }

  private metadata(transfer: Transfer, frame: Extract<FileReplyFrame, { op: "fileMeta" }>): void {
    if (transfer.stage !== "open" || frame.name.length === 0 || frame.name.length > 1024 || frame.mimeType.length === 0 || frame.mimeType.length > 255) {
      this.abort(transfer, 502, "invalid file metadata");
      return;
    }
    if (frame.size > MAX_FILE_BYTES) {
      this.abort(transfer, 413, errorMessages.too_large);
      return;
    }
    this.clearTimer(transfer);
    transfer.stage = "body";
    transfer.declaredSize = frame.size;
    transfer.response.writeHead(200, {
      "content-type": "application/octet-stream",
      "content-length": String(frame.size),
      "content-disposition": disposition(frame.name),
      "x-content-type-options": "nosniff",
      "content-security-policy": "sandbox; default-src 'none'",
      "cache-control": "no-store",
      "referrer-policy": "no-referrer",
      "x-file-changed": frame.changed ? "true" : "false",
    });
    transfer.response.flushHeaders();
    this.next(transfer);
  }

  private next(transfer: Transfer): void {
    if (this.transfers.get(transfer.requestId) !== transfer || transfer.waiting || transfer.stage !== "body") return;
    transfer.waiting = true;
    this.arm(transfer, this.timeoutMs);
    try {
      transfer.socket.write(encodeExtensionFrame({ op: "fileNext", sessionId: transfer.sessionId, requestId: transfer.requestId }), (error) => {
        if (error && this.transfers.get(transfer.requestId) === transfer) this.abort(transfer, 503, "session extension is not connected");
      });
    } catch {
      this.abort(transfer, 503, "session extension is not connected");
    }
  }

  private arm(transfer: Transfer, ms: number): void {
    this.clearTimer(transfer);
    transfer.timer = setTimeout(() => this.abort(transfer, 504, "file transfer timed out"), ms);
    transfer.timer.unref();
  }

  private clearTimer(transfer: Transfer): void {
    if (transfer.timer) clearTimeout(transfer.timer);
    transfer.timer = undefined;
  }

  private cleanup(transfer: Transfer): void {
    if (this.transfers.get(transfer.requestId) === transfer) this.transfers.delete(transfer.requestId);
    this.clearTimer(transfer);
    if (transfer.drain) {
      transfer.response.off("drain", transfer.drain);
      transfer.drain = undefined;
    }
  }

  private abort(transfer: Transfer, status: number, message: string, notify = true): void {
    this.cleanup(transfer);
    if (notify && !transfer.socket.destroyed && transfer.socket.writable) {
      try {
        transfer.socket.write(encodeExtensionFrame({ op: "fileClose", sessionId: transfer.sessionId, requestId: transfer.requestId }));
      } catch {
        // The extension close path also releases its handle.
      }
    }
    if (transfer.response.headersSent) {
      if (!transfer.response.writableEnded) transfer.response.destroy();
    } else if (status !== 499) {
      errorJson(transfer.response, status, message);
    } else if (!transfer.response.writableEnded) {
      transfer.response.destroy();
    }
  }

  closeSocket(socket: Socket): void {
    for (const transfer of [...this.transfers.values()]) {
      if (transfer.socket === socket) this.abort(transfer, 503, "session extension disconnected", false);
    }
  }

  closeSession(sessionId: string, socket?: Socket): void {
    for (const transfer of [...this.transfers.values()]) {
      if (transfer.sessionId === sessionId && (!socket || transfer.socket === socket)) {
        this.abort(transfer, 503, "session extension disconnected");
      }
    }
  }

  closeStale(stale: (token: string) => boolean): void {
    for (const transfer of [...this.transfers.values()]) {
      if (transfer.token !== undefined && stale(transfer.token)) this.abort(transfer, 401, "login session ended");
    }
  }

  close(): void {
    for (const transfer of [...this.transfers.values()]) this.abort(transfer, 503, "daemon is shutting down");
  }
}
