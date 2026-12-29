import { createServer, type IncomingHttpHeaders, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import { request as httpRequest } from "node:http";
import { request as httpsRequest } from "node:https";
import { chmod, lstat, mkdir, rm } from "node:fs/promises";
import { dirname } from "node:path";
import { lookup as lookupCallback } from "node:dns";
import { lookup as dnsLookup } from "node:dns/promises";
import { isIP, type Socket } from "node:net";

const MAX_BODY = 64 * 1024;
const MAX_RESPONSE = 4 * 1024 * 1024;
const MAX_TEXT = 50_000;
const DEFAULT_TIMEOUT_MS = 15_000;

export interface ResearchLogEvent {
  operation: "search" | "fetch" | "redirect";
  target: string;
  status?: number;
  bytes?: number;
  location?: string;
  error?: string;
}

export interface ResearchOptions {
  searxngUrl?: string;
  fetchImpl?: typeof fetch;
  timeoutMs?: number;
  maxResponseBytes?: number;
  onEvent?: (event: ResearchLogEvent) => void;
}

interface HttpResult {
  status: number;
  headers: IncomingHttpHeaders | Headers;
  body: Buffer;
}

function headerValue(headers: IncomingHttpHeaders | Headers, name: string): string | null {
  if (headers instanceof Headers) return headers.get(name);
  const value = headers[name];
  return Array.isArray(value) ? value.join(", ") : typeof value === "string" ? value : null;
}

async function readBody(request: IncomingMessage): Promise<unknown> {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const chunk of request) {
    size += chunk.length;
    if (size > MAX_BODY) throw new Error("request too large");
    chunks.push(chunk);
  }
  return JSON.parse(Buffer.concat(chunks).toString("utf8"));
}

function reply(response: ServerResponse, status: number, value: unknown): void {
  if (response.destroyed || response.writableEnded) return;
  const body = JSON.stringify(value);
  response.writeHead(status, { "content-type": "application/json", "content-length": Buffer.byteLength(body) });
  response.end(body);
}

function ipv4Bytes(address: string): number[] | null {
  const parts = address.split(".");
  if (parts.length !== 4) return null;
  const bytes: number[] = [];
  for (const part of parts) {
    if (!/^[0-9]{1,3}$/.test(part)) return null;
    const value = Number(part);
    if (value > 255) return null;
    bytes.push(value);
  }
  return bytes;
}

function ipv4Private([a, b, c]: number[]): boolean {
  return a === 0 || a === 10 || a === 127
    || (a === 169 && b === 254)
    || (a === 172 && b >= 16 && b <= 31)
    || (a === 192 && b === 168)
    || (a === 100 && b >= 64 && b <= 127)
    || (a === 198 && (b === 18 || b === 19))
    || (a === 192 && b === 0)
    || (a === 198 && b === 51 && c === 100)
    || (a === 203 && b === 0 && c === 113)
    || a >= 224;
}

function ipv6Bytes(address: string): number[] | null {
  let text = address.toLowerCase();
  const zone = text.indexOf("%");
  if (zone >= 0) text = text.slice(0, zone);
  if (text.includes(".")) {
    const colon = text.lastIndexOf(":");
    if (colon < 0) return null;
    const embedded = ipv4Bytes(text.slice(colon + 1));
    if (!embedded) return null;
    text = `${text.slice(0, colon + 1)}${((embedded[0] << 8) | embedded[1]).toString(16)}:${((embedded[2] << 8) | embedded[3]).toString(16)}`;
  }
  const halves = text.split("::");
  if (halves.length > 2) return null;
  const parse = (part: string): number[] | null => {
    if (!part) return [];
    const groups: number[] = [];
    for (const group of part.split(":")) {
      if (!/^[0-9a-f]{1,4}$/.test(group)) return null;
      groups.push(Number.parseInt(group, 16));
    }
    return groups;
  };
  const left = parse(halves[0] ?? "");
  const right = halves.length === 2 ? parse(halves[1] ?? "") : [];
  if (!left || !right) return null;
  let groups: number[];
  if (halves.length === 1) {
    if (left.length !== 8) return null;
    groups = left;
  } else {
    const missing = 8 - left.length - right.length;
    if (missing < 1) return null;
    groups = [...left, ...Array.from({ length: missing }, () => 0), ...right];
  }
  const bytes: number[] = [];
  for (const group of groups) bytes.push(group >> 8, group & 0xff);
  return bytes;
}

function privateAddress(address: string): boolean {
  const clean = address.trim().replace(/^\[|\]$/g, "");
  if (isIP(clean) === 4) {
    const bytes = ipv4Bytes(clean);
    return !bytes || ipv4Private(bytes);
  }
  if (isIP(clean) === 6) {
    const bytes = ipv6Bytes(clean);
    if (!bytes) return true;
    if (bytes.slice(0, 10).every((byte) => byte === 0) && bytes[10] === 0xff && bytes[11] === 0xff) {
      return ipv4Private(bytes.slice(12));
    }
    if (bytes.slice(0, 12).every((byte) => byte === 0)) return true;
    if (bytes[0] === 0xff || (bytes[0] === 0xfe && (bytes[1] & 0xc0) >= 0x80) || (bytes[0] & 0xfe) === 0xfc) return true;
    if (bytes[0] === 0x20 && bytes[1] === 0x02) return ipv4Private(bytes.slice(2, 6));
    return false;
  }
  return true;
}

function unbracket(hostname: string): string {
  return hostname.replace(/^\[|\]$/g, "");
}

function parseUrl(value: unknown): URL {
  if (typeof value !== "string") throw new Error("url must be a string");
  let url: URL;
  try { url = new URL(value); } catch { throw new Error("invalid url"); }
  if (url.protocol !== "https:" && url.protocol !== "http:") throw new Error("only http and https are allowed");
  if (url.username || url.password) throw new Error("credentials in URLs are not allowed");
  const host = unbracket(url.hostname);
  if (isIP(host) && privateAddress(host)) throw new Error("private addresses are not allowed");
  return url;
}

async function assertPublicDns(url: URL): Promise<void> {
  const host = unbracket(url.hostname);
  if (!host || isIP(host)) return;
  const addresses = await dnsLookup(host, { all: true, verbatim: true });
  if (addresses.length === 0 || addresses.some(({ address }) => privateAddress(address))) {
    throw new Error("private addresses are not allowed");
  }
}

function abortReason(signal: AbortSignal): Error {
  const reason = signal.reason;
  return reason instanceof Error ? reason : new Error(typeof reason === "string" ? reason : "request aborted");
}

function raceAbort<T>(promise: Promise<T>, signal: AbortSignal): Promise<T> {
  if (signal.aborted) return Promise.reject(abortReason(signal));
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => reject(abortReason(signal));
    signal.addEventListener("abort", onAbort, { once: true });
    promise.then(
      (value) => { signal.removeEventListener("abort", onAbort); resolve(value); },
      (error) => { signal.removeEventListener("abort", onAbort); reject(error); },
    );
  });
}

function linkedSignal(parent: AbortSignal, timeoutMs: number): { signal: AbortSignal; dispose(): void } {
  const controller = new AbortController();
  const onParent = () => controller.abort(parent.reason ?? new Error("cancelled"));
  if (parent.aborted) onParent();
  else parent.addEventListener("abort", onParent, { once: true });
  const timer = setTimeout(() => {
    const error = new Error("request timed out");
    error.name = "TimeoutError";
    controller.abort(error);
  }, timeoutMs);
  timer.unref?.();
  return {
    signal: controller.signal,
    dispose() {
      clearTimeout(timer);
      parent.removeEventListener("abort", onParent);
    },
  };
}

function nodeRequestBuffer(
  url: URL,
  options: { method: string; headers: Record<string, string>; maxBytes: number; signal: AbortSignal; validatePublic: boolean },
): Promise<HttpResult> {
  const lookup = options.validatePublic
    ? (hostname: string, lookupOptions: Record<string, unknown>, callback: (error: Error | null, address?: unknown, family?: number) => void) => {
      lookupCallback(hostname, { all: true, verbatim: true }, (error, list) => {
        if (error) { callback(error); return; }
        const addresses = list as Array<{ address: string; family: number }>;
        if (addresses.length === 0 || addresses.some(({ address }) => privateAddress(address))) {
          callback(new Error("private addresses are not allowed"));
          return;
        }
        if (lookupOptions.all) callback(null, addresses);
        else callback(null, addresses[0].address, addresses[0].family);
      });
    }
    : undefined;

  return new Promise<HttpResult>((resolve, reject) => {
    let settled = false;
    let response: IncomingMessage | undefined;
    let request: ReturnType<typeof httpRequest> | undefined;
    const cleanup = () => {
      options.signal.removeEventListener("abort", onAbort);
    };
    const finish = (error?: Error, result?: HttpResult) => {
      if (settled) return;
      settled = true;
      cleanup();
      if (error) {
        response?.destroy();
        request?.destroy();
        reject(error);
      } else {
        resolve(result!);
      }
    };
    const onAbort = () => finish(abortReason(options.signal));
    if (options.signal.aborted) { finish(abortReason(options.signal)); return; }
    options.signal.addEventListener("abort", onAbort, { once: true });
    const send = url.protocol === "https:" ? httpsRequest : httpRequest;
    try {
      request = send(url, { method: options.method, headers: options.headers, ...(lookup ? { lookup } : {}) }, (incoming) => {
        response = incoming;
        if (settled) { incoming.destroy(); return; }
        const chunks: Buffer[] = [];
        let size = 0;
        incoming.on("data", (chunk: Buffer) => {
          if (settled) return;
          size += chunk.length;
          if (size > options.maxBytes) { finish(new Error("response too large")); return; }
          chunks.push(Buffer.from(chunk));
        });
        incoming.once("end", () => finish(undefined, {
          status: incoming.statusCode ?? 502,
          headers: incoming.headers,
          body: Buffer.concat(chunks),
        }));
        incoming.once("error", (error) => finish(error));
        incoming.once("aborted", () => finish(new Error("response aborted")));
      });
    } catch (error) {
      finish(error instanceof Error ? error : new Error(String(error)));
      return;
    }
    request.on("error", (error) => finish(error));
    request.end();
  });
}

async function fetchRequestBuffer(
  url: URL,
  options: { fetchImpl: typeof fetch; method: string; headers: Record<string, string>; maxBytes: number; signal: AbortSignal; validatePublic: boolean },
): Promise<HttpResult> {
  if (options.validatePublic) await raceAbort(assertPublicDns(url), options.signal);
  const response = await raceAbort(options.fetchImpl(url, {
    method: options.method,
    headers: options.headers,
    redirect: "manual",
    signal: options.signal,
  }), options.signal);
  const declared = Number(response.headers.get("content-length"));
  if (Number.isFinite(declared) && declared > options.maxBytes) {
    await response.body?.cancel().catch(() => {});
    throw new Error("response too large");
  }
  if (!response.body) return { status: response.status, headers: response.headers, body: Buffer.alloc(0) };
  const reader = response.body.getReader();
  const chunks: Buffer[] = [];
  let size = 0;
  try {
    for (;;) {
      const { done, value } = await raceAbort(reader.read(), options.signal);
      if (done) break;
      const chunk = Buffer.from(value);
      size += chunk.length;
      if (size > options.maxBytes) throw new Error("response too large");
      chunks.push(chunk);
    }
  } catch (error) {
    await reader.cancel().catch(() => {});
    throw error;
  }
  return { status: response.status, headers: response.headers, body: Buffer.concat(chunks) };
}

function readableText(html: string, contentType: string): string {
  const sliced = html.slice(0, MAX_TEXT * 4);
  if (!contentType.includes("html")) return sliced.slice(0, MAX_TEXT);
  return sliced
    .replace(/<!--[\s\S]*?-->/g, " ")
    .replace(/<(script|style|noscript|svg|template)\b[^>]*>[\s\S]*?<\/\1>/gi, " ")
    .replace(/<br\s*\/?\s*>|<\/(p|div|li|h[1-6]|tr|section|article)>/gi, "\n")
    .replace(/<[^>]+>/g, " ")
    .replace(/&nbsp;/gi, " ").replace(/&amp;/gi, "&").replace(/&lt;/gi, "<").replace(/&gt;/gi, ">")
    .replace(/&quot;/gi, '"').replace(/&#39;/g, "'")
    .replace(/[ \t]+/g, " ").replace(/\n[ \t]+/g, "\n").replace(/\n\s*\n+/g, "\n\n")
    .trim().slice(0, MAX_TEXT);
}

export class ResearchSocket {
  readonly server: Server;
  readonly socketPath: string;
  private readonly controller = new AbortController();
  private readonly sockets = new Set<Socket>();
  private readonly searxng: string;
  private readonly fetchImpl?: typeof fetch;
  private readonly timeoutMs: number;
  private readonly maxResponseBytes: number;
  private readonly onEvent?: (event: ResearchLogEvent) => void;
  private closing?: Promise<void>;

  constructor(socketPath: string, options: ResearchOptions = {}) {
    this.socketPath = socketPath;
    this.searxng = options.searxngUrl ?? "http://127.0.0.1:8880/search";
    this.fetchImpl = options.fetchImpl;
    this.timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
    this.maxResponseBytes = options.maxResponseBytes ?? MAX_RESPONSE;
    this.onEvent = options.onEvent;
    this.server = createServer((request, response) => {
      void this.handle(request, response).catch((error: unknown) => {
        reply(response, 400, { error: error instanceof Error ? error.message : String(error) });
      });
    });
    this.server.on("connection", (socket) => {
      this.sockets.add(socket);
      socket.once("close", () => this.sockets.delete(socket));
    });
  }

  private emit(event: ResearchLogEvent): void {
    try { this.onEvent?.(event); } catch { /* logging must not break research */ }
  }

  async listen(): Promise<void> {
    await mkdir(dirname(this.socketPath), { recursive: true, mode: 0o700 });
    await chmod(dirname(this.socketPath), 0o700);
    try {
      const info = await lstat(this.socketPath);
      if (!info.isSocket()) throw new Error(`refusing to replace non-socket ${this.socketPath}`);
      await rm(this.socketPath);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
    }
    await new Promise<void>((resolve, reject) => {
      this.server.once("error", reject);
      this.server.listen(this.socketPath, () => { this.server.off("error", reject); resolve(); });
    });
    await chmod(this.socketPath, 0o600);
  }

  async close(): Promise<void> {
    this.closing ??= (async () => {
      this.controller.abort(new Error("research disabled"));
      for (const socket of this.sockets) socket.destroy();
      this.sockets.clear();
      this.server.closeAllConnections();
      await new Promise<void>((resolve) => {
        if (!this.server.listening) { resolve(); return; }
        this.server.close(() => resolve());
      });
      await rm(this.socketPath, { force: true });
    })();
    return this.closing;
  }

  private async requestBuffer(
    url: URL,
    options: { method: string; headers: Record<string, string>; validatePublic: boolean },
  ): Promise<HttpResult> {
    const linked = linkedSignal(this.controller.signal, this.timeoutMs);
    try {
      if (this.fetchImpl) {
        return await fetchRequestBuffer(url, {
          fetchImpl: this.fetchImpl,
          ...options,
          maxBytes: this.maxResponseBytes,
          signal: linked.signal,
        });
      }
      return await nodeRequestBuffer(url, {
        ...options,
        maxBytes: this.maxResponseBytes,
        signal: linked.signal,
      });
    } finally {
      linked.dispose();
    }
  }

  private async handle(request: IncomingMessage, response: ServerResponse): Promise<void> {
    if (request.method !== "POST" || (request.url !== "/search" && request.url !== "/fetch")) {
      reply(response, 404, { error: "unknown research operation" });
      return;
    }
    const input = await readBody(request) as { query?: unknown; url?: unknown; maxResults?: unknown };
    if (request.url === "/search") {
      if (typeof input.query !== "string" || !input.query.trim()) throw new Error("query is required");
      const target = new URL(this.searxng);
      target.searchParams.set("q", input.query);
      target.searchParams.set("format", "json");
      this.emit({ operation: "search", target: input.query });
      try {
        const result = await this.requestBuffer(target, { method: "GET", headers: { accept: "application/json" }, validatePublic: false });
        this.emit({ operation: "search", target: input.query, status: result.status, bytes: result.body.length });
        if (result.status < 200 || result.status >= 300) throw new Error(`search returned ${result.status}`);
        let data: { results?: Array<Record<string, unknown>> };
        try { data = JSON.parse(result.body.toString("utf8")) as typeof data; } catch { throw new Error("invalid search response"); }
        const limit = typeof input.maxResults === "number" ? Math.max(1, Math.min(10, Math.floor(input.maxResults))) : 6;
        reply(response, 200, {
          query: input.query,
          results: (data.results ?? []).slice(0, limit).map((item) => ({
            title: item.title, url: item.url, content: item.content, engine: item.engine,
          })),
        });
      } catch (error) {
        this.emit({ operation: "search", target: input.query, error: error instanceof Error ? error.message : String(error) });
        throw error;
      }
      return;
    }

    let url = parseUrl(input.url);
    let result: HttpResult | undefined;
    for (let redirects = 0; ; redirects += 1) {
      if (redirects > 5) throw new Error("too many redirects");
      this.emit({ operation: "fetch", target: url.href });
      try {
        result = await this.requestBuffer(url, {
          method: "GET",
          headers: { "user-agent": "pi-durable-webchat/1.0", accept: "text/html,text/plain,application/json" },
          validatePublic: true,
        });
        this.emit({ operation: "fetch", target: url.href, status: result.status, bytes: result.body.length });
      } catch (error) {
        this.emit({ operation: "fetch", target: url.href, error: error instanceof Error ? error.message : String(error) });
        throw error;
      }
      if (![301, 302, 303, 307, 308].includes(result.status)) break;
      const location = headerValue(result.headers, "location");
      if (!location) break;
      let next: URL;
      try { next = parseUrl(new URL(location, url).href); } catch (error) {
        this.emit({ operation: "redirect", target: url.href, location, status: result.status, error: error instanceof Error ? error.message : String(error) });
        throw error;
      }
      this.emit({ operation: "redirect", target: url.href, location: next.href, status: result.status });
      url = next;
    }
    if (!result || result.status < 200 || result.status >= 300) throw new Error(`fetch returned ${result?.status ?? 0}`);
    const type = headerValue(result.headers, "content-type") ?? "text/plain";
    if (!/^(text\/|application\/(json|xml)|application\/xhtml)/i.test(type)) throw new Error(`unsupported content type ${type}`);
    reply(response, 200, {
      url: url.href,
      status: result.status,
      contentType: type,
      text: readableText(result.body.toString("utf8"), type),
    });
  }
}
