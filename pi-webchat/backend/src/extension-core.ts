import {
  allCapabilities,
  APPROVAL_ENTRY,
  APPROVAL_ROLE,
  decodeApprovalRecord,
  decodeCommand,
  encodeExtensionFrame,
  MAX_FRAME_BYTES,
  MAX_MESSAGES_PER_SESSION,
  MAX_SNAPSHOT_FRAME_BYTES,
  readOnlyCapabilities,
  truncateFields,
  type AgentRecord,
  type ApprovalRecord,
  type Command,
  type ExtensionFrame,
  type QueueItem,
  type QueueMode,
  type ServerEvent,
  type SessionCapabilities,
  type SessionMeta,
  type TaskRecord,
  type ToolState,
  type WireMessage,
} from "./protocol.ts";
import { type AgentLifecycleKind, type AgentRegistry, getGlobalAgentRegistry } from "./agents.ts";
import { pidNamespace } from "./approval-links.ts";
import type { QueueSource, QueueState } from "./queue.ts";
import type { TaskSource } from "./tasks.ts";

export interface PiModelLike {
  id: string;
  provider: string;
  thinkingLevelMap?: Record<string, string | null | undefined>;
  [key: string]: unknown;
}

export interface PiEntryLike {
  type: string;
  message?: unknown;
  summary?: unknown;
  tokensBefore?: unknown;
  timestamp?: unknown;
  [key: string]: unknown;
}

export interface PiSessionManagerLike {
  getSessionId?(): string;
  getSessionName?(): string | undefined;
  getSessionFile?(): string | null | undefined;
  getCwd?(): string;
  getBranch?(): PiEntryLike[];
  getHeader?(): { parentSession?: string } | null;
}

export interface PiContextLike {
  cwd?: string;
  sessionManager?: PiSessionManagerLike;
  model?: PiModelLike;
  scopedModels?: readonly ({ model: PiModelLike } | PiModelLike)[];
  modelRegistry?: {
    getAvailable?(): PiModelLike[];
    find?(provider: string, id: string): PiModelLike | undefined;
  };
  thinkingLevel?: string;
  isIdle?(): boolean;
  abort?(): void | Promise<void>;
  compact?(options?: { customInstructions?: string }): void | Promise<void>;
  newSession?(): unknown | Promise<unknown>;
  sendUserMessage?(text: string, options?: { deliverAs?: "steer" | "followUp" }): void | Promise<void>;
  getContextUsage?(): { percent?: number | null } | undefined;
  ui?: { notify?(message: string, type?: "info" | "warning" | "error"): void };
  [key: string]: unknown;
}

export interface PiLike {
  getSessionName?(): string | undefined;
  getThinkingLevel?(): string;
  sendUserMessage?(text: string, options?: { deliverAs?: "steer" | "followUp" }): void | Promise<void>;
  setModel?(model: PiModelLike): boolean | Promise<boolean>;
  setThinkingLevel?(level: string): void | Promise<void>;
  appendEntry?(customType: string, data?: unknown): void;
  [key: string]: unknown;
}

export type FrameWriter = (frame: ExtensionFrame) => void | Promise<void>;

function asRecord(value: unknown): Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};
}

function modelName(model: PiModelLike | undefined): string | undefined {
  return model ? `${model.provider}/${model.id}` : undefined;
}

function timestamp(value: unknown): number | undefined {
  if (typeof value === "number" && Number.isFinite(value)) return value;
  if (typeof value === "string") {
    const parsed = Date.parse(value);
    if (Number.isFinite(parsed)) return parsed;
  }
  return undefined;
}

const PID_NAMESPACE = pidNamespace();

function approvalRecordOf(entry: PiEntryLike): ApprovalRecord | undefined {
  return entry.type === "custom" && entry.customType === APPROVAL_ENTRY ? decodeApprovalRecord(entry.data) : undefined;
}

function approvalMessage(record: ApprovalRecord, at: number | undefined): WireMessage {
  return { ...record, role: APPROVAL_ROLE, timestamp: at };
}

export function messagesFromBranch(entries: readonly PiEntryLike[] | undefined): WireMessage[] {
  const messages: WireMessage[] = [];
  for (let index = (entries?.length ?? 0) - 1; index >= 0 && messages.length < MAX_MESSAGES_PER_SESSION; index -= 1) {
    const entry = entries![index];
    const record = approvalRecordOf(entry);
    if (record) {
      messages.push(approvalMessage(record, timestamp(entry.timestamp)));
    } else if (entry.type === "message" && entry.message) {
      messages.push(entry.message as WireMessage);
    } else if (entry.type === "compaction") {
      messages.push({
        role: "compactionSummary",
        summary: typeof entry.summary === "string" ? entry.summary : "",
        tokensBefore: typeof entry.tokensBefore === "number" ? entry.tokensBefore : 0,
        timestamp: timestamp(entry.timestamp),
      });
    } else if (entry.type === "branch_summary") {
      messages.push({
        role: "branchSummary",
        summary: typeof entry.summary === "string" ? entry.summary : "",
        timestamp: timestamp(entry.timestamp),
      });
    }
  }
  return messages.reverse();
}

function scopedModels(ctx: PiContextLike): PiModelLike[] {
  return (ctx.scopedModels ?? []).map((entry) => "model" in entry ? entry.model : entry);
}

function availableModels(ctx: PiContextLike): PiModelLike[] {
  const scoped = scopedModels(ctx);
  return scoped.length > 0 ? scoped : ctx.modelRegistry?.getAvailable?.() ?? [];
}

function allModels(ctx: PiContextLike): PiModelLike[] {
  const models = [...scopedModels(ctx), ...(ctx.modelRegistry?.getAvailable?.() ?? [])];
  return models.filter((model, index) => models.findIndex((candidate) => candidate.provider === model.provider && candidate.id === model.id) === index);
}

function capabilitiesFor(pi: PiLike, ctx: PiContextLike): SessionCapabilities {
  const prompt = Boolean(pi.sendUserMessage ?? ctx.sendUserMessage);
  return {
    ...allCapabilities,
    prompt,
    steer: prompt,
    followUp: prompt,
    abort: Boolean(ctx.abort),
    compact: Boolean(ctx.compact),
    newSession: Boolean(ctx.newSession),
    model: Boolean(pi.setModel),
    thinking: Boolean(pi.setThinkingLevel),
  };
}

function isFinalAgentStatus(status: AgentRecord["status"]): boolean {
  return status === "completed" || status === "failed" || status === "aborted" || status === "stopped" || status === "ended";
}

export function sessionMeta(
  pi: PiLike,
  ctx: PiContextLike,
  overrides: { model?: PiModelLike; thinkingLevel?: string; name?: string; waitingUi?: boolean } = {},
): SessionMeta {
  const model = overrides.model ?? ctx.model;
  const manager = ctx.sessionManager;
  const id = manager?.getSessionId?.() ?? "unknown";
  const thinkingLevel = overrides.thinkingLevel ?? ctx.thinkingLevel ?? pi.getThinkingLevel?.();
  const thinkingLevels = model?.thinkingLevelMap
    ? Object.entries(model.thinkingLevelMap).filter(([, value]) => value !== null).map(([key]) => key)
    : [];
  const waitingUi = overrides.waitingUi ?? false;
  const status = waitingUi ? "waiting_ui" : ctx.isIdle?.() === false ? "running" : "idle";
  const usage = ctx.getContextUsage?.();
  return {
    id,
    name: overrides.name ?? pi.getSessionName?.() ?? manager?.getSessionName?.(),
    cwd: ctx.cwd ?? manager?.getCwd?.(),
    model: modelName(model),
    models: availableModels(ctx).map(modelName).filter((name): name is string => Boolean(name)),
    thinkingLevel,
    thinkingLevels,
    status,
    controllable: true,
    capabilities: capabilitiesFor(pi, ctx),
    contextPercent: usage?.percent ?? undefined,
    compacting: false,
    pid: process.pid,
    pidns: PID_NAMESPACE,
    parentId: null,
    forkedFrom: manager?.getHeader?.()?.parentSession,
    updatedAt: Date.now(),
  };
}

function contentStructure(message: WireMessage | null): string {
  if (!message) return "null";
  const content = Array.isArray(message.content) ? message.content : [];
  return JSON.stringify(content.map((value) => {
    const block = asRecord(value);
    if (block.type === "text") return { type: "text" };
    if (block.type === "thinking") return { type: "thinking", redacted: block.redacted };
    return block;
  }));
}

function appendDelta(
  partial: WireMessage,
  contentIndex: number,
  kind: "text" | "thinking",
  delta: string,
): WireMessage {
  const content = Array.isArray(partial.content) ? partial.content.map((block) => ({ ...asRecord(block) })) : [];
  while (content.length <= contentIndex) content.push(kind === "text" ? { type: "text", text: "" } : { type: "thinking", thinking: "" });
  const block = content[contentIndex];
  if (kind === "text" && block.type === "text") block.text = `${typeof block.text === "string" ? block.text : ""}${delta}`;
  if (kind === "thinking" && block.type === "thinking") block.thinking = `${typeof block.thinking === "string" ? block.thinking : ""}${delta}`;
  return { ...partial, content };
}

function partialText(value: unknown): string | undefined {
  if (value === undefined) return undefined;
  if (typeof value === "string") return value;
  try {
    return JSON.stringify(value);
  } catch {
    return String(value);
  }
}

interface PreparedMessage {
  message: WireMessage;
  encodedBytes: number;
}

function messagePlaceholder(message: WireMessage, text: string): WireMessage {
  const placeholder: WireMessage = { role: message.role, content: [{ type: "text", text }] };
  if (message.role === "toolResult") {
    if (typeof message.toolCallId === "string") placeholder.toolCallId = message.toolCallId;
    if (typeof message.toolName === "string") placeholder.toolName = message.toolName;
  }
  if (typeof message.timestamp === "number" || typeof message.timestamp === "string") {
    placeholder.timestamp = message.timestamp;
  }
  return placeholder;
}

function prepareMessage(message: WireMessage, maxBytes: number): PreparedMessage {
  let prepared = truncateFields(message) as WireMessage;
  let encoded: string;
  try {
    encoded = JSON.stringify(prepared);
  } catch {
    prepared = messagePlaceholder(message, "[Message omitted: content could not be serialized.]");
    encoded = JSON.stringify(prepared);
  }
  let encodedBytes = Buffer.byteLength(encoded);
  if (encodedBytes > maxBytes) {
    prepared = messagePlaceholder(message, `[Message omitted: ${encodedBytes} bytes exceeds the ${MAX_FRAME_BYTES}-byte frame limit.]`);
    encodedBytes = Buffer.byteLength(JSON.stringify(prepared));
  }
  return { message: prepared, encodedBytes };
}

function yieldToEventLoop(): Promise<void> {
  return new Promise((resolve) => setImmediate(resolve));
}

export class BoundedFrameQueue {
  readonly maxQueue: number;
  dropped = 0;
  overflows = 0;
  private queue: ExtensionFrame[] = [];
  private running = false;
  private waiters: (() => void)[] = [];

  private readonly write: FrameWriter;
  private readonly resync: () => ExtensionFrame[];

  constructor(write: FrameWriter, resync: () => ExtensionFrame[], maxQueue = 5000) {
    this.write = write;
    this.resync = resync;
    this.maxQueue = maxQueue;
  }

  enqueue(frame: ExtensionFrame): void {
    if (this.queue.length >= this.maxQueue) {
      this.dropped += this.queue.length + 1;
      this.overflows += 1;
      this.queue = this.resync().slice(0, Math.max(2, this.maxQueue));
    } else {
      this.queue.push(frame);
    }
    void this.drain();
  }

  private async drain(): Promise<void> {
    if (this.running) return;
    this.running = true;
    try {
      while (this.queue.length > 0) {
        const frame = this.queue.shift()!;
        try {
          await this.write(frame);
        } catch {
          // The socket close path marks the session offline; keep draining.
        }
      }
    } finally {
      this.running = false;
      if (this.queue.length === 0) {
        for (const resolve of this.waiters.splice(0)) resolve();
      } else {
        void this.drain();
      }
    }
  }

  async whenIdle(): Promise<void> {
    if (!this.running && this.queue.length === 0) return;
    await new Promise<void>((resolve) => this.waiters.push(resolve));
  }
}

export interface ExtensionCoreOptions {
  maxQueue?: number;
  commandContextProvider?: () => { newSession?(): unknown | Promise<unknown> } | undefined;
  taskSource?: TaskSource;
  agentRegistry?: AgentRegistry;
  queueSource?: QueueSource;
}

const MAX_FAILED_SENDS = 5;

const TASK_TOOL_NAMES = new Set([
  "TaskCreate",
  "TaskList",
  "TaskGet",
  "TaskUpdate",
  "TaskOutput",
  "TaskStop",
  "TaskExecute",
]);

export class ExtensionCore {
  readonly queue: BoundedFrameQueue;
  partial: WireMessage | null = null;
  readonly tools = new Map<string, ToolState>();
  tasks: TaskRecord[] = [];
  meta: SessionMeta;
  agents: AgentRecord[] = [];
  private waitingUi = false;
  private tasksLoaded = false;
  private stopped = false;
  private stopTaskWatch?: () => void;
  private stopQueueWatch?: () => void;
  private taskRefreshChain: Promise<void> = Promise.resolve();
  private linkedAgent?: AgentRecord;
  private readonly queueSource?: QueueSource;
  private pending: QueueState = { steering: [], followUp: [] };
  private failedSends: QueueItem[] = [];
  private nextFailedId = 1;
  private historyGeneration = 0;
  private historyPromise: Promise<void> = Promise.resolve();

  readonly pi: PiLike;
  readonly ctx: PiContextLike;
  private readonly commandContextProvider?: () => { newSession?(): unknown | Promise<unknown> } | undefined;
  private readonly taskSource?: TaskSource;
  private readonly agentRegistry: AgentRegistry;

  constructor(pi: PiLike, ctx: PiContextLike, write: FrameWriter, options: ExtensionCoreOptions = {}) {
    this.pi = pi;
    this.ctx = ctx;
    this.commandContextProvider = options.commandContextProvider;
    this.taskSource = options.taskSource;
    this.queueSource = options.queueSource;
    this.agentRegistry = options.agentRegistry ?? getGlobalAgentRegistry();
    this.meta = this.buildMeta();
    this.linkAgent();
    this.agents = this.agentRegistry.forParent(this.sessionId);
    this.queue = new BoundedFrameQueue(write, () => this.resyncFrames(), options.maxQueue ?? 5000);
  }

  private get sessionId(): string {
    return this.meta.id;
  }

  private buildMeta(overrides: { model?: PiModelLike; thinkingLevel?: string; name?: string; waitingUi?: boolean } = {}): SessionMeta {
    const meta = sessionMeta(this.pi, this.ctx, { ...overrides, waitingUi: overrides.waitingUi ?? this.waitingUi });
    const capability = meta.capabilities ?? { ...allCapabilities };
    meta.capabilities = {
      ...capability,
      newSession: capability.newSession || Boolean(this.commandContextProvider?.()),
    };
    if (this.linkedAgent) {
      const agent = this.linkedAgent;
      meta.parentId = agent.parentSessionId ?? null;
      meta.agentId = agent.id;
      meta.agentType = agent.type;
      meta.agentDescription = agent.description;
      meta.agentStatus = agent.status;
      meta.depth = agent.depth ?? 1;
      meta.linkage = "inferred";
      meta.order = agent.order;
      meta.createdAt = agent.createdAt;
      meta.startedAt = agent.startedAt;
      meta.completedAt = agent.completedAt;
      meta.capabilities = {
        ...meta.capabilities,
        newSession: false,
      };
      if (isFinalAgentStatus(agent.status)) {
        meta.status = "ended";
        meta.controllable = false;
        meta.capabilities = { ...readOnlyCapabilities };
      }
    }
    return meta;
  }

  private linkAgent(): void {
    const linked = this.agentRegistry.linkByName(this.meta.name, this.sessionId);
    if (!linked) return;
    this.linkedAgent = linked.record;
    this.meta = this.buildMeta();
  }

  private eventFrame(event: ServerEvent): ExtensionFrame | undefined {
    if (event.t === "sessions") return undefined;
    const truncated = truncateFields(event) as ServerEvent;
    const { sessionId: _sessionId, ...fields } = truncated;
    let frame = { op: "event", sessionId: truncated.sessionId, ...fields } as ExtensionFrame;
    let encodedBytes = Buffer.byteLength(encodeExtensionFrame(frame));
    if (encodedBytes > MAX_FRAME_BYTES && frame.t === "delta" && this.partial) {
      frame = { op: "event", sessionId: frame.sessionId, t: "partial", message: truncateFields(this.partial) } as ExtensionFrame;
      encodedBytes = Buffer.byteLength(encodeExtensionFrame(frame));
    }
    if (encodedBytes > MAX_FRAME_BYTES) {
      const message = (frame as Record<string, unknown>).message;
      if (message !== null && typeof message === "object" && !Array.isArray(message)) {
        frame = {
          ...frame,
          message: messagePlaceholder(message as WireMessage, `[Message omitted: ${encodedBytes} bytes exceeds the ${MAX_FRAME_BYTES}-byte frame limit.]`),
        } as ExtensionFrame;
      } else {
        frame = {
          op: "event",
          sessionId: frame.sessionId,
          t: "notice",
          level: "warning",
          text: `[Event omitted: ${encodedBytes} bytes exceeds the ${MAX_FRAME_BYTES}-byte frame limit.]`,
        } as ExtensionFrame;
      }
    }
    return frame;
  }

  private sendEvent(event: ServerEvent): void {
    const frame = this.eventFrame(event);
    if (frame) this.queue.enqueue(frame);
  }

  private sendMeta(): void {
    this.meta = this.buildMeta();
    this.sendEvent({ t: "meta", sessionId: this.sessionId, meta: this.meta });
  }

  private notice(level: "info" | "warning" | "error", text: string): void {
    this.sendEvent({ t: "notice", sessionId: this.sessionId, level, text });
  }

  private helloFrame(): ExtensionFrame {
    this.meta = this.buildMeta();
    return { op: "hello", session: this.meta, snapshotProtocol: 1 };
  }

  private snapshotStartFrame(): ExtensionFrame {
    const generation = ++this.historyGeneration;
    const snapshotId = String(generation);
    const messages = messagesFromBranch(this.ctx.sessionManager?.getBranch?.());
    this.historyPromise = this.sendHistory(snapshotId, messages, generation);
    return { op: "snapshotStart", sessionId: this.sessionId, snapshotId };
  }

  private async sendHistory(snapshotId: string, messages: WireMessage[], generation: number): Promise<void> {
    await yieldToEventLoop();
    const envelopeBytes = Buffer.byteLength(encodeExtensionFrame({
      op: "snapshotChunk",
      sessionId: this.sessionId,
      snapshotId,
      messages: [],
    }));
    let chunk: WireMessage[] = [];
    let chunkBytes = envelopeBytes;
    const flush = () => {
      if (chunk.length === 0) return;
      this.queue.enqueue({ op: "snapshotChunk", sessionId: this.sessionId, snapshotId, messages: chunk });
      chunk = [];
      chunkBytes = envelopeBytes;
    };
    for (const message of messages) {
      if (generation !== this.historyGeneration || this.stopped) return;
      const prepared = prepareMessage(message, MAX_FRAME_BYTES - envelopeBytes);
      const separatorBytes = chunk.length > 0 ? 1 : 0;
      if (chunk.length > 0 && chunkBytes + separatorBytes + prepared.encodedBytes > MAX_SNAPSHOT_FRAME_BYTES) {
        flush();
        await yieldToEventLoop();
        if (generation !== this.historyGeneration || this.stopped) return;
      }
      chunkBytes += (chunk.length > 0 ? 1 : 0) + prepared.encodedBytes;
      chunk.push(prepared.message);
      if (chunkBytes >= MAX_SNAPSHOT_FRAME_BYTES) {
        flush();
        await yieldToEventLoop();
      }
    }
    if (generation !== this.historyGeneration || this.stopped) return;
    flush();
    if (generation !== this.historyGeneration || this.stopped) return;
    this.queue.enqueue({ op: "snapshotEnd", sessionId: this.sessionId, snapshotId });
  }

  private resyncFrames(): ExtensionFrame[] {
    const frames: ExtensionFrame[] = [this.helloFrame(), this.snapshotStartFrame()];
    if (this.tasksLoaded) {
      frames.push({ op: "tasks", sessionId: this.sessionId, tasks: this.tasks });
    }
    if (this.agents.length > 0) {
      frames.push({ op: "agents", sessionId: this.sessionId, agents: this.agents });
    }
    frames.push({ op: "queue", sessionId: this.sessionId, queue: this.queueSnapshot() });
    if (this.partial) frames.push(this.eventFrame({ t: "partial", sessionId: this.sessionId, message: this.partial })!);
    for (const tool of this.tools.values()) {
      frames.push(this.eventFrame({ t: "tool", sessionId: this.sessionId, tool })!);
    }
    return frames;
  }

  /** pi's pending arrays exactly as pi reports them, then the sends pi refused. */
  private queueSnapshot(): QueueItem[] {
    const pending = (mode: QueueMode, texts: readonly string[], offset: number): QueueItem[] =>
      texts.map((text, index) => ({ id: `${mode}-${index}`, text, mode, order: offset + index, status: "queued" }));
    const steering = pending("steer", this.pending.steering, 0);
    const followUp = pending("followUp", this.pending.followUp, steering.length);
    const queued = steering.length + followUp.length;
    const failed = this.failedSends.map((item, index) => ({ ...item, order: queued + index }));
    return [...steering, ...followUp, ...failed];
  }

  get queueItems(): QueueItem[] {
    return this.queueSnapshot();
  }

  private sendQueue(): void {
    this.queue.enqueue({ op: "queue", sessionId: this.sessionId, queue: this.queueSnapshot() });
  }

  handleQueueUpdate(state: QueueState, options: { emit?: boolean } = {}): void {
    this.pending = { steering: [...state.steering], followUp: [...state.followUp] };
    if (options.emit ?? true) this.sendQueue();
  }

  private recordFailedSend(text: string, mode: QueueMode, error: unknown): void {
    const message = error instanceof Error ? error.message : String(error);
    const now = Date.now();
    this.failedSends.push({ id: `failed-${this.nextFailedId++}`, text, mode, order: 0, status: "failed", createdAt: now, updatedAt: now, error: message });
    this.failedSends = this.failedSends.slice(-MAX_FAILED_SENDS);
    this.sendQueue();
  }

  private applyTasks(tasks: TaskRecord[]): void {
    const serialized = JSON.stringify(tasks);
    if (this.tasksLoaded && JSON.stringify(this.tasks) === serialized) return;
    this.tasks = tasks;
    this.tasksLoaded = true;
    this.queue.enqueue({ op: "tasks", sessionId: this.sessionId, tasks });
  }

  refreshTasks(): Promise<void> {
    const source = this.taskSource;
    if (!source || this.stopped) return Promise.resolve();
    this.taskRefreshChain = this.taskRefreshChain.then(async () => {
      if (this.stopped) return;
      try {
        const tasks = await source.read();
        if (!this.stopped) this.applyTasks(tasks);
      } catch {
        // A missing or unreadable task file must not interrupt the session.
      }
    });
    return this.taskRefreshChain;
  }

  start(): void {
    if (this.queueSource) {
      this.handleQueueUpdate(this.queueSource.read(), { emit: false });
      this.stopQueueWatch = this.queueSource.subscribe((state) => this.handleQueueUpdate(state));
    }
    this.queue.enqueue(this.helloFrame());
    this.queue.enqueue(this.snapshotStartFrame());
    this.queue.enqueue({ op: "queue", sessionId: this.sessionId, queue: this.queueSnapshot() });
    if (this.agents.length > 0) {
      this.queue.enqueue({ op: "agents", sessionId: this.sessionId, agents: this.agents });
    }
    if (this.taskSource) {
      this.stopTaskWatch = this.taskSource.watch((tasks) => this.applyTasks(tasks));
      void this.refreshTasks();
    }
  }

  stop(): void {
    this.stopped = true;
    this.historyGeneration += 1;
    this.stopTaskWatch?.();
    this.stopTaskWatch = undefined;
    this.stopQueueWatch?.();
    this.stopQueueWatch = undefined;
  }

  async whenIdle(): Promise<void> {
    while (true) {
      const generation = this.historyGeneration;
      await this.historyPromise;
      await this.queue.whenIdle();
      if (generation === this.historyGeneration) return;
    }
  }

  handleAgentEvent(kind: AgentLifecycleKind, value: unknown): void {
    const record = this.agentRegistry.recordLifecycle(this.sessionId, kind, value);
    if (!record) return;
    this.agents = this.agentRegistry.forParent(this.sessionId);
    this.queue.enqueue({ op: "agents", sessionId: this.sessionId, agents: this.agents });
  }

  handleEvent(type: string, value: unknown, _eventContext: PiContextLike = this.ctx): void {
    const event = asRecord(value);
    switch (type) {
      case "message_start": {
        const message = event.message as WireMessage | undefined;
        if (message?.role === "assistant") {
          this.partial = message;
          this.sendEvent({ t: "partial", sessionId: this.sessionId, message });
        }
        break;
      }
      case "message_update": {
        const message = event.message as WireMessage | undefined;
        if (message?.role !== "assistant") break;
        const streamEvent = asRecord(event.assistantMessageEvent);
        const previous = this.partial;
        const structural = !previous || contentStructure(previous) !== contentStructure(message);
        const deltaType = streamEvent.type;
        if (structural) {
          this.partial = message;
          this.sendEvent({ t: "partial", sessionId: this.sessionId, message });
        } else if ((deltaType === "text_delta" || deltaType === "thinking_delta") && typeof streamEvent.delta === "string") {
          const contentIndex = typeof streamEvent.contentIndex === "number" ? streamEvent.contentIndex : 0;
          const kind = deltaType === "text_delta" ? "text" : "thinking";
          const merged = appendDelta(previous!, contentIndex, kind, streamEvent.delta);
          this.partial = { ...message, content: merged.content };
          this.sendEvent({ t: "delta", sessionId: this.sessionId, contentIndex, kind, delta: streamEvent.delta });
        } else if (JSON.stringify(previous) !== JSON.stringify(message)) {
          this.partial = message;
          this.sendEvent({ t: "partial", sessionId: this.sessionId, message });
        }
        break;
      }
      case "message_end": {
        const message = event.message as WireMessage | undefined;
        if (!message) break;
        if (message.role === "assistant") this.partial = null;
        if (message.role === "toolResult" && typeof message.toolCallId === "string") this.tools.delete(message.toolCallId);
        this.sendEvent({ t: "message", sessionId: this.sessionId, message });
        break;
      }
      case "tool_execution_start":
      case "tool_execution_update":
      case "tool_execution_end": {
        const toolCallId = typeof event.toolCallId === "string" ? event.toolCallId : "";
        if (!toolCallId) break;
        const previous = this.tools.get(toolCallId);
        const toolName = typeof event.toolName === "string" ? event.toolName : previous?.toolName ?? "";
        const tool: ToolState = {
          toolCallId,
          toolName,
          status: type === "tool_execution_end" ? event.isError ? "error" : "done" : "running",
          startedAt: previous?.startedAt ?? Date.now(),
          ...(type === "tool_execution_update" ? { partial: partialText(event.partialResult) } : {}),
          ...(type === "tool_execution_end" && typeof event.durationMs === "number" ? { durationMs: event.durationMs } : {}),
        };
        this.tools.set(toolCallId, tool);
        this.sendEvent({ t: "tool", sessionId: this.sessionId, tool });
        if (type === "tool_execution_end" && TASK_TOOL_NAMES.has(toolName)) void this.refreshTasks();
        break;
      }
      case "agent_start":
        this.sendMeta();
        break;
      case "agent_settled":
        this.sendMeta();
        void this.refreshTasks();
        break;
      case "ui_prompt_start":
        this.waitingUi = true;
        this.sendMeta();
        break;
      case "ui_prompt_end":
        this.waitingUi = false;
        this.sendMeta();
        break;
      case "model_select": {
        this.meta = this.buildMeta({ model: event.model as PiModelLike });
        this.sendEvent({ t: "meta", sessionId: this.sessionId, meta: this.meta });
        break;
      }
      case "thinking_level_select": {
        this.meta = this.buildMeta({ thinkingLevel: typeof event.level === "string" ? event.level : undefined });
        this.sendEvent({ t: "meta", sessionId: this.sessionId, meta: this.meta });
        break;
      }
      case "session_info_changed": {
        this.meta = this.buildMeta();
        this.meta.name = typeof event.name === "string" ? event.name : undefined;
        this.sendEvent({ t: "meta", sessionId: this.sessionId, meta: this.meta });
        break;
      }
      case "session_compact":
        this.notice("info", "Session compacted");
        break;
      case "session_compact_failed":
        this.notice("error", typeof event.errorMessage === "string" ? event.errorMessage : "Session compaction failed");
        break;
      case "session_shutdown":
        this.sendEvent({ t: "removed", sessionId: this.sessionId });
        this.agentRegistry.clearParent(this.sessionId);
        break;
      default:
        break;
    }
  }

  /**
   * Keeps one line of approval history in the session file, once: a prompt
   * that appeared, or the outcome of one this session recorded.
   */
  recordApproval(record: ApprovalRecord): void {
    if (!this.pi.appendEntry) return;
    const recorded = (this.ctx.sessionManager?.getBranch?.() ?? [])
      .map(approvalRecordOf)
      .filter((line): line is ApprovalRecord => line?.id === record.id && line.scope === record.scope);
    if (recorded.some((line) => line.phase === record.phase)) return;
    if (record.phase === "resolved" && recorded.length === 0) return;
    this.pi.appendEntry(APPROVAL_ENTRY, record);
    this.sendEvent({ t: "message", sessionId: this.sessionId, message: approvalMessage(record, Date.now()) });
  }

  async dispatch(value: Command): Promise<void> {
    let command: Command;
    try {
      command = decodeCommand(value);
    } catch (error) {
      this.notice("error", error instanceof Error ? error.message : "Invalid command");
      return;
    }
    try {
      switch (command.action) {
        case "prompt": {
          const send = this.pi.sendUserMessage ?? this.ctx.sendUserMessage;
          if (!send) throw new Error("Pi cannot accept prompts");
          const receiver = this.pi.sendUserMessage ? this.pi : this.ctx;
          const idle = this.ctx.isIdle?.() ?? true;
          const deliveryMode = command.mode ?? "followUp";
          try {
            if (idle) await send.call(receiver, command.text);
            else await send.call(receiver, command.text, { deliverAs: deliveryMode });
          } catch (error) {
            if (!idle) this.recordFailedSend(command.text, deliveryMode, error);
            throw error;
          }
          break;
        }
        case "clearQueue": {
          if (!this.queueSource) throw new Error("Pi does not expose the session queue to this extension");
          this.queueSource.clear();
          this.failedSends = [];
          this.handleQueueUpdate({ steering: [], followUp: [] });
          break;
        }
        case "abort":
          if (!this.ctx.abort) throw new Error("Pi cannot abort this session");
          await this.ctx.abort();
          break;
        case "compact":
          if (!this.ctx.compact) throw new Error("Pi cannot compact this session");
          await this.ctx.compact({ customInstructions: command.text });
          break;
        case "new": {
          const commandCtx = this.commandContextProvider?.();
          const newSession = commandCtx?.newSession ?? this.ctx.newSession;
          if (!newSession) {
            this.notice("info", "Run /webchat in the terminal once to enable new sessions");
            break;
          }
          const receiver = commandCtx?.newSession ? commandCtx : this.ctx;
          await newSession.call(receiver);
          break;
        }
        case "model": {
          const models = allModels(this.ctx);
          let model = models.find((candidate) => modelName(candidate) === command.model || candidate.id === command.model);
          const separator = command.model.indexOf("/");
          if (!model && separator > 0 && this.ctx.modelRegistry?.find) {
            model = this.ctx.modelRegistry.find(command.model.slice(0, separator), command.model.slice(separator + 1));
          }
          if (!model) {
            this.notice("error", `Unknown model: ${command.model}`);
            break;
          }
          if (!this.pi.setModel) throw new Error("Pi cannot change models");
          const success = await this.pi.setModel(model);
          if (success === false) this.notice("error", `No credentials for ${command.model}`);
          break;
        }
        case "thinking":
          if (!this.pi.setThinkingLevel) throw new Error("Pi cannot change thinking level");
          await this.pi.setThinkingLevel(command.level);
          break;
      }
    } catch (error) {
      this.notice("error", error instanceof Error ? error.message : String(error));
    }
  }
}

export function createExtensionCore(
  pi: PiLike,
  ctx: PiContextLike,
  write: FrameWriter,
  options: ExtensionCoreOptions = {},
): ExtensionCore {
  return new ExtensionCore(pi, ctx, write, options);
}

export function encodeCoreFrame(frame: ExtensionFrame): string {
  return encodeExtensionFrame(frame);
}
