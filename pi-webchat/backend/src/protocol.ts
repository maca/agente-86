import { homedir } from "node:os";
import { join } from "node:path";

export const MAX_FILE_BYTES = 50 * 1024 * 1024;
export const MAX_FILE_CHUNK_BYTES = 256 * 1024;
export const MAX_MESSAGES_PER_SESSION = 2000;
export const MAX_FIELD_CHARS = 100_000;
export const MAX_FRAME_BYTES = 8 * 1024 * 1024;
export const MAX_SNAPSHOT_FRAME_BYTES = 1024 * 1024;
export const MAX_SNAPSHOT_BUFFER_BYTES = 256 * 1024 * 1024;

export function defaultSocketPath(): string {
  return join(homedir(), ".local", "state", "pi-webchat", "agent.sock");
}

export type SessionStatus = "idle" | "running" | "waiting_ui" | "offline" | "ended";
export type ToolStatus = "running" | "done" | "error";
export type DeltaKind = "text" | "thinking";
export type NoticeLevel = "info" | "warning" | "error";
export type TaskStatus = "pending" | "in_progress" | "completed";
export type AgentStatus = "queued" | "running" | "completed" | "failed" | "aborted" | "stopped" | "ended";
export type Linkage = "exact" | "inferred";

export interface SessionCapabilities {
  prompt: boolean;
  steer: boolean;
  followUp: boolean;
  abort: boolean;
  compact: boolean;
  newSession: boolean;
  model: boolean;
  thinking: boolean;
  research?: boolean;
  rename?: boolean;
  delete?: boolean;
}

export const allCapabilities: SessionCapabilities = {
  prompt: true,
  steer: true,
  followUp: true,
  abort: true,
  compact: true,
  newSession: true,
  model: true,
  thinking: true,
};

export const readOnlyCapabilities: SessionCapabilities = {
  prompt: false,
  steer: false,
  followUp: false,
  abort: false,
  compact: false,
  newSession: false,
  model: false,
  thinking: false,
};

export interface AgentRecord {
  id: string;
  type?: string;
  description?: string;
  status?: AgentStatus;
  parentSessionId?: string;
  parentAgentId?: string;
  depth?: number;
  linkage?: Linkage;
  order?: number;
  createdAt?: number;
  startedAt?: number;
  completedAt?: number;
  updatedAt?: number;
}

export interface Usage {
  input?: number;
  output?: number;
  cacheRead?: number;
  cacheWrite?: number;
  cost?: number;
}

export interface SessionMeta {
  id: string;
  name?: string;
  cwd?: string;
  model?: string;
  models?: string[];
  thinkingLevel?: string;
  thinkingLevels?: string[];
  status?: SessionStatus;
  controllable?: boolean;
  capabilities?: SessionCapabilities;
  research?: boolean;
  usage?: Usage;
  contextPercent?: number;
  compacting?: boolean;
  pid?: number;
  /** The pid namespace `pid` belongs to, on Linux. */
  pidns?: string;
  parentId?: string | null;
  forkedFrom?: string;
  agentId?: string;
  agentType?: string;
  agentDescription?: string;
  agentStatus?: AgentStatus;
  depth?: number;
  linkage?: Linkage;
  order?: number;
  createdAt?: number;
  startedAt?: number;
  completedAt?: number;
  updatedAt?: number;
  [key: string]: unknown;
}

export interface WireMessage {
  role: string;
  [key: string]: unknown;
}

/** The custom entry type a session's approval history is kept under. */
export const APPROVAL_ENTRY = "pi-webchat-approval";
/** The transcript role an approval history entry is shown as. */
export const APPROVAL_ROLE = "passApproval";

export type ApprovalOutcome = "allowed" | "denied" | "dismissed" | "expired" | "unlocked" | "withdrawn";

/**
 * One line of a session's approval history: the prompt appeared, or it was
 * resolved. Kept in the session file, which the sandboxed agent can write, so
 * it is only ever shown as a record, never as something to act on.
 */
export type ApprovalRecord =
  | {
    phase: "pending";
    id: string;
    scope: string;
    kind: "approval" | "cold";
    entry: string;
    dir: string;
    action?: string;
    link: "process" | "ancestor";
  }
  | { phase: "resolved"; id: string; scope: string; outcome: ApprovalOutcome };

export type Block =
  | { type: "text"; text: string }
  | { type: "thinking"; thinking: string; redacted?: boolean }
  | { type: "toolCall"; id: string; name: string; arguments: unknown }
  | { type: "image"; mimeType: string; data: string }
  | { type: string; [key: string]: unknown };

export interface ToolState {
  toolCallId: string;
  toolName: string;
  status: ToolStatus;
  partial?: string;
  startedAt: number;
  durationMs?: number;
}

export interface TaskRecord {
  id: string;
  subject: string;
  description: string;
  status: TaskStatus;
  activeForm?: string;
  owner?: string;
  blocks: string[];
  blockedBy: string[];
  metadata: Record<string, unknown>;
  createdAt?: number;
  updatedAt?: number;
}

export type QueueMode = "steer" | "followUp";
/** `queued` is pi's own pending queue; `failed` is a send pi refused. */
export type QueueItemStatus = "queued" | "failed";

export interface QueueItem {
  id: string;
  text: string;
  mode: QueueMode;
  order: number;
  status: QueueItemStatus;
  createdAt?: number;
  updatedAt?: number;
  error?: string;
}

export interface Snapshot {
  meta: SessionMeta;
  messages: WireMessage[];
  partial: WireMessage | null;
  tools: ToolState[];
  tasks: TaskRecord[];
  queue: QueueItem[];
  seq: number;
}

export type ServerEvent =
  | { t: "sessions"; sessions: SessionMeta[] }
  | { t: "meta"; sessionId: string; meta: SessionMeta; seq?: number }
  | { t: "message"; sessionId: string; message: WireMessage; seq?: number }
  | { t: "partial"; sessionId: string; message: WireMessage | null; seq?: number }
  | { t: "delta"; sessionId: string; contentIndex: number; kind: DeltaKind; delta: string; seq?: number }
  | { t: "tool"; sessionId: string; tool: ToolState; seq?: number }
  | { t: "tasks"; sessionId: string; tasks: TaskRecord[]; seq?: number }
  | { t: "queue"; sessionId: string; queue: QueueItem[]; seq?: number }
  | { t: "notice"; sessionId: string; level: NoticeLevel; text: string; seq?: number }
  | { t: "removed"; sessionId: string; seq?: number };

export type Command =
  | { sessionId: string; action: "prompt"; text: string; mode?: "steer" | "followUp" }
  | { sessionId: string; action: "abort" }
  | { sessionId: string; action: "compact"; text?: string }
  | { sessionId: string; action: "clearQueue" }
  | { sessionId: string; action: "new" }
  | { sessionId: string; action: "model"; model: string }
  | { sessionId: string; action: "thinking"; level: string };

export type FileErrorCode = "not_found" | "gone" | "too_large" | "not_a_file" | "failed";

export type FileReplyFrame =
  | { op: "fileMeta"; sessionId: string; requestId: string; name: string; mimeType: string; size: number; changed: boolean }
  | { op: "fileChunk"; sessionId: string; requestId: string; data: string }
  | { op: "fileEnd"; sessionId: string; requestId: string }
  | { op: "fileError"; sessionId: string; requestId: string; code: FileErrorCode; message: string };

export type ExtensionFrame =
  | FileReplyFrame
  | { op: "fileOpen"; sessionId: string; requestId: string; fileId: string }
  | { op: "fileNext"; sessionId: string; requestId: string }
  | { op: "fileClose"; sessionId: string; requestId: string }
  | { op: "hello"; session: SessionMeta; snapshotProtocol?: 1 }
  | { op: "snapshot"; sessionId: string; messages: WireMessage[] }
  | { op: "snapshotStart"; sessionId: string; snapshotId: string }
  | { op: "snapshotChunk"; sessionId: string; snapshotId: string; messages: WireMessage[] }
  | { op: "snapshotEnd"; sessionId: string; snapshotId: string }
  | { op: "tasks"; sessionId: string; tasks: TaskRecord[] }
  | { op: "queue"; sessionId: string; queue: QueueItem[] }
  | { op: "agents"; sessionId: string; agents: AgentRecord[] }
  | { op: "approval"; sessionId: string; record: ApprovalRecord }
  | ({ op: "event"; sessionId: string } & Record<string, unknown>)
  | ({ op: "command" } & Command);

export function truncateFields(value: unknown, depth = 0): unknown {
  if (typeof value === "string") return value.length > MAX_FIELD_CHARS ? value.slice(0, MAX_FIELD_CHARS) : value;
  if (depth > 20) return "[truncated]";
  if (value === null || typeof value !== "object") return value;
  if (Array.isArray(value)) return value.map((item) => truncateFields(item, depth + 1));
  const input = value as Record<string, unknown>;
  if (input.type === "image" && typeof input.data === "string" && input.data.length > MAX_FIELD_CHARS) {
    return { type: "text", text: `[Image omitted: base64 data exceeds ${MAX_FIELD_CHARS} characters.]` };
  }
  const result: Record<string, unknown> = {};
  for (const [key, item] of Object.entries(input)) result[key] = truncateFields(item, depth + 1);
  return result;
}

export class ProtocolError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "ProtocolError";
  }
}

function record(value: unknown): Record<string, unknown> {
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    throw new ProtocolError("expected a JSON object");
  }
  return value as Record<string, unknown>;
}

function stringField(value: Record<string, unknown>, key: string, fallback?: string): string | undefined {
  const field = value[key];
  if (field === undefined || field === null) return fallback;
  if (typeof field !== "string") throw new ProtocolError(`${key} must be a string`);
  return field;
}

function numberField(value: Record<string, unknown>, key: string, fallback = 0): number {
  const field = value[key];
  if (field === undefined || field === null) return fallback;
  if (typeof field !== "number" || !Number.isFinite(field)) throw new ProtocolError(`${key} must be a finite number`);
  return field;
}

export function normalizeUsage(value: unknown): Usage {
  const empty = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: 0 };
  if (typeof value !== "object" || value === null || Array.isArray(value)) return empty;
  const input = value as Record<string, unknown>;
  const finite = (object: Record<string, unknown>, key: string): number => {
    const field = object[key];
    return typeof field === "number" && Number.isFinite(field) ? field : 0;
  };
  const cost = input.cost;
  return {
    input: finite(input, "input"),
    output: finite(input, "output"),
    cacheRead: finite(input, "cacheRead"),
    cacheWrite: finite(input, "cacheWrite"),
    cost: typeof cost === "number" && Number.isFinite(cost)
      ? cost
      : typeof cost === "object" && cost !== null && !Array.isArray(cost)
        ? finite(cost as Record<string, unknown>, "total")
        : 0,
  };
}

const statuses = new Set<SessionStatus>(["idle", "running", "waiting_ui", "offline", "ended"]);
const agentStatuses = new Set<AgentStatus>(["queued", "running", "completed", "failed", "aborted", "stopped", "ended"]);

export function normalizeCapabilities(value: unknown): SessionCapabilities {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return { ...allCapabilities };
  const input = value as Record<string, unknown>;
  const flag = (key: keyof SessionCapabilities): boolean =>
    typeof input[key] === "boolean" ? input[key] as boolean : true;
  const optional = (key: "research" | "rename" | "delete"): Partial<SessionCapabilities> =>
    typeof input[key] === "boolean" ? { [key]: input[key] as boolean } : {};
  return {
    prompt: flag("prompt"),
    steer: flag("steer"),
    followUp: flag("followUp"),
    abort: flag("abort"),
    compact: flag("compact"),
    newSession: flag("newSession"),
    model: flag("model"),
    thinking: flag("thinking"),
    ...optional("research"),
    ...optional("rename"),
    ...optional("delete"),
  };
}

export function normalizeAgentStatus(value: unknown): AgentStatus | undefined {
  if (typeof value !== "string") return undefined;
  if (agentStatuses.has(value as AgentStatus)) return value as AgentStatus;
  if (value === "error") return "failed";
  if (value === "steered") return "completed";
  return undefined;
}

function normalizeLinkage(value: unknown): Linkage | undefined {
  return value === "exact" || value === "inferred" ? value : undefined;
}

function finiteNumber(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

export function normalizeSessionMeta(value: unknown): SessionMeta {
  const input = record(value);
  const id = typeof input.id === "string" ? input.id : undefined;
  if (!id) throw new ProtocolError("session id is required");
  const rawStatus = input.status;
  const status = typeof rawStatus === "string" && statuses.has(rawStatus as SessionStatus)
    ? rawStatus as SessionStatus
    : "offline";
  const parentId = input.parentId;
  const depth = finiteNumber(input.depth);
  const meta: SessionMeta = {
    ...input,
    id,
    name: typeof input.name === "string" ? input.name : undefined,
    cwd: typeof input.cwd === "string" ? input.cwd : undefined,
    model: typeof input.model === "string" ? input.model : undefined,
    models: Array.isArray(input.models) ? input.models.filter((item): item is string => typeof item === "string") : [],
    thinkingLevel: typeof input.thinkingLevel === "string" ? input.thinkingLevel : undefined,
    thinkingLevels: Array.isArray(input.thinkingLevels) ? input.thinkingLevels.filter((item): item is string => typeof item === "string") : [],
    status,
    controllable: typeof input.controllable === "boolean" ? input.controllable : true,
    capabilities: normalizeCapabilities(input.capabilities),
    usage: normalizeUsage(input.usage),
    contextPercent: finiteNumber(input.contextPercent),
    compacting: typeof input.compacting === "boolean" ? input.compacting : false,
    pid: finiteNumber(input.pid),
    pidns: typeof input.pidns === "string" && /^pid:\[[0-9]{1,20}\]$/.test(input.pidns) ? input.pidns : undefined,
    parentId: typeof parentId === "string" ? parentId : parentId === null ? null : undefined,
    forkedFrom: typeof input.forkedFrom === "string" ? input.forkedFrom : undefined,
    agentId: typeof input.agentId === "string" ? input.agentId : undefined,
    agentType: typeof input.agentType === "string" ? input.agentType : undefined,
    agentDescription: typeof input.agentDescription === "string" ? input.agentDescription : undefined,
    agentStatus: normalizeAgentStatus(input.agentStatus),
    depth: depth !== undefined && Number.isInteger(depth) && depth >= 0 ? depth : undefined,
    linkage: normalizeLinkage(input.linkage),
    order: finiteNumber(input.order),
    createdAt: finiteNumber(input.createdAt),
    startedAt: finiteNumber(input.startedAt),
    completedAt: finiteNumber(input.completedAt),
    updatedAt: finiteNumber(input.updatedAt) ?? 0,
  };
  if (typeof input.research === "boolean") meta.research = input.research;
  else delete meta.research;
  return meta;
}

export const decodeSessionMeta = normalizeSessionMeta;
export const encodeSessionMeta = (meta: SessionMeta): string => JSON.stringify(normalizeSessionMeta(meta));

export function decodeWireMessage(value: unknown): WireMessage {
  const input = record(value);
  const role = typeof input.role === "string" ? input.role : undefined;
  if (role === undefined) throw new ProtocolError("message role is required");
  return { ...input, role } as WireMessage;
}

export const encodeWireMessage = (message: WireMessage): string => JSON.stringify(decodeWireMessage(message));

export function decodeToolState(value: unknown): ToolState {
  const input = record(value);
  const toolCallId = stringField(input, "toolCallId");
  const toolName = stringField(input, "toolName");
  if (!toolCallId || !toolName) throw new ProtocolError("toolCallId and toolName are required");
  const rawStatus = input.status;
  const status: ToolStatus = rawStatus === "running" || rawStatus === "error" ? rawStatus : "done";
  const partial = typeof input.partial === "string" ? input.partial : undefined;
  const durationMs = typeof input.durationMs === "number" && Number.isFinite(input.durationMs)
    ? input.durationMs
    : undefined;
  return {
    ...input,
    toolCallId,
    toolName,
    status,
    partial,
    startedAt: typeof input.startedAt === "number" && Number.isFinite(input.startedAt) ? input.startedAt : 0,
    durationMs,
  } as ToolState;
}

export const encodeToolState = (tool: ToolState): string => JSON.stringify(decodeToolState(tool));

const taskStatuses = new Set<TaskStatus>(["pending", "in_progress", "completed"]);

function stringList(value: unknown): string[] {
  return Array.isArray(value) ? value.filter((item): item is string => typeof item === "string") : [];
}

export function decodeTaskRecord(value: unknown): TaskRecord {
  const input = record(value);
  const id = stringField(input, "id");
  if (!id) throw new ProtocolError("task id is required");
  const rawStatus = input.status;
  const status: TaskStatus = typeof rawStatus === "string" && taskStatuses.has(rawStatus as TaskStatus)
    ? rawStatus as TaskStatus
    : "pending";
  const metadata = input.metadata !== null && typeof input.metadata === "object" && !Array.isArray(input.metadata)
    ? input.metadata as Record<string, unknown>
    : {};
  const activeForm = stringField(input, "activeForm");
  const owner = stringField(input, "owner");
  const createdAt = typeof input.createdAt === "number" && Number.isFinite(input.createdAt) ? input.createdAt : undefined;
  const updatedAt = typeof input.updatedAt === "number" && Number.isFinite(input.updatedAt) ? input.updatedAt : undefined;
  return {
    id,
    subject: stringField(input, "subject", "") ?? "",
    description: stringField(input, "description", "") ?? "",
    status,
    ...(activeForm !== undefined ? { activeForm } : {}),
    ...(owner !== undefined ? { owner } : {}),
    blocks: stringList(input.blocks),
    blockedBy: stringList(input.blockedBy),
    metadata,
    ...(createdAt !== undefined ? { createdAt } : {}),
    ...(updatedAt !== undefined ? { updatedAt } : {}),
  };
}

export const encodeTaskRecord = (task: TaskRecord): string => JSON.stringify(decodeTaskRecord(task));

const queueModes = new Set<QueueMode>(["steer", "followUp"]);
const queueItemStatuses = new Set<QueueItemStatus>(["queued", "failed"]);

export function decodeQueueItem(value: unknown): QueueItem {
  const input = record(value);
  const id = stringField(input, "id");
  if (!id) throw new ProtocolError("queue item id is required");
  const text = stringField(input, "text");
  if (text === undefined) throw new ProtocolError("queue item text is required");
  const rawMode = input.mode;
  if (typeof rawMode !== "string" || !queueModes.has(rawMode as QueueMode)) {
    throw new ProtocolError("queue item mode must be steer or followUp");
  }
  const rawStatus = input.status ?? "queued";
  if (typeof rawStatus !== "string" || !queueItemStatuses.has(rawStatus as QueueItemStatus)) {
    throw new ProtocolError(`unknown queue status: ${String(rawStatus)}`);
  }
  const status = rawStatus as QueueItemStatus;
  const order = finiteNumber(input.order);
  const createdAt = finiteNumber(input.createdAt);
  const updatedAt = finiteNumber(input.updatedAt);
  const error = stringField(input, "error");
  return {
    id,
    text,
    mode: rawMode as QueueMode,
    order: order ?? 0,
    status,
    ...(createdAt !== undefined ? { createdAt } : {}),
    ...(updatedAt !== undefined ? { updatedAt } : {}),
    ...(error !== undefined ? { error } : {}),
  };
}

/** Items with a status this side does not know are skipped, never shown as pending. */
export function decodeQueueList(value: unknown[]): QueueItem[] {
  const items: QueueItem[] = [];
  for (const raw of value) {
    try {
      items.push(decodeQueueItem(raw));
    } catch (error) {
      if (!(error instanceof ProtocolError) || !error.message.startsWith("unknown queue status")) throw error;
    }
  }
  return items;
}

export const encodeQueueItem = (item: QueueItem): string => JSON.stringify(decodeQueueItem(item));

export function decodeAgentRecord(value: unknown): AgentRecord {
  const input = record(value);
  const id = stringField(input, "id");
  if (!id) throw new ProtocolError("agent id is required");
  const depth = finiteNumber(input.depth);
  return {
    id,
    type: stringField(input, "type"),
    description: stringField(input, "description"),
    status: normalizeAgentStatus(input.status),
    parentSessionId: stringField(input, "parentSessionId"),
    parentAgentId: stringField(input, "parentAgentId"),
    depth: depth !== undefined && Number.isInteger(depth) && depth >= 0 ? depth : undefined,
    linkage: normalizeLinkage(input.linkage),
    order: finiteNumber(input.order),
    createdAt: finiteNumber(input.createdAt),
    startedAt: finiteNumber(input.startedAt),
    completedAt: finiteNumber(input.completedAt),
    updatedAt: finiteNumber(input.updatedAt),
  };
}

export const encodeAgentRecord = (agent: AgentRecord): string => JSON.stringify(decodeAgentRecord(agent));

export function decodeSnapshot(value: unknown): Snapshot {
  const input = record(value);
  const partial = input.partial === undefined || input.partial === null ? null : decodeWireMessage(input.partial);
  return {
    meta: normalizeSessionMeta(input.meta),
    messages: Array.isArray(input.messages) ? input.messages.map(decodeWireMessage) : [],
    partial,
    tools: Array.isArray(input.tools) ? input.tools.map(decodeToolState) : [],
    tasks: Array.isArray(input.tasks) ? input.tasks.map(decodeTaskRecord) : [],
    queue: Array.isArray(input.queue) ? decodeQueueList(input.queue) : [],
    seq: finiteNumber(input.seq) ?? 0,
  };
}

export const encodeSnapshot = (snapshot: Snapshot): string => JSON.stringify(decodeSnapshot(snapshot));

function requiredString(input: Record<string, unknown>, key: string): string {
  const value = stringField(input, key);
  if (!value) throw new ProtocolError(`${key} is required`);
  return value;
}

function requiredText(input: Record<string, unknown>, key: string): string {
  const value = stringField(input, key);
  if (value === undefined) throw new ProtocolError(`${key} is required`);
  return value;
}

export function decodeServerEvent(value: unknown): ServerEvent {
  const input = record(value);
  const t = requiredString(input, "t");
  const sessionId = () => requiredString(input, "sessionId");
  const seq = finiteNumber(input.seq);
  const seqFields = seq === undefined ? {} : { seq };
  switch (t) {
    case "sessions":
      if (!Array.isArray(input.sessions)) throw new ProtocolError("sessions must be an array");
      return { t, sessions: input.sessions.map(normalizeSessionMeta) };
    case "meta":
      return { t, sessionId: sessionId(), meta: normalizeSessionMeta(input.meta), ...seqFields };
    case "message":
      return { t, sessionId: sessionId(), message: decodeWireMessage(input.message), ...seqFields };
    case "partial":
      return {
        t,
        sessionId: sessionId(),
        message: input.message === null || input.message === undefined ? null : decodeWireMessage(input.message),
        ...seqFields,
      };
    case "delta": {
      const contentIndex = numberField(input, "contentIndex");
      if (!Number.isInteger(contentIndex) || contentIndex < 0) throw new ProtocolError("contentIndex must be a non-negative integer");
      const kind = requiredString(input, "kind");
      if (kind !== "text" && kind !== "thinking") throw new ProtocolError("invalid delta kind");
      const delta = stringField(input, "delta");
      if (delta === undefined) throw new ProtocolError("delta is required");
      return { t, sessionId: sessionId(), contentIndex, kind, delta, ...seqFields };
    }
    case "tool":
      return { t, sessionId: sessionId(), tool: decodeToolState(input.tool), ...seqFields };
    case "tasks":
      if (!Array.isArray(input.tasks)) throw new ProtocolError("tasks must be an array");
      return { t, sessionId: sessionId(), tasks: input.tasks.map(decodeTaskRecord), ...seqFields };
    case "queue":
      if (!Array.isArray(input.queue)) throw new ProtocolError("queue must be an array");
      return { t, sessionId: sessionId(), queue: decodeQueueList(input.queue), ...seqFields };
    case "notice": {
      const level = requiredString(input, "level");
      if (level !== "info" && level !== "warning" && level !== "error") throw new ProtocolError("invalid notice level");
      return { t, sessionId: sessionId(), level, text: requiredText(input, "text"), ...seqFields };
    }
    case "removed":
      return { t, sessionId: sessionId(), ...seqFields };
    default:
      throw new ProtocolError(`unknown server event: ${t}`);
  }
}

export const encodeServerEvent = (event: ServerEvent): string => JSON.stringify(event);

export function decodeCommand(value: unknown): Command {
  const input = record(value);
  const sessionId = requiredString(input, "sessionId");
  const action = requiredString(input, "action");
  switch (action) {
    case "prompt": {
      const text = requiredText(input, "text");
      const mode = input.mode;
      if (mode !== undefined && mode !== "steer" && mode !== "followUp") {
        throw new ProtocolError("mode must be steer or followUp");
      }
      return { sessionId, action, text, ...(mode ? { mode } : {}) };
    }
    case "abort":
    case "clearQueue":
    case "new":
      return { sessionId, action };
    case "compact": {
      const text = stringField(input, "text");
      return { sessionId, action, ...(text !== undefined ? { text } : {}) };
    }
    case "model":
      return { sessionId, action, model: requiredString(input, "model") };
    case "thinking":
      return { sessionId, action, level: requiredString(input, "level") };
    default:
      throw new ProtocolError(`unknown command action: ${action}`);
  }
}

export const encodeCommand = (command: Command): string => JSON.stringify(decodeCommand(command));

const approvalOutcomes = new Set<ApprovalOutcome>(["allowed", "denied", "dismissed", "expired", "unlocked", "withdrawn"]);

function recordText(value: unknown, max: number): string | undefined {
  return typeof value === "string" && value.length <= max && !/[\u0000-\u001f\u007f]/.test(value) ? value : undefined;
}

/** A well-formed approval record with only its own fields, or undefined. */
export function decodeApprovalRecord(value: unknown): ApprovalRecord | undefined {
  const input = value !== null && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : {};
  const { phase, id, scope } = input;
  if (typeof id !== "string" || !/^[0-9a-f]{32}$/.test(id)) return undefined;
  if (typeof scope !== "string" || !/^[0-9a-f]{12}$/.test(scope)) return undefined;
  if (phase === "resolved") {
    const outcome = input.outcome as ApprovalOutcome;
    return approvalOutcomes.has(outcome) ? { phase, id, scope, outcome } : undefined;
  }
  if (phase !== "pending") return undefined;
  const { kind, link } = input;
  const entry = recordText(input.entry, 256);
  const dir = recordText(input.dir, 4096);
  const action = input.action === undefined ? undefined : recordText(input.action, 1024);
  if (kind !== "approval" && kind !== "cold") return undefined;
  if (link !== "process" && link !== "ancestor") return undefined;
  if (entry === undefined || dir === undefined || !dir.startsWith("/")) return undefined;
  if (input.action !== undefined && action === undefined) return undefined;
  return { phase, id, scope, kind, entry, dir, ...(action === undefined ? {} : { action }), link };
}

const fileErrorCodes = new Set<FileErrorCode>(["not_found", "gone", "too_large", "not_a_file", "failed"]);

export function decodeExtensionFrame(value: unknown): ExtensionFrame {
  const input = record(value);
  const op = requiredString(input, "op");
  switch (op) {
    case "hello": {
      const snapshotProtocol = numberField(input, "snapshotProtocol");
      return {
        op,
        session: normalizeSessionMeta(input.session),
        ...(snapshotProtocol === 1 ? { snapshotProtocol: 1 as const } : {}),
      };
    }
    case "snapshot": {
      if (!Array.isArray(input.messages)) throw new ProtocolError("messages must be an array");
      return { op, sessionId: requiredString(input, "sessionId"), messages: input.messages.map(decodeWireMessage) };
    }
    case "snapshotStart":
    case "snapshotEnd":
      return { op, sessionId: requiredString(input, "sessionId"), snapshotId: requiredString(input, "snapshotId") };
    case "snapshotChunk": {
      if (!Array.isArray(input.messages)) throw new ProtocolError("messages must be an array");
      return {
        op,
        sessionId: requiredString(input, "sessionId"),
        snapshotId: requiredString(input, "snapshotId"),
        messages: input.messages.map(decodeWireMessage),
      };
    }
    case "tasks": {
      if (!Array.isArray(input.tasks)) throw new ProtocolError("tasks must be an array");
      return { op, sessionId: requiredString(input, "sessionId"), tasks: input.tasks.map(decodeTaskRecord) };
    }
    case "queue": {
      if (!Array.isArray(input.queue)) throw new ProtocolError("queue must be an array");
      return { op, sessionId: requiredString(input, "sessionId"), queue: decodeQueueList(input.queue) };
    }
    case "agents": {
      if (!Array.isArray(input.agents)) throw new ProtocolError("agents must be an array");
      return { op, sessionId: requiredString(input, "sessionId"), agents: input.agents.map(decodeAgentRecord) };
    }
    case "event": {
      const sessionId = requiredString(input, "sessionId");
      const event = decodeServerEvent({ ...input, t: input.t, sessionId });
      const { sessionId: _sessionId, ...fields } = event;
      return { op, sessionId, ...fields };
    }
    case "command":
      return { op, ...decodeCommand(input) };
    case "fileOpen":
      return { op, sessionId: requiredString(input, "sessionId"), requestId: requiredString(input, "requestId"), fileId: requiredString(input, "fileId") };
    case "fileNext":
    case "fileClose":
      return { op, sessionId: requiredString(input, "sessionId"), requestId: requiredString(input, "requestId") };
    case "fileMeta": {
      const size = numberField(input, "size", NaN);
      if (!Number.isSafeInteger(size) || size < 0) throw new ProtocolError("file size must be a non-negative integer");
      if (typeof input.changed !== "boolean") throw new ProtocolError("changed must be a boolean");
      return {
        op,
        sessionId: requiredString(input, "sessionId"),
        requestId: requiredString(input, "requestId"),
        name: requiredString(input, "name"),
        mimeType: requiredString(input, "mimeType"),
        size,
        changed: input.changed,
      };
    }
    case "fileChunk":
      return { op, sessionId: requiredString(input, "sessionId"), requestId: requiredString(input, "requestId"), data: requiredText(input, "data") };
    case "fileEnd":
      return { op, sessionId: requiredString(input, "sessionId"), requestId: requiredString(input, "requestId") };
    case "fileError": {
      const code = requiredString(input, "code") as FileErrorCode;
      if (!fileErrorCodes.has(code)) throw new ProtocolError(`unknown file error code: ${code}`);
      return {
        op,
        sessionId: requiredString(input, "sessionId"),
        requestId: requiredString(input, "requestId"),
        code,
        message: requiredText(input, "message"),
      };
    }
    case "approval": {
      const record = decodeApprovalRecord(input.record);
      if (!record) throw new ProtocolError("invalid approval record");
      return { op, sessionId: requiredString(input, "sessionId"), record };
    }
    default:
      throw new ProtocolError(`unknown extension frame operation: ${op}`);
  }
}

export function encodeExtensionFrame(frame: ExtensionFrame): string {
  return `${JSON.stringify(frame)}\n`;
}

export function decodeFrameLine(line: string): ExtensionFrame {
  if (!line.trim()) throw new ProtocolError("empty frame");
  let value: unknown;
  try {
    value = JSON.parse(line);
  } catch {
    throw new ProtocolError("invalid JSON frame");
  }
  return decodeExtensionFrame(value);
}
