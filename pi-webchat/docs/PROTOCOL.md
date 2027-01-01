# Wire protocol

Browser ↔ daemon over same-origin HTTP.

- `GET /` serves `frontend/static/index.html` (+ `main.js`, `styles.css`).
- `GET /api/stream` is an SSE stream of server events. Every line is
  `data: <json>\n\n`. Unknown event types must be ignored by clients.
- `GET /api/snapshot?session=<id>` returns a Snapshot.
- `GET /api/file?session=<sessionId>&id=<toolCallId>` streams a file offered
  by `share_file`; the browser never supplies a path.
- `POST /api/upload?session=<sessionId>&name=<file name>` stores the raw body
  (50 MB at most, else 413) and returns `{"ok":true,"path"}`. The page uploads
  on send and lists the paths in the prompt. Files live in
  `/tmp/pi-webchat-uploads/<sessionId>/<hash>-<name>`, readable by the agent and
  writable only by the daemon, which deletes them after seven days; a durable
  chat's files also go when the chat is deleted.
- `POST /api/command` with a Command JSON returns `{"ok":true}` or
  `{"ok":false,"error":"..."}` (HTTP 400/500 allowed).
- Auth: the daemon holds one password as a scrypt hash line
  (`scrypt$N$r$p$<salt b64>$<hash b64>`, from `pi-webchat-hash-password`) in
  `--password-file PATH`; `--no-password` serves everyone instead (pass
  approvals refuse to start that way). The shell and its assets are public.
  - `POST /api/login` with `{"password":"..."}` (JSON, same origin) returns
    `{"token","expiresAt"}`; 401 on a wrong password, 429 with `Retry-After`
    while locked out (each consecutive failure doubles a daemon-wide lock from
    1 s, capped at 60 s, forgotten after 15 quiet minutes).
  - Every other `/api/*` request, the stream included, needs
    `Authorization: Bearer <token>` and gets 401 with `WWW-Authenticate: Bearer`
    otherwise. No cookie is ever set.
  - Sessions are opaque random tokens in the daemon's memory (a restart signs
    everyone out). One ends after `--session-idle` seconds without use
    (default 900) or `--session-max-age` seconds after login (default 172800),
    whichever comes first; the daemon then closes its stream.
  - Use renews it: every request except the stream and its keepalives.
    `POST /api/session/touch` renews it on its own and returns `{"ok","expiresAt"}`;
    the page sends one on user input at most once a minute.
  - `POST /api/logout` ends the session and closes its stream.
  - The page keeps the token in `sessionStorage` and reads the stream with
    `fetch`, since `EventSource` cannot send the header.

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


### Extension history transport

The extension announces `{"op":"hello","session":SessionMeta,"snapshotProtocol":1}`
and then sends one history as:

```json
{"op":"snapshotStart","sessionId":"...","snapshotId":"17"}
{"op":"snapshotChunk","sessionId":"...","snapshotId":"17","messages":[WireMessage]}
{"op":"snapshotEnd","sessionId":"...","snapshotId":"17"}
```

The snapshot id is scoped to its socket and changes for every resync. Chunks
are at most 1 MiB unless one message needs a larger frame; no frame may exceed
8 MiB. The extension yields between chunks. It sends only the newest 2000
messages and applies the daemon's 100000-character string-field limit before
serializing them. Oversized base64 image data becomes a readable text block
rather than invalid, truncated base64. A message that still cannot fit becomes
a readable placeholder with the same role and, for a tool result, the same
`toolCallId` and `toolName`; live `message` and `partial` events follow the same
rule.

A marked hello is not published as a session until its history commits. The
daemon buffers at most 256 MiB of history and intervening state frames per
socket, publishes the assembled history once, then applies intervening events
in arrival order. Chunks never appear as complete snapshots to browsers. A
close, replacement start, or mismatched/stale piece discards staging; exceeding
the staging bound closes that socket. A `removed` event takes effect
immediately instead of being stranded behind an unfinished history.

The daemon still accepts the legacy unmarked hello and single
`{"op":"snapshot","sessionId":"...","messages":[WireMessage]}` frame. An
unmarked hello is published immediately for older extensions that send no
history. Older daemons ignore the new operations without closing the socket:
a new extension therefore stays connected and live events continue, but full
history requires the new daemon. It does not fall back to a potentially
oversized legacy frame. Reconnect backoff doubles from 500 ms to 10 s and resets
only after a connection remains useful for five seconds.

### On-demand files

The pi extension registers `share_file(path, title?)`. Relative paths resolve
against the session cwd. A successful call records only
`details.file = {path,name,title?,mimeType,size,sha256}` and a one-line text
result: the path is absolute, size is at most 50 MiB, and the SHA-256 is
computed by streaming. The model is told that the file must stay in place
because it is read when opened. Directories, devices, FIFOs, missing files and
larger files are errors; nonblocking open prevents a FIFO from hanging the
call.

A browser downloads that result with
`GET /api/file?session=<sessionId>&id=<toolCallId>`. The extension looks up a
successful, non-error `toolResult` with that exact id and `toolName:
"share_file"` on `sessionManager.getBranch()`. This branch entry is the only
authorization and the only persistent registry, so downloads work after pi
restarts and resumes a session. Entries from another tool, another branch, or
an errored result do not authorize a read.

The daemon allocates a random `requestId` and talks to the owning extension
over the existing newline-JSON unix socket:

```json
{"op":"fileOpen","sessionId":"...","requestId":"...","fileId":"toolCallId"}
{"op":"fileNext","sessionId":"...","requestId":"..."}
{"op":"fileClose","sessionId":"...","requestId":"..."}
```

The extension reopens the recorded path, requires a regular file no larger
than 50 MiB, and recomputes its digest before replying. It then serves from
that same open handle, always closing it on completion, error, cancellation,
socket close or session shutdown:

```json
{"op":"fileMeta","sessionId":"...","requestId":"...","name":"report.pdf","mimeType":"application/pdf","size":123,"changed":false}
{"op":"fileChunk","sessionId":"...","requestId":"...","data":"base64"}
{"op":"fileEnd","sessionId":"...","requestId":"..."}
{"op":"fileError","sessionId":"...","requestId":"...","code":"not_found|gone|too_large|not_a_file|failed","message":"..."}
```

`changed` says whether the current digest differs from the shared result; the
current bytes are still served. The bytes sent are hashed too: a file rewritten
during the transfer ends in `fileError`, never in a complete download. A file deleted after sharing is `gone`, while
an unknown or unauthorized tool result is `not_found`. A chunk contains at
most 256 KiB of raw bytes. Transfer is pull-based: exactly one chunk per
`fileNext`, and the daemon sends the next pull only after the HTTP response
drains, for at most 60 seconds (`fileStallMs`) so a stalled browser cannot keep
a transfer slot. It waits at most 15 seconds for metadata and for each requested chunk
(the timeout is injectable in `DaemonOptions`). An older extension that ignores
these frames therefore produces 504 rather than hanging the request.

The daemon accepts file replies only on the socket and for the session and
`requestId` that opened them. It never opens, stats or resolves an extension-
or browser-supplied path, writes no downloaded file or cache, and buffers at
most the current chunk. It enforces both the 50 MiB cap and `fileMeta.size`;
an oversized, malformed, overlong or short transfer destroys the HTTP response
so truncation cannot look successful. Extension names, MIME types and error
strings are length-checked and otherwise untrusted. The extension's MIME type
is deliberately not used as the download content type.

A successful response has `Content-Type: application/octet-stream`,
`Content-Length`, `Content-Disposition: attachment` with a safe ASCII
`filename` and RFC 5987 `filename*`, `X-Content-Type-Options: nosniff`,
`Content-Security-Policy: sandbox; default-src 'none'`, `Cache-Control:
no-store`, and `X-File-Changed: true|false`. Errors use the usual JSON shape.
Statuses are 400 (missing parameters), 404 (unknown session or `not_found`),
410 (`gone`), 413 (`too_large`), 415 (`not_a_file`), 502 (`failed` or an
invalid reply), 503 (extension disconnected), 504 (timeout), and 429 (more
than eight concurrent transfers). Browser disconnect sends `fileClose`;
extension disconnect, daemon shutdown, logout, and idle or maximum-age login
expiry also abort the transfer.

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
