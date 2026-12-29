import type { Socket } from "node:net";

export const MAX_JSONL_FRAME_BYTES = 1024 * 1024;

export class JsonlError extends Error {
  override name = "JsonlError";
}

export interface JsonlReaderOptions {
  maxFrameBytes?: number;
  onError?: (error: Error) => void;
  onEnd?: () => void;
}

export interface JsonlReader {
  cancel(reason?: Error): void;
}

export function encodeJsonl(value: unknown, maxFrameBytes = MAX_JSONL_FRAME_BYTES): Buffer {
  if (!Number.isSafeInteger(maxFrameBytes) || maxFrameBytes < 2) throw new RangeError("invalid frame limit");
  let json: string | undefined;
  try { json = JSON.stringify(value); } catch (error) {
    throw new JsonlError(`value is not JSON serializable: ${error instanceof Error ? error.message : String(error)}`);
  }
  if (json === undefined) throw new JsonlError("value is not JSON serializable");
  const frame = Buffer.from(`${json}\n`, "utf8");
  if (frame.byteLength > maxFrameBytes) throw new JsonlError(`frame exceeds ${maxFrameBytes} bytes`);
  return frame;
}

export function decodeJsonl(frame: Buffer | string, maxFrameBytes = MAX_JSONL_FRAME_BYTES): unknown {
  if (!Number.isSafeInteger(maxFrameBytes) || maxFrameBytes < 2) throw new RangeError("invalid frame limit");
  const bytes = typeof frame === "string" ? Buffer.from(frame, "utf8") : frame;
  if (bytes.byteLength > maxFrameBytes) throw new JsonlError(`frame exceeds ${maxFrameBytes} bytes`);
  const text = bytes.toString("utf8");
  const line = text.endsWith("\n") ? text.slice(0, -1) : text;
  if (!line.trim()) throw new JsonlError("empty frame");
  try { return JSON.parse(line); } catch { throw new JsonlError("invalid JSON frame"); }
}

/** Attaches a bounded reader without changing the socket's encoding. */
export function createJsonlReader(
  socket: Socket,
  onFrame: (value: unknown) => void,
  options: JsonlReaderOptions = {},
): JsonlReader {
  const max = options.maxFrameBytes ?? MAX_JSONL_FRAME_BYTES;
  if (!Number.isSafeInteger(max) || max < 2) throw new RangeError("invalid frame limit");
  let pending = Buffer.alloc(0);
  let failed = false;
  let ended = false;

  const cleanup = () => {
    socket.off("data", onData);
    socket.off("end", onEnd);
    socket.off("error", onSocketError);
    socket.off("close", onClose);
  };
  const fail = (error: Error, destroy: boolean) => {
    if (failed || ended) return;
    failed = true;
    pending = Buffer.alloc(0);
    cleanup();
    options.onError?.(error);
    if (destroy) socket.destroy();
  };
  const onData = (chunk: Buffer | string) => {
    if (failed) return;
    pending = pending.length ? Buffer.concat([pending, Buffer.from(chunk)]) : Buffer.from(chunk);
    while (true) {
      const newline = pending.indexOf(0x0a);
      if (newline < 0) {
        if (pending.byteLength >= max) fail(new JsonlError(`frame exceeds ${max} bytes`), true);
        return;
      }
      if (newline + 1 > max) { fail(new JsonlError(`frame exceeds ${max} bytes`), true); return; }
      const bytes = pending.subarray(0, newline + 1);
      pending = pending.subarray(newline + 1);
      let value: unknown;
      try { value = decodeJsonl(bytes, max); } catch (error) { fail(error as Error, true); return; }
      try { onFrame(value); } catch (error) {
        fail(error instanceof Error ? error : new JsonlError(String(error)), true);
        return;
      }
    }
  };
  const onEnd = () => {
    if (failed || ended) return;
    ended = true;
    const incomplete = pending.length > 0;
    cleanup();
    if (incomplete) options.onError?.(new JsonlError("truncated final frame"));
    else options.onEnd?.();
  };
  const onSocketError = (error: Error) => fail(error, false);
  const onClose = () => {
    if (failed || ended) return;
    ended = true;
    cleanup();
    if (pending.length) options.onError?.(new JsonlError("truncated final frame"));
    else options.onEnd?.();
  };

  socket.on("data", onData);
  socket.once("end", onEnd);
  socket.on("error", onSocketError);
  socket.once("close", onClose);
  return {
    cancel(reason = new JsonlError("reader cancelled")) {
      fail(reason, false);
    },
  };
}

/** Resolves after the frame is flushed and, when needed, the socket drains. */
export function writeJsonl(socket: Socket, value: unknown, maxFrameBytes = MAX_JSONL_FRAME_BYTES): Promise<void> {
  const frame = encodeJsonl(value, maxFrameBytes);
  if (socket.destroyed || !socket.writable) return Promise.reject(new JsonlError("socket is not writable"));
  return new Promise<void>((resolve, reject) => {
    let needsDrain = false;
    let flushed = false;
    let settled = false;
    const cleanup = () => {
      socket.off("error", onError);
      socket.off("close", onClose);
      socket.off("drain", onDrain);
    };
    const finish = (error?: Error) => {
      if (settled) return;
      settled = true;
      cleanup();
      if (error) reject(error); else resolve();
    };
    const maybeFinish = () => { if (flushed && !needsDrain) finish(); };
    const onError = (error: Error) => finish(error);
    const onClose = () => finish(new JsonlError("socket closed before frame was flushed"));
    const onDrain = () => { needsDrain = false; maybeFinish(); };
    socket.once("error", onError);
    socket.once("close", onClose);
    socket.on("drain", onDrain);
    try {
      needsDrain = !socket.write(frame, () => { flushed = true; maybeFinish(); });
    } catch (error) {
      finish(error instanceof Error ? error : new JsonlError(String(error)));
    }
  });
}
