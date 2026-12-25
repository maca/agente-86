# pi-webchat — implementation spec

Cleanroom port of pi-websession's idea: watch and drive running pi sessions from
a browser, with an idiomatic Elm front end and a small Node daemon.

No code is copied from pi-websession. The wire protocol below is its own
contract, implemented independently on both sides.

## Layout

```
elm.json                     application, source dirs ["frontend/src"], tests in tests/
frontend/src/Main.elm        Browser.element + ports (serverEvent)
frontend/src/PiWebchat/      public modules: Protocol, Session, App, Transcript,
                             Composer, Tool, Markdown, Highlight, Diff, Ansi
frontend/src/PiWebchat/Internal/  implementation modules (parsers, highlights,
                             diff algorithm, view helpers)
frontend/static/index.html   page shell, fetch-based SSE glue -> port serverEvent
frontend/static/styles.css   mobile-first styles
tests/                       elm-test modules
review/                      elm-review config
backend/src/protocol.ts      shared wire types
backend/src/daemon.ts        host daemon: HTTP + SSE + unix socket ingest
backend/src/auth.ts          password hash, in-memory sessions, login backoff
backend/src/extension.ts     pi extension: attached to a running session
backend/tests/               node --test
```

Rules:

- Public Elm modules expose a small API and opaque types where useful; anything
  that is an implementation detail lives under `PiWebchat.Internal`.
- Code written for this repo is original. pi-websession is a feature reference
  only, never a source to copy from.
- Backend: Node standard library only, TypeScript run directly by Node ≥ 23
  (`node file.ts`), no build step, no dependencies.
- Extension never blocks pi: unix socket writes are async, outbound queue is
  bounded (drop + resync on overflow), no secret reads, no sync fs/child
  processes in hot paths.

## Wire protocol (`docs/PROTOCOL.md` is the same text)

Browser ↔ daemon over same-origin HTTP.

- `GET /` serves `frontend/static/index.html` (+ `main.js`, `styles.css`).
- `GET /api/stream` is an SSE stream of server events. Every line is
  `data: <json>\n\n`. Unknown event types must be ignored by clients.
- `GET /api/snapshot?session=<id>` returns a Snapshot.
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
 "usage":{"input":0,"output":0,"cost":0},"contextPercent":0,
 "compacting":false,"pid":123,"parentId":null,"updatedAt":0}
```
Only `id` is required; every other field is optional and has a default.

`ToolState`: `{"toolCallId","toolName","status":"running|done|error","partial?","startedAt","durationMs?"}`.

`Snapshot`: `{"meta":SessionMeta,"messages":[WireMessage],"partial":WireMessage|null,"tools":[ToolState]}`.

### Server events (SSE)

```json
{"t":"sessions","sessions":[SessionMeta]}
{"t":"meta","sessionId":"...","meta":SessionMeta}
{"t":"message","sessionId":"...","message":WireMessage}
{"t":"partial","sessionId":"...","message":WireMessage|null}
{"t":"delta","sessionId":"...","contentIndex":0,"kind":"text|thinking","delta":"..."}
{"t":"tool","sessionId":"...","tool":ToolState}
{"t":"notice","sessionId":"...","level":"info|warning|error","text":"..."}
{"t":"removed","sessionId":"..."}
```
`meta` always carries the full SessionMeta. `partial` carries the whole partial
assistant message (structural change); `delta` appends to the content block at
`contentIndex` of the current partial (text or thinking). A committed
`message` with role assistant clears the partial; a committed toolResult
clears the matching live ToolState.

### Commands (POST /api/command)

```json
{"sessionId":"...","action":"prompt","text":"...","mode":"steer|followUp"}
{"sessionId":"...","action":"abort"}
{"sessionId":"...","action":"compact","text":"optional focus"}
{"sessionId":"...","action":"new"}
{"sessionId":"...","action":"model","model":"provider/id"}
{"sessionId":"...","action":"thinking","level":"high"}
```

## Extension ↔ daemon

Unix socket at `~/.local/state/pi-webchat/agent.sock` by default (daemon
`--sock`, extension `PI_WEBCHAT_SOCK` override), newline-delimited JSON, both
directions.
Extension → daemon:

- `{"op":"hello","session":SessionMeta}` on connect and on changes.
- `{"op":"snapshot","sessionId","messages":[WireMessage]}` on connect.
- `{"op":"event","sessionId", ...server event fields without sessionId...}`
  for meta / message / partial / delta / tool / notice / removed.
- `{"op":"image", ...}` optional (skip for MVP; images inline in messages).

Daemon → extension:

- `{"op":"command", ...Command}`.

The daemon keeps per-session state (meta, messages, partial, tools) so a browser
connect does not disturb the extension. A session id is owned by the first live
connection that sends `hello` for it: frames for that id from other connections
are ignored, commands go only to the owner, and ownership is released (marking
the session offline) when the owner disconnects.

## Elm module contracts

`PiWebchat.Protocol` (written, stable):
- types `Block`, `Message`, `Usage`, `SessionMeta`, `SessionStatus`, `ToolState`,
  `ToolStatus`, `Snapshot`, `ServerEvent`, `Command`, `CommandAction`
- `decodeServerEvent : Decode.Value -> Result String ServerEvent`
- `decodeSnapshot : Decode.Value -> Result String Snapshot`
- `decodeSessionMeta : Decode.Decoder SessionMeta`
- `encodeCommand : Command -> Encode.Value`
- `metaDecoder : Decode.Decoder SessionMeta` (re-exported)

`PiWebchat.Session`:
- `type Session` (opaque)
- `fromSnapshot : Snapshot -> Session`
- `id : Session -> String`, `meta : Session -> SessionMeta`, `messages : Session -> List Message`,
  `partial : Session -> Maybe Message`, `tools : Session -> List ToolState`
- `setMeta : SessionMeta -> Session -> Session`
- `apply : ServerEvent -> Session -> Session` (events for other sessions ignored)
- `toolFor : String -> Session -> Maybe ToolState`

`PiWebchat.Markdown`: `toHtml : String -> Html msg`.
`PiWebchat.Highlight`: `block : String -> String -> Html msg` (language, code).
`PiWebchat.Diff`: `view : String -> Html msg` (unified diff text).
`PiWebchat.Ansi`: `toHtml : String -> Html msg`.

`PiWebchat.Transcript`: `view : Bool -> Bool -> Session -> Html msg`
(args: thinking expanded, tool outputs expanded; renders `messages`, `partial`
and `tools`).
`PiWebchat.Tool`: `card : ToolState -> Message -> Html msg` etc. (internal use ok).
`PiWebchat.App`: `Model`, `Msg`, `init : Flags -> (Model, Cmd Msg)`,
`update : Msg -> Model -> (Model, Cmd Msg)`, `view : Model -> Html Msg`,
`subscriptions : Model -> Sub Msg`.
`Main.elm`: ports and Browser.element wiring.

Backend API used by tests:
- `daemon.ts` exports `startDaemon(options)` returning `{port, close, ...}` for
  integration tests; CLI entry runs when invoked directly.
- extension logic in a testable class/function with a mock pi API.

## Testing

Local (sandbox): `ELM_HOME=$PWD/.elm-home nixbin elm make frontend/src/Main.elm --output=frontend/static/main.js`,
`ELM_HOME=$PWD/.elm-home nixbin elm-test`, `nixbin elm-review`, backend
`node --test backend/tests/`.

VM: the same commands plus browser smoke test with Chromium (chrome-ctl).
