import {
  MAX_FRAME_BYTES,
  MAX_MESSAGES_PER_SESSION,
  MAX_SNAPSHOT_FRAME_BYTES,
  normalizeUsage,
  truncateFields,
  type ExtensionFrame,
  type QueueItem,
  type QueueMode,
  type SessionMeta,
  type ToolState,
  type Usage,
  type WireMessage,
} from "../../../../pi-webchat/backend/src/protocol.ts";
import type { ConversationView, EntryRecord, LiveState, ToolSlot } from "@earendil-works/pi-durable";
import type { PiEntryLike } from "../../../../pi-webchat/backend/src/extension-core.ts";

export interface AdapterOptions {
  chatId: string;
  title: string | undefined;
  root: string;
  modelName: string;
  contextWindow: number;
}

interface SentState {
  lastEntryId: number;
  partial: WireMessage | null;
  tools: Map<string, ToolState>;
  queueKey: string;
  metaKey: string;
  compactionFailureKey: string;
}

function asObject(value: unknown): Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};
}

function textOfContent(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .map((block) => {
      const record = asObject(block);
      return record.type === "text" && typeof record.text === "string" ? record.text : "";
    })
    .filter((text) => text.length > 0)
    .join("\n");
}

function summaryOf(text: string): string {
  const match = text.match(/<summary>\n?([\s\S]*?)\n?<\/summary>/);
  return match ? match[1]! : text;
}

export function wireMessagesForEntry(entry: EntryRecord): WireMessage[] {
  if (entry.kind === "pi.system" || entry.kind === "pi.reset") return [];
  if (entry.kind === "pi.compaction") {
    const message = asObject(entry.model?.[0]);
    return [{ role: "compactionSummary", summary: summaryOf(textOfContent(message.content)) }];
  }
  if (!Array.isArray(entry.model)) return [];
  return entry.model.map((message) => message as unknown as WireMessage);
}

export function branchEntries(view: ConversationView | undefined): PiEntryLike[] {
  const entries: PiEntryLike[] = [];
  for (const entry of view?.entries ?? []) {
    if (entry.kind === "pi.compaction") {
      const message = asObject(entry.model?.[0]);
      entries.push({ type: "compaction", summary: summaryOf(textOfContent(message.content)), tokensBefore: 0 });
      continue;
    }
    if (entry.kind === "pi.system" || entry.kind === "pi.reset") continue;
    for (const message of entry.model ?? []) entries.push({ type: "message", message });
  }
  return entries;
}

function prepareMessage(message: WireMessage, maxBytes: number): { message: WireMessage; bytes: number } {
  let prepared = truncateFields(message) as WireMessage;
  let bytes = Buffer.byteLength(JSON.stringify(prepared));
  if (bytes > maxBytes) {
    const placeholder: WireMessage = {
      role: message.role,
      content: [{ type: "text", text: "[Message omitted: exceeds the frame limit.]" }],
    };
    if (typeof message.toolCallId === "string") placeholder.toolCallId = message.toolCallId;
    if (typeof message.toolName === "string") placeholder.toolName = message.toolName;
    if (typeof message.timestamp === "number" || typeof message.timestamp === "string") placeholder.timestamp = message.timestamp;
    prepared = placeholder;
    bytes = Buffer.byteLength(JSON.stringify(prepared));
  }
  return { message: prepared, bytes };
}

function snapshotFrames(options: AdapterOptions, meta: SessionMeta, messages: WireMessage[], snapshotId: string): ExtensionFrame[] {
  const frames: ExtensionFrame[] = [
    { op: "hello", session: meta, snapshotProtocol: 1 },
    { op: "snapshotStart", sessionId: options.chatId, snapshotId },
  ];
  const envelopeBytes = Buffer.byteLength(JSON.stringify({
    op: "snapshotChunk",
    sessionId: options.chatId,
    snapshotId,
    messages: [],
  }));
  let chunk: WireMessage[] = [];
  let chunkBytes = envelopeBytes;
  const flush = () => {
    if (chunk.length === 0) return;
    frames.push({ op: "snapshotChunk", sessionId: options.chatId, snapshotId, messages: chunk });
    chunk = [];
    chunkBytes = envelopeBytes;
  };
  const selected = messages.length > MAX_MESSAGES_PER_SESSION
    ? messages.slice(-MAX_MESSAGES_PER_SESSION)
    : messages;
  for (const message of selected) {
    const prepared = prepareMessage(message, MAX_FRAME_BYTES - envelopeBytes - 64);
    if (chunk.length > 0 && chunkBytes + 1 + prepared.bytes > MAX_SNAPSHOT_FRAME_BYTES) flush();
    chunkBytes += (chunk.length > 0 ? 1 : 0) + prepared.bytes;
    chunk.push(prepared.message);
    if (chunkBytes >= MAX_SNAPSHOT_FRAME_BYTES) flush();
  }
  flush();
  frames.push({ op: "snapshotEnd", sessionId: options.chatId, snapshotId });
  return frames;
}

function liveState(view: ConversationView): LiveState | undefined {
  const value = view.docs["pi.live"];
  return value === undefined ? undefined : value as unknown as LiveState;
}

function liveTools(view: ConversationView): ToolSlot[] {
  const tools = liveState(view)?.tools;
  return Array.isArray(tools) ? tools.filter((tool) => typeof tool?.callId === "string" && typeof tool.name === "string") : [];
}

function currentPartial(view: ConversationView): WireMessage | null {
  const message = liveState(view)?.generation?.message;
  if (typeof message !== "object" || message === null) return null;
  return message as unknown as WireMessage;
}

function queueFromView(view: ConversationView): QueueItem[] {
  const items = asObject(view.docs["pi.inbox"]).items;
  if (!Array.isArray(items)) return [];
  return items.flatMap((raw, index) => {
    const item = asObject(raw);
    if (item.mode !== "steer" && item.mode !== "followUp") return [];
    if (typeof item.id !== "number") return [];
    return [{
      id: String(item.id),
      text: textOfContent(item.content),
      mode: item.mode as QueueMode,
      order: index,
      status: "queued" as const,
    }];
  });
}

function usageOf(view: ConversationView): Usage | undefined {
  const doc = asObject(view.docs["pi.usage"]);
  let total: Usage | undefined;
  for (const bucket of [asObject(doc.models), asObject(doc.tools)]) {
    for (const value of Object.values(bucket)) {
      const usage = normalizeUsage(value);
      total ??= { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: 0 };
      total.input = (total.input ?? 0) + (usage.input ?? 0);
      total.output = (total.output ?? 0) + (usage.output ?? 0);
      total.cacheRead = (total.cacheRead ?? 0) + (usage.cacheRead ?? 0);
      total.cacheWrite = (total.cacheWrite ?? 0) + (usage.cacheWrite ?? 0);
      total.cost = (total.cost ?? 0) + (usage.cost ?? 0);
    }
  }
  return total;
}

function contextPercentOf(view: ConversationView, contextWindow: number): number | undefined {
  for (let index = view.entries.length - 1; index >= 0; index -= 1) {
    const entry = view.entries[index]!;
    if (entry.kind !== "pi.assistant") continue;
    const message = asObject(entry.model?.[0]);
    const usage = asObject(message.usage);
    const input = typeof usage.input === "number" ? usage.input : 0;
    const cacheRead = typeof usage.cacheRead === "number" ? usage.cacheRead : 0;
    if (input + cacheRead > 0 && contextWindow > 0) {
      return Math.min(100, (input + cacheRead) / contextWindow * 100);
    }
    break;
  }
  return undefined;
}

function buildMeta(view: ConversationView, options: AdapterOptions, updatedAt: number): SessionMeta {
  const live = liveState(view);
  const status = live?.run ? "running" : "idle";
  const compacting = Array.isArray(live?.compactions) && live.compactions.length > 0;
  const usage = usageOf(view);
  const contextPercent = contextPercentOf(view, options.contextWindow);
  return {
    id: options.chatId,
    ...(options.title ? { name: options.title } : {}),
    cwd: options.root,
    model: options.modelName,
    models: [options.modelName],
    thinkingLevel: "off",
    thinkingLevels: [],
    status,
    controllable: true,
    capabilities: {
      prompt: true,
      steer: true,
      followUp: true,
      abort: true,
      compact: true,
      newSession: false,
      model: false,
      thinking: false,
    },
    ...(usage ? { usage } : {}),
    ...(contextPercent === undefined ? {} : { contextPercent }),
    compacting,
    pid: process.pid,
    parentId: null,
    updatedAt,
  };
}

function contentShape(message: WireMessage): string {
  const content = Array.isArray(message.content) ? message.content : [];
  return JSON.stringify(content.map((value) => {
    const block = asObject(value);
    if (block.type === "text") return { type: "text" };
    if (block.type === "thinking") return { type: "thinking", redacted: block.redacted };
    return block;
  }));
}

function partialFrames(options: AdapterOptions, previous: WireMessage, next: WireMessage): ExtensionFrame[] {
  if (contentShape(previous) !== contentShape(next)) return [partialFrame(options, next)];
  const previousContent = Array.isArray(previous.content) ? previous.content : [];
  const nextContent = Array.isArray(next.content) ? next.content : [];
  if (previousContent.length !== nextContent.length) return [partialFrame(options, next)];
  const frames: ExtensionFrame[] = [];
  for (let index = 0; index < nextContent.length; index += 1) {
    const before = asObject(previousContent[index]);
    const after = asObject(nextContent[index]);
    if (before.type === "text" && after.type === "text") {
      const oldText = typeof before.text === "string" ? before.text : "";
      const newText = typeof after.text === "string" ? after.text : "";
      if (!newText.startsWith(oldText)) return [partialFrame(options, next)];
      if (newText.length > oldText.length) {
        frames.push({
          op: "event", sessionId: options.chatId, t: "delta",
          contentIndex: index, kind: "text", delta: newText.slice(oldText.length),
        });
      }
    } else if (before.type === "thinking" && after.type === "thinking") {
      const oldText = typeof before.thinking === "string" ? before.thinking : "";
      const newText = typeof after.thinking === "string" ? after.thinking : "";
      if (!newText.startsWith(oldText)) return [partialFrame(options, next)];
      if (newText.length > oldText.length) {
        frames.push({
          op: "event", sessionId: options.chatId, t: "delta",
          contentIndex: index, kind: "thinking", delta: newText.slice(oldText.length),
        });
      }
    } else if (JSON.stringify(before) !== JSON.stringify(after)) {
      return [partialFrame(options, next)];
    }
  }
  return frames;
}

function partialFrame(options: AdapterOptions, message: WireMessage | null): ExtensionFrame {
  return { op: "event", sessionId: options.chatId, t: "partial", message };
}

function maxEntryId(view: ConversationView): number {
  let max = 0;
  for (const entry of view.entries) if (entry.id > max) max = entry.id;
  return max;
}

function emptySent(): SentState {
  return {
    lastEntryId: 0,
    partial: null,
    tools: new Map(),
    queueKey: "",
    metaKey: "",
    compactionFailureKey: "",
  };
}

export class ClassicAdapter {
  view: ConversationView | undefined;
  private readonly options: AdapterOptions;
  private writer: ((frame: ExtensionFrame) => Promise<void>) | undefined;
  private sent: SentState = emptySent();
  private chain: Promise<void> = Promise.resolve();
  private snapshotCounter = 0;

  constructor(options: AdapterOptions) {
    this.options = options;
  }

  setView(view: ConversationView): Promise<void> {
    this.view = view;
    return this.enqueue(() => this.emitDiff().catch(() => {}));
  }

  attach(writer: (frame: ExtensionFrame) => Promise<void>): Promise<void> {
    return this.enqueue(async () => {
      this.writer = writer;
      this.sent = emptySent();
      await this.emitSnapshot();
    });
  }

  detach(): void {
    this.writer = undefined;
  }

  writeFrame(frame: ExtensionFrame): Promise<void> {
    const writer = this.writer;
    return writer ? writer(frame) : Promise.reject(new Error("control socket is closed"));
  }

  private enqueue(operation: () => Promise<void>): Promise<void> {
    const run = this.chain.then(operation, operation);
    this.chain = run.catch(() => {});
    return run;
  }

  private async send(frame: ExtensionFrame): Promise<void> {
    const writer = this.writer;
    if (writer) await writer(frame);
  }

  private async emitSnapshot(): Promise<void> {
    const view = this.view;
    if (!view || !this.writer) return;
    const options = this.options;
    const meta = buildMeta(view, options, Date.now());
    const messages = view.entries.flatMap(wireMessagesForEntry);
    const snapshotId = String(++this.snapshotCounter);
    for (const frame of snapshotFrames(options, meta, messages, snapshotId)) await this.send(frame);

    const sent = emptySent();
    sent.lastEntryId = maxEntryId(view);
    sent.metaKey = JSON.stringify(buildMeta(view, options, 0));
    const failure = liveState(view)?.compactionFailure;
    sent.compactionFailureKey = failure === undefined ? "" : JSON.stringify(failure);

    const queue = queueFromView(view);
    sent.queueKey = JSON.stringify(queue);
    await this.send({ op: "queue", sessionId: options.chatId, queue });

    const partial = currentPartial(view);
    sent.partial = partial;
    if (partial) await this.send(partialFrame(options, partial));

    for (const slot of liveTools(view)) {
      const tool: ToolState = {
        toolCallId: slot.callId,
        toolName: slot.name,
        status: slot.status === "done" ? "done" : "running",
        ...(typeof slot.output === "string" && slot.output.length > 0 ? { partial: slot.output } : {}),
        startedAt: Date.now(),
      };
      sent.tools.set(tool.toolCallId, tool);
      await this.send({ op: "event", sessionId: options.chatId, t: "tool", tool });
    }
    this.sent = sent;
  }

  private async emitDiff(): Promise<void> {
    const view = this.view;
    if (!view || !this.writer) return;
    const options = this.options;
    const sent = this.sent;
    const newEntries = view.entries.filter((entry) => entry.id > sent.lastEntryId);
    const newMessages = newEntries.flatMap((entry) => wireMessagesForEntry(entry).map((message) => ({ entry, message })));
    const resultCallIds = new Set<string>();
    for (const { message } of newMessages) {
      const record = asObject(message);
      if (message.role === "toolResult" && typeof record.toolCallId === "string") resultCallIds.add(record.toolCallId);
    }
    const newAssistant = newMessages.some(({ message }) => message.role === "assistant");

    const previousPartial = sent.partial;
    const nextPartial = currentPartial(view);
    if (previousPartial && !nextPartial && newAssistant) {
      sent.partial = null;
    } else if (previousPartial && nextPartial) {
      for (const frame of partialFrames(options, previousPartial, nextPartial)) await this.send(frame);
      sent.partial = nextPartial;
    } else if (!previousPartial && nextPartial) {
      await this.send(partialFrame(options, nextPartial));
      sent.partial = nextPartial;
    } else if (previousPartial && !nextPartial) {
      await this.send(partialFrame(options, null));
      sent.partial = null;
    }

    const slots = liveTools(view);
    const liveIds = new Set(slots.map((slot) => slot.callId));
    for (const slot of slots) {
      if (resultCallIds.has(slot.callId)) continue;
      const previous = sent.tools.get(slot.callId);
      const next: ToolState = {
        toolCallId: slot.callId,
        toolName: slot.name,
        status: slot.status === "done" ? "done" : "running",
        startedAt: previous?.startedAt ?? Date.now(),
        ...(typeof slot.output === "string" && slot.output.length > 0 ? { partial: slot.output } : {}),
        ...(previous?.durationMs === undefined ? {} : { durationMs: previous.durationMs }),
      };
      if (JSON.stringify(previous) !== JSON.stringify(next)) {
        sent.tools.set(slot.callId, next);
        await this.send({ op: "event", sessionId: options.chatId, t: "tool", tool: next });
      }
    }
    for (const [toolCallId, previous] of [...sent.tools]) {
      if (liveIds.has(toolCallId) || resultCallIds.has(toolCallId)) continue;
      if (previous.status === "running") {
        await this.send({
          op: "event", sessionId: options.chatId, t: "tool",
          tool: { ...previous, status: "done" },
        });
      }
      sent.tools.delete(toolCallId);
    }

    for (const entry of newEntries) {
      for (const message of wireMessagesForEntry(entry)) {
        if (message.role === "toolResult") await this.emitToolResult(message, sent);
        await this.send({ op: "event", sessionId: options.chatId, t: "message", message });
      }
      if (entry.kind === "pi.compaction") {
        await this.send({ op: "event", sessionId: options.chatId, t: "notice", level: "info", text: "Session compacted" });
      }
    }
    const newest = maxEntryId(view);
    if (newest > sent.lastEntryId) sent.lastEntryId = newest;

    const queue = queueFromView(view);
    const queueKey = JSON.stringify(queue);
    if (queueKey !== sent.queueKey) {
      sent.queueKey = queueKey;
      await this.send({ op: "queue", sessionId: options.chatId, queue });
    }

    const metaKey = JSON.stringify(buildMeta(view, options, 0));
    if (metaKey !== sent.metaKey) {
      sent.metaKey = metaKey;
      await this.send({
        op: "event", sessionId: options.chatId, t: "meta",
        meta: buildMeta(view, options, Date.now()),
      });
    }

    const failure = liveState(view)?.compactionFailure;
    const failureKey = failure === undefined ? "" : JSON.stringify(failure);
    if (failureKey !== sent.compactionFailureKey) {
      sent.compactionFailureKey = failureKey;
      if (failure !== undefined) {
        await this.send({
          op: "event", sessionId: options.chatId, t: "notice",
          level: "error", text: `Compaction failed: ${failure.error}`,
        });
      }
    }
  }

  private async emitToolResult(message: WireMessage, sent: SentState): Promise<void> {
    const record = asObject(message);
    if (typeof record.toolCallId !== "string") return;
    const previous = sent.tools.get(record.toolCallId);
    const tool: ToolState = {
      toolCallId: record.toolCallId,
      toolName: typeof record.toolName === "string" ? record.toolName : previous?.toolName ?? "tool",
      status: record.isError === true ? "error" : "done",
      startedAt: previous?.startedAt ?? Date.now(),
      ...(typeof record.durationMs === "number" ? { durationMs: record.durationMs } : {}),
    };
    sent.tools.delete(record.toolCallId);
    await this.send({ op: "event", sessionId: this.options.chatId, t: "tool", tool });
  }
}
