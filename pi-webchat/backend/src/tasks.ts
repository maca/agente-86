import { readFile, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { decodeTaskRecord, type TaskRecord } from "./protocol.ts";

export interface TaskSourceOptions {
  cwd?: string;
  sessionId?: string;
  hasSessionFile?: boolean;
  env?: NodeJS.ProcessEnv;
  agentDir?: string;
  homeDir?: string;
  pollMs?: number;
}

export interface TaskSource {
  read(): Promise<TaskRecord[]>;
  watch(onChange: (tasks: TaskRecord[]) => void): () => void;
}

interface RawConfig {
  taskScope?: unknown;
}

function expandTilde(path: string, home: string): string {
  if (path === "~") return home;
  if (path.startsWith("~/")) return join(home, path.slice(2));
  return path;
}

function resolveAgentDir(env: NodeJS.ProcessEnv, home: string): string {
  const configured = env.PI_CODING_AGENT_DIR;
  return configured ? expandTilde(configured, home) : join(home, ".pi", "agent");
}

async function readConfig(path: string | undefined): Promise<RawConfig> {
  if (!path) return {};
  try {
    const parsed: unknown = JSON.parse(await readFile(path, "utf8"));
    return parsed !== null && typeof parsed === "object" && !Array.isArray(parsed)
      ? parsed as RawConfig
      : {};
  } catch {
    return {};
  }
}

async function fileExists(path: string): Promise<boolean> {
  try {
    return (await stat(path)).isFile();
  } catch {
    return false;
  }
}

export function taskProjectKey(cwd: string): string {
  return `--${resolve(cwd).replace(/^[/\\]/, "").replace(/[/\\:]/g, "-")}--`;
}

async function loadTaskScope(cwd: string | undefined, agentDir: string): Promise<string> {
  const globalConfig = await readConfig(join(agentDir, "tasks-config.json"));
  const projectConfig = await readConfig(cwd ? join(cwd, ".pi", "tasks-config.json") : undefined);
  const merged = { ...globalConfig, ...projectConfig };
  const scope = merged.taskScope;
  return scope === "memory" || scope === "session" || scope === "session-global" || scope === "project"
    ? scope
    : "session";
}

/** Resolve the same task-store file that @tintinweb/pi-tasks would open for a session. */
export async function resolveTaskPath(options: TaskSourceOptions = {}): Promise<string | undefined> {
  const env = options.env ?? process.env;
  const home = options.homeDir ?? homedir();
  const agentDir = options.agentDir ?? resolveAgentDir(env, home);
  const piTasks = env.PI_TASKS;

  if (piTasks === "off") return undefined;
  if (piTasks?.startsWith("/")) return piTasks;
  if (piTasks?.startsWith(".")) return options.cwd ? resolve(options.cwd, piTasks) : undefined;
  if (piTasks) return join(home, ".pi", "tasks", `${piTasks}.json`);

  const scope = await loadTaskScope(options.cwd, agentDir);
  if (scope === "memory" || !options.cwd) return undefined;
  if (scope === "project") return join(options.cwd, ".pi", "tasks", "tasks.json");
  if (!options.sessionId || options.hasSessionFile === false) return undefined;

  const workspacePath = join(options.cwd, ".pi", "tasks", `tasks-${options.sessionId}.json`);
  if (scope !== "session-global") return workspacePath;
  if (await fileExists(workspacePath)) return workspacePath;
  return join(agentDir, "tasks", "sessions", taskProjectKey(options.cwd), `tasks-${options.sessionId}.json`);
}

function compareTaskIds(left: TaskRecord, right: TaskRecord): number {
  const leftNumber = Number(left.id);
  const rightNumber = Number(right.id);
  if (Number.isFinite(leftNumber) && Number.isFinite(rightNumber) && leftNumber !== rightNumber) {
    return leftNumber - rightNumber;
  }
  return left.id.localeCompare(right.id);
}

/** Map a persisted pi-tasks store into wire task records, skipping malformed rows. */
export function tasksFromStoreData(value: unknown): TaskRecord[] {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return [];
  const input = value as Record<string, unknown>;
  if (!Array.isArray(input.tasks)) return [];
  const tasks: TaskRecord[] = [];
  for (const raw of input.tasks) {
    try {
      tasks.push(decodeTaskRecord(raw));
    } catch {
      // Ignore rows that cannot be represented; one bad row must not hide the list.
    }
  }
  return tasks.sort(compareTaskIds);
}

export async function readTaskFile(path: string | undefined): Promise<TaskRecord[]> {
  if (!path) return [];
  let raw: string;
  try {
    raw = await readFile(path, "utf8");
  } catch {
    return [];
  }
  try {
    return tasksFromStoreData(JSON.parse(raw));
  } catch {
    return [];
  }
}

export async function readTasks(options: TaskSourceOptions = {}): Promise<TaskRecord[]> {
  return readTaskFile(await resolveTaskPath(options));
}

export function createTaskSource(options: TaskSourceOptions = {}): TaskSource {
  const pollMs = options.pollMs ?? 500;
  return {
    read: () => readTasks(options),
    watch(onChange) {
      let stopped = false;
      let running = false;
      let last: string | undefined;
      const tick = async () => {
        if (stopped || running) return;
        running = true;
        try {
          const tasks = await readTasks(options);
          const serialized = JSON.stringify(tasks);
          if (!stopped && serialized !== last) {
            last = serialized;
            onChange(tasks);
          }
        } catch {
          // Keep watching across transient read failures.
        } finally {
          running = false;
        }
      };
      const timer = setInterval(() => { void tick(); }, pollMs);
      timer.unref?.();
      return () => {
        stopped = true;
        clearInterval(timer);
      };
    },
  };
}
