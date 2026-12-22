import { createConnection, type Socket } from "node:net";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import {
  decodeFrameLine,
  defaultSocketPath,
  encodeExtensionFrame,
  type Command,
  type ExtensionFrame,
} from "./protocol.ts";
import { ExtensionCore, type PiContextLike, type PiLike } from "./extension-core.ts";
import { type AgentLifecycleKind, getGlobalAgentRegistry } from "./agents.ts";
import {
  type AgentSessionConstructorLike,
  forgetAgentSession,
  installAgentSessionCapture,
  lookupAgentSession,
  queueSourceFromSession,
} from "./queue.ts";
import { createTaskSource } from "./tasks.ts";

export interface PiWebchatExtensionOptions {
  /** pi's AgentSession class, supplied by the extension wrapper loaded through pi's module aliases. */
  AgentSession?: AgentSessionConstructorLike;
}

interface PiEventBusLike {
  on?(event: string, handler: (payload: unknown) => void): (() => void) | void;
}

const AGENT_LIFECYCLE_EVENTS: AgentLifecycleKind[] = [
  "subagents:created",
  "subagents:started",
  "subagents:completed",
  "subagents:failed",
  "subagents:compacted",
  "subagents:steered",
];

type PiEventHandler = (event: never, ctx: ExtensionContext) => void | Promise<void>;

function writeFrame(socket: Socket, frame: ExtensionFrame): Promise<void> {
  return new Promise((resolve, reject) => {
    if (socket.destroyed || !socket.writable) {
      reject(new Error("pi-webchat socket is closed"));
      return;
    }
    try {
      socket.write(encodeExtensionFrame(frame), (error?: Error | null) => error ? reject(error) : resolve());
    } catch (error) {
      reject(error);
    }
  });
}

function errorText(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

function closedConnection(error: unknown): boolean {
  const code = (error as NodeJS.ErrnoException | undefined)?.code;
  return code === "ENOENT"
    || code === "ECONNREFUSED"
    || code === "EPIPE"
    || code === "ECONNRESET"
    || code === "ECONNABORTED"
    || code === "ENOTCONN"
    || code === "ESHUTDOWN"
    || code === "ERR_STREAM_DESTROYED";
}

function socketPath(): string {
  return process.env.PI_WEBCHAT_SOCK ?? defaultSocketPath();
}

const INITIAL_BACKOFF_MS = 500;
const MAX_BACKOFF_MS = 10000;

export default function piWebchatExtension(pi: ExtensionAPI, options: PiWebchatExtensionOptions = {}): void {
  if (options.AgentSession) installAgentSessionCapture(options.AgentSession);
  let core: ExtensionCore | undefined;
  let socket: Socket | undefined;
  let generation = 0;
  let reconnectTimer: ReturnType<typeof setTimeout> | undefined;
  let sessionAlive = false;
  let notifiedFailure = false;
  let backoffMs = INITIAL_BACKOFF_MS;
  let lastCtx: ExtensionContext | undefined;
  let commandContext: { newSession?(): unknown | Promise<unknown> } | undefined;
  let unsubscribeAgents: (() => void)[] = [];
  const on = pi.on.bind(pi) as (name: string, handler: PiEventHandler) => void;
  const agentRegistry = getGlobalAgentRegistry();

  function clearAgentListeners(): void {
    for (const unsubscribe of unsubscribeAgents.splice(0)) unsubscribe();
  }

  function listenForAgents(ctx: ExtensionContext): void {
    clearAgentListeners();
    const events = (pi as unknown as { events?: PiEventBusLike }).events;
    if (!events?.on) return;
    const parentSessionId = ctx.sessionManager?.getSessionId?.();
    if (!parentSessionId) return;
    for (const kind of AGENT_LIFECYCLE_EVENTS) {
      const handler = (payload: unknown) => {
        if (core && core.meta.id === parentSessionId) {
          core.handleAgentEvent(kind, payload);
        } else {
          agentRegistry.recordLifecycle(parentSessionId, kind, payload);
        }
      };
      const unsubscribe = events.on(kind, handler);
      if (typeof unsubscribe === "function") unsubscribeAgents.push(unsubscribe);
    }
  }

  function clearReconnectTimer(): void {
    if (reconnectTimer) {
      clearTimeout(reconnectTimer);
      reconnectTimer = undefined;
    }
  }

  function scheduleReconnect(): void {
    if (!sessionAlive || reconnectTimer) return;
    reconnectTimer = setTimeout(() => {
      reconnectTimer = undefined;
      void connect();
    }, backoffMs);
    backoffMs = Math.min(backoffMs * 2, MAX_BACKOFF_MS);
  }

  async function connect(): Promise<void> {
    if (!sessionAlive || !lastCtx) return;
    const ctx = lastCtx;
    const current = ++generation;
    clearReconnectTimer();
    if (core) {
      core.stop();
      core = undefined;
    }
    if (socket) {
      socket.removeAllListeners();
      socket.destroy();
      socket = undefined;
    }
    const client = createConnection(socketPath());
    socket = client;
    client.setEncoding("utf8");
    let buffer = "";
    client.on("data", (chunk: string) => {
      buffer += chunk;
      let newline = buffer.indexOf("\n");
      while (newline >= 0) {
        const line = buffer.slice(0, newline);
        buffer = buffer.slice(newline + 1);
        try {
          const frame = decodeFrameLine(line);
          if (frame.op === "command" && core) {
            const { op: _op, ...command } = frame;
            void core.dispatch(command as Command);
          } else if (frame.op === "approval" && core && frame.sessionId === core.meta.id) {
            core.recordApproval(frame.record);
          }
        } catch {
          // Ignore malformed daemon frames without interrupting Pi.
        }
        newline = buffer.indexOf("\n");
      }
    });
    client.on("error", (error) => {
      if (current !== generation) return;
      if (!closedConnection(error) && !notifiedFailure) {
        notifiedFailure = true;
        ctx.ui?.notify(`pi-webchat: ${errorText(error)}`, "error");
      }
      if (socket === client) socket = undefined;
      if (core) {
        core.stop();
        core = undefined;
      }
      client.destroy();
      scheduleReconnect();
    });
    client.on("close", () => {
      if (current !== generation) return;
      socket = undefined;
      if (core) {
        core.stop();
        core = undefined;
      }
      scheduleReconnect();
    });
    const connected = await new Promise<boolean>((resolve) => {
      client.once("connect", () => resolve(true));
      client.once("error", () => resolve(false));
    });
    if (!connected || current !== generation || !sessionAlive) {
      client.destroy();
      return;
    }
    // Connected successfully: reset backoff, clear failure notification.
    backoffMs = INITIAL_BACKOFF_MS;
    notifiedFailure = false;
    const piLike = pi as unknown as PiLike;
    const contextLike = ctx as unknown as PiContextLike;
    const manager = ctx.sessionManager;
    const hasSessionFile = typeof manager?.getSessionFile === "function" ? Boolean(manager.getSessionFile()) : true;
    const taskSource = createTaskSource({
      cwd: ctx.cwd ?? manager?.getCwd?.(),
      sessionId: manager?.getSessionId?.(),
      hasSessionFile,
    });
    const sessionId = manager?.getSessionId?.();
    const queueSource = queueSourceFromSession(sessionId ? lookupAgentSession(sessionId) : undefined);
    core = new ExtensionCore(piLike, contextLike, (frame) => writeFrame(client, frame), {
      commandContextProvider: () => commandContext,
      taskSource,
      queueSource,
    });
    core.start();
  }

  on("session_start", async (_event, ctx) => {
    lastCtx = ctx;
    sessionAlive = true;
    listenForAgents(ctx);
    try {
      await connect();
    } catch (error) {
      if (!closedConnection(error) && !notifiedFailure) {
        notifiedFailure = true;
        ctx.ui?.notify(`pi-webchat: ${errorText(error)}`, "error");
      }
      scheduleReconnect();
    }
  });

  // Register /webchat slash command to capture a command-capable context
  // for newSession(), which is only available on ExtensionCommandContext.
  pi.registerCommand("webchat", {
    description: "Enable new-session support from the webchat daemon",
    handler: async (_args, ctx) => {
      commandContext = ctx;
      // Refresh meta if core is connected so the daemon sees current state.
      if (core) {
        core.handleEvent("session_info_changed", { name: ctx.sessionManager?.getSessionName?.() }, ctx as unknown as PiContextLike);
      }
    },
  });

  const forward = (name: string): PiEventHandler => (event, ctx) => {
    core?.handleEvent(name, event, ctx as unknown as PiContextLike);
  };

  for (const name of [
    "message_start",
    "message_update",
    "message_end",
    "tool_execution_start",
    "tool_execution_update",
    "tool_execution_end",
    "agent_start",
    "agent_settled",
    "ui_prompt_start",
    "ui_prompt_end",
    "model_select",
    "thinking_level_select",
    "session_info_changed",
    "session_compact",
    "session_compact_failed",
  ]) on(name, forward(name));

  on("session_shutdown", async (event, ctx) => {
    sessionAlive = false;
    clearAgentListeners();
    clearReconnectTimer();
    generation += 1;
    const sessionId = ctx.sessionManager?.getSessionId?.();
    if (sessionId) forgetAgentSession(sessionId);
    const currentCore = core;
    currentCore?.handleEvent("session_shutdown", event, ctx as unknown as PiContextLike);
    currentCore?.stop();
    if (currentCore) await currentCore.whenIdle();
    if (socket) {
      socket.removeAllListeners();
      socket.end();
      socket = undefined;
    }
    core = undefined;
    commandContext = undefined;
    lastCtx = undefined;
  });
}
