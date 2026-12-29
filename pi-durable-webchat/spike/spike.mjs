// pi-durable webchat spike — in-process Harness + SQLite + NodeExecutionEnv,
// coding tools only (no pi coding-agent extensions), oMLX via a custom
// openai-completions provider.
import assert from "node:assert/strict";
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { Harness, createRegistry, defineExtension, defineTool } from "@earendil-works/pi-durable";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { createBashTool, createReadTool, createWriteTool, createEditTool } from "@earendil-works/pi-durable/tools";
import { createModels, createProvider, envApiKeyAuth } from "@earendil-works/pi-ai";
import { obj } from "@earendil-works/pi-schema";
import { openAICompletionsApi } from "@earendil-works/pi-ai/api/openai-completions.lazy";
import { TODO_CONTEXT } from "@earendil-works/chord/context";

const BASE_URL = "http://coatlicue.tail.internal:60000/v1";
const MODEL = "Qwen4-35B-A3B-oQ8e-mtp";

// --- API key: read the sk-omlx-... literal out of the extension source ------
const omlx = readFileSync(
  "/Users/maca/nix/flake/pi/agent/extensions/omlx-discover.ts",
  "utf8",
);
const key = omlx.match(/sk-omlx-[A-Za-z0-9_-]+/)?.[0];
if (!key) throw new Error("no sk-omlx-... key in omlx-discover.ts");
process.env.SPIKE_OMLX_KEY = key;

// --- provider + models: exactly one model, no failover/list ------------------
const provider = createProvider({
  id: "omlx",
  name: "oMLX (coatlicue)",
  baseUrl: BASE_URL,
  auth: { apiKey: envApiKeyAuth("oMLX", ["SPIKE_OMLX_KEY"]) },
  models: [{
    id: MODEL,
    name: MODEL,
    api: "openai-completions",
    provider: "omlx",
    baseUrl: BASE_URL,
    reasoning: true,
    input: ["text"],
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    contextWindow: 262144,
    maxTokens: 32768,
    compat: {
      maxTokensField: "max_tokens",
      supportsDeveloperRole: false,
      thinkingFormat: "qwen",
    },
  }],
  api: openAICompletionsApi(),
});
const models = createModels();
models.setProvider(provider);

// --- scratch cwd + env -------------------------------------------------------
const cwd = mkdtempSync(join(tmpdir(), "pid-spike-"));
writeFileSync(join(cwd, "hello.txt"), "hello from spike\n");

const env = new NodeExecutionEnv({
  cwd,
  shellEnv: { PATH: process.env.PATH, HOME: cwd, LANG: "C.UTF-8" }, // scrubbed
});

const storage = await openNodeSqliteStorage(join(cwd, "harness.sqlite"));

// --- exactly the four file/shell tools, plus a replay-safe test extension ----
const coding = defineExtension({
  name: "spike-coding",
  tools: [createBashTool(), createReadTool(), createWriteTool(), createEditTool()],
});
const testExtension = defineExtension({
  name: "spike-test",
  tools: [defineTool({
    name: "spike_proof",
    description: "Prove this host extension executes. Takes no arguments.",
    parameters: obj({}),
    replay: "safe",
    execute: async (_args, api) => {
      api.output("EXTENSION_OK");
      return {};
    },
  })],
});
const registry = createRegistry();
registry.install(coding);
registry.install(testExtension);

// --- open harness ------------------------------------------------------------
const harness = await Harness.open(
  storage,
  {
    registry,
    models,
    env: () => env,
    settings: { extensions: [coding, testExtension] },
  },
  TODO_CONTEXT,
);

// --- one conversation with our system-prompt string + model ------------------
const conversation = await harness.createConversation(
  {
    ownership: { kind: "ownerless" },
    agent: {
      model: { provider: "omlx", modelId: MODEL },
      instructions:
        "You are a coding agent. Use the bash tool to run commands and the read tool to read files.",
    },
  },
  TODO_CONTEXT,
);

const agent = await conversation.agent(TODO_CONTEXT);
const offered = agent.tools.map((tool) => tool.name).sort();
assert.deepEqual(offered, ["bash", "edit", "read", "spike_proof", "write"]);
console.log("OFFERED:", offered.join(","));

// --- committed event subscription, then one user turn ------------------------
const watch = await conversation.watch(TODO_CONTEXT);
let eventCount = 0;
watch.start(async (call) => {
  if (call.kind === "value") eventCount++;
});
const submission = await conversation.submit(
  {
    type: "input",
    content:
      "Do exactly these three tool calls, in order: (1) spike_proof with {}; " +
      "(2) bash with command `printf 'BASH_OK\\n' > bash.txt`; " +
      "(3) read with path `./bash.txt`. Then answer SPIKE_DONE. Do not call other tools.",
  },
  TODO_CONTEXT,
);
const settled = await submission.wait(TODO_CONTEXT);
console.log("=== settled:", JSON.stringify(settled, null, 2), "===");

// --- transcript assertions and concise proof ---------------------------------
const page = await conversation.entries({ order: "ascending" }, 100, undefined, TODO_CONTEXT);
const items = page.items;
const toolCalls = [];
const toolResults = [];
for (const entry of items) {
  for (const message of entry.model ?? []) {
    if (message.role === "assistant") {
      for (const content of message.content ?? []) {
        if (content.type === "toolCall") toolCalls.push(content);
        if (content.type === "text") console.log("ASSISTANT:", content.text);
      }
    }
    if (message.role === "toolResult") toolResults.push(message);
  }
}
const called = toolCalls.map((call) => call.name);
assert.deepEqual(called, ["spike_proof", "bash", "read"]);
assert.equal(readFileSync(join(cwd, "bash.txt"), "utf8"), "BASH_OK\n");
assert.ok(toolResults.some((message) => JSON.stringify(message.content).includes("BASH_OK")));
assert.ok(toolResults.some((message) => JSON.stringify(message.content).includes("EXTENSION_OK")));
for (const call of toolCalls) console.log("TOOL_CALL:", call.name, JSON.stringify(call.arguments));
for (const message of toolResults) console.log("TOOL_RESULT:", JSON.stringify(message.content));
assert.equal(settled.status, "done");
await watch.stop();
assert.ok(eventCount > 0);
console.log("WATCH_EVENTS:", eventCount);
console.log("PASS: extension + bash + read; scratch:", cwd);

await harness.close(TODO_CONTEXT);
rmSync(cwd, { recursive: true, force: true });
console.log("done");
