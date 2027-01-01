import { spawn, type ChildProcess } from "node:child_process";
import { connect, createServer as createNetServer, type Server as NetServer, type Socket } from "node:net";
import { appendFile, chmod, lstat, mkdir, rm } from "node:fs/promises";
import type { IncomingMessage, ServerResponse } from "node:http";
import { dirname, join, resolve, sep } from "node:path";
import type { Daemon } from "../../../pi-webchat/backend/src/daemon.ts";
import {
  decodeExtensionFrame, MAX_FRAME_BYTES,
  type ExtensionFrame, type SessionCapabilities, type SessionMeta,
} from "../../../pi-webchat/backend/src/protocol.ts";
import { createJsonlReader, writeJsonl, type JsonlReader } from "./lib/jsonl.ts";
import { ChatRegistry, type ChatRecord } from "./lib/registry.ts";
import { ModelRelay } from "./model-relay.ts";
import { ResearchSocket, type ResearchLogEvent } from "./research.ts";

const WORKER_OPS = new Set([
  "hello", "snapshot", "snapshotStart", "snapshotChunk", "snapshotEnd",
  "queue", "event", "fileMeta", "fileChunk", "fileEnd", "fileError",
]);
const WORK_TASKS = new Set(["prompt", "compact"]);
const TITLE_CHARS = 80;
const MAX_HTTP_BODY = 64 * 1024;

export interface ChatPaths {
  stateDir: string;
  scratchDir: string;
  sockDir: string;
  controlSock: string;
  modelSock: string;
  researchSock: string;
  logFile: string;
  researchLog: string;
}

export function chatPaths(stateDirectory: string, id: string): ChatPaths {
  if (!/^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$/.test(id)) throw new Error("invalid chat id");
  const root = resolve(stateDirectory);
  const safe = (parent: string, ...parts: string[]): string => {
    const base = resolve(root, parent);
    const target = resolve(base, ...parts);
    if (!target.startsWith(`${base}${sep}`)) throw new Error("path escapes the state directory");
    return target;
  };
  const shortId = id.replace(/[^A-Za-z0-9]/g, "").slice(0, 12);
  const sockDir = safe("r", shortId);
  return {
    stateDir: safe("chats", id),
    scratchDir: safe("scratch", id),
    sockDir,
    controlSock: join(sockDir, "control.sock"),
    modelSock: join(sockDir, "model.sock"),
    researchSock: join(sockDir, "research.sock"),
    logFile: safe("logs", `${id}.log`),
    researchLog: safe("logs", `${id}.research.log`),
  };
}

export interface SupervisorOptions {
  name: string;
  stateDir?: string;
  directory: string;
  launcher: string;
  model: string;
  embeddingModel: string;
  llmBaseUrl: string;
  llmKeyFile: string;
  searxngUrl?: string;
  systemPrompt: string;
  environment?: Record<string, string>;
  registry: ChatRegistry;
  daemon: Daemon;
  idleMs?: number;
  crashBackoffMs?: number;
  crashResetMs?: number;
  stopGraceMs?: number;
  researchTimeoutMs?: number;
  researchMaxResponseBytes?: number;
  spawnEnv?: NodeJS.ProcessEnv;
}

interface ChatRuntime {
  id: string;
  paths: ChatPaths;
  classic?: Socket;
  classicReader?: JsonlReader;
  forwardChain: Promise<void>;
  incomingChain: Promise<void>;
  lastMeta: SessionMeta;
  worker?: ChildProcess;
  starting?: Promise<void>;
  workerExit?: Promise<void>;
  exiting?: Promise<void>;
  workerSocket?: Socket;
  controlServer?: NetServer;
  controlSockets: Set<Socket>;
  modelRelay?: ModelRelay;
  research?: ResearchSocket;
  ready: boolean;
  queue: ExtensionFrame[];
  sendChain: Promise<void>;
  stopping: boolean;
  deleting: boolean;
  crashCount: number;
  restartTimer?: ReturnType<typeof setTimeout>;
  resetTimer?: ReturnType<typeof setTimeout>;
  lastActivity: number;
  busy: boolean;
  logChain: Promise<void>;
  researchChain: Promise<void>;
  logCredential?: string;
  logPending?: string;
}

class HttpError extends Error {
  readonly status: number;
  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

function shortenTitle(text: string): string {
  return text.replace(/\s+/g, " ").trim().slice(0, TITLE_CHARS);
}

async function ensurePrivateDir(path: string): Promise<void> {
  await mkdir(path, { recursive: true, mode: 0o700 });
  await chmod(path, 0o700);
}

async function ensureLogFile(path: string): Promise<void> {
  await ensurePrivateDir(dirname(path));
  await appendFile(path, "", { mode: 0o600 });
  await chmod(path, 0o600);
}

async function removeSocketFile(path: string): Promise<void> {
  try {
    const info = await lstat(path);
    if (!info.isSocket()) throw new Error(`refusing to replace non-socket ${path}`);
    await rm(path);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
  }
}

function connectSocket(path: string): Promise<Socket> {
  return new Promise((resolveConnect, reject) => {
    const socket = connect(path);
    socket.once("connect", () => { socket.off("error", reject); resolveConnect(socket); });
    socket.once("error", reject);
  });
}

function listenNet(server: NetServer, path: string): Promise<void> {
  return new Promise((resolveListen, reject) => {
    server.once("error", reject);
    server.listen(path, () => { server.off("error", reject); resolveListen(); });
  });
}

async function closeNet(server: NetServer, path: string): Promise<void> {
  if (server.listening) await new Promise<void>((resolveClose) => server.close(() => resolveClose()));
  await rm(path, { force: true });
}

function isAuthFrame(value: unknown, chatId: string, registry: ChatRegistry): boolean {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return false;
  const frame = value as Record<string, unknown>;
  return frame.op === "auth" && frame.chatId === chatId && typeof frame.credential === "string"
    && registry.authenticate(chatId, frame.credential);
}

function readJsonBody(request: IncomingMessage): Promise<Record<string, unknown>> {
  return new Promise((resolveBody, reject) => {
    const chunks: Buffer[] = [];
    let size = 0;
    request.on("data", (chunk: Buffer | string) => {
      const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      size += buffer.length;
      if (size > MAX_HTTP_BODY) { reject(new HttpError(400, "request body too large")); return; }
      chunks.push(buffer);
    });
    request.on("error", (error) => reject(error));
    request.on("end", () => {
      const text = Buffer.concat(chunks).toString("utf8").trim();
      if (!text) { resolveBody({}); return; }
      let value: unknown;
      try { value = JSON.parse(text); } catch { reject(new HttpError(400, "invalid JSON")); return; }
      if (value === null || typeof value !== "object" || Array.isArray(value)) {
        reject(new HttpError(400, "body must be a JSON object"));
        return;
      }
      resolveBody(value as Record<string, unknown>);
    });
  });
}

function replyJson(response: ServerResponse, status: number, value: unknown): void {
  if (response.headersSent || response.writableEnded) return;
  const body = JSON.stringify(value);
  response.writeHead(status, { "content-type": "application/json; charset=utf-8", "content-length": Buffer.byteLength(body) });
  response.end(body);
}

function replyEmpty(response: ServerResponse, status: number): void {
  if (response.headersSent || response.writableEnded) return;
  response.writeHead(status);
  response.end();
}

function decodeId(segment: string): string | undefined {
  try {
    const id = decodeURIComponent(segment);
    return /^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$/.test(id) ? id : undefined;
  } catch {
    return undefined;
  }
}

export class Supervisor {
  readonly options: SupervisorOptions;
  readonly stateDir: string;
  readonly registry: ChatRegistry;
  readonly chats = new Map<string, ChatRuntime>();
  private readonly idleMs: number;
  private readonly crashBackoffMs: number;
  private readonly crashResetMs: number;
  private readonly stopGraceMs: number;
  private idleInterval?: ReturnType<typeof setInterval>;
  private closed = false;

  constructor(options: SupervisorOptions) {
    this.options = options;
    this.registry = options.registry;
    this.stateDir = resolve(options.stateDir ?? options.registry.stateDirectory);
    this.idleMs = options.idleMs ?? 15 * 60_000;
    this.crashBackoffMs = options.crashBackoffMs ?? 100;
    this.crashResetMs = options.crashResetMs ?? 30_000;
    this.stopGraceMs = options.stopGraceMs ?? 1_000;
  }

  async start(): Promise<void> {
    await ensurePrivateDir(join(this.stateDir, "logs"));
    await ensurePrivateDir(join(this.stateDir, "r"));
    for (const record of this.registry.list()) {
      const chat = this.#runtime(record);
      this.chats.set(record.id, chat);
    }
    await Promise.all([...this.chats.values()].map((chat) => this.#connectClassic(chat)));
    await Promise.all([...this.chats.values()].map(async (chat) => {
      if (this.registry.get(chat.id)?.research) await this.#startResearch(chat);
    }));
    const interval = Math.max(10, Math.min(1000, Math.floor(this.idleMs / 4)));
    this.idleInterval = setInterval(() => { void this.#checkIdle(); }, interval);
    this.idleInterval.unref?.();
    await Promise.all([...this.chats.values()]
      .filter((chat) => this.registry.get(chat.id)?.resumeRequired)
      .map((chat) => this.#ensureWorker(chat, false).catch(() => {})));
  }

  async close(): Promise<void> {
    if (this.closed) return;
    this.closed = true;
    if (this.idleInterval) clearInterval(this.idleInterval);
    await Promise.all([...this.chats.values()].map((chat) => this.#shutdownChat(chat)));
  }

  async handleHttp(request: IncomingMessage, response: ServerResponse, url: URL): Promise<boolean> {
    try {
      await this.#route(request, response, url);
    } catch (error) {
      const status = error instanceof HttpError ? error.status : 500;
      replyJson(response, status, { error: error instanceof Error ? error.message : "request failed" });
    }
    return true;
  }

  async #route(request: IncomingMessage, response: ServerResponse, url: URL): Promise<void> {
    const path = url.pathname;
    if (path === "/api/durable") {
      if (request.method !== "GET") throw new HttpError(405, "method not allowed");
      replyJson(response, 200, { durable: true, name: this.options.name });
      return;
    }
    if (path === "/api/durable/chats") {
      if (request.method !== "POST") throw new HttpError(405, "method not allowed");
      await readJsonBody(request);
      const created = await this.registry.create();
      const chat = this.#runtime(created.record);
      this.chats.set(created.record.id, chat);
      try { await this.#connectClassic(chat); } catch (error) {
        this.chats.delete(created.record.id);
        await this.registry.delete(created.record.id).catch(() => {});
        throw error;
      }
      replyJson(response, 201, { id: created.record.id });
      return;
    }
    const openMatch = /^\/api\/durable\/chats\/([^/]+)\/open$/.exec(path);
    if (openMatch) {
      if (request.method !== "POST") throw new HttpError(405, "method not allowed");
      const id = decodeId(openMatch[1]!);
      const chat = id ? this.chats.get(id) : undefined;
      if (!chat) throw new HttpError(404, "chat not found");
      await readJsonBody(request);
      await this.#ensureWorker(chat, true);
      replyEmpty(response, 204);
      return;
    }
    const chatMatch = /^\/api\/durable\/chats\/([^/]+)$/.exec(path);
    if (chatMatch) {
      const id = decodeId(chatMatch[1]!);
      const chat = id ? this.chats.get(id) : undefined;
      if (request.method === "PATCH") {
        if (!chat) throw new HttpError(404, "chat not found");
        const input = await readJsonBody(request);
        const keys = Object.keys(input);
        if (keys.some((key) => key !== "title" && key !== "research")) throw new HttpError(400, "unknown chat field");
        const title = input.title;
        const research = input.research;
        if (title !== undefined && (typeof title !== "string" || !title.trim() || title.length > 200)) {
          throw new HttpError(400, "invalid title");
        }
        if (research !== undefined && typeof research !== "boolean") throw new HttpError(400, "research must be boolean");
        if (typeof title === "string") await this.registry.rename(chat.id, title);
        if (typeof research === "boolean") {
          if (research) {
            if (!chat.research) await this.#startResearch(chat);
            await this.registry.setResearch(chat.id, true);
          } else {
            await this.registry.setResearch(chat.id, false);
            await this.#stopResearch(chat);
          }
        }
        if (title !== undefined || research !== undefined) await this.#sendMeta(chat);
        replyEmpty(response, 204);
        return;
      }
      if (request.method === "DELETE") {
        if (!chat) throw new HttpError(404, "chat not found");
        await this.#deleteChat(chat);
        replyEmpty(response, 204);
        return;
      }
      throw new HttpError(404, "not found");
    }
    throw new HttpError(404, "not found");
  }

  #runtime(record: ChatRecord): ChatRuntime {
    const paths = chatPaths(this.stateDir, record.id);
    const meta: SessionMeta = {
      id: record.id,
      name: record.title || "New chat",
      status: "offline",
      research: record.research,
      capabilities: this.#capabilities(),
      controllable: true,
      model: this.options.model,
      updatedAt: Date.now(),
    };
    return {
      id: record.id,
      paths,
      forwardChain: Promise.resolve(),
      incomingChain: Promise.resolve(),
      lastMeta: meta,
      controlSockets: new Set(),
      ready: false,
      queue: [],
      sendChain: Promise.resolve(),
      stopping: false,
      deleting: false,
      crashCount: 0,
      lastActivity: Date.now(),
      busy: false,
      logChain: Promise.resolve(),
      researchChain: Promise.resolve(),
    };
  }

  #capabilities(): SessionCapabilities {
    return {
      prompt: true, steer: true, followUp: true, abort: true, compact: true,
      newSession: false, model: false, thinking: false,
      research: true, rename: true, delete: true,
    };
  }

  #metaFor(chat: ChatRuntime, source: SessionMeta): SessionMeta {
    const record = this.registry.get(chat.id);
    return {
      ...source,
      id: chat.id,
      name: record?.title || "New chat",
      research: record?.research ?? false,
      capabilities: this.#capabilities(),
      controllable: true,
      pid: source.pid ?? chat.worker?.pid,
    };
  }

  async #connectClassic(chat: ChatRuntime): Promise<void> {
    const socket = await connectSocket(this.options.daemon.sockPath);
    chat.classic = socket;
    socket.on("error", () => socket.destroy());
    chat.classicReader = createJsonlReader(socket, (value) => {
      let frame: ExtensionFrame;
      try { frame = decodeExtensionFrame(value); } catch { socket.destroy(); return; }
      chat.incomingChain = chat.incomingChain.then(() => this.#handleClassicFrame(chat, frame)).catch(() => {});
    }, {
      maxFrameBytes: MAX_FRAME_BYTES,
      onError: () => socket.destroy(),
    });
    socket.once("close", () => {
      chat.classicReader?.cancel();
      chat.classic = undefined;
    });
    chat.lastMeta = this.#metaFor(chat, { ...chat.lastMeta, status: "offline", updatedAt: Date.now() });
    await writeJsonl(socket, { op: "hello", session: chat.lastMeta }, MAX_FRAME_BYTES);
  }

  async #sendMeta(chat: ChatRuntime, source?: SessionMeta): Promise<void> {
    const meta = this.#metaFor(chat, source ?? chat.lastMeta);
    chat.lastMeta = meta;
    await this.#forwardToClassic(chat, { op: "event", sessionId: chat.id, t: "meta", meta });
  }

  #forwardToClassic(chat: ChatRuntime, frame: ExtensionFrame | Record<string, unknown>): Promise<void> {
    chat.forwardChain = chat.forwardChain.then(async () => {
      const socket = chat.classic;
      if (!socket || socket.destroyed || !socket.writable) return;
      try { await writeJsonl(socket, frame, MAX_FRAME_BYTES); } catch { /* connection closed */ }
    }).catch(() => {});
    return chat.forwardChain;
  }

  async #handleClassicFrame(chat: ChatRuntime, frame: ExtensionFrame): Promise<void> {
    if (frame.op === "command") {
      if (frame.sessionId !== chat.id) return;
      if (frame.action === "prompt") {
        const record = this.registry.get(chat.id);
        if (record && record.title === "") {
          const title = shortenTitle(frame.text);
          if (title) {
            await this.registry.rename(chat.id, title);
            await this.#sendMeta(chat);
          }
        }
      }
      if (WORK_TASKS.has(frame.action)) {
        if (this.registry.get(chat.id)?.resumeRequired !== true) await this.registry.setResumeRequired(chat.id, true);
      }
      await this.#ensureWorker(chat, true);
      chat.lastActivity = Date.now();
      await this.#enqueue(chat, frame);
      return;
    }
    if (frame.op === "fileOpen" || frame.op === "fileNext" || frame.op === "fileClose") {
      if (frame.sessionId !== chat.id) return;
      if (frame.op !== "fileClose") await this.#ensureWorker(chat, true);
      if (!chat.worker && frame.op === "fileClose") return;
      chat.lastActivity = Date.now();
      await this.#enqueue(chat, frame);
    }
  }

  async #enqueue(chat: ChatRuntime, frame: ExtensionFrame): Promise<void> {
    if (chat.workerSocket && chat.ready && !chat.workerSocket.destroyed) {
      chat.sendChain = chat.sendChain.then(async () => {
        const socket = chat.workerSocket;
        if (!socket || socket.destroyed) return;
        await writeJsonl(socket, frame, MAX_FRAME_BYTES);
      }).catch(() => {});
      await chat.sendChain;
      return;
    }
    chat.queue.push(frame);
  }

  #flushQueue(chat: ChatRuntime): void {
    while (chat.queue.length > 0) {
      const frame = chat.queue.shift()!;
      chat.sendChain = chat.sendChain.then(async () => {
        const socket = chat.workerSocket;
        if (!socket || socket.destroyed) return;
        await writeJsonl(socket, frame, MAX_FRAME_BYTES);
      }).catch(() => {});
    }
  }

  #handleControlConnection(chat: ChatRuntime, socket: Socket): void {
    chat.controlSockets.add(socket);
    if (chat.deleting || this.closed) { socket.destroy(); return; }
    let authenticated = false;
    const drop = () => socket.destroy();
    socket.on("error", () => socket.destroy());
    socket.once("close", () => {
      chat.controlSockets.delete(socket);
      if (chat.workerSocket !== socket) return;
      chat.workerSocket = undefined;
      chat.ready = false;
      if (chat.worker && !chat.stopping && !chat.deleting && !this.closed) {
        void this.#terminateChild(chat.worker, chat.workerExit).catch(() => {});
      }
    });
    createJsonlReader(socket, (value) => {
      if (!authenticated) {
        if (!isAuthFrame(value, chat.id, this.registry)) { drop(); return; }
        if (chat.workerSocket && chat.workerSocket !== socket && !chat.workerSocket.destroyed) { drop(); return; }
        authenticated = true;
        chat.workerSocket = socket;
        chat.ready = false;
        chat.lastActivity = Date.now();
        return;
      }
      if (chat.workerSocket !== socket) { drop(); return; }
      let frame: ExtensionFrame;
      try { frame = decodeExtensionFrame(value); } catch { drop(); return; }
      if (!WORKER_OPS.has(frame.op)) { drop(); return; }
      const sessionId = frame.op === "hello" ? frame.session.id : frame.sessionId;
      if (sessionId !== chat.id) { drop(); return; }
      this.#onWorkerFrame(chat, frame);
    }, {
      maxFrameBytes: MAX_FRAME_BYTES,
      onError: () => drop(),
      onEnd: () => {
        if (chat.workerSocket === socket) {
          chat.workerSocket = undefined;
          chat.ready = false;
        }
      },
    });
  }

  #onWorkerFrame(chat: ChatRuntime, frame: ExtensionFrame): void {
    chat.lastActivity = Date.now();
    if (frame.op === "hello") {
      const session = this.#metaFor(chat, frame.session);
      chat.lastMeta = session;
      chat.busy = session.status === "running" || session.status === "waiting_ui";
      void this.#forwardToClassic(chat, { ...frame, session });
      if (frame.snapshotProtocol !== 1) {
        chat.ready = true;
        this.#flushQueue(chat);
      }
      if (session.status === "idle") chat.busy = false;
      return;
    }
    if (frame.op === "snapshotEnd") {
      void this.#forwardToClassic(chat, frame);
      chat.ready = true;
      this.#flushQueue(chat);
      return;
    }
    if (frame.op === "event" && frame.t === "removed") return;
    if (frame.op === "event" && frame.t === "meta") {
      const meta = this.#metaFor(chat, frame.meta);
      chat.lastMeta = meta;
      chat.busy = meta.status === "running" || meta.status === "waiting_ui";
      void this.#forwardToClassic(chat, { ...frame, meta });
      if (meta.status === "idle" && chat.queue.length === 0) void this.#clearUnfinished(chat);
      return;
    }
    void this.#forwardToClassic(chat, frame);
  }

  async #clearUnfinished(chat: ChatRuntime): Promise<void> {
    if (chat.deleting || this.registry.get(chat.id)?.resumeRequired !== true) return;
    await this.registry.markResumed(chat.id).catch(() => {});
  }

  #ensureWorker(chat: ChatRuntime, user: boolean): Promise<void> {
    if (chat.deleting || this.closed) return Promise.resolve();
    if (user) {
      chat.crashCount = 0;
      if (chat.restartTimer) { clearTimeout(chat.restartTimer); chat.restartTimer = undefined; }
    }
    if (chat.exiting) return chat.exiting.then(() => this.#ensureWorker(chat, user));
    if (chat.worker || chat.starting) return chat.starting ?? Promise.resolve();
    const starting = this.#launchWorker(chat).finally(() => {
      if (chat.starting === starting) chat.starting = undefined;
    });
    chat.starting = starting;
    return starting;
  }

  async #launchWorker(chat: ChatRuntime): Promise<void> {
    if (chat.deleting || this.closed || chat.worker) return;
    const record = this.registry.get(chat.id);
    const credential = this.registry.getCredential(chat.id);
    if (!record || !credential) throw new Error("chat not found");
    await ensurePrivateDir(this.stateDir).catch(() => {});
    await ensurePrivateDir(join(this.stateDir, "logs"));
    await ensurePrivateDir(join(this.stateDir, "r"));
    await ensurePrivateDir(chat.paths.stateDir);
    await ensurePrivateDir(chat.paths.scratchDir);
    await ensurePrivateDir(chat.paths.sockDir);
    await ensureLogFile(chat.paths.logFile);
    const uploadDir = await this.options.daemon.uploads.directory(chat.id);

    let server: NetServer | undefined;
    let relay: ModelRelay | undefined;
    try {
      await removeSocketFile(chat.paths.controlSock);
      server = createNetServer();
      server.on("connection", (socket) => this.#handleControlConnection(chat, socket));
      await listenNet(server, chat.paths.controlSock);
      await chmod(chat.paths.controlSock, 0o600);
      chat.controlServer = server;
      relay = new ModelRelay({
        socketPath: chat.paths.modelSock,
        baseUrl: this.options.llmBaseUrl,
        apiKeyFile: this.options.llmKeyFile,
        chatModel: this.options.model,
        embeddingModel: this.options.embeddingModel,
      });
      await relay.listen();
      chat.modelRelay = relay;
      if (chat.deleting || this.closed) throw new Error("chat is stopping");

      const child = spawn(this.options.launcher, [
        "--root", this.options.directory,
        "--state", chat.paths.stateDir,
        "--scratch", chat.paths.scratchDir,
        "--sock-dir", chat.paths.sockDir,
        "--read-only", uploadDir,
      ], {
        stdio: ["pipe", "pipe", "pipe"],
        detached: true,
        env: this.options.spawnEnv ?? process.env,
      });
      chat.worker = child;
      chat.logCredential = credential;
      chat.logPending = "";
      chat.ready = false;
      chat.busy = false;
      chat.lastActivity = Date.now();

      let finish!: () => void;
      const exitPromise = new Promise<void>((resolveExit) => { finish = resolveExit; });
      chat.workerExit = exitPromise;
      let exited = false;
      const onExit = (code: number | null, signal: NodeJS.Signals | null) => {
        if (exited) return;
        exited = true;
        const handled = this.#handleWorkerExit(chat, child, code, signal);
        chat.exiting = handled;
        void handled.finally(() => {
          if (chat.exiting === handled) chat.exiting = undefined;
          finish();
        });
      };
      child.once("exit", onExit);
      child.once("error", (error) => {
        void this.#appendWorkerLog(chat, `[worker error] ${error.message}\n`);
        if (child.pid === undefined) onExit(null, null);
      });
      child.stdout?.on("data", (chunk: Buffer) => { void this.#appendWorkerLog(chat, chunk.toString("utf8")); });
      child.stderr?.on("data", (chunk: Buffer) => { void this.#appendWorkerLog(chat, chunk.toString("utf8")); });
      child.stdin?.on("error", () => {});
      const payload = JSON.stringify({
        chatId: chat.id,
        credential,
        title: record.title || "New chat",
        model: this.options.model,
        systemPrompt: this.options.systemPrompt,
        environment: this.options.environment ?? {},
      });
      child.stdin?.end(`${payload}\n`);
      chat.resetTimer = setTimeout(() => { chat.crashCount = 0; }, this.crashResetMs);
      chat.resetTimer.unref?.();
    } catch (error) {
      if (server) await closeNet(server, chat.paths.controlSock).catch(() => {});
      chat.controlServer = undefined;
      if (relay) await relay.close().catch(() => {});
      chat.modelRelay = undefined;
      throw error;
    }
  }

  async #appendWorkerLog(chat: ChatRuntime, text: string): Promise<void> {
    const credential = chat.logCredential;
    let output = text;
    if (credential) {
      const combined = `${chat.logPending ?? ""}${text}`;
      const redacted = combined.replaceAll(credential, "[redacted]");
      let hold = 0;
      for (let length = Math.min(credential.length - 1, redacted.length); length > 0; length -= 1) {
        if (credential.startsWith(redacted.slice(-length))) { hold = length; break; }
      }
      chat.logPending = hold > 0 ? redacted.slice(-hold) : "";
      output = hold > 0 ? redacted.slice(0, -hold) : redacted;
    }
    if (!output) return;
    chat.logChain = chat.logChain.then(() => appendFile(chat.paths.logFile, output, { mode: 0o600 })).catch(() => {});
    await chat.logChain;
  }

  async #logResearch(chat: ChatRuntime, event: ResearchLogEvent): Promise<void> {
    const line = `${JSON.stringify({ time: new Date().toISOString(), chatId: chat.id, ...event })}\n`;
    chat.researchChain = chat.researchChain.then(async () => {
      await ensureLogFile(chat.paths.researchLog);
      await appendFile(chat.paths.researchLog, line, { mode: 0o600 });
    }).catch(() => {});
    await chat.researchChain;
  }

  async #handleWorkerExit(chat: ChatRuntime, child: ChildProcess, _code: number | null, _signal: NodeJS.Signals | null): Promise<void> {
    if (chat.worker !== child) return;
    chat.worker = undefined;
    if (chat.resetTimer) { clearTimeout(chat.resetTimer); chat.resetTimer = undefined; }
    await this.#closeWorkerSockets(chat);
    if (chat.deleting) return;
    if (!this.closed) await this.#sendMeta(chat, { ...chat.lastMeta, status: "offline", updatedAt: Date.now() });
    if (chat.stopping || this.closed || chat.deleting) return;
    chat.crashCount += 1;
    if (chat.crashCount >= 5) {
      await this.#forwardToClassic(chat, {
        op: "event", sessionId: chat.id, t: "notice", level: "error",
        text: "Chat crashed 5 times and is waiting for you to open it again.",
      });
      return;
    }
    const delay = Math.min(this.crashBackoffMs * 2 ** (chat.crashCount - 1), 5000);
    chat.restartTimer = setTimeout(() => {
      chat.restartTimer = undefined;
      if (!chat.deleting && !this.closed && !chat.worker) {
        void this.#ensureWorker(chat, false).catch(() => {});
      }
    }, delay);
    chat.restartTimer.unref?.();
  }

  async #closeWorkerSockets(chat: ChatRuntime): Promise<void> {
    const socket = chat.workerSocket;
    chat.workerSocket = undefined;
    chat.ready = false;
    socket?.destroy();
    for (const other of chat.controlSockets) other.destroy();
    chat.controlSockets.clear();
    const server = chat.controlServer;
    chat.controlServer = undefined;
    if (server) await closeNet(server, chat.paths.controlSock).catch(() => {});
    const relay = chat.modelRelay;
    chat.modelRelay = undefined;
    if (relay) await relay.close().catch(() => {});
  }

  #killChild(child: ChildProcess, signal: NodeJS.Signals): void {
    if (child.exitCode !== null || child.signalCode !== null) return;
    if (child.pid !== undefined) {
      try { process.kill(-child.pid, signal); } catch { /* already gone */ }
      try { child.kill(signal); } catch { /* already gone */ }
    }
  }

  async #terminateChild(child: ChildProcess, exit: Promise<void> | undefined): Promise<void> {
    this.#killChild(child, "SIGTERM");
    const done = exit ?? Promise.resolve();
    let timer: ReturnType<typeof setTimeout> | undefined;
    await Promise.race([
      done,
      new Promise<void>((resolveWait) => { timer = setTimeout(resolveWait, this.stopGraceMs); timer.unref?.(); }),
    ]);
    if (timer) clearTimeout(timer);
    if (child.exitCode === null && child.signalCode === null) {
      this.#killChild(child, "SIGKILL");
      await done;
    }
  }

  async #stopWorker(chat: ChatRuntime): Promise<void> {
    if (!chat.worker) return;
    chat.stopping = true;
    const child = chat.worker;
    const exit = chat.workerExit;
    if (chat.resetTimer) { clearTimeout(chat.resetTimer); chat.resetTimer = undefined; }
    try {
      await this.#terminateChild(child, exit);
      if (exit) await exit;
    } finally {
      chat.stopping = false;
    }
  }

  async #checkIdle(): Promise<void> {
    if (this.closed) return;
    const now = Date.now();
    for (const chat of this.chats.values()) {
      if (!chat.worker || chat.stopping || chat.deleting || chat.busy || chat.queue.length > 0) continue;
      if (now - chat.lastActivity < this.idleMs) continue;
      await this.#stopWorker(chat).catch(() => {});
    }
  }

  async #startResearch(chat: ChatRuntime): Promise<void> {
    if (chat.research) return;
    await ensurePrivateDir(chat.paths.sockDir);
    const research = new ResearchSocket(chat.paths.researchSock, {
      searxngUrl: this.options.searxngUrl,
      timeoutMs: this.options.researchTimeoutMs,
      maxResponseBytes: this.options.researchMaxResponseBytes,
      onEvent: (event) => { void this.#logResearch(chat, event); },
    });
    await research.listen();
    chat.research = research;
  }

  async #stopResearch(chat: ChatRuntime): Promise<void> {
    const research = chat.research;
    if (!research) return;
    chat.research = undefined;
    await research.close();
  }

  async #deleteChat(chat: ChatRuntime): Promise<void> {
    chat.deleting = true;
    if (chat.restartTimer) { clearTimeout(chat.restartTimer); chat.restartTimer = undefined; }
    if (chat.resetTimer) { clearTimeout(chat.resetTimer); chat.resetTimer = undefined; }
    if (chat.starting) await chat.starting.catch(() => {});
    if (chat.exiting) await chat.exiting.catch(() => {});
    if (chat.worker) await this.#stopWorker(chat);
    else if (chat.workerExit) await chat.workerExit.catch(() => {});
    await this.#stopResearch(chat);
    await this.#closeWorkerSockets(chat);
    await this.#forwardToClassic(chat, { op: "event", sessionId: chat.id, t: "removed" });
    chat.classic?.destroy();
    chat.classic = undefined;
    this.chats.delete(chat.id);
    await this.registry.delete(chat.id);
    await rm(chat.paths.stateDir, { recursive: true, force: true });
    await rm(chat.paths.scratchDir, { recursive: true, force: true });
    await rm(chat.paths.sockDir, { recursive: true, force: true });
    await this.options.daemon.uploads.remove(chat.id);
    await rm(chat.paths.logFile, { force: true });
    await rm(chat.paths.researchLog, { force: true });
  }

  async #shutdownChat(chat: ChatRuntime): Promise<void> {
    chat.stopping = true;
    if (chat.restartTimer) { clearTimeout(chat.restartTimer); chat.restartTimer = undefined; }
    if (chat.resetTimer) { clearTimeout(chat.resetTimer); chat.resetTimer = undefined; }
    if (chat.starting) await chat.starting.catch(() => {});
    if (chat.exiting) await chat.exiting.catch(() => {});
    if (chat.worker) await this.#stopWorker(chat).catch(() => {});
    else if (chat.workerExit) await chat.workerExit.catch(() => {});
    await this.#stopResearch(chat).catch(() => {});
    await this.#closeWorkerSockets(chat).catch(() => {});
    chat.classic?.destroy();
    chat.classic = undefined;
  }
}
