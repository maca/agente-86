import test from "node:test";
import assert from "node:assert/strict";
import { AgentRegistry, agentNamePrefix } from "../src/agents.ts";
import { ExtensionCore, sessionMeta, type PiContextLike } from "../src/extension-core.ts";
import { decodeExtensionFrame, decodeServerEvent, decodeSnapshot, readOnlyCapabilities } from "../src/protocol.ts";
import type { ExtensionFrame } from "../src/protocol.ts";

function ctx(overrides: Partial<PiContextLike> = {}): PiContextLike {
  return {
    cwd: "/work",
    sessionManager: {
      getSessionId: () => "root-1",
      getSessionName: () => "root session",
      getHeader: () => ({ parentSession: "/sessions/parent.jsonl" }),
      getBranch: () => [],
    },
    model: { id: "m", provider: "p" },
    scopedModels: [],
    modelRegistry: { getAvailable: () => [] },
    isIdle: () => true,
    ...overrides,
  };
}

test("session metadata separates forkedFrom from session parentId", () => {
  const meta = sessionMeta({}, ctx());
  assert.equal(meta.forkedFrom, "/sessions/parent.jsonl");
  assert.equal(meta.parentId, null);
  assert.equal(meta.capabilities?.newSession, false);
});

test("agent registry tracks lifecycle metadata and ordering", () => {
  const registry = new AgentRegistry();
  const started = registry.recordLifecycle("root-1", "subagents:started", {
    id: "abcdef12-3456-7890-abcd-ef1234567890",
    type: "Explore",
    description: "Find things",
  }, 1000);
  assert.equal(started?.status, "running");
  assert.equal(started?.parentSessionId, "root-1");
  assert.equal(started?.depth, 1);
  assert.equal(started?.startedAt, 1000);
  assert.equal(started?.order, 1);

  const second = registry.recordLifecycle("root-1", "subagents:created", {
    id: "12345678-aaaa-bbbb-cccc-ddddeeeeffff",
    type: "Plan",
    description: "Plan work",
  }, 1100);
  assert.equal(second?.status, "queued");
  assert.equal(second?.order, 2);

  const completed = registry.recordLifecycle("root-1", "subagents:completed", {
    id: started!.id,
    status: "completed",
    durationMs: 250,
  }, 2000);
  assert.equal(completed?.status, "completed");
  assert.equal(completed?.completedAt, 2000);
  assert.equal(completed?.startedAt, 1000);
  assert.equal(completed?.type, "Explore");

  const failed = registry.recordLifecycle("root-1", "subagents:failed", {
    id: second!.id,
    status: "error",
  }, 3000);
  assert.equal(failed?.status, "failed");

  registry.recordLifecycle("root-1", "subagents:compacted", { id: second!.id, type: "Plan" }, 3100);
  assert.equal(registry.forParent("root-1").length, 2);
  assert.equal(registry.forParent("root-1")[0].id, started!.id);
});

test("name-prefix linking resolves unique agents and refuses ambiguous ones", () => {
  const registry = new AgentRegistry();
  const id = "abcdef12-3456-7890-abcd-ef1234567890";
  registry.recordLifecycle("root-1", "subagents:started", { id, type: "Explore", description: "Find" }, 10);
  assert.equal(agentNamePrefix("Explore#abcdef12"), "abcdef12");
  const linked = registry.linkByName("Explore#abcdef12", "child-1");
  assert.equal(linked?.record.id, id);
  assert.equal(linked?.linkage, "inferred");
  assert.equal(registry.linkByName("Explore#deadbeef", "child-1"), undefined);

  const ambiguous = new AgentRegistry();
  ambiguous.recordLifecycle("root-a", "subagents:started", { id: "abcdef12-aaaa", type: "Explore" }, 10);
  ambiguous.recordLifecycle("root-b", "subagents:started", { id: "abcdef12-bbbb", type: "Explore" }, 11);
  assert.equal(ambiguous.linkByName("Explore#abcdef12", "child-2"), undefined);
});

test("root core emits agent registry frames and resyncs them", async () => {
  const registry = new AgentRegistry();
  const frames: ExtensionFrame[] = [];
  const core = new ExtensionCore({}, ctx(), (frame) => { frames.push(frame); }, { agentRegistry: registry });
  core.handleAgentEvent("subagents:started", {
    id: "abcdef12-3456-7890-abcd-ef1234567890",
    type: "Explore",
    description: "Find things",
  });
  core.handleAgentEvent("subagents:completed", {
    id: "abcdef12-3456-7890-abcd-ef1234567890",
    status: "completed",
    durationMs: 100,
  });
  await core.whenIdle();
  const agentFrames = frames.filter((frame) => frame.op === "agents");
  assert.equal(agentFrames.length, 2);
  assert.equal(agentFrames[1].agents[0].status, "completed");
  assert.equal(agentFrames[1].agents[0].description, "Find things");

  const resyncFrames: ExtensionFrame[] = [];
  const reconnected = new ExtensionCore({}, ctx(), (frame) => { resyncFrames.push(frame); }, { agentRegistry: registry });
  reconnected.start();
  await reconnected.whenIdle();
  assert.ok(resyncFrames.some((frame) => frame.op === "agents" && frame.agents[0].id === "abcdef12-3456-7890-abcd-ef1234567890"));
});

test("child core links itself to its parent session and marks finished agents read-only", async () => {
  const registry = new AgentRegistry();
  registry.recordLifecycle("root-1", "subagents:started", {
    id: "abcdef12-3456-7890-abcd-ef1234567890",
    type: "Explore",
    description: "Find things",
  }, 10);
  const childCtx = ctx({
    sessionManager: {
      getSessionId: () => "child-1",
      getSessionName: () => "Explore#abcdef12",
      getHeader: () => null,
      getBranch: () => [],
    },
  });
  const frames: ExtensionFrame[] = [];
  const child = new ExtensionCore({ sendUserMessage: () => {} }, childCtx, (frame) => { frames.push(frame); }, { agentRegistry: registry });
  assert.equal(child.meta.parentId, "root-1");
  assert.equal(child.meta.agentId, "abcdef12-3456-7890-abcd-ef1234567890");
  assert.equal(child.meta.agentType, "Explore");
  assert.equal(child.meta.agentDescription, "Find things");
  assert.equal(child.meta.depth, 1);
  assert.equal(child.meta.linkage, "inferred");
  assert.equal(child.meta.capabilities?.newSession, false);
  assert.equal(child.meta.capabilities?.steer, true);
  assert.equal(child.meta.capabilities?.followUp, true);
  child.start();
  await child.whenIdle();
  const hello = frames.find((frame) => frame.op === "hello");
  assert.equal(hello?.op === "hello" && hello.session.parentId, "root-1");

  registry.recordLifecycle("root-1", "subagents:completed", { id: "abcdef12-3456-7890-abcd-ef1234567890", status: "completed" }, 20);
  const finished = new ExtensionCore({}, childCtx, () => {}, { agentRegistry: registry });
  assert.equal(finished.meta.status, "ended");
  assert.equal(finished.meta.controllable, false);
  assert.deepEqual(finished.meta.capabilities, readOnlyCapabilities);
});

test("protocol decodes agent frames, capabilities, sequence numbers and snapshot seq", () => {
  const frame = decodeExtensionFrame({
    op: "agents",
    sessionId: "root-1",
    agents: [{ id: "a1", type: "Explore", status: "running", depth: 1, order: 3 }],
  });
  assert.equal(frame.op, "agents");
  assert.equal(frame.op === "agents" && frame.agents[0].depth, 1);

  const event = decodeServerEvent({ t: "meta", sessionId: "s", seq: 7, meta: { id: "s" } });
  assert.equal("seq" in event && event.seq, 7);
  const snapshot = decodeSnapshot({ meta: { id: "s" }, seq: 9 });
  assert.equal(snapshot.seq, 9);
  assert.equal(snapshot.meta.capabilities?.prompt, true);
  const meta = decodeSnapshot({ meta: { id: "s", capabilities: { prompt: false }, agentStatus: "completed", linkage: "exact" } }).meta;
  assert.equal(meta.capabilities?.prompt, false);
  assert.equal(meta.capabilities?.abort, true);
  assert.equal(meta.agentStatus, "completed");
  assert.equal(meta.linkage, "exact");
});
