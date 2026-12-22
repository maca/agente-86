import test from "node:test";
import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import { createTaskSource, readTasks, resolveTaskPath, tasksFromStoreData } from "../src/tasks.ts";
import type { TaskRecord } from "../src/protocol.ts";

async function waitFor(predicate: () => boolean, message: string): Promise<void> {
  const deadline = Date.now() + 2000;
  while (!predicate()) {
    if (Date.now() >= deadline) throw new Error(message);
    await new Promise((resolveWait) => setTimeout(resolveWait, 10));
  }
}

function taskRecord(overrides: Partial<TaskRecord> = {}): Record<string, unknown> {
  return {
    id: "1",
    subject: "Inspect the task store",
    description: "Read persisted rows",
    status: "pending",
    blocks: [],
    blockedBy: [],
    metadata: {},
    createdAt: 10,
    updatedAt: 20,
    ...overrides,
  };
}

test("resolves pi-tasks paths from scope, session, and environment", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  const agentDir = join(dir, "agent");
  try {
    const base = { cwd: dir, sessionId: "s1", hasSessionFile: true, env: {}, homeDir: dir, agentDir };
    assert.equal(
      await resolveTaskPath(base),
      join(dir, ".pi", "tasks", "tasks-s1.json"),
    );
    assert.equal(await resolveTaskPath({ ...base, hasSessionFile: false }), undefined);
    assert.equal(await resolveTaskPath({ ...base, sessionId: undefined }), undefined);

    await mkdir(join(dir, ".pi"), { recursive: true });
    await writeFile(join(dir, ".pi", "tasks-config.json"), JSON.stringify({ taskScope: "project" }));
    assert.equal(await resolveTaskPath({ ...base, hasSessionFile: false }), join(dir, ".pi", "tasks", "tasks.json"));

    await writeFile(join(dir, ".pi", "tasks-config.json"), JSON.stringify({ taskScope: "memory" }));
    assert.equal(await resolveTaskPath(base), undefined);

    await rm(join(dir, ".pi", "tasks-config.json"));
    await mkdir(agentDir, { recursive: true });
    await writeFile(join(agentDir, "tasks-config.json"), JSON.stringify({ taskScope: "session-global" }));
    const globalPath = join(agentDir, "tasks", "sessions", `--${resolve(dir).replace(/^[/\\]/, "").replace(/[/\\:]/g, "-")}--`, "tasks-s1.json");
    assert.equal(await resolveTaskPath(base), globalPath);

    const workspacePath = join(dir, ".pi", "tasks", "tasks-s1.json");
    await mkdir(dirname(workspacePath), { recursive: true });
    await writeFile(workspacePath, JSON.stringify({ nextId: 1, tasks: [] }));
    assert.equal(await resolveTaskPath(base), workspacePath);

    assert.equal(await resolveTaskPath({ ...base, env: { PI_TASKS: "off" } }), undefined);
    assert.equal(await resolveTaskPath({ ...base, env: { PI_TASKS: "/tmp/shared.json" } }), "/tmp/shared.json");
    assert.equal(await resolveTaskPath({ ...base, env: { PI_TASKS: "./custom.json" } }), resolve(dir, "./custom.json"));
    assert.equal(await resolveTaskPath({ ...base, env: { PI_TASKS: "sprint" } }), join(dir, ".pi", "tasks", "sprint.json"));
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("maps persisted task rows with defaults and skips malformed entries", () => {
  const tasks = tasksFromStoreData({
    nextId: 12,
    tasks: [
      taskRecord({
        id: "10",
        subject: "Commits",
        status: "in_progress",
        activeForm: "Committing",
        owner: "agent-1",
        blockedBy: ["2", 3],
        blocks: ["11"],
        metadata: { agentId: "agent-1" },
      }),
      taskRecord({ id: "2", subject: "Older row", status: "completed" }),
      { subject: "missing id" },
      { id: "3", subject: "Missing optional fields" },
    ],
  });

  assert.deepEqual(tasks.map((task) => task.id), ["2", "3", "10"]);
  assert.equal(tasks[0].status, "completed");
  assert.deepEqual(tasks[1], {
    id: "3",
    subject: "Missing optional fields",
    description: "",
    status: "pending",
    blocks: [],
    blockedBy: [],
    metadata: {},
  });
  assert.equal(tasks[2].activeForm, "Committing");
  assert.equal(tasks[2].owner, "agent-1");
  assert.deepEqual(tasks[2].blockedBy, ["2"]);
  assert.deepEqual(tasks[2].blocks, ["11"]);
  assert.deepEqual(tasks[2].metadata, { agentId: "agent-1" });
});

test("reads task files and watches live updates", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-test-"));
  const options = { cwd: dir, sessionId: "watch-session", hasSessionFile: true, env: {}, homeDir: dir, agentDir: join(dir, "agent"), pollMs: 10 };
  const path = join(dir, ".pi", "tasks", "tasks-watch-session.json");
  let stop: (() => void) | undefined;
  try {
    assert.deepEqual(await readTasks(options), []);
    await mkdir(dirname(path), { recursive: true });
    await writeFile(path, JSON.stringify({ nextId: 2, tasks: [taskRecord({ status: "in_progress", activeForm: "Working" })] }));
    assert.deepEqual((await readTasks(options)).map((task) => task.status), ["in_progress"]);

    const changes: TaskRecord[][] = [];
    const source = createTaskSource(options);
    stop = source.watch((tasks) => changes.push(tasks));
    await waitFor(() => changes.some((tasks) => tasks[0]?.activeForm === "Working"), "watcher did not emit initial tasks");

    await writeFile(path, JSON.stringify({ nextId: 3, tasks: [taskRecord({ status: "completed" }), taskRecord({ id: "2", subject: "Next" })] }));
    await waitFor(() => changes.some((tasks) => tasks.length === 2 && tasks[0]?.status === "completed"), "watcher did not emit task update");

    await writeFile(path, "not json");
    await waitFor(() => changes.some((tasks) => tasks.length === 0), "watcher did not emit cleared tasks");
  } finally {
    stop?.();
    await rm(dir, { recursive: true, force: true });
  }
});
