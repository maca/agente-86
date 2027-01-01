import { createServer as createHttpServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import { createConnection, createServer as createNetServer, type Socket } from "node:net";
import { chmod, lstat, mkdir, readFile, rm } from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import {
  allCapabilities,
  decodeAgentRecord,
  decodeCommand,
  defaultSocketPath,
  decodeFrameLine,
  decodeQueueList,
  decodeServerEvent,
  decodeTaskRecord,
  decodeToolState,
  decodeWireMessage,
  encodeExtensionFrame,
  MAX_FIELD_CHARS,
  MAX_FRAME_BYTES,
  MAX_MESSAGES_PER_SESSION,
  MAX_SNAPSHOT_BUFFER_BYTES,
  normalizeSessionMeta,
  ProtocolError,
  readOnlyCapabilities,
  truncateFields,
  type AgentRecord,
  type ApprovalRecord,
  type Command,
  type ExtensionFrame,
  type QueueItem,
  type ServerEvent,
  type SessionCapabilities,
  type SessionMeta,
  type Snapshot,
  type TaskRecord,
  type ToolState,
  type WireMessage,
} from "./protocol.ts";
import { agentNamePrefix } from "./agents.ts";
import { ApprovalError, PassApprovals, promptKey, resolvePassScopes, type Approval, type Resolution } from "./pass-approvals.ts";
import { approvalTargets, pidNamespace, type ApprovalTarget, type LinkableSession } from "./approval-links.ts";
import { LoginLimiter, parsePasswordHash, SessionTable, verifyPassword, type PasswordHash } from "./auth.ts";
import { FileTransfers } from "./daemon-files.ts";
import { DownloadTickets, validDownloadId } from "./download-tickets.ts";
import { UploadError, UploadStore } from "./uploads.ts";
import { PasskeyService } from "./passkeys.ts";

export { MAX_FIELD_CHARS, MAX_FRAME_BYTES, MAX_MESSAGES_PER_SESSION };
export const MAX_QUEUE_ITEMS = 100;
export const DEFAULT_ENDED_TTL_MS = 5 * 60_000;
export const MAX_ENDED_CHILDREN = 50;
const MAX_HTTP_BODY = 1024 * 1024;
const UPLOAD_PRUNE_INTERVAL_MS = 60 * 60_000;

export interface SessionState {
  meta: SessionMeta;
  messages: WireMessage[];
  partial: WireMessage | null;
  tools: ToolState[];
  tasks: TaskRecord[];
  queue: QueueItem[];
  seq: number;
  endedAt?: number;
}

type EventListener = (event: ServerEvent) => void;

const truncated = truncateFields;

function messageBlocks(message: WireMessage): Record<string, unknown>[] {
  if (Array.isArray(message.content)) {
    return message.content.map((block) => {
      if (block !== null && typeof block === "object" && !Array.isArray(block)) {
        return { ...(block as Record<string, unknown>) };
      }
      return { type: "text", text: String(block ?? "") };
    });
  }
  if (typeof message.content === "string") return [{ type: "text", text: message.content }];
  return [];
}

function appendDelta(partial: WireMessage | null, contentIndex: number, kind: "text" | "thinking", delta: string): WireMessage {
  const message: WireMessage = partial ?? { role: "assistant", content: [] };
  const blocks = messageBlocks(message);
  while (blocks.length <= contentIndex) blocks.push(kind === "text" ? { type: "text", text: "" } : { type: "thinking", thinking: "" });
  const block = blocks[contentIndex];
  if (kind === "text") {
    if (block.type !== "text") {
      blocks[contentIndex] = { type: "text", text: delta };
    } else {
      block.text = `${typeof block.text === "string" ? block.text : ""}${delta}`;
    }
  } else if (block.type !== "thinking") {
    blocks[contentIndex] = { type: "thinking", thinking: delta };
  } else {
    block.thinking = `${typeof block.thinking === "string" ? block.thinking : ""}${delta}`;
  }
  return { ...message, content: blocks };
}

function metaWithId(value: unknown, sessionId: string): SessionMeta {
  const input = value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};
  return truncated(normalizeSessionMeta({ ...input, id: sessionId })) as SessionMeta;
}

function isChildMeta(meta: SessionMeta): boolean {
  return typeof meta.agentId === "string" || (typeof meta.parentId === "string" && meta.parentId.length > 0);
}

function isFinalAgentStatus(status: AgentRecord["status"]): boolean {
  return status === "completed" || status === "failed" || status === "aborted" || status === "stopped" || status === "ended";
}

function agentNameMatches(meta: SessionMeta, agent: AgentRecord): boolean {
  if (meta.agentId !== undefined) return meta.agentId === agent.id;
  const prefix = agentNamePrefix(meta.name);
  return prefix !== undefined && agent.id.toLowerCase().startsWith(prefix);
}

function mergeAgentMeta(
  meta: SessionMeta,
  parentSessionId: string,
  agent: AgentRecord,
  now: number,
): SessionMeta {
  const exact = meta.parentId === parentSessionId && meta.linkage === "exact";
  const capabilities = meta.capabilities ?? { ...allCapabilities };
  let next: SessionMeta = {
    ...meta,
    parentId: parentSessionId,
    linkage: exact ? "exact" : "inferred",
    agentId: agent.id,
    agentType: agent.type ?? meta.agentType,
    agentDescription: agent.description ?? meta.agentDescription,
    agentStatus: agent.status ?? meta.agentStatus,
    depth: agent.depth ?? meta.depth ?? 1,
    order: agent.order ?? meta.order,
    createdAt: agent.createdAt ?? meta.createdAt,
    startedAt: agent.startedAt ?? meta.startedAt,
    completedAt: agent.completedAt ?? meta.completedAt,
    updatedAt: now,
    capabilities: {
      ...capabilities,
      newSession: false,
    },
  };
  if (isFinalAgentStatus(agent.status)) {
    next = {
      ...next,
      status: "ended",
      controllable: false,
      capabilities: { ...readOnlyCapabilities },
      updatedAt: now,
    };
  } else if (agent.status === "running" && (next.status === "ended" || next.status === "offline")) {
    next.status = "running";
  }
  return next;
}

export interface SessionHubOptions {
  endedTtlMs?: number;
  maxEndedChildren?: number;
  now?: () => number;
}

export class SessionHub {
  readonly sessions = new Map<string, SessionState>();
  readonly rootAgents = new Map<string, AgentRecord[]>();
  readonly endedTtlMs: number;
  readonly maxEndedChildren: number;
  private readonly now: () => number;
  private listeners = new Set<EventListener>();

  constructor(options: SessionHubOptions = {}) {
    this.endedTtlMs = options.endedTtlMs ?? DEFAULT_ENDED_TTL_MS;
    this.maxEndedChildren = options.maxEndedChildren ?? MAX_ENDED_CHILDREN;
    this.now = options.now ?? (() => Date.now());
  }

  subscribe(listener: EventListener): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  private emit(event: ServerEvent): void {
    for (const listener of this.listeners) listener(event);
  }

  private emitSessions(): void {
    this.emit({ t: "sessions", sessions: this.listMeta() });
  }

  private nextSeq(state: SessionState): number {
    state.seq += 1;
    return state.seq;
  }

  private emitSession(sessionId: string, event: Record<string, unknown>): void {
    const state = this.sessions.get(sessionId);
    if (!state) return;
    const seq = this.nextSeq(state);
    this.emit({ ...event, sessionId, seq } as ServerEvent);
  }

  listMeta(): SessionMeta[] {
    return [...this.sessions.values()].map((state) => state.meta);
  }

  agentsForParent(parentSessionId: string): AgentRecord[] {
    return (this.rootAgents.get(parentSessionId) ?? []).map((agent) => ({ ...agent }));
  }

  ensure(sessionId: string, meta?: unknown): SessionState {
    let state = this.sessions.get(sessionId);
    if (!state) {
      state = {
        meta: metaWithId(meta, sessionId),
        messages: [],
        partial: null,
        tools: [],
        tasks: [],
        queue: [],
        seq: 0,
      };
      state.meta.id = sessionId;
      this.sessions.set(sessionId, state);
    } else if (meta !== undefined) {
      state.meta = metaWithId(meta, sessionId);
    }
    return state;
  }

  private lookupAgent(sessionId: string, meta: SessionMeta): { parentId: string; agent: AgentRecord } | undefined {
    const candidates: { parentId: string; agent: AgentRecord }[] = [];
    for (const [parentId, agents] of this.rootAgents) {
      if (parentId === sessionId) continue;
      for (const agent of agents) {
        if (meta.parentId && meta.parentId !== parentId) continue;
        if (!agentNameMatches(meta, agent)) continue;
        candidates.push({ parentId, agent });
      }
    }
    if (candidates.length !== 1) return undefined;
    return candidates[0];
  }

  private preserveLifecycle(state: SessionState, incoming: SessionMeta): SessionMeta {
    const existing = state.meta;
    let next = incoming;
    if (existing.agentId && !next.agentId) {
      next = {
        ...next,
        parentId: existing.parentId,
        linkage: existing.linkage,
        agentId: existing.agentId,
        agentType: existing.agentType,
        agentDescription: existing.agentDescription,
        agentStatus: existing.agentStatus,
        depth: existing.depth,
        order: existing.order,
        createdAt: existing.createdAt,
        startedAt: existing.startedAt,
        completedAt: existing.completedAt,
        capabilities: next.capabilities ?? existing.capabilities,
      };
    } else if (existing.parentId && !next.parentId) {
      next = { ...next, parentId: existing.parentId, linkage: existing.linkage };
    }
    if (existing.agentStatus && isFinalAgentStatus(existing.agentStatus)) {
      next = {
        ...next,
        status: "ended",
        controllable: false,
        capabilities: { ...readOnlyCapabilities },
        agentStatus: existing.agentStatus,
        completedAt: existing.completedAt ?? next.completedAt,
      };
    }
    return next;
  }

  private updateMeta(sessionId: string, value: unknown): SessionState {
    const state = this.ensure(sessionId);
    let incoming = metaWithId(value, sessionId);
    incoming = this.preserveLifecycle(state, incoming);
    if (!incoming.parentId || !incoming.agentId) {
      const linked = this.lookupAgent(sessionId, incoming);
      if (linked) incoming = mergeAgentMeta(incoming, linked.parentId, linked.agent, this.now());
    }
    state.meta = incoming;
    if (incoming.status !== "ended") state.endedAt = undefined;
    return state;
  }

  setMeta(sessionId: string, value: unknown): SessionMeta {
    const state = this.updateMeta(sessionId, value);
    this.emitSession(sessionId, { t: "meta", meta: state.meta });
    this.emitSessions();
    return state.meta;
  }

  setMessages(sessionId: string, messages: unknown[], meta?: unknown, publish = true): void {
    const state = meta === undefined ? this.ensure(sessionId) : this.updateMeta(sessionId, meta);
    state.messages = messages.slice(-MAX_MESSAGES_PER_SESSION).map((message) => truncated(decodeWireMessage(message)) as WireMessage);
    state.partial = null;
    state.tools = [];
    state.tasks = [];
    state.queue = [];
    state.seq += 1;
    if (meta !== undefined) this.emitSession(sessionId, { t: "meta", meta: state.meta });
    if (publish) this.emitSessions();
  }

  setTasks(sessionId: string, tasks: unknown[]): TaskRecord[] {
    const isNew = !this.sessions.has(sessionId);
    const state = this.ensure(sessionId);
    state.tasks = tasks.map((task) => truncated(decodeTaskRecord(task)) as TaskRecord);
    this.emitSession(sessionId, { t: "tasks", tasks: [...state.tasks] });
    if (isNew) this.emitSessions();
    return state.tasks;
  }

  setQueue(sessionId: string, queue: unknown[]): QueueItem[] {
    const isNew = !this.sessions.has(sessionId);
    const state = this.ensure(sessionId);
    const normalized = decodeQueueList(queue)
      .map((item) => truncated(item) as QueueItem)
      .slice(-MAX_QUEUE_ITEMS);
    state.queue = normalized;
    this.emitSession(sessionId, { t: "queue", queue: [...state.queue] });
    if (isNew) this.emitSessions();
    return state.queue;
  }

  setAgents(parentSessionId: string, agents: unknown[]): void {
    const normalized: AgentRecord[] = [];
    for (const raw of agents) {
      try {
        const decoded = decodeAgentRecord(truncated(raw)) as AgentRecord;
        normalized.push({ ...decoded, parentSessionId: decoded.parentSessionId ?? parentSessionId });
      } catch {
        // One malformed agent row must not drop the rest of the registry update.
      }
    }
    this.rootAgents.set(parentSessionId, normalized);
    const now = this.now();
    for (const agent of normalized) {
      const matches = [...this.sessions.values()].filter((state) =>
        state.meta.id !== parentSessionId &&
        (!state.meta.parentId || state.meta.parentId === parentSessionId) &&
        agentNameMatches(state.meta, agent)
      );
      if (matches.length !== 1) continue;
      const state = matches[0];
      const next = mergeAgentMeta(state.meta, parentSessionId, agent, now);
      if (JSON.stringify(next) === JSON.stringify(state.meta)) continue;
      state.meta = next;
      if (isFinalAgentStatus(agent.status)) state.endedAt = now;
      this.emitSession(state.meta.id, { t: "meta", meta: state.meta });
      this.emitSessions();
    }
    this.enforceEndedLimits();
  }

  retainEnded(sessionId: string, statusOverride?: AgentRecord["status"]): void {
    const state = this.sessions.get(sessionId);
    if (!state) return;
    const now = this.now();
    const finalStatus = state.meta.agentStatus && isFinalAgentStatus(state.meta.agentStatus)
      ? state.meta.agentStatus
      : statusOverride ?? "ended";
    state.meta = {
      ...state.meta,
      status: "ended",
      controllable: false,
      capabilities: { ...readOnlyCapabilities },
      agentStatus: finalStatus,
      completedAt: state.meta.completedAt ?? now,
      updatedAt: now,
    };
    state.endedAt = now;
    this.emitSession(sessionId, { t: "meta", meta: state.meta });
    this.emitSessions();
    this.enforceEndedLimits();
  }

  private removeNow(sessionId: string): void {
    const state = this.sessions.get(sessionId);
    if (!state) return;
    const seq = this.nextSeq(state);
    this.sessions.delete(sessionId);
    this.emit({ t: "removed", sessionId, seq });
    this.emitSessions();
  }

  private enforceEndedLimits(): void {
    const ended = [...this.sessions.values()]
      .filter((state) => isChildMeta(state.meta) && state.meta.status === "ended" && state.endedAt !== undefined)
      .sort((left, right) => (left.endedAt ?? 0) - (right.endedAt ?? 0));
    while (ended.length > this.maxEndedChildren) {
      const oldest = ended.shift();
      if (oldest) this.removeNow(oldest.meta.id);
    }
  }

  pruneEnded(now = this.now()): string[] {
    const removed: string[] = [];
    for (const [sessionId, state] of [...this.sessions]) {
      if (!isChildMeta(state.meta) || state.meta.status !== "ended" || state.endedAt === undefined) continue;
      if (now - state.endedAt < this.endedTtlMs) continue;
      this.removeNow(sessionId);
      removed.push(sessionId);
    }
    for (const [rootId, agents] of [...this.rootAgents]) {
      if (!this.sessions.has(rootId)) {
        this.rootAgents.delete(rootId);
        continue;
      }
      const fresh = agents.filter((agent) => {
        if (!isFinalAgentStatus(agent.status)) return true;
        const stamp = agent.updatedAt ?? agent.completedAt ?? 0;
        return now - stamp < this.endedTtlMs;
      });
      if (fresh.length === 0) this.rootAgents.delete(rootId);
      else if (fresh.length !== agents.length) this.rootAgents.set(rootId, fresh);
    }
    return removed;
  }

  offline(sessionId: string): void {
    const state = this.sessions.get(sessionId);
    if (!state) return;
    if (isChildMeta(state.meta)) {
      this.retainEnded(sessionId);
      return;
    }
    const now = this.now();
    state.meta = { ...state.meta, status: "offline", updatedAt: now };
    this.emitSession(sessionId, { t: "meta", meta: state.meta });
    for (const [childId, child] of this.sessions) {
      if (child.meta.parentId !== sessionId) continue;
      if (child.meta.status === "ended") continue;
      child.meta = { ...child.meta, status: "offline", updatedAt: now };
      this.emitSession(childId, { t: "meta", meta: child.meta });
    }
    this.emitSessions();
  }

  remove(sessionId: string): void {
    const state = this.sessions.get(sessionId);
    if (!state) return;
    if (isChildMeta(state.meta)) {
      this.retainEnded(sessionId);
      return;
    }
    const descendants: string[] = [];
    const frontier = [sessionId];
    while (frontier.length > 0) {
      const parentId = frontier.shift()!;
      for (const [childId, child] of this.sessions) {
        if (child.meta.parentId !== parentId) continue;
        if (childId === sessionId || descendants.includes(childId)) continue;
        descendants.push(childId);
        frontier.push(childId);
      }
    }
    this.rootAgents.delete(sessionId);
    this.removeNow(sessionId);
    for (const childId of descendants) {
      const child = this.sessions.get(childId);
      if (!child) continue;
      if (child.meta.status !== "ended") this.retainEnded(childId);
    }
  }

  applyEvent(sessionId: string, value: Record<string, unknown>): void {
    const event = truncated(decodeServerEvent({ ...value, sessionId })) as ServerEvent;
    if (event.t === "removed") {
      this.remove(sessionId);
      return;
    }
    const isNew = !this.sessions.has(sessionId);
    const state = this.ensure(sessionId);
    if (isNew && event.t !== "meta") this.emitSessions();
    switch (event.t) {
      case "meta":
        this.setMeta(sessionId, event.meta);
        break;
      case "message": {
        const message = truncated(event.message) as WireMessage;
        state.messages.push(message);
        if (state.messages.length > MAX_MESSAGES_PER_SESSION) state.messages.splice(0, state.messages.length - MAX_MESSAGES_PER_SESSION);
        if (message.role === "assistant") state.partial = null;
        if (message.role === "toolResult") {
          const toolCallId = message.toolCallId;
          if (typeof toolCallId === "string") state.tools = state.tools.filter((tool) => tool.toolCallId !== toolCallId);
        }
        this.emitSession(sessionId, { t: "message", message });
        break;
      }
      case "partial":
        state.partial = event.message === null ? null : truncated(event.message) as WireMessage;
        this.emitSession(sessionId, { t: "partial", message: state.partial });
        break;
      case "delta":
        state.partial = appendDelta(state.partial, event.contentIndex, event.kind, event.delta);
        this.emitSession(sessionId, {
          t: "delta",
          contentIndex: event.contentIndex,
          kind: event.kind,
          delta: event.delta,
        });
        break;
      case "tool": {
        const tool = decodeToolState(truncated(event.tool)) as ToolState;
        const index = state.tools.findIndex((item) => item.toolCallId === tool.toolCallId);
        if (index < 0) state.tools.push(tool);
        else state.tools[index] = tool;
        this.emitSession(sessionId, { t: "tool", tool });
        break;
      }
      case "tasks":
        state.tasks = event.tasks.map((task) => truncated(task) as TaskRecord);
        this.emitSession(sessionId, { t: "tasks", tasks: [...state.tasks] });
        break;
      case "queue":
        state.queue = event.queue
          .map((item) => truncated(item) as QueueItem)
          .slice(-MAX_QUEUE_ITEMS);
        this.emitSession(sessionId, { t: "queue", queue: [...state.queue] });
        break;
      case "notice":
        this.emitSession(sessionId, { t: "notice", level: event.level, text: event.text });
        break;
      case "sessions":
        break;
    }
  }

  snapshot(sessionId: string): Snapshot | undefined {
    const state = this.sessions.get(sessionId);
    if (!state) return undefined;
    return {
      meta: state.meta,
      messages: [...state.messages],
      partial: state.partial,
      tools: [...state.tools],
      tasks: [...state.tasks],
      queue: [...state.queue],
      seq: state.seq,
    };
  }
}

export function createHub(options: SessionHubOptions = {}): SessionHub {
  return new SessionHub(options);
}

export interface DaemonOptions {
  port?: number;
  host?: string;
  /** Listen for HTTP/SSE on this unix socket instead of host and port. */
  listenSocket?: string;
  sockPath?: string;
  staticDir?: string;
  /** A `scrypt$…` hash line; with neither this nor passwordFile the UI is unauthenticated. */
  passwordHash?: string;
  passwordFile?: string;
  /** Stored WebAuthn credentials; defaults next to the extension socket. */
  passkeysFile?: string;
  sessionIdleMs?: number;
  sessionMaxAgeMs?: number;
  /** How often expired sessions are dropped and their streams closed. */
  sessionSweepMs?: number;
  loginBackoffMs?: number;
  endedTtlMs?: number;
  maxEndedChildren?: number;
  maintenanceIntervalMs?: number;
  /** Directories whose pass-sandbox prompts browsers may answer; none disables approvals. */
  passScopes?: string[];
  passSshHost?: string;
  /** PASS_SANDBOX_SCOPE the scopes were launched with. */
  passScopeSalt?: string;
  passGateSock?: string;
  passRetryMs?: number;
  /** Time allowed for the extension's first file reply and each requested chunk. */
  fileTimeoutMs?: number;
  fileStallMs?: number;
  maxFileTransfers?: number;
  downloadTicketTtlMs?: number;
  maxDownloadTickets?: number;
  maxDownloadTicketsPerLogin?: number;
  uploadDir?: string;
  uploadTtlMs?: number;
  maxUploadBytes?: number;
  /** Answers requests under /api/durable after auth and origin checks; true when handled. */
  extraRoutes?: (request: IncomingMessage, response: ServerResponse, url: URL) => boolean | Promise<boolean>;
}

export interface Daemon {
  port?: number;
  listenSocket?: string;
  sockPath: string;
  sessions: Map<string, SessionState>;
  hub: SessionHub;
  approvals?: PassApprovals;
  uploads: UploadStore;
  close(): Promise<void>;
}

interface PendingHello {
  sessionId: string;
  session: SessionMeta;
}

interface PendingSnapshot {
  sessionId: string;
  snapshotId: string;
  messages: WireMessage[];
  buffered: ExtensionFrame[];
  bytes: number;
}

async function resolvePassword(options: DaemonOptions): Promise<PasswordHash | undefined> {
  if (options.passwordFile) {
    let raw: string;
    try {
      raw = await readFile(options.passwordFile, "utf8");
    } catch (error) {
      throw new Error(`cannot read password file ${options.passwordFile}: ${error instanceof Error ? error.message : String(error)}`);
    }
    try {
      return parsePasswordHash(raw);
    } catch (error) {
      throw new Error(`password file ${options.passwordFile}: ${error instanceof Error ? error.message : String(error)}`);
    }
  }
  return options.passwordHash === undefined ? undefined : parsePasswordHash(options.passwordHash);
}

function requestOrigin(request: IncomingMessage): string | undefined {
  const host = request.headers.host;
  if (!host) return undefined;
  const forwarded = request.headers["x-forwarded-proto"];
  const header = Array.isArray(forwarded) ? forwarded[0] : forwarded;
  const proto = header?.split(",")[0].trim() || "http";
  return `${proto}://${host}`;
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

function probeSocket(sockPath: string): Promise<boolean> {
  return new Promise((resolveProbe) => {
    const probe = createConnection(sockPath);
    const finish = (live: boolean) => {
      probe.removeAllListeners();
      probe.destroy();
      resolveProbe(live);
    };
    probe.once("connect", () => finish(true));
    probe.once("error", () => finish(false));
  });
}

async function removeStaleSocket(sockPath: string): Promise<void> {
  try {
    await lstat(sockPath);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return;
    throw error;
  }
  if (await probeSocket(sockPath)) throw new Error(`pi-webchat daemon already listening at ${sockPath}`);
  await rm(sockPath, { force: true });
}

function json(response: ServerResponse, status: number, value: unknown, headers: Record<string, string> = {}): void {
  const body = JSON.stringify(value);
  response.writeHead(status, { ...headers, "content-type": "application/json; charset=utf-8", "content-length": Buffer.byteLength(body) });
  response.end(body);
}

function text(response: ServerResponse, status: number, body: string, type = "text/plain; charset=utf-8", headers: Record<string, string> = {}): void {
  response.writeHead(status, { "content-type": type, "content-length": Buffer.byteLength(body), ...headers });
  response.end(body);
}

async function body(request: IncomingMessage): Promise<string> {
  let size = 0;
  const chunks: Buffer[] = [];
  for await (const chunk of request) {
    const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    size += buffer.length;
    if (size > MAX_HTTP_BODY) throw new ProtocolError("request body too large");
    chunks.push(buffer);
  }
  return Buffer.concat(chunks).toString("utf8");
}

function listen(server: Server | ReturnType<typeof createNetServer>, ...args: unknown[]): Promise<void> {
  return new Promise((resolveListen, reject) => {
    server.once("error", reject);
    (server.listen as (...values: unknown[]) => void)(...args, () => {
      server.off("error", reject);
      resolveListen();
    });
  });
}

function closeServer(server: Server | ReturnType<typeof createNetServer>): Promise<void> {
  if (!server.listening) return Promise.resolve();
  return new Promise((resolveClose) => server.close(() => resolveClose()));
}

async function passApprovals(options: DaemonOptions, authenticated: boolean): Promise<PassApprovals | undefined> {
  const dirs = options.passScopes ?? [];
  if (dirs.length === 0 && !options.passSshHost) return undefined;
  if (dirs.length === 0 || !options.passSshHost) throw new Error("pass approvals need both --pass-scope and --pass-ssh-host");
  if (!authenticated) throw new Error("pass approvals need a password file; refusing to expose them unauthenticated");
  return new PassApprovals({
    scopes: await resolvePassScopes(dirs, options.passScopeSalt ?? ""),
    sshHost: options.passSshHost,
    salt: options.passScopeSalt ?? "",
    gateSock: options.passGateSock,
    retryMinMs: options.passRetryMs,
    retryMaxMs: options.passRetryMs === undefined ? undefined : options.passRetryMs * 4,
  });
}

type PublicApproval = Omit<Approval, "pids"> & { targets: ApprovalTarget[] };

interface ApprovalsEvent {
  t: "approvals";
  approvals: PublicApproval[];
}

/** The browser gets the sessions a prompt is linked to, never the process chain itself. */
function publicApproval(approval: Approval, targets: ApprovalTarget[]): PublicApproval {
  const { pids: _pids, ...rest } = approval;
  return { ...rest, targets };
}

/** What a session keeps of a prompt: never the unlock command, which only the live mirror shows. */
function pendingRecord(approval: PublicApproval, link: "process" | "ancestor"): ApprovalRecord {
  const action = approval.params.find((param) => param.label === "action")?.value.replace(/\s+/g, " ").trim().slice(0, 1024);
  return {
    phase: "pending",
    id: approval.id,
    scope: approval.scope,
    kind: approval.kind,
    entry: approval.entry,
    dir: approval.dir,
    ...(action ? { action } : {}),
    link,
  };
}

function commandCapability(command: Command): keyof SessionCapabilities {
  switch (command.action) {
    case "prompt":
      return command.mode === "steer" ? "steer" : command.mode === "followUp" ? "followUp" : "prompt";
    case "abort":
      return "abort";
    case "compact":
      return "compact";
    case "clearQueue":
      return "steer";
    case "new":
      return "newSession";
    case "model":
      return "model";
    case "thinking":
      return "thinking";
  }
}

function commandAllowed(capabilities: SessionCapabilities, command: Command): boolean {
  if (command.action === "clearQueue") return capabilities.steer || capabilities.followUp;
  return capabilities[commandCapability(command)] !== false;
}

function sameOrigin(request: IncomingMessage): boolean {
  const origin = request.headers.origin;
  if (origin === undefined) return true;
  try {
    return new URL(origin).host === request.headers.host;
  } catch {
    return false;
  }
}

const staticPlaceholders: Record<string, { body: string; type: string }> = {
  "index.html": { body: "<!doctype html><html><body><h1>pi-webchat</h1><p>Frontend bundle not built.</p></body></html>", type: "text/html; charset=utf-8" },
  "main.js": { body: "// Frontend bundle not built.\n", type: "text/javascript; charset=utf-8" },
  "styles.css": { body: "/* Frontend styles not built. */\n", type: "text/css; charset=utf-8" },
};

export async function startDaemon(options: DaemonOptions = {}): Promise<Daemon> {
  const hub = createHub({
    endedTtlMs: options.endedTtlMs,
    maxEndedChildren: options.maxEndedChildren,
  });
  const listenSocket = options.listenSocket;
  if (listenSocket !== undefined) {
    if (!listenSocket.startsWith("/") || listenSocket.includes("\0") || Buffer.byteLength(listenSocket) > 103) {
      throw new Error("listen socket needs an absolute unix socket path of at most 103 bytes");
    }
    if (options.port !== undefined || options.host !== undefined) {
      throw new Error("give either a listen socket or host and port, not both");
    }
  }
  const portOption = options.port ?? 8787;
  const host = options.host ?? "127.0.0.1";
  const sockPath = options.sockPath ?? defaultSocketPath();
  if (listenSocket !== undefined && listenSocket === sockPath) throw new Error("listen socket must differ from the extension socket");
  const staticDir = options.staticDir ?? resolve("frontend/static");
  const password = await resolvePassword(options);
  const passkeys = password
    ? await PasskeyService.open({
      file: options.passkeysFile ?? join(dirname(sockPath), "passkeys.json"),
      rpName: "pi-webchat",
    })
    : undefined;
  const sessions = new SessionTable({ idleMs: options.sessionIdleMs, maxAgeMs: options.sessionMaxAgeMs });
  const limiter = new LoginLimiter({ baseDelayMs: options.loginBackoffMs });
  let loginInFlight = false;
  const approvals = await passApprovals(options, password !== undefined);
  const httpServer = createHttpServer();
  const extensionServer = createNetServer();
  const socketSessions = new Map<Socket, Set<string>>();
  const sessionOwner = new Map<string, Socket>();
  const extensionSockets = new Set<Socket>();
  const pendingHellos = new Map<Socket, PendingHello>();
  const pendingSnapshots = new Map<Socket, PendingSnapshot>();
  const fileTransfers = new FileTransfers({ timeoutMs: options.fileTimeoutMs, stallMs: options.fileStallMs, maxConcurrent: options.maxFileTransfers });
  const downloadTickets = new DownloadTickets({
    ttlMs: options.downloadTicketTtlMs,
    maxTickets: options.maxDownloadTickets,
    maxTicketsPerLogin: options.maxDownloadTicketsPerLogin,
  });
  const uploads = new UploadStore({
    root: options.uploadDir,
    ttlMs: options.uploadTtlMs,
    maxBytes: options.maxUploadBytes,
  });
  const sseClients = new Map<ServerResponse, { keepalive: ReturnType<typeof setInterval>; token?: string }>();
  const httpSockets = new Set<Socket>();
  let closed = false;

  function liveOwner(sessionId: string): Socket | undefined {
    const owner = sessionOwner.get(sessionId);
    if (!owner) return undefined;
    if (owner.destroyed) {
      release(owner, sessionId, true);
      return undefined;
    }
    return owner;
  }

  function claim(socket: Socket, sessionId: string): void {
    sessionOwner.set(sessionId, socket);
    let ids = socketSessions.get(socket);
    if (!ids) {
      ids = new Set();
      socketSessions.set(socket, ids);
    }
    ids.add(sessionId);
  }

  function release(socket: Socket, sessionId: string, markOffline: boolean): void {
    if (sessionOwner.get(sessionId) === socket) sessionOwner.delete(sessionId);
    socketSessions.get(socket)?.delete(sessionId);
    fileTransfers.closeSession(sessionId, socket);
    if (markOffline && !sessionOwner.has(sessionId)) hub.offline(sessionId);
    publishApprovals();
  }

  function rejectForeign(socket: Socket, sessionId: string, frameDescription: string): boolean {
    const owner = liveOwner(sessionId);
    if (!owner || owner === socket) return false;
    console.error(`pi-webchat: ignoring ${frameDescription} for session ${sessionId} owned by another connection`);
    return true;
  }

  function rejectNonOwner(socket: Socket, sessionId: string, frameDescription: string): boolean {
    if (liveOwner(sessionId) === socket) return false;
    console.error(`pi-webchat: ignoring ${frameDescription} for session ${sessionId}: not owned by this connection`);
    return true;
  }

  function discardSnapshot(socket: Socket): void {
    pendingSnapshots.delete(socket);
  }

  function commitHello(socket: Socket, sessionId: string): void {
    const pending = pendingHellos.get(socket);
    if (!pending || pending.sessionId !== sessionId) return;
    pendingHellos.delete(socket);
    hub.setMeta(sessionId, pending.session);
    publishApprovals();
  }

  function commitMessages(socket: Socket, sessionId: string, messages: WireMessage[]): void {
    const pending = pendingHellos.get(socket);
    if (pending?.sessionId === sessionId) {
      pendingHellos.delete(socket);
      hub.setMessages(sessionId, messages, pending.session);
      publishApprovals();
    } else {
      hub.setMessages(sessionId, messages, undefined, false);
    }
  }

  function bufferSnapshotBytes(socket: Socket, pending: PendingSnapshot, bytes: number): boolean {
    pending.bytes += bytes;
    if (pending.bytes <= MAX_SNAPSHOT_BUFFER_BYTES) return true;
    discardSnapshot(socket);
    socket.destroy();
    return false;
  }

  function handleFrame(socket: Socket, frame: ExtensionFrame, frameBytes: number): void {
    if (frame.op === "hello") {
      const sessionId = frame.session.id;
      discardSnapshot(socket);
      if (rejectForeign(socket, sessionId, "hello")) return;
      for (const previousId of [...(socketSessions.get(socket) ?? [])]) {
        if (previousId !== sessionId) release(socket, previousId, true);
      }
      claim(socket, sessionId);
      pendingHellos.delete(socket);
      if (frame.snapshotProtocol === 1) {
        pendingHellos.set(socket, { sessionId, session: frame.session });
      } else {
        hub.setMeta(sessionId, frame.session);
        publishApprovals();
      }
      return;
    }
    if (frame.op === "snapshotStart") {
      discardSnapshot(socket);
      if (rejectNonOwner(socket, frame.sessionId, "snapshot start")) return;
      pendingSnapshots.set(socket, {
        sessionId: frame.sessionId,
        snapshotId: frame.snapshotId,
        messages: [],
        buffered: [],
        bytes: frameBytes,
      });
      return;
    }
    if (frame.op === "snapshotChunk" || frame.op === "snapshotEnd") {
      const pending = pendingSnapshots.get(socket);
      if (!pending || pending.sessionId !== frame.sessionId || pending.snapshotId !== frame.snapshotId) {
        discardSnapshot(socket);
        return;
      }
      if (rejectNonOwner(socket, frame.sessionId, "snapshot piece")) {
        discardSnapshot(socket);
        return;
      }
      if (!bufferSnapshotBytes(socket, pending, frameBytes)) return;
      if (frame.op === "snapshotChunk") {
        pending.messages.push(...frame.messages);
        if (pending.messages.length > MAX_MESSAGES_PER_SESSION) {
          pending.messages.splice(0, pending.messages.length - MAX_MESSAGES_PER_SESSION);
        }
        return;
      }
      pendingSnapshots.delete(socket);
      commitMessages(socket, frame.sessionId, pending.messages);
      for (const buffered of pending.buffered) handleFrame(socket, buffered, 0);
      return;
    }
    if (frame.op === "snapshot") {
      discardSnapshot(socket);
      if (rejectNonOwner(socket, frame.sessionId, "snapshot")) return;
      commitMessages(socket, frame.sessionId, frame.messages);
      return;
    }
    const pending = pendingSnapshots.get(socket);
    if (pending && (frame.op === "event" || frame.op === "tasks" || frame.op === "queue" || frame.op === "agents")) {
      if (frame.op === "event" && frame.t === "removed") {
        discardSnapshot(socket);
        pendingHellos.delete(socket);
      } else {
        if (rejectNonOwner(socket, frame.sessionId, "buffered frame")) return;
        if (!bufferSnapshotBytes(socket, pending, frameBytes)) return;
        pending.buffered.push(frame);
        return;
      }
    }
    if (frame.op === "tasks") {
      if (rejectNonOwner(socket, frame.sessionId, "tasks")) return;
      commitHello(socket, frame.sessionId);
      hub.setTasks(frame.sessionId, frame.tasks);
      return;
    }
    if (frame.op === "queue") {
      if (rejectNonOwner(socket, frame.sessionId, "queue")) return;
      commitHello(socket, frame.sessionId);
      hub.setQueue(frame.sessionId, frame.queue);
      return;
    }
    if (frame.op === "agents") {
      if (rejectNonOwner(socket, frame.sessionId, "agents")) return;
      commitHello(socket, frame.sessionId);
      hub.setAgents(frame.sessionId, frame.agents);
      return;
    }
    if (frame.op === "fileMeta" || frame.op === "fileChunk" || frame.op === "fileEnd" || frame.op === "fileError") {
      fileTransfers.handle(socket, frame);
      return;
    }
    if (frame.op === "command" || frame.op === "approval" || frame.op === "fileOpen" || frame.op === "fileNext" || frame.op === "fileClose") return;
    if (rejectNonOwner(socket, frame.sessionId, "event")) return;
    commitHello(socket, frame.sessionId);
    hub.applyEvent(frame.sessionId, frame);
    if (frame.t === "removed") release(socket, frame.sessionId, false);
    else if (frame.t === "meta") publishApprovals();
  }

  extensionServer.on("connection", (socket) => {
    extensionSockets.add(socket);
    socket.setEncoding("utf8");
    let buffer = "";
    socket.on("data", (chunk: string) => {
      buffer += chunk;
      let newline = buffer.indexOf("\n");
      while (newline >= 0) {
        const line = buffer.slice(0, newline);
        buffer = buffer.slice(newline + 1);
        const frameBytes = Buffer.byteLength(line) + 1;
        if (frameBytes > MAX_FRAME_BYTES) {
          socket.destroy();
          return;
        }
        try {
          if (line.trim()) handleFrame(socket, decodeFrameLine(line), frameBytes);
        } catch {
          fileTransfers.rejectMalformed(socket, line);
        }
        if (socket.destroyed) return;
        newline = buffer.indexOf("\n");
      }
      if (Buffer.byteLength(buffer) > MAX_FRAME_BYTES) socket.destroy();
    });
    socket.on("error", () => socket.destroy());
    socket.on("close", () => {
      discardSnapshot(socket);
      pendingHellos.delete(socket);
      fileTransfers.closeSocket(socket);
      for (const sessionId of [...(socketSessions.get(socket) ?? [])]) release(socket, sessionId, true);
      socketSessions.delete(socket);
      extensionSockets.delete(socket);
    });
  });

  function broadcast(event: unknown): void {
    const payload = `data: ${JSON.stringify(event)}\n\n`;
    for (const response of sseClients.keys()) response.write(payload);
  }

  const ownPidns = pidNamespace();
  // The sessions each pending prompt was recorded in, so its outcome is recorded in the same ones.
  const recordedIn = new Map<string, Set<string>>();
  let publishedApprovals = "";

  /** Only sessions held by a live extension connection; their pid came from that connection. */
  function linkableSessions(): LinkableSession[] {
    const sessions: LinkableSession[] = [];
    for (const [id, owner] of sessionOwner) {
      const meta = hub.sessions.get(id)?.meta;
      if (owner.destroyed || !meta) continue;
      sessions.push({ id, pid: meta.pid, pidns: meta.pidns, cwd: meta.cwd, parentId: meta.parentId });
    }
    return sessions;
  }

  function approvalsEvent(source: PassApprovals): ApprovalsEvent {
    const sessions = linkableSessions();
    return { t: "approvals", approvals: source.list().map((approval) => publicApproval(approval, approvalTargets(approval, sessions, ownPidns))) };
  }

  function sendRecord(sessionId: string, record: ApprovalRecord): boolean {
    const owner = sessionOwner.get(sessionId);
    if (!owner || owner.destroyed || !owner.writable) return false;
    owner.write(encodeExtensionFrame({ op: "approval", sessionId, record }));
    return true;
  }

  /**
   * Hands outcomes and new links to the sessions' extensions, which keep the
   * history, then sends the pending prompts to browsers if they, or the
   * sessions they link to, changed. A prompt linked only by scope is not
   * recorded: nothing says that session asked.
   */
  function publishApprovals(resolved: Resolution[] = []): void {
    if (!approvals) return;
    for (const { approval, outcome } of resolved) {
      const key = promptKey(approval.scope, approval.id);
      for (const sessionId of recordedIn.get(key) ?? []) sendRecord(sessionId, { phase: "resolved", id: approval.id, scope: approval.scope, outcome });
      recordedIn.delete(key);
    }
    const event = approvalsEvent(approvals);
    const pending = new Set<string>();
    for (const approval of event.approvals) {
      const key = promptKey(approval.scope, approval.id);
      pending.add(key);
      for (const target of approval.targets) {
        if (target.link === "scope" || recordedIn.get(key)?.has(target.session)) continue;
        if (!sendRecord(target.session, pendingRecord(approval, target.link))) continue;
        recordedIn.set(key, (recordedIn.get(key) ?? new Set()).add(target.session));
      }
    }
    for (const key of recordedIn.keys()) if (!pending.has(key)) recordedIn.delete(key);
    const serialized = JSON.stringify(event);
    if (serialized === publishedApprovals) return;
    publishedApprovals = serialized;
    broadcast(event);
  }

  const unsubscribeApprovals = approvals?.onChange((_pending, resolved) => publishApprovals(resolved));
  const unsubscribe = hub.subscribe((event) => {
    broadcast(event);
  });

  httpServer.on("connection", (socket) => {
    httpSockets.add(socket);
    socket.on("close", () => httpSockets.delete(socket));
  });

  async function handleApproval(request: IncomingMessage, response: ServerResponse): Promise<void> {
    if (!approvals) {
      json(response, 404, { ok: false, error: "approvals are not enabled" });
      return;
    }
    if (!sameOrigin(request) || !/^application\/json\b/i.test(request.headers["content-type"] ?? "")) {
      json(response, 403, { ok: false, error: "cross-origin or non-JSON approval refused" });
      return;
    }
    let input: Record<string, unknown>;
    try {
      const value: unknown = JSON.parse(await body(request));
      if (value === null || typeof value !== "object" || Array.isArray(value)) throw new Error();
      input = value as Record<string, unknown>;
      if (Object.keys(input).some((key) => key !== "scope" && key !== "id" && key !== "decision")) throw new Error();
    } catch {
      json(response, 400, { ok: false, error: "invalid approval decision" });
      return;
    }
    try {
      await approvals.decide(input.scope, input.id, input.decision);
      json(response, 200, { ok: true });
    } catch (error) {
      const status = error instanceof ApprovalError ? error.status : 500;
      json(response, status, { ok: false, error: error instanceof Error ? error.message : "approval failed" });
    }
  }

  async function serveStatic(pathname: string, response: ServerResponse): Promise<void> {
    const name = pathname === "/" || pathname === "/index.html" ? "index.html" : pathname.slice(1);
    if (!Object.hasOwn(staticPlaceholders, name)) {
      text(response, 404, "Not found");
      return;
    }
    try {
      const body = await readFile(resolve(staticDir, name), "utf8");
      text(response, 200, body, staticPlaceholders[name].type, { "cache-control": "no-store" });
    } catch {
      text(response, 200, staticPlaceholders[name].body, staticPlaceholders[name].type, { "cache-control": "no-store" });
    }
  }

  function bearer(request: IncomingMessage): string | undefined {
    return request.headers.authorization?.match(/^Bearer\s+(\S+)\s*$/i)?.[1];
  }

  function closeStreams(stale: (token: string) => boolean): void {
    fileTransfers.closeStale(stale);
    downloadTickets.closeStale(stale);
    let closedAny = false;
    for (const [response, client] of sseClients) {
      if (client.token === undefined || !stale(client.token)) continue;
      clearInterval(client.keepalive);
      sseClients.delete(response);
      response.end();
      closedAny = true;
    }
    if (closedAny && sseClients.size === 0) approvals?.stop();
  }

  async function handleLogin(request: IncomingMessage, response: ServerResponse): Promise<void> {
    const noStore = { "cache-control": "no-store" };
    if (!password) {
      json(response, 404, { ok: false, error: "authentication is not enabled" }, noStore);
      return;
    }
    if (!sameOrigin(request) || !/^application\/json\b/i.test(request.headers["content-type"] ?? "")) {
      json(response, 403, { ok: false, error: "cross-origin or non-JSON login refused" }, noStore);
      return;
    }
    const wait = limiter.retryAfter();
    if (wait > 0 || loginInFlight) {
      json(response, 429, { ok: false, error: "too many attempts; try again later" }, { ...noStore, "retry-after": String(Math.max(1, Math.ceil(wait / 1000))) });
      return;
    }
    loginInFlight = true;
    try {
      let supplied: unknown;
      try {
        supplied = (JSON.parse(await body(request)) as Record<string, unknown> | null)?.password;
      } catch {
        supplied = undefined;
      }
      if (typeof supplied !== "string" || !(await verifyPassword(supplied, password))) {
        limiter.failed();
        json(response, 401, { ok: false, error: "wrong password" }, noStore);
        return;
      }
      limiter.succeeded();
      json(response, 200, sessions.create(), noStore);
    } finally {
      loginInFlight = false;
    }
  }

  function passkeyHeaders(): Record<string, string> {
    return { "cache-control": "no-store" };
  }

  function passkeyRequestAllowed(request: IncomingMessage, response: ServerResponse): boolean {
    if (!/^application\/json\b/i.test(request.headers["content-type"] ?? "") || !sameOrigin(request)) {
      json(response, 403, { ok: false, error: "cross-origin or non-JSON passkey request refused" }, passkeyHeaders());
      return false;
    }
    return true;
  }

  async function readJsonBody(request: IncomingMessage): Promise<Record<string, unknown>> {
    const parsed: unknown = JSON.parse(await body(request));
    if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) throw new Error("invalid JSON body");
    return parsed as Record<string, unknown>;
  }

  async function handlePasskeyStatus(response: ServerResponse): Promise<void> {
    json(response, 200, {
      enabled: passkeys !== undefined,
      registered: passkeys?.hasCredentials() ?? false,
    }, passkeyHeaders());
  }

  async function handlePasskeyLoginBegin(request: IncomingMessage, response: ServerResponse): Promise<void> {
    if (!passkeys) {
      json(response, 404, { ok: false, error: "passkeys are not enabled" }, passkeyHeaders());
      return;
    }
    if (!passkeyRequestAllowed(request, response)) return;
    const origin = requestOrigin(request);
    if (!origin) {
      json(response, 400, { ok: false, error: "missing request host" }, passkeyHeaders());
      return;
    }
    const wait = limiter.retryAfter();
    if (wait > 0 || loginInFlight) {
      json(response, 429, { ok: false, error: "too many attempts; try again later" }, { ...passkeyHeaders(), "retry-after": String(Math.max(1, Math.ceil(wait / 1000))) });
      return;
    }
    try {
      json(response, 200, passkeys.loginOptions(origin), passkeyHeaders());
    } catch (error) {
      json(response, 400, { ok: false, error: errorMessage(error) }, passkeyHeaders());
    }
  }

  async function handlePasskeyLoginFinish(request: IncomingMessage, response: ServerResponse): Promise<void> {
    if (!passkeys) {
      json(response, 404, { ok: false, error: "passkeys are not enabled" }, passkeyHeaders());
      return;
    }
    if (!passkeyRequestAllowed(request, response)) return;
    const wait = limiter.retryAfter();
    if (wait > 0 || loginInFlight) {
      json(response, 429, { ok: false, error: "too many attempts; try again later" }, { ...passkeyHeaders(), "retry-after": String(Math.max(1, Math.ceil(wait / 1000))) });
      return;
    }
    loginInFlight = true;
    try {
      let credential: unknown;
      try {
        credential = (await readJsonBody(request)).credential;
      } catch {
        credential = undefined;
      }
      const origin = requestOrigin(request);
      if (!origin || credential === undefined) {
        limiter.failed();
        json(response, 400, { ok: false, error: "invalid passkey assertion" }, passkeyHeaders());
        return;
      }
      try {
        await passkeys.finishLogin(origin, credential);
      } catch (error) {
        limiter.failed();
        json(response, 401, { ok: false, error: errorMessage(error) }, passkeyHeaders());
        return;
      }
      limiter.succeeded();
      json(response, 200, sessions.create(), passkeyHeaders());
    } finally {
      loginInFlight = false;
    }
  }

  async function handlePasskeyRegisterBegin(request: IncomingMessage, response: ServerResponse): Promise<void> {
    if (!passkeys) {
      json(response, 404, { ok: false, error: "passkeys are not enabled" }, passkeyHeaders());
      return;
    }
    if (!passkeyRequestAllowed(request, response)) return;
    const origin = requestOrigin(request);
    if (!origin) {
      json(response, 400, { ok: false, error: "missing request host" }, passkeyHeaders());
      return;
    }
    try {
      json(response, 200, passkeys.registrationOptions(origin), passkeyHeaders());
    } catch (error) {
      json(response, 400, { ok: false, error: errorMessage(error) }, passkeyHeaders());
    }
  }

  async function handlePasskeyRegisterFinish(request: IncomingMessage, response: ServerResponse): Promise<void> {
    if (!passkeys) {
      json(response, 404, { ok: false, error: "passkeys are not enabled" }, passkeyHeaders());
      return;
    }
    if (!passkeyRequestAllowed(request, response)) return;
    const origin = requestOrigin(request);
    if (!origin) {
      json(response, 400, { ok: false, error: "missing request host" }, passkeyHeaders());
      return;
    }
    try {
      const input = await readJsonBody(request);
      const name = typeof input.name === "string" ? input.name : "Android device";
      const credential = await passkeys.finishRegistration(origin, input.credential, name);
      json(response, 200, { ok: true, credential: { id: credential.id, name: credential.name } }, passkeyHeaders());
    } catch (error) {
      json(response, 400, { ok: false, error: errorMessage(error) }, passkeyHeaders());
    }
  }

  async function handleDownloadTicket(request: IncomingMessage, response: ServerResponse, token: string | undefined): Promise<void> {
    const headers = { "cache-control": "no-store", "referrer-policy": "no-referrer" };
    if (!sameOrigin(request) || !/^application\/json\b/i.test(request.headers["content-type"] ?? "")) {
      json(response, 403, { ok: false, error: "cross-origin or non-JSON download refused" }, headers);
      return;
    }
    let sessionId: unknown;
    let fileId: unknown;
    try {
      const value: unknown = JSON.parse(await body(request));
      if (value === null || typeof value !== "object" || Array.isArray(value)) throw new Error();
      const input = value as Record<string, unknown>;
      if (Object.keys(input).length !== 2 || !Object.hasOwn(input, "session") || !Object.hasOwn(input, "id")) throw new Error();
      sessionId = input.session;
      fileId = input.id;
    } catch {
      json(response, 400, { ok: false, error: "invalid download request" }, headers);
      return;
    }
    if (!validDownloadId(sessionId) || !validDownloadId(fileId)) {
      json(response, 400, { ok: false, error: "invalid download request" }, headers);
      return;
    }
    if (!hub.sessions.has(sessionId)) {
      json(response, 404, { ok: false, error: "download is not available" }, headers);
      return;
    }
    const socket = liveOwner(sessionId);
    if (!socket || !socket.writable) {
      json(response, 503, { ok: false, error: "session extension is not connected" }, headers);
      return;
    }
    const issued = downloadTickets.issue(password ? token : undefined, sessionId, fileId);
    if (!issued) {
      json(response, 429, { ok: false, error: "too many pending downloads" }, { ...headers, "retry-after": "1" });
      return;
    }
    json(response, 200, { ok: true, ...issued }, headers);
  }

  async function handleUpload(request: IncomingMessage, response: ServerResponse, url: URL): Promise<void> {
    const refuse = (status: number, error: string) => {
      json(response, status, { ok: false, error }, { "cache-control": "no-store", connection: "close" });
      request.resume();
    };
    if (!sameOrigin(request)) return refuse(403, "cross-origin upload refused");
    const sessionId = url.searchParams.get("session");
    const name = url.searchParams.get("name");
    if (!sessionId || !name) return refuse(400, "session and name are required");
    const meta = hub.sessions.get(sessionId)?.meta;
    if (!meta) return refuse(404, "session not found");
    if (meta.controllable === false || !(meta.capabilities ?? allCapabilities).prompt) {
      return refuse(400, "session does not accept prompts");
    }
    try {
      const path = await uploads.save(sessionId, name, request);
      json(response, 200, { ok: true, path }, { "cache-control": "no-store" });
    } catch (error) {
      if (!(error instanceof UploadError)) throw error;
      refuse(error.status, error.message);
    }
  }

  async function handleRequest(request: IncomingMessage, response: ServerResponse): Promise<void> {
    const url = new URL(request.url ?? "/", "http://localhost");

    if (request.method === "GET" && (url.pathname === "/" || url.pathname === "/index.html" || url.pathname === "/main.js" || url.pathname === "/styles.css")) {
      await serveStatic(url.pathname, response);
      return;
    }

    if (request.method === "GET" && !url.pathname.startsWith("/api/") && !url.pathname.includes(".")) {
      await serveStatic("/index.html", response);
      return;
    }

    if (request.method === "GET" && url.pathname === "/api/passkey/status") {
      await handlePasskeyStatus(response);
      return;
    }

    if (request.method === "POST" && url.pathname === "/api/passkey/login/begin") {
      await handlePasskeyLoginBegin(request, response);
      return;
    }

    if (request.method === "POST" && url.pathname === "/api/passkey/login/finish") {
      await handlePasskeyLoginFinish(request, response);
      return;
    }

    if (request.method === "POST" && url.pathname === "/api/login") {
      await handleLogin(request, response);
      return;
    }

    if (!url.pathname.startsWith("/api/")) {
      text(response, 404, "Not found");
      return;
    }

    // The stream only checks its session; anything else a browser asks for is use.
    // A native download cannot send Bearer, so only its single-use ticket authorizes it.
    const token = bearer(request);
    const isNativeDownload = request.method === "GET" && url.pathname === "/api/file/download";
    if (password && !isNativeDownload) {
      const isStream = request.method === "GET" && url.pathname === "/api/stream";
      const expiresAt = token === undefined ? undefined : isStream ? sessions.check(token) : sessions.touch(token);
      if (expiresAt === undefined) {
        json(response, 401, { ok: false, error: "unauthorized" }, { "www-authenticate": "Bearer" });
        return;
      }
    }

    if (options.extraRoutes && (url.pathname === "/api/durable" || url.pathname.startsWith("/api/durable/"))) {
      if (!sameOrigin(request)) {
        json(response, 403, { error: "cross-origin request refused" });
        return;
      }
      if (await options.extraRoutes(request, response, url)) return;
      text(response, 404, "Not found");
      return;
    }

    if (request.method === "POST" && url.pathname === "/api/upload") {
      await handleUpload(request, response, url);
      return;
    }

    if (request.method === "POST" && url.pathname === "/api/passkey/register/begin") {
      await handlePasskeyRegisterBegin(request, response);
      return;
    }

    if (request.method === "POST" && url.pathname === "/api/passkey/register/finish") {
      await handlePasskeyRegisterFinish(request, response);
      return;
    }

    if (request.method === "POST" && url.pathname === "/api/file/ticket") {
      await handleDownloadTicket(request, response, token);
      return;
    }

    if (isNativeDownload) {
      const headers = { "cache-control": "no-store", "referrer-policy": "no-referrer" };
      const keys = [...url.searchParams.keys()];
      const binding = keys.length === 3 && ["ticket", "session", "id"].every((key) => url.searchParams.getAll(key).length === 1)
        ? downloadTickets.consume(
          url.searchParams.get("ticket"),
          url.searchParams.get("session"),
          url.searchParams.get("id"),
          (loginToken) => !password || (loginToken !== undefined && sessions.check(loginToken) !== undefined),
        )
        : undefined;
      if (!binding) {
        json(response, 404, { ok: false, error: "download is not available" }, headers);
        return;
      }
      const socket = liveOwner(binding.sessionId);
      if (!socket || !socket.writable) {
        json(response, 503, { ok: false, error: "session extension is not connected" }, headers);
        return;
      }
      fileTransfers.start(response, binding.sessionId, binding.fileId, socket, password ? binding.loginToken : undefined);
      return;
    }

    if (request.method === "POST" && url.pathname === "/api/logout") {
      if (password && token !== undefined) {
        sessions.delete(token);
        closeStreams((open) => open === token);
      }
      json(response, 200, { ok: true });
      return;
    }

    if (request.method === "POST" && url.pathname === "/api/session/touch") {
      json(response, 200, password && token !== undefined ? { ok: true, expiresAt: sessions.check(token) } : { ok: true });
      return;
    }

    if (request.method === "GET" && url.pathname === "/api/stream") {
      response.writeHead(200, {
        "content-type": "text/event-stream",
        "cache-control": "no-cache",
        connection: "keep-alive",
      });
      response.write(`data: ${JSON.stringify({ t: "sessions", sessions: hub.listMeta() })}\n\n`);
      if (approvals) response.write(`data: ${JSON.stringify(approvalsEvent(approvals))}\n\n`);
      const keepalive = setInterval(() => response.write(": keepalive\n\n"), 20_000);
      keepalive.unref();
      sseClients.set(response, { keepalive, token: password ? token : undefined });
      if (sseClients.size === 1) approvals?.start();
      request.on("close", () => {
        clearInterval(keepalive);
        if (!sseClients.delete(response)) return;
        if (sseClients.size === 0) approvals?.stop();
      });
      return;
    }

    if (request.method === "GET" && url.pathname === "/api/file") {
      const sessionId = url.searchParams.get("session");
      const fileId = url.searchParams.get("id");
      if (!sessionId || !fileId) {
        json(response, 400, { ok: false, error: "session and id are required" }, { "cache-control": "no-store" });
        return;
      }
      if (!hub.sessions.has(sessionId)) {
        json(response, 404, { ok: false, error: "session not found" }, { "cache-control": "no-store" });
        return;
      }
      const socket = liveOwner(sessionId);
      if (!socket || !socket.writable) {
        json(response, 503, { ok: false, error: "session extension is not connected" }, { "cache-control": "no-store" });
        return;
      }
      fileTransfers.start(response, sessionId, fileId, socket, password ? token : undefined);
      return;
    }

    if (request.method === "GET" && url.pathname === "/api/snapshot") {
      const sessionId = url.searchParams.get("session");
      const snapshot = sessionId ? hub.snapshot(sessionId) : undefined;
      if (!snapshot) json(response, 404, { error: "session not found" });
      else json(response, 200, snapshot);
      return;
    }

    if (request.method === "POST" && url.pathname === "/api/command") {
      let command: Command;
      try {
        command = decodeCommand(JSON.parse(await body(request)));
      } catch (error) {
        json(response, 400, { ok: false, error: error instanceof Error ? error.message : "invalid command" });
        return;
      }
      const state = hub.sessions.get(command.sessionId);
      if (state) {
        const capabilities = state.meta.capabilities ?? allCapabilities;
        if (state.meta.controllable === false || !commandAllowed(capabilities, command)) {
          json(response, 400, { ok: false, error: "command is not supported for this session" });
          return;
        }
      }
      const socket = liveOwner(command.sessionId);
      if (!socket || !socket.writable) {
        json(response, 500, { ok: false, error: "session extension is not connected" });
        return;
      }
      try {
        await new Promise<void>((resolveWrite, rejectWrite) => {
          socket.write(encodeExtensionFrame({ op: "command", ...command }), (error) => error ? rejectWrite(error) : resolveWrite());
        });
        json(response, 200, { ok: true });
      } catch (error) {
        json(response, 500, { ok: false, error: error instanceof Error ? error.message : "command failed" });
      }
      return;
    }

    if (request.method === "POST" && url.pathname === "/api/approval") {
      await handleApproval(request, response);
      return;
    }
    text(response, 404, "Not found");
  }

  httpServer.on("request", (request, response) => {
    void handleRequest(request, response).catch((error) => {
      if (!response.headersSent) json(response, 500, { ok: false, error: error instanceof Error ? error.message : "internal error" });
      else response.end();
    });
  });

  let listenSocketBound = false;
  try {
    await mkdir(dirname(sockPath), { recursive: true, mode: 0o700 });
    await removeStaleSocket(sockPath);
    await listen(extensionServer, sockPath);
    await chmod(sockPath, 0o600);
    if (listenSocket !== undefined) {
      await mkdir(dirname(listenSocket), { recursive: true, mode: 0o700 });
      await removeStaleSocket(listenSocket);
      await listen(httpServer, listenSocket);
      listenSocketBound = true;
      await chmod(listenSocket, 0o600);
    } else {
      await listen(httpServer, portOption, host);
    }
  } catch (error) {
    const bound = extensionServer.listening;
    const closing = [closeServer(extensionServer), closeServer(httpServer)];
    for (const socket of extensionSockets) socket.destroy();
    await Promise.all(closing);
    if (bound) await rm(sockPath, { force: true });
    if (listenSocketBound && listenSocket !== undefined) await rm(listenSocket, { force: true });
    throw error;
  }

  const maintenance = setInterval(() => {
    hub.pruneEnded();
  }, options.maintenanceIntervalMs ?? 30_000);
  maintenance.unref();
  const pruneUploads = () => {
    void uploads.prune().catch((error) => console.error(`pi-webchat: cannot prune uploads: ${error instanceof Error ? error.message : error}`));
  };
  pruneUploads();
  const uploadPrune = setInterval(pruneUploads, UPLOAD_PRUNE_INTERVAL_MS);
  uploadPrune.unref();
  const sweep = setInterval(() => {
    sessions.prune();
    downloadTickets.prune();
    closeStreams((token) => sessions.check(token) === undefined);
  }, options.sessionSweepMs ?? 5_000);
  sweep.unref();
  const address = httpServer.address();
  const port = listenSocket !== undefined ? undefined : (typeof address === "object" && address ? address.port : portOption);

  return {
    port,
    listenSocket,
    sockPath,
    sessions: hub.sessions,
    hub,
    approvals,
    uploads,
    async close() {
      if (closed) return;
      closed = true;
      clearInterval(maintenance);
      clearInterval(uploadPrune);
      clearInterval(sweep);
      unsubscribe();
      unsubscribeApprovals?.();
      approvals?.close();
      fileTransfers.close();
      downloadTickets.close();
      for (const [response, { keepalive }] of sseClients) {
        clearInterval(keepalive);
        response.end();
      }
      sseClients.clear();
      const closing = [closeServer(extensionServer), closeServer(httpServer)];
      for (const socket of httpSockets) socket.destroy();
      for (const socket of extensionSockets) socket.destroy();
      await Promise.all(closing);
      await rm(sockPath, { force: true });
      if (listenSocket !== undefined) await rm(listenSocket, { force: true });
    },
  };
}

function seconds(arg: string, value: string): number {
  if (!/^[1-9]\d*$/.test(value)) throw new Error(`${arg} needs a positive whole number of seconds`);
  return Number(value) * 1000;
}

export function cliOptions(argv: string[]): DaemonOptions {
  const options: DaemonOptions = {};
  let noPassword = false;
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    const value = argv[index + 1];
    if (arg === "--no-password") noPassword = true;
    else if (arg === "--port" && value) options.port = Number(value);
    else if (arg === "--host" && value) options.host = value;
    else if (arg === "--listen-socket" && value) options.listenSocket = value;
    else if (arg === "--sock" && value) options.sockPath = value;
    else if (arg === "--static" && value) options.staticDir = value;
    else if (arg === "--password-file" && value) options.passwordFile = value;
    else if (arg === "--session-idle" && value) options.sessionIdleMs = seconds(arg, value);
    else if (arg === "--session-max-age" && value) options.sessionMaxAgeMs = seconds(arg, value);
    else if (arg === "--pass-scope" && value) options.passScopes = [...(options.passScopes ?? []), value];
    else if (arg === "--pass-ssh-host" && value) options.passSshHost = value;
    else if (arg === "--pass-scope-salt" && value) options.passScopeSalt = value;
    else if (arg === "--pass-gate-sock" && value) options.passGateSock = value;
    else throw new Error(`unknown or incomplete argument: ${arg}`);
    if (arg !== "--no-password") index += 1;
  }
  if (noPassword === (options.passwordFile !== undefined)) throw new Error("give exactly one of --password-file PATH or --no-password");
  if (options.listenSocket !== undefined && (options.port !== undefined || options.host !== undefined)) {
    throw new Error("give either --listen-socket PATH or --host/--port");
  }
  return options;
}

async function main(): Promise<void> {
  const daemon = await startDaemon(cliOptions(process.argv.slice(2)));
  console.log(`pi-webchat daemon listening on ${daemon.listenSocket ?? `port ${daemon.port}`}`);
  const shutdown = () => void daemon.close();
  process.once("SIGINT", shutdown);
  process.once("SIGTERM", shutdown);
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  void main().catch((error) => {
    console.error(error instanceof Error ? error.message : error);
    process.exitCode = 1;
  });
}
