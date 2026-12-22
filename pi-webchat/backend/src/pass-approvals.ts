// Browser approvals for pass-sandbox, relayed from the gate's management socket.
//
// The daemon subscribes (`weblisten`) to each configured scope and forwards
// pending prompts to browsers; a browser decision becomes one `webdecide`.
// Nothing here can read a secret, start a process, or reach a scope that is not
// in the daemon's own configuration: the browser picks among prompts the gate
// announced, and a cold cache only ever yields an SSH command for the user.

import { createConnection, type Socket } from "node:net";
import { createHash } from "node:crypto";
import { realpath, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { sshUnlockCommand, validEntry } from "./unlock-command.ts";

export const UNLOCK_TTL_SECONDS = 900;
const MAX_GATE_FRAME = 1024 * 1024;
const MAX_PROMPT_TEXT = 16 * 1024;
const MAX_PARAMS = 16;
const DECIDE_TIMEOUT_MS = 10_000;
const PROMPT_ID = /^[0-9a-f]{32}$/;
const SCOPE_KEY = /^[0-9a-f]{12}$/;
const SCOPE_SALT = /^[A-Za-z0-9._-]*$/;
const ANSI_SGR = /\x1b\[[0-9;]*m/g;
const ORPHAN_SGR = /\[[0-9;]*m/g;
const PARAM_LABELS = new Set(["command", "action", "because", "from", "prog", "running", "in"]);
const PIDS = /^[0-9]{1,10}(,[0-9]{1,10}){0,63}$/;

export type ApprovalKind = "approval" | "cold";
export type Decision = "allow" | "deny";
export type Outcome = "allowed" | "denied" | "dismissed" | "expired" | "unlocked" | "withdrawn";

export interface ApprovalParam {
  label: string;
  value: string;
}

export interface Approval {
  id: string;
  kind: ApprovalKind;
  scope: string;
  dir: string;
  entry: string;
  params: ApprovalParam[];
  expiresAt: number;
  /** When this daemon first saw the prompt. */
  createdAt: number;
  /** The requesting command's process and its ancestors, nearest first, as the gate read them from the kernel. */
  pids: number[];
  command?: string;
}

/** A prompt that has just left the gate, and why. Not kept: it is handed on once. */
export interface Resolution {
  approval: Approval;
  outcome: Outcome;
}

export interface PassScope {
  dir: string;
  key: string;
}

export interface PassApprovalOptions {
  scopes: PassScope[];
  sshHost: string;
  salt?: string;
  gateSock?: string;
  retryMinMs?: number;
  retryMaxMs?: number;
}

export interface GateRequest {
  op: string;
  args?: string[];
}

export interface GateResponse {
  ok: boolean;
  error?: string;
  fields?: Record<string, string>;
}

export class ApprovalError extends Error {
  readonly status: number;
  constructor(status: number, message: string) {
    super(message);
    this.name = "ApprovalError";
    this.status = status;
  }
}

export function defaultGateSocket(): string {
  return join(homedir(), ".pass-sandbox", "gate.sock");
}

/** The key pass-sandbox derives for a launch directory: sha256(dir NUL salt), 12 hex. */
export function scopeKey(canonicalDir: string, salt = ""): string {
  return createHash("sha256").update(`${canonicalDir}\0${salt}`).digest("hex").slice(0, 12);
}

export async function resolvePassScopes(dirs: string[], salt = ""): Promise<PassScope[]> {
  if (!SCOPE_SALT.test(salt)) throw new Error("invalid pass-sandbox scope salt");
  const scopes = new Map<string, PassScope>();
  for (const dir of dirs) {
    if (!dir.startsWith("/") || /[\0\r\n]/.test(dir)) throw new Error(`pass scope must be an absolute path: ${dir}`);
    const canonical = await realpath(dir);
    if (!(await stat(canonical)).isDirectory()) throw new Error(`pass scope is not a directory: ${dir}`);
    const key = scopeKey(canonical, salt);
    scopes.set(key, { dir: canonical, key });
  }
  return [...scopes.values()];
}

function frame(payload: Buffer): Buffer {
  const header = Buffer.alloc(4);
  header.writeUInt32BE(payload.length);
  return Buffer.concat([header, payload]);
}

export function encodeGateRequest(request: GateRequest): Buffer {
  return Buffer.concat([frame(Buffer.from(JSON.stringify(request))), frame(Buffer.alloc(0))]);
}

export function encodeGateResponse(response: GateResponse): Buffer {
  return Buffer.concat([frame(Buffer.from(JSON.stringify(response))), frame(Buffer.alloc(0)), frame(Buffer.alloc(0))]);
}

/** Splits the gate's length-prefixed stream into responses (header, body, stderr). */
export class GateResponseReader {
  private buffer = Buffer.alloc(0);
  private frames: Buffer[] = [];

  push(chunk: Buffer): GateResponse[] {
    this.buffer = this.buffer.length ? Buffer.concat([this.buffer, chunk]) : chunk;
    const responses: GateResponse[] = [];
    while (this.buffer.length >= 4) {
      const size = this.buffer.readUInt32BE(0);
      if (size > MAX_GATE_FRAME) throw new Error("gate frame too large");
      if (this.buffer.length < 4 + size) break;
      this.frames.push(this.buffer.subarray(4, 4 + size));
      this.buffer = this.buffer.subarray(4 + size);
      if (this.frames.length === 3) {
        responses.push(decodeGateHeader(this.frames[0]));
        this.frames = [];
      }
    }
    return responses;
  }
}

function decodeGateHeader(payload: Buffer): GateResponse {
  const value: unknown = JSON.parse(payload.toString("utf8"));
  if (value === null || typeof value !== "object" || Array.isArray(value)) throw new Error("gate response is not an object");
  const input = value as Record<string, unknown>;
  const fields: Record<string, string> = {};
  if (input.fields !== undefined && input.fields !== null) {
    if (typeof input.fields !== "object" || Array.isArray(input.fields)) throw new Error("gate fields are not an object");
    for (const [key, item] of Object.entries(input.fields)) if (typeof item === "string") fields[key] = item;
  }
  return {
    ok: input.ok === true,
    ...(typeof input.error === "string" ? { error: input.error } : {}),
    fields,
  };
}

type GateEvent =
  | { event: "prompt"; approval: Approval }
  | { event: "resolved"; id: string; result: string };

function stripAnsi(value: string): string {
  return value.replace(ANSI_SGR, "").replace(ORPHAN_SGR, "");
}

function boundedText(value: string): string {
  const plain = stripAnsi(stripAnsi(value).replace(/[\u0000-\u0008\u000b-\u001f\u007f]/g, ""));
  return plain.length > MAX_PROMPT_TEXT ? plain.slice(0, MAX_PROMPT_TEXT) : plain;
}

function decodeParams(raw: string | undefined): ApprovalParam[] | undefined {
  if (raw === undefined) return undefined;
  let value: unknown;
  try {
    value = JSON.parse(raw);
  } catch {
    return undefined;
  }
  if (!Array.isArray(value) || value.length === 0 || value.length > MAX_PARAMS) return undefined;
  const params: ApprovalParam[] = [];
  for (const item of value) {
    if (item === null || typeof item !== "object" || Array.isArray(item)) return undefined;
    if (Object.keys(item).some((key) => key !== "label" && key !== "value")) return undefined;
    const { label, value: text } = item as Record<string, unknown>;
    if (typeof label !== "string" || !PARAM_LABELS.has(label)) return undefined;
    if (typeof text !== "string") return undefined;
    const clean = boundedText(text);
    if (clean === "") return undefined;
    params.push({ label, value: clean });
  }
  return params;
}

/** A malformed chain only costs the link to a session, not the prompt. */
function decodePids(raw: string | undefined): number[] {
  if (raw === undefined || !PIDS.test(raw)) return [];
  return raw.split(",").map(Number).filter((pid) => Number.isSafeInteger(pid) && pid > 1);
}

function outcomeOf(kind: ApprovalKind, result: string): Outcome {
  if (result === "allow") return "allowed";
  if (result === "deny") return kind === "cold" ? "dismissed" : "denied";
  if (result === "expired") return "expired";
  if (result === "unlocked" && kind === "cold") return "unlocked";
  return "withdrawn";
}

/** Validates one gate event against the scope it was subscribed for; undefined drops it. */
export function decodeGateEvent(fields: Record<string, string>, scope: PassScope, sshHost: string, salt = ""): GateEvent | undefined {
  const { event, id, kind, entry } = fields;
  if (!id || !PROMPT_ID.test(id)) return undefined;
  if (fields.scope !== scope.key || fields.dir !== scope.dir) return undefined;
  if (event === "resolved") return { event, id, result: fields.result ?? "" };
  if (event !== "prompt") return undefined;
  if (kind !== "approval" && kind !== "cold") return undefined;
  if (entry === undefined || (entry !== "" && !validEntry(entry))) return undefined;
  if (kind === "cold" && entry === "") return undefined;
  const expires = fields.expires;
  if (!expires || !/^[0-9]{1,12}$/.test(expires)) return undefined;
  const params = decodeParams(fields.params);
  if (!params) return undefined;
  const approval: Approval = {
    id,
    kind,
    scope: scope.key,
    dir: scope.dir,
    entry,
    params,
    expiresAt: Number(expires) * 1000,
    createdAt: Date.now(),
    pids: decodePids(fields.pids),
  };
  if (kind === "cold") {
    try {
      approval.command = sshUnlockCommand({ host: sshHost, directory: scope.dir, entry, ttlSeconds: UNLOCK_TTL_SECONDS, scopeSalt: salt });
    } catch {
      return undefined;
    }
  }
  return { event, approval };
}

/** Sends one request to the gate and returns its single response. */
export function gateCall(sockPath: string, request: GateRequest, timeoutMs = DECIDE_TIMEOUT_MS): Promise<GateResponse> {
  return new Promise((resolveCall, rejectCall) => {
    const socket = createConnection(sockPath);
    const reader = new GateResponseReader();
    let settled = false;
    const finish = (error: Error | undefined, response?: GateResponse) => {
      if (settled) return;
      settled = true;
      socket.destroy();
      if (error) rejectCall(error);
      else resolveCall(response!);
    };
    socket.setTimeout(timeoutMs, () => finish(new Error("gate did not answer")));
    socket.once("connect", () => socket.write(encodeGateRequest(request)));
    socket.on("data", (chunk: Buffer) => {
      try {
        const [response] = reader.push(chunk);
        if (response) finish(undefined, response);
      } catch (error) {
        finish(error instanceof Error ? error : new Error("bad gate response"));
      }
    });
    socket.once("error", (error) => finish(error));
    socket.once("close", () => finish(new Error("gate closed the connection")));
  });
}

export class PassApprovals {
  private readonly scopes: Map<string, PassScope>;
  private readonly sshHost: string;
  private readonly salt: string;
  private readonly gateSock: string;
  private readonly retryMinMs: number;
  private readonly retryMaxMs: number;
  private readonly prompts = new Map<string, Approval>();
  private readonly deciding = new Set<string>();
  private readonly sockets = new Map<string, Socket>();
  private readonly timers = new Map<string, ReturnType<typeof setTimeout>>();
  private readonly listeners = new Set<(approvals: Approval[], resolved: Resolution[]) => void>();
  private closed = false;
  private active = false;

  constructor(options: PassApprovalOptions) {
    if (options.scopes.length === 0) throw new Error("no pass scopes configured");
    // Validates the host once at startup rather than at the first cold prompt.
    const salt = options.salt ?? "";
    sshUnlockCommand({ host: options.sshHost, directory: "/", entry: "probe", ttlSeconds: UNLOCK_TTL_SECONDS, scopeSalt: salt });
    for (const scope of options.scopes) {
      if (!SCOPE_KEY.test(scope.key) || scopeKey(scope.dir, salt) !== scope.key) throw new Error(`scope key does not match ${scope.dir}`);
    }
    this.scopes = new Map(options.scopes.map((scope) => [scope.key, scope]));
    this.sshHost = options.sshHost;
    this.salt = salt;
    this.gateSock = options.gateSock ?? defaultGateSocket();
    this.retryMinMs = options.retryMinMs ?? 1000;
    this.retryMaxMs = options.retryMaxMs ?? 30_000;
  }

  /** Holds gate subscriptions only while at least one browser can answer. */
  start(): void {
    if (this.closed || this.active) return;
    this.active = true;
    for (const scope of this.scopes.values()) this.subscribe(scope, this.retryMinMs);
  }

  /** Releases the gate so pending prompts fall back to the dialog/pinentry. */
  stop(): void {
    this.active = false;
    for (const timer of this.timers.values()) clearTimeout(timer);
    this.timers.clear();
    const sockets = [...this.sockets.values()];
    this.sockets.clear();
    for (const socket of sockets) {
      socket.removeAllListeners();
      socket.destroy();
    }
    const resolved: Resolution[] = [];
    for (const [key, approval] of this.prompts) {
      this.prompts.delete(key);
      resolved.push({ approval, outcome: "withdrawn" });
    }
    if (resolved.length > 0) this.emit(resolved);
  }

  /** Called with the pending prompts after every change, and with any prompt that change resolved. */
  onChange(listener: (approvals: Approval[], resolved: Resolution[]) => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  list(): Approval[] {
    return [...this.prompts.values()].sort((a, b) => a.expiresAt - b.expiresAt || a.id.localeCompare(b.id));
  }

  async decide(scope: unknown, id: unknown, decision: unknown): Promise<void> {
    if (typeof scope !== "string" || !this.scopes.has(scope)) throw new ApprovalError(404, "unknown scope");
    if (typeof id !== "string" || !PROMPT_ID.test(id)) throw new ApprovalError(400, "invalid prompt id");
    if (decision !== "allow" && decision !== "deny") throw new ApprovalError(400, "decision must be allow or deny");
    const key = promptKey(scope, id);
    const prompt = this.prompts.get(key);
    if (!prompt || this.deciding.has(key)) throw new ApprovalError(409, "prompt is gone or already decided");
    if (prompt.kind === "cold" && decision === "allow") throw new ApprovalError(400, "a cold-cache notice cannot be approved");
    this.deciding.add(key);
    try {
      const response = await gateCall(this.gateSock, { op: "webdecide", args: [scope, id, decision] });
      if (!response.ok) {
        this.remove(key, "withdrawn");
        throw new ApprovalError(409, response.error ?? "gate refused the decision");
      }
      this.remove(key, outcomeOf(prompt.kind, decision));
    } catch (error) {
      if (error instanceof ApprovalError) throw error;
      throw new ApprovalError(502, "gate is unreachable");
    } finally {
      this.deciding.delete(key);
    }
  }

  close(): void {
    this.closed = true;
    this.active = false;
    for (const timer of this.timers.values()) clearTimeout(timer);
    this.timers.clear();
    for (const socket of this.sockets.values()) {
      socket.removeAllListeners();
      socket.destroy();
    }
    this.sockets.clear();
    this.prompts.clear();
    this.listeners.clear();
  }

  private emit(resolved: Resolution[] = []): void {
    const approvals = this.list();
    for (const listener of this.listeners) listener(approvals, resolved);
  }

  private remove(key: string, outcome: Outcome): void {
    const approval = this.prompts.get(key);
    if (approval && this.prompts.delete(key)) this.emit([{ approval, outcome }]);
  }

  /** A lost subscription is not an outcome: the gate replays whatever is still pending. */
  private dropScope(scope: PassScope): void {
    let changed = false;
    for (const [key, prompt] of this.prompts) {
      if (prompt.scope === scope.key) changed = this.prompts.delete(key) || changed;
    }
    if (changed) this.emit();
  }

  private subscribe(scope: PassScope, delayMs: number): void {
    if (this.closed || !this.active) return;
    const socket = createConnection(this.gateSock);
    const reader = new GateResponseReader();
    const startedAt = Date.now();
    let healthy = false;
    this.sockets.set(scope.key, socket);
    socket.once("connect", () => socket.write(encodeGateRequest({ op: "weblisten", args: [scope.key] })));
    socket.on("data", (chunk: Buffer) => {
      let responses: GateResponse[];
      try {
        responses = reader.push(chunk);
      } catch {
        console.error(`pi-webchat: malformed gate stream for scope ${scope.key}`);
        socket.destroy();
        return;
      }
      for (const response of responses) {
        if (!response.ok) {
          console.error(`pi-webchat: gate refused weblisten for scope ${scope.key}: ${response.error ?? "unknown error"}`);
          socket.destroy();
          return;
        }
        healthy = true;
        this.apply(scope, response.fields ?? {});
      }
    });
    socket.on("error", () => socket.destroy());
    socket.once("close", () => {
      if (this.sockets.get(scope.key) !== socket) return;
      this.sockets.delete(scope.key);
      this.dropScope(scope);
      if (this.closed || !this.active) return;
      const lived = healthy || Date.now() - startedAt > this.retryMaxMs;
      const next = lived ? this.retryMinMs : Math.min(delayMs * 2, this.retryMaxMs);
      const timer = setTimeout(() => {
        this.timers.delete(scope.key);
        this.subscribe(scope, next);
      }, lived ? this.retryMinMs : delayMs);
      timer.unref();
      this.timers.set(scope.key, timer);
    });
  }

  private apply(scope: PassScope, fields: Record<string, string>): void {
    const event = decodeGateEvent(fields, scope, this.sshHost, this.salt);
    if (!event) {
      console.error(`pi-webchat: ignoring an invalid gate event for scope ${scope.key}`);
      return;
    }
    const key = promptKey(scope.key, event.event === "resolved" ? event.id : event.approval.id);
    if (event.event === "resolved") {
      const prompt = this.prompts.get(key);
      if (prompt) this.remove(key, outcomeOf(prompt.kind, event.result));
      return;
    }
    const createdAt = this.prompts.get(key)?.createdAt ?? event.approval.createdAt;
    this.prompts.set(key, { ...event.approval, createdAt });
    this.emit();
  }
}

export function promptKey(scope: string, id: string): string {
  return `${scope}:${id}`;
}
