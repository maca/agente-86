# Wire protocol

Browser ↔ daemon over same-origin HTTP.

- `GET /` serves `frontend/static/index.html` (+ `main.js`, `styles.css`).
- `GET /api/stream` is an SSE stream of server events. Every line is
  `data: <json>\n\n`. Unknown event types must be ignored by clients.
- `GET /api/snapshot?session=<id>` returns a Snapshot.
- `POST /api/command` with a Command JSON returns `{"ok":true}` or
  `{"ok":false,"error":"..."}` (HTTP 400/500 allowed).
- Auth: daemon has an optional token (`--token`, `--token-file <path>`,
  `PI_WEBCHAT_TOKEN`, or config).
  `GET /?t=<token>` sets an HttpOnly SameSite=Strict cookie and redirects to
  `/`. Requests without valid cookie/bearer get 401 (`--no-token` disables).

### Types (JSON)

`WireMessage` is a pi AgentMessage object as stored in the session file:
user / assistant / toolResult / bashExecution / custom / compactionSummary /
branchSummary / system. Unknown roles are kept as `Other` and rendered as
plain JSON.

`Block`: `{type:"text",text}`, `{type:"thinking",thinking,redacted?}`,
`{type:"toolCall",id,name,arguments}`, `{type:"image",mimeType,data}`.

`Usage`: `{input?,output?,cacheRead?,cacheWrite?,cost?}` (all optional, 0 default).

`SessionMeta`:
```json
{"id":"...","name":"...","cwd":"...","model":"provider/id",
 "models":["provider/id"],"thinkingLevel":"high","thinkingLevels":["off","low","high"],
 "status":"idle|running|waiting_ui|offline|ended","controllable":true,
 "capabilities":{"prompt":true,"steer":true,"followUp":true,"abort":true,
                 "compact":true,"newSession":true,"model":true,"thinking":true},
 "usage":{"input":0,"output":0,"cost":0},"contextPercent":0,
 "compacting":false,"pid":123,"pidns":"pid:[4026531836]","parentId":null,"forkedFrom":"...",
 "agentId":"...","agentType":"Explore","agentDescription":"...",
 "agentStatus":"queued|running|completed|failed|aborted|stopped|ended",
 "depth":1,"linkage":"exact|inferred","order":1,
 "createdAt":0,"startedAt":0,"completedAt":0,"updatedAt":0}
```
Only `id` is required; every other field is optional and has a default.
`forkedFrom` is the parent session file recorded by pi's session header,
`parentId` is the parent pi session id for a pi-subagents child session, and
`capabilities` describes which commands the daemon can route to the session.
`pid` is the pi process the extension runs in and `pidns` its pid namespace
(Linux only, from `/proc/self/ns/pid`); together they link pass-sandbox
prompts to sessions.
Finished or retained agent sessions have every capability false and
`controllable:false`.

`ToolState`: `{"toolCallId","toolName","status":"running|done|error","partial?","startedAt","durationMs?"}`.

`TaskRecord`: `{"id","subject","description","status":"pending|in_progress|completed","activeForm?","owner?","blocks":[id],"blockedBy":[id],"metadata":{},"createdAt?","updatedAt?"}`. Tasks are pi's TaskCreate/TaskUpdate work items, kept separate from sessions and agent records.

`QueueItem`: `{"id","text","mode":"steer|followUp","order":1,"status":"queued|failed","createdAt?","updatedAt?","error?"}`. `queued` items are pi's live steering and follow-up queues exactly as pi reports them (steering first, the order pi delivers in); pi keeps them in memory, not in the session file, so snapshots carry pi's current queue. A delivered message leaves pi's queue and appears in the transcript as the user message it became; nothing about delivery is inferred. `failed` items are sends pi refused, recorded where the send was made; the last few are kept until the queue is cleared.

`Snapshot`: `{"meta":SessionMeta,"messages":[WireMessage],"partial":WireMessage|null,"tools":[ToolState],"tasks":[TaskRecord],"queue":[QueueItem],"seq":0}`. Older snapshots without `tasks` or `queue` decode as empty lists; snapshots without `seq` default to 0.

### Server events (SSE)

```json
{"t":"sessions","sessions":[SessionMeta]}
{"t":"meta","sessionId":"...","meta":SessionMeta}
{"t":"message","sessionId":"...","message":WireMessage}
{"t":"partial","sessionId":"...","message":WireMessage|null}
{"t":"delta","sessionId":"...","contentIndex":0,"kind":"text|thinking","delta":"..."}
{"t":"tool","sessionId":"...","tool":ToolState}
{"t":"tasks","sessionId":"...","tasks":[TaskRecord]}
{"t":"queue","sessionId":"...","queue":[QueueItem]}
{"t":"notice","sessionId":"...","level":"info|warning|error","text":"..."}
{"t":"removed","sessionId":"..."}
```
`meta` always carries the full SessionMeta. `partial` carries the whole partial
assistant message (structural change); `delta` appends to the content block at
`contentIndex` of the current partial (text or thinking). A committed
`message` with role assistant clears the partial; a committed toolResult
clears the matching live ToolState.

Every session-scoped server event carries a per-session `seq` that increases
monotonically; `Snapshot.seq` is the session's current sequence. A browser
loading a snapshot buffers events for that session and replays only those with
a sequence greater than the snapshot after it loads; on SSE reconnect it
requests a fresh snapshot. Child agent sessions retain their state as `ended`
after removal for a bounded TTL and count cap instead of disappearing
immediately; removing or disconnecting a root cascades to its descendants.

### Commands (POST /api/command)

```json
{"sessionId":"...","action":"prompt","text":"...","mode":"steer|followUp"}
{"sessionId":"...","action":"abort"}
{"sessionId":"...","action":"compact","text":"optional focus"}
{"sessionId":"...","action":"clearQueue"}
{"sessionId":"...","action":"new"}
{"sessionId":"...","action":"model","model":"provider/id"}
{"sessionId":"...","action":"thinking","level":"high"}
```

`clearQueue` uses the public `AgentSession.clearQueue()` operation and cancels all pending
steer/follow-up messages for that session. pi's TUI-only `restoreQueuedMessagesToEditor`
(edit-all) is not exposed to extensions, so the browser does not offer an edit-all editor.


### pass-sandbox approvals

Enabled only by daemon configuration (`--pass-scope`, `--pass-ssh-host`; see
README). The daemon relays the gate's prompts for those scopes and nothing
else; scopes, the SSH host and the command are never taken from the page.

```json
{"t":"approvals","approvals":[Approval]}
```
The full pending list, sent on connect and on every change. `Approval`:
`{"id","kind":"approval|cold","scope","dir","entry","params":[{"label","value"}],"expiresAt","createdAt","targets":[Target]}`
plus `"command"` for `kind:"cold"`: the deterministic
`ssh -t HOST 'cd DIR && pass-sandbox unlock ENTRY -t 900'` for the user to run
in a terminal before retrying. `entry` may be empty for non-decrypt approvals;
`expiresAt` and `createdAt` (when the daemon first saw it) are in milliseconds.
This list is the only source of anything that can be answered.

`Target`: `{"session","link":"process|ancestor|scope","shared?"}`, the
sessions whose feed shows the prompt. The gate sends the requesting command's
process and its ancestors as read from the kernel (`pids`, nearest first; never
forwarded to the page). A session whose `pid` is in that chain, from an
extension connection the daemon holds and in the daemon's own pid namespace,
is linked: the nearest pi process as `process`, outer ones as `ancestor`. Every
match is kept, so a session claiming a pid can add itself but never take a
prompt from the pi that ran the command. Sessions sharing one pi process
(in-process subagents) are one match, shown in those whose parent is not also
there, with `shared` the count. With no match, sessions whose `cwd` is inside
the scope get it as `scope` (unattributed); with none of those, `targets` is
empty and the prompt is shown on its own.

History lives in pi, not the daemon. For each `process`/`ancestor` link the
daemon sends the session's extension, over its socket:
```json
{"op":"approval","sessionId":"...","record":{"phase":"pending","id","scope","kind","entry","dir","action?","link"}}
{"op":"approval","sessionId":"...","record":{"phase":"resolved","id","scope","outcome":"allowed|denied|dismissed|expired|unlocked|withdrawn"}}
```
The extension keeps each phase once as a pi custom entry (`pi-webchat-approval`,
in the session file, not in the model's context) and shows it in the transcript
as a `WireMessage` with `role:"passApproval"` and the record's fields. The
sandboxed agent can write the session file, so a record is displayed as a
compact line and never carries the unlock command or anything to act on. An
extension may not send an `approval` frame to the daemon. A lost gate
subscription is not an outcome; the gate replays whatever is still pending.

`POST /api/approval` with exactly `{"scope","id","decision":"allow|deny"}`
(`Content-Type: application/json`, same origin) answers one prompt once:
`{"ok":true}`, or `{"ok":false,"error"}` with 400 (invalid, or allowing a cold
notice), 403 (cross-origin or not JSON), 404 (unknown scope or approvals off),
409 (gone or already decided), 502 (gate unreachable). Denying a cold notice
dismisses it.
