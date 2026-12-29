import { Readable } from "node:stream";
import { requestUnixSocket } from "../lib/sockets.ts";

type BodyBytes = string | Uint8Array | undefined;

function isRequest(input: unknown): input is Request {
  return typeof Request !== "undefined" && input instanceof Request;
}

async function bodyBytes(body: BodyInit | null | undefined): Promise<BodyBytes> {
  if (body === undefined || body === null) return undefined;
  if (typeof body === "string") return body;
  if (body instanceof Uint8Array) return body;
  if (body instanceof ArrayBuffer) return new Uint8Array(body);
  if (ArrayBuffer.isView(body)) return new Uint8Array(body.buffer, body.byteOffset, body.byteLength);
  if (body instanceof URLSearchParams) return body.toString();
  if (body instanceof Blob) return new Uint8Array(await body.arrayBuffer());
  if (body instanceof ReadableStream) return new Uint8Array(await new Response(body).arrayBuffer());
  throw new TypeError("unix socket fetch does not support this request body");
}

function requestHeaders(request: Request | undefined, init: RequestInit | undefined): Headers {
  const headers = new Headers(request?.headers);
  if (init?.headers) {
    for (const [key, value] of new Headers(init.headers)) headers.set(key, value);
  }
  return headers;
}

function responseHeaders(input: Record<string, string | string[] | undefined>): Headers {
  const headers = new Headers();
  for (const [key, value] of Object.entries(input)) {
    if (Array.isArray(value)) {
      for (const item of value) headers.append(key, item);
    } else if (typeof value === "string") {
      headers.append(key, value);
    }
  }
  return headers;
}

// requestUnixSocket registers its abort listener with EventEmitter methods.
function signalFor(signal: AbortSignal | null | undefined): AbortSignal | undefined {
  if (!signal) return undefined;
  return {
    get aborted() { return signal.aborted; },
    get reason() { return signal.reason; },
    once(type: string, listener: () => void) {
      signal.addEventListener(type, listener, { once: true });
    },
    off(type: string, listener: () => void) {
      signal.removeEventListener(type, listener);
    },
  } as unknown as AbortSignal;
}

export function unixFetch(socketPath: string): typeof globalThis.fetch {
  return (async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
    const request = isRequest(input) ? input : undefined;
    const url = new URL(request?.url ?? (input instanceof URL ? input.href : String(input)));
    const method = init?.method ?? request?.method ?? "GET";
    const headers = requestHeaders(request, init);
    let body: BodyBytes = await bodyBytes(init?.body);
    if (body === undefined && request?.body) body = new Uint8Array(await request.arrayBuffer());
    const response = await requestUnixSocket({
      socketPath,
      path: url.pathname + url.search,
      method,
      headers: Object.fromEntries(headers),
      body,
      signal: signalFor(init?.signal ?? request?.signal),
    });
    const status = response.statusCode || 502;
    const statusText = response.statusMessage;
    const outHeaders = responseHeaders(response.headers);
    if (status === 204 || status === 304) {
      response.body.resume();
      return new Response(null, { status, statusText, headers: outHeaders });
    }
    const stream = Readable.toWeb(response.body) as ReadableStream<Uint8Array>;
    return new Response(stream, { status, statusText, headers: outHeaders });
  }) as typeof globalThis.fetch;
}
