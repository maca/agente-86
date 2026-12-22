import type { AgentRecord, AgentStatus, Linkage } from "./protocol.ts";

export type AgentLifecycleKind =
  | "subagents:created"
  | "subagents:started"
  | "subagents:completed"
  | "subagents:failed"
  | "subagents:compacted"
  | "subagents:steered";

const REGISTRY_KEY = Symbol.for("pi-webchat:agent-registry");
const NAME_SUFFIX = /#([0-9a-fA-F]{8})$/;

interface LifecyclePayload {
  id?: unknown;
  type?: unknown;
  description?: unknown;
  status?: unknown;
  durationMs?: unknown;
  error?: unknown;
}

function asRecord(value: unknown): Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};
}

function payloadOf(value: unknown): LifecyclePayload {
  const input = asRecord(value);
  return {
    id: input.id,
    type: input.type,
    description: input.description,
    status: input.status,
    durationMs: input.durationMs,
    error: input.error,
  };
}

function optionalString(value: unknown): string | undefined {
  return typeof value === "string" ? value : undefined;
}

function mapStatus(value: unknown, kind: AgentLifecycleKind): AgentStatus {
  if (kind === "subagents:started") return "running";
  if (kind === "subagents:completed") {
    return typeof value === "string" && value === "completed" ? "completed" : "completed";
  }
  if (kind === "subagents:failed") {
    if (value === "aborted") return "aborted";
    if (value === "stopped") return "stopped";
    return "failed";
  }
  return "running";
}

function isFinalStatus(status: AgentStatus | undefined): boolean {
  return status === "completed" || status === "failed" || status === "aborted" || status === "stopped" || status === "ended";
}

/** Name suffix pi-subagents puts on child session names: `<base>#<agentId.slice(0, 8)>`. */
export function agentNamePrefix(sessionName: string | undefined): string | undefined {
  if (!sessionName) return undefined;
  const match = sessionName.match(NAME_SUFFIX);
  return match?.[1]?.toLowerCase();
}

/**
 * Process-global registry shared by the root extension and every child session.
 * Each pi-subagents child activates its own extension loader, so a module-local
 * map in one loader cannot be seen by the others.
 */
export class AgentRegistry {
  private entries: AgentRecord[] = [];
  private orderCounter = 0;

  all(): AgentRecord[] {
    return this.entries.map((entry) => ({ ...entry }));
  }

  forParent(parentSessionId: string): AgentRecord[] {
    return this.entries
      .filter((entry) => entry.parentSessionId === parentSessionId)
      .map((entry) => ({ ...entry }))
      .sort((left, right) => (left.order ?? 0) - (right.order ?? 0));
  }

  private find(parentSessionId: string, id: string): AgentRecord | undefined {
    return this.entries.find((entry) => entry.parentSessionId === parentSessionId && entry.id === id);
  }

  private nextOrder(): number {
    this.orderCounter += 1;
    return this.orderCounter;
  }

  recordLifecycle(
    parentSessionId: string,
    kind: AgentLifecycleKind,
    value: unknown,
    now = Date.now(),
  ): AgentRecord | undefined {
    const payload = payloadOf(value);
    const id = optionalString(payload.id);
    if (!id) return undefined;
    let record = this.find(parentSessionId, id);
    if (!record) {
      record = {
        id,
        parentSessionId,
        depth: 1,
        order: this.nextOrder(),
        createdAt: now,
        updatedAt: now,
      };
      this.entries.push(record);
    }
    record.type = optionalString(payload.type) ?? record.type;
    record.description = optionalString(payload.description) ?? record.description;
    record.updatedAt = now;

    switch (kind) {
      case "subagents:created":
        record.status ??= "queued";
        record.createdAt ??= now;
        break;
      case "subagents:started":
        record.status = "running";
        record.startedAt = now;
        record.createdAt ??= now;
        record.completedAt = undefined;
        break;
      case "subagents:completed":
      case "subagents:failed": {
        const status = mapStatus(payload.status, kind);
        record.status = status;
        const duration = typeof payload.durationMs === "number" && Number.isFinite(payload.durationMs) && payload.durationMs >= 0
          ? payload.durationMs
          : undefined;
        record.completedAt = now;
        record.startedAt ??= duration !== undefined ? now - duration : now;
        record.createdAt ??= record.startedAt;
        break;
      }
      case "subagents:compacted":
      case "subagents:steered":
        if (!record.status || isFinalStatus(record.status)) record.status ??= "running";
        break;
    }
    return { ...record };
  }

  /** Agent records whose id prefix matches `prefix` (lowercase hex, 8 chars). */
  matchPrefix(prefix: string, excludeParentSessionId?: string): AgentRecord[] {
    const normalized = prefix.toLowerCase();
    return this.entries
      .filter((entry) => entry.id.toLowerCase().startsWith(normalized))
      .filter((entry) => entry.parentSessionId !== excludeParentSessionId)
      .map((entry) => ({ ...entry }));
  }

  /**
   * Resolve a child session name to its agent record. Only a unique match is
   * accepted: two roots spawning agents with the same eight-character prefix
   * must not be guessed between.
   */
  linkByName(sessionName: string | undefined, selfSessionId?: string): { record: AgentRecord; linkage: Linkage } | undefined {
    const prefix = agentNamePrefix(sessionName);
    if (!prefix) return undefined;
    const matches = this.matchPrefix(prefix, selfSessionId);
    if (matches.length !== 1) return undefined;
    return { record: matches[0], linkage: "inferred" };
  }

  clearParent(parentSessionId: string): void {
    this.entries = this.entries.filter((entry) => entry.parentSessionId !== parentSessionId);
  }

  reset(): void {
    this.entries = [];
    this.orderCounter = 0;
  }
}

export function createAgentRegistry(): AgentRegistry {
  return new AgentRegistry();
}

export function getGlobalAgentRegistry(): AgentRegistry {
  const holder = globalThis as Record<symbol, unknown>;
  const existing = holder[REGISTRY_KEY];
  if (existing instanceof AgentRegistry) return existing;
  const registry = new AgentRegistry();
  holder[REGISTRY_KEY] = registry;
  return registry;
}

export function resetGlobalAgentRegistry(): AgentRegistry {
  const registry = getGlobalAgentRegistry();
  registry.reset();
  return registry;
}
