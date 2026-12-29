# pi-durable spike

Status: PASS against coatlicue oMLX (`http://coatlicue.tail.internal:60000/v1`) with
`Qwen4-35B-A3B-oQ8e-mtp`, using `@earendil-works/pi-durable` 1.11.0.

## Run and observed result

The spike and its dependency tree live under `/tmp/pid` for this experiment:

```sh
cd /tmp/pid
node spike/spike.mjs
```

`spike/spike.mjs` is the same script, copied into this package. Once this package
has the four imports installed, it can be run directly as `node spike/spike.mjs`.
The current run selected exactly `bash,edit,read,spike_proof,write`; the model called
`spike_proof`, `bash`, and `read` in that order. Results included `EXTENSION_OK` and
`BASH_OK`, the final answer was `SPIKE_DONE`, the submission settled `done`, and the
watch observed 31 committed changes on the final run. The scratch directory and SQLite store are
removed after success. Node prints its expected experimental SQLite warning.

The key extraction from `flake/pi/agent/extensions/omlx-discover.ts` is deliberately
local-spike-only. It is neither logged nor included in output. Do not carry that
coupling into the service.

## Exact public setup

- `createModels()` creates the facade; `models.setProvider(provider)` installs a
  `createProvider(...)` result. The facade's public `getModel(provider, modelId)`
  returns the full `Model` used by generation.
- `createProvider({ apiKey, models, prepare? })` accepts static full model definitions
  plus provider defaults/hooks. `prepare(model)` runs before each request and returns
  additional request options, including `fetch`.
- `createRegistry()` plus `registry.install(defineExtension({ name, tools }))` installs
  host tools. The four coding tools are constructed independently with
  `createBashTool()`, `createReadTool()`, `createWriteTool()`, and `createEditTool()`;
  this avoids `createCodingTools()`'s extra grep/find/ls surface.
- `defineTool({ name, description, parameters, replay, execute })` defines the test
  tool. `parameters: obj({})` comes from `@earendil-works/pi-schema`.
- `Harness.open(new NodeSQLiteStorage(path), options, BACKGROUND_CONTEXT)` takes
  `{ models, registry, settings, env }`. `settings.extensions` selects the two spike
  extensions. `settings.stream` accepts per-request provider options.
- `env: () => new NodeExecutionEnv({ cwd })` supplies tool filesystem/shell execution.
- `harness.root(BACKGROUND_CONTEXT, { agent: { model: { provider, modelId } } })`
  opens the root conversation. `conversation.submit({ type: "input", content }, ctx)`
  returns a submission; `await submission.wait(ctx)` waits for its settlement.
- `conversation.entries({ order: "ascending" }, 100, undefined, ctx)` returns
  `{ items, next }` of committed entries. Model tool calls have content type
  `toolCall`; tool results have role `toolResult`.
- `await conversation.watch(ctx)` returns a Chord watch. Use `watch.start(listener)`
  and `await watch.stop()`; close the Harness with `await harness.close(ctx)`.

## Model-resolution fix

The failure was not a ModelRef leak in `generation.js`: generation resolves the ref
through `runtime.models.getModel(...)` and `streamSimple(...)` forwards that model.
The registered model was incomplete. `assertChatModel` filled defaults for some fields
but did not supply `input`, so `openai-completions` failed on `model.input.includes`.

Register a complete model: `id`, `name`, `api`, `provider`, `baseUrl`, `reasoning`,
`input`, `cost`, `contextWindow`, `maxTokens`, and the required `compat` fields. No
node_modules patch, stream wrapper, or custom facade is needed for this static case.

### Per-chat unix-socket seam

Keep the stock generation/provider path. Give each chat's model ref a distinct
provider key and resolve it to a complete model whose `baseUrl` is a valid dummy HTTP
URL such as `http://localhost/v1`. A small public `Models` facade can synthesize these
chat-specific definitions; use `createProvider({ apiKey, prepare })` and have
`prepare(model)` select the chat's fetch/dispatcher from `model.provider`.

For Node, that fetch can use an undici Agent configured with the chat's `socketPath`.
`prepare` is preferable to wrapping `provider.stream`: it is the supported transport
hook and also covers compaction, hooks, and tools. Keep socket-to-provider-key mapping
and Agent lifecycle in the host. A single static model cannot identify a chat, so the
facade/provider-key mapping is the piece still to implement.

## Compaction

There is no separate compaction-model setting in this path. `CompactionTask` reads the
conversation's active `agent.model` ref and resolves it through the same Models facade.
Accurate `contextWindow` therefore matters. Configure `settings.compaction` with
`enabled`, `reserveTokens`, `keepRecentTokens`, `backgroundTokens`, and optional
`modelOverrides["provider/modelId"]`. Automatic threshold/overflow compaction and
manual `conversation.compact(instructions, ctx)` use that same model.

## Resume, crash, and replay

Entries and task/tool intents are committed to SQLite; transcript entries are immutable.
Reopen the same store with compatible extensions to resume scheduling. Generation
retries are policy-driven, not a reason to replay unsafe side effects.

Built-in file/shell tools default to replay-unsafe: an interrupted call receives an
`interrupted` tool result rather than blindly executing again. The spike extension is
explicitly `replay: "safe"`, so it may run again after a crash and must remain
idempotent. Completed calls are not repeated. Test crash recovery with the real socket
transport before relying on exactly-once behavior; transport failure and process-crash
windows remain distinct.

## Events and remaining risks

`watch()` is a committed structural-view subscription, not a token stream. A UI should
maintain entry snapshots/deltas, use `ConversationTranscript` for paging/resume gaps,
and handle coalesced callbacks. It must tolerate reconnects and missed watch windows.

Remaining risks: unix-socket fetch was not exercised; oMLX/Qwen tool-call behavior can
vary; static token limits need verification; bash is unsandboxed within `cwd`; and the
spike does not test crash recovery, compaction, concurrent writers, or multi-chat socket
lifecycle. The experimental Node SQLite API may change.
