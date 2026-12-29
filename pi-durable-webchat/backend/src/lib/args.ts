import { homedir } from "node:os";
import { isAbsolute } from "node:path";

export class ArgsError extends Error {
  override name = "ArgsError";
}

export interface DaemonArgs {
  name: string;
  listenSocket?: string;
  host?: "127.0.0.1";
  port?: number;
  state: string;
  directory: string;
  prompt: string;
  model: string;
  embeddingModel: string;
  llmBaseUrl: string;
  llmKeyFile: string;
  passwordFile: string;
  readOnly: string[];
  checkout: string;
  launcher: string;
  staticDir: string;
  searxngUrl: string;
  chatEnvFile: string;
}

export interface WorkerArgs {
  root: string;
  state: string;
  scratch: string;
  sockDir: string;
}

const daemonFlags = new Set([
  "--name", "--listen-socket", "--host", "--port", "--state", "--directory", "--prompt",
  "--model", "--embedding-model", "--llm-base-url", "--llm-key-file",
  "--password-file", "--read-only", "--checkout",
  "--launcher", "--static-dir", "--searxng-url", "--chat-env-file",
]);
const workerFlags = new Set(["--root", "--state", "--scratch", "--sock-dir"]);

function parse(argv: readonly string[], allowed: ReadonlySet<string>, repeatable = "", optional: ReadonlySet<string> = new Set()): Map<string, string[]> {
  const values = new Map<string, string[]>();
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i]!;
    if (!allowed.has(flag)) throw new ArgsError(`unknown argument: ${flag}`);
    if (flag !== repeatable && values.has(flag)) throw new ArgsError(`duplicate argument: ${flag}`);
    const value = argv[i + 1];
    if (value === undefined || value.startsWith("--")) throw new ArgsError(`missing value for ${flag}`);
    values.set(flag, [...(values.get(flag) ?? []), value]);
    i += 1;
  }
  for (const flag of allowed) {
    if (flag !== repeatable && !optional.has(flag) && !values.has(flag)) throw new ArgsError(`missing required argument: ${flag}`);
  }
  return values;
}

function one(values: ReadonlyMap<string, string[]>, flag: string): string {
  return values.get(flag)![0]!;
}

function absolute(value: string, flag: string): string {
  if (!isAbsolute(value) || value.includes("\0")) throw new ArgsError(`${flag} requires an absolute path without NUL bytes`);
  return value;
}

function requiredPath(value: string, flag: string): string {
  const path = absolute(value, flag);
  if (path === "/" || path === homedir()) throw new ArgsError(`${flag} must not name root or the home directory`);
  return path;
}

function httpUrl(value: string, flag: string): string {
  let url: URL;
  try { url = new URL(value); } catch { throw new ArgsError(`${flag} must be a valid URL`); }
  if (url.protocol !== "http:" && url.protocol !== "https:") throw new ArgsError(`${flag} must use HTTP(S)`);
  if (url.username || url.password) throw new ArgsError(`${flag} must not contain credentials`);
  return value;
}

export function parseDaemonArgs(argv: readonly string[]): DaemonArgs {
  const values = parse(argv, daemonFlags, "--read-only", new Set(["--listen-socket", "--host", "--port"]));
  const name = one(values, "--name");
  if (!/^[A-Za-z0-9][A-Za-z0-9_-]{0,62}$/.test(name)) throw new ArgsError("--name must be 1-63 safe instance characters");
  const listenSocketValue = values.get("--listen-socket")?.[0];
  const hostValue = values.get("--host")?.[0];
  const portValue = values.get("--port")?.[0];
  if (listenSocketValue !== undefined && (hostValue !== undefined || portValue !== undefined)) {
    throw new ArgsError("give either --listen-socket PATH or --host/--port, not both");
  }
  if (listenSocketValue === undefined && (hostValue === undefined || portValue === undefined)) {
    throw new ArgsError("missing required arguments: give --listen-socket PATH or both --host and --port");
  }
  let listenSocket: string | undefined;
  let host: "127.0.0.1" | undefined;
  let port: number | undefined;
  if (listenSocketValue !== undefined) {
    listenSocket = requiredPath(listenSocketValue, "--listen-socket");
    if (Buffer.byteLength(listenSocket) > 103) throw new ArgsError("--listen-socket is too long for a unix socket");
  } else {
    host = hostValue as "127.0.0.1";
    if (host !== "127.0.0.1") throw new ArgsError("--host must be 127.0.0.1");
    const portText = portValue!;
    if (!/^[0-9]+$/.test(portText)) throw new ArgsError("--port must be an integer");
    const parsedPort = Number(portText);
    if (!Number.isInteger(parsedPort) || parsedPort < 1 || parsedPort > 65_535) throw new ArgsError("--port must be between 1 and 65535");
    port = parsedPort;
  }
  const state = requiredPath(one(values, "--state"), "--state");
  const directory = requiredPath(one(values, "--directory"), "--directory");
  if (state === directory || state.startsWith(`${directory}/`) || directory.startsWith(`${state}/`)) {
    throw new ArgsError("--state and --directory must not overlap");
  }
  const model = one(values, "--model");
  const embeddingModel = one(values, "--embedding-model");
  if (!model || !embeddingModel) throw new ArgsError("model identifiers must not be empty");
  const llmBaseUrl = httpUrl(one(values, "--llm-base-url"), "--llm-base-url");
  if (listenSocket !== undefined && (listenSocket === directory || listenSocket.startsWith(`${directory}/`))) {
    throw new ArgsError("--listen-socket must not be inside --directory");
  }
  return {
    name,
    ...(listenSocket !== undefined ? { listenSocket } : { host, port }),
    state,
    directory,
    prompt: absolute(one(values, "--prompt"), "--prompt"),
    model,
    embeddingModel,
    llmBaseUrl,
    llmKeyFile: absolute(one(values, "--llm-key-file"), "--llm-key-file"),
    passwordFile: absolute(one(values, "--password-file"), "--password-file"),
    readOnly: (values.get("--read-only") ?? []).map((path) => absolute(path, "--read-only")),
    checkout: requiredPath(one(values, "--checkout"), "--checkout"),
    launcher: requiredPath(one(values, "--launcher"), "--launcher"),
    staticDir: requiredPath(one(values, "--static-dir"), "--static-dir"),
    searxngUrl: httpUrl(one(values, "--searxng-url"), "--searxng-url"),
    chatEnvFile: requiredPath(one(values, "--chat-env-file"), "--chat-env-file"),
  };
}

export function parseWorkerArgs(argv: readonly string[]): WorkerArgs {
  const values = parse(argv, workerFlags);
  const root = requiredPath(one(values, "--root"), "--root");
  const state = requiredPath(one(values, "--state"), "--state");
  const scratch = requiredPath(one(values, "--scratch"), "--scratch");
  const sockDir = requiredPath(one(values, "--sock-dir"), "--sock-dir");
  if (Buffer.byteLength(sockDir) > 103) throw new ArgsError("--sock-dir is too long for a unix socket");
  return { root, state, scratch, sockDir };
}
