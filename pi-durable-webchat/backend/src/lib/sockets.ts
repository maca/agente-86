import { chmod, lstat, mkdir, unlink } from "node:fs/promises";
import http, { type IncomingHttpHeaders, type IncomingMessage, type RequestListener } from "node:http";
import { dirname } from "node:path";

export interface UnixHttpRequest {
  socketPath: string;
  path: string;
  method?: string;
  headers?: http.OutgoingHttpHeaders;
  body?: string | Uint8Array;
  signal?: AbortSignal;
  maxHeaderBytes?: number;
}

export interface UnixHttpResponse {
  statusCode: number;
  statusMessage: string;
  headers: IncomingHttpHeaders;
  body: IncomingMessage;
  cancel(reason?: Error): void;
}

export interface UnixHttpServer {
  server: http.Server;
  socketPath: string;
  close(): Promise<void>;
}

function abortError(): Error {
  const error = new Error("request aborted");
  error.name = "AbortError";
  return error;
}

function checkSocketPath(path: string): void {
  if (!path.startsWith("/") || path.includes("\0") || Buffer.byteLength(path) > 103) {
    throw new Error("invalid unix socket path");
  }
}

/** HTTP over an explicitly named unix socket; there is no TCP fallback. */
export function requestUnixSocket(options: UnixHttpRequest): Promise<UnixHttpResponse> {
  checkSocketPath(options.socketPath);
  if (!options.path.startsWith("/") || /[\r\n#]/.test(options.path)) throw new Error("request path must be origin-form");
  const method = options.method ?? "GET";
  if (!/^[!#$%&'*+.^_`|~0-9A-Za-z-]+$/.test(method)) throw new Error("invalid HTTP method");
  if (options.signal?.aborted) return Promise.reject(options.signal.reason ?? abortError());

  return new Promise<UnixHttpResponse>((resolve, reject) => {
    let responded = false;
    const request = http.request({
      socketPath: options.socketPath,
      path: options.path,
      method,
      headers: options.headers,
      maxHeaderSize: options.maxHeaderBytes ?? 16 * 1024,
    });
    const onAbort = () => request.destroy(options.signal?.reason ?? abortError());
    options.signal?.once("abort", onAbort);
    request.once("close", () => options.signal?.off("abort", onAbort));
    request.on("response", (body) => {
      responded = true;
      resolve({
        statusCode: body.statusCode ?? 0,
        statusMessage: body.statusMessage ?? "",
        headers: body.headers,
        body,
        cancel(reason = abortError()) { request.destroy(reason); },
      });
    });
    request.on("error", (error) => { if (!responded) reject(error); });
    request.end(options.body);
  });
}

async function removeSocket(path: string, missingOk: boolean): Promise<void> {
  try {
    const stat = await lstat(path);
    if (!stat.isSocket()) throw new Error(`refusing to replace non-socket: ${path}`);
    await unlink(path);
  } catch (error) {
    if (!missingOk || (error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
  }
}

/** Creates a private HTTP/1.1 listener and removes only stale socket files. */
export async function listenUnixHttpServer(socketPath: string, handler: RequestListener): Promise<UnixHttpServer> {
  checkSocketPath(socketPath);
  await mkdir(dirname(socketPath), { recursive: true, mode: 0o700 });
  await removeSocket(socketPath, true);
  const server = http.createServer(handler);
  try {
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(socketPath, () => { server.off("error", reject); resolve(); });
    });
    await chmod(socketPath, 0o600);
  } catch (error) {
    server.close();
    await removeSocket(socketPath, true).catch(() => {});
    throw error;
  }

  let closing: Promise<void> | undefined;
  return {
    server,
    socketPath,
    close() {
      closing ??= (async () => {
        const done = new Promise<void>((resolve, reject) => {
          server.close((error) => { if (error) reject(error); else resolve(); });
        });
        server.closeAllConnections();
        await done;
        await removeSocket(socketPath, true);
      })();
      return closing;
    },
  };
}
