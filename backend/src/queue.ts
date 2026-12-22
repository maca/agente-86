export interface QueueState {
  steering: readonly string[];
  followUp: readonly string[];
}

export interface QueueClearResult {
  steering: string[];
  followUp: string[];
}

/** Public AgentSession queue surface installed pi exposes to RPC and the TUI. */
export interface AgentSessionLike {
  sessionId?: unknown;
  bindExtensions?(...args: unknown[]): unknown;
  subscribe?(listener: (event: unknown) => void): unknown;
  getSteeringMessages?(): readonly string[];
  getFollowUpMessages?(): readonly string[];
  clearQueue?(): QueueClearResult;
}

export interface QueueSource {
  read(): QueueState;
  clear(): QueueClearResult;
  subscribe(listener: (state: QueueState) => void): () => void;
}

export interface AgentSessionConstructorLike {
  prototype?: AgentSessionLike & Record<PropertyKey, unknown>;
}

const REGISTRY_KEY = Symbol.for("pi-webchat:agent-sessions");
const PATCHED_KEY = Symbol.for("pi-webchat:agent-session-capture");

function registry(): Map<string, AgentSessionLike> {
  const holder = globalThis as Record<symbol, unknown>;
  const existing = holder[REGISTRY_KEY];
  if (existing instanceof Map) return existing as Map<string, AgentSessionLike>;
  const map = new Map<string, AgentSessionLike>();
  holder[REGISTRY_KEY] = map;
  return map;
}

function asRecord(value: unknown): Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};
}

function asStrings(value: unknown): string[] {
  return Array.isArray(value) ? value.filter((item): item is string => typeof item === "string") : [];
}

function sessionKey(session: AgentSessionLike): string | undefined {
  try {
    if (typeof session.sessionId === "string" && session.sessionId) return session.sessionId;
  } catch {
    // A stale or partially constructed session can throw from its getter.
  }
  return undefined;
}

/**
 * Capture live AgentSession instances without changing pi: extension handlers
 * receive no session object, but bindExtensions/subscribe run on every session.
 */
export function installAgentSessionCapture(AgentSessionClass: AgentSessionConstructorLike): void {
  const proto = AgentSessionClass?.prototype;
  if (!proto || proto[PATCHED_KEY]) return;
  const bind = proto.bindExtensions;
  const subscribe = proto.subscribe;
  if (typeof bind !== "function" || typeof subscribe !== "function") return;

  const register = function (this: AgentSessionLike): void {
    const id = sessionKey(this);
    if (id) registry().set(id, this);
  };

  const wrappedBind = function (this: AgentSessionLike, ...args: unknown[]): unknown {
    register.call(this);
    return bind.apply(this, args);
  };
  const wrappedSubscribe = function (this: AgentSessionLike, ...args: unknown[]): unknown {
    register.call(this);
    return subscribe.apply(this, args);
  };

  Object.defineProperties(proto, {
    bindExtensions: { value: wrappedBind, configurable: true, writable: true },
    subscribe: { value: wrappedSubscribe, configurable: true, writable: true },
  });
  Object.defineProperty(proto, PATCHED_KEY, { value: true, enumerable: false });
}

export function lookupAgentSession(sessionId: string): AgentSessionLike | undefined {
  return registry().get(sessionId);
}

export function forgetAgentSession(sessionId: string, session?: AgentSessionLike): void {
  const entries = registry();
  if (!session || entries.get(sessionId) === session) entries.delete(sessionId);
}

export function resetAgentSessions(): void {
  registry().clear();
}

export function queueSourceFromSession(session: AgentSessionLike | undefined): QueueSource | undefined {
  if (!session) return undefined;
  const { getSteeringMessages, getFollowUpMessages, clearQueue, subscribe } = session;
  if (
    typeof getSteeringMessages !== "function"
    || typeof getFollowUpMessages !== "function"
    || typeof clearQueue !== "function"
    || typeof subscribe !== "function"
  ) {
    return undefined;
  }

  const read = (): QueueState => {
    try {
      return {
        steering: asStrings(getSteeringMessages.call(session)),
        followUp: asStrings(getFollowUpMessages.call(session)),
      };
    } catch {
      return { steering: [], followUp: [] };
    }
  };

  return {
    read,
    clear: () => {
      const result = clearQueue.call(session);
      return {
        steering: asStrings(result?.steering),
        followUp: asStrings(result?.followUp),
      };
    },
    subscribe: (listener) => {
      const unsubscribe = subscribe.call(session, (value) => {
        const event = asRecord(value);
        if (event.type !== "queue_update") return;
        listener({
          steering: asStrings(event.steering),
          followUp: asStrings(event.followUp),
        });
      });
      return typeof unsubscribe === "function" ? unsubscribe as () => void : () => {};
    },
  };
}
