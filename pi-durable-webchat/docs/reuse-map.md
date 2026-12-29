# pi-durable-webchat reuse map

Pointers are `path:line` relative to `agente-86/`. Classic = `pi-webchat/`.
Spec = `flake/docs/pi-durable-webchat.md`.

## 1. Backend module inventory (pi-webchat/backend/src/)

| File | Role | Verdict |
|---|---|---|
| `daemon.ts` | Host daemon: HTTP + SSE + unix-socket ingest; SessionHub, auth, routes, approvals. Does **not** spawn pi — pi attaches via the extension. | CLASSIC-ONLY (thin rewrite for durable) |
| `protocol.ts` | Wire types + validation: capabilities, Command, ExtensionFrame, frame encode/decode. | **PRODUCT-NEUTRAL** — extract as-is |
| `extension.ts` | pi extension: connects pi→daemon socket, forwards lifecycle events, handles commands/approvals/files. | MIXED (framing neutral, pi-API glue classic) |
| `extension-core.ts` | `ExtensionCore` class: event→frame mapping, bounded queue, command dispatch, hello/snapshot emission. | MIXED (mostly neutral) |
| `auth.ts` | scrypt password check, in-memory token sessions, login backoff, idle/maxAge. | **PRODUCT-NEUTRAL** |
| `hash-password.ts` | CLI: prints a scrypt hash line. | **PRODUCT-NEUTRAL** |
| `files.ts` | File sharing between pi process and daemon (fileMeta/Chunk/End). | MIXED |
| `agents.ts` | Global agent registry + lifecycle event mapping. | MIXED |
| `queue.ts` | AgentSession capture + queue source bridging. | CLASSIC-ONLY (private pi API capture) |
| `tasks.ts` | Task source creation. | MIXED |
| `sandbox.ts`, `approval-links.ts` | Sandbox pid-namespace matching for approval attribution. | CLASSIC-ONLY |
| `daemon-files.ts`, `download-tickets.ts`, `pass-approvals.ts`, `unlock-command.ts` | Download tickets, pass-sandbox gate subscription, SSH unlock text. | CLASSIC-ONLY (pass/ssh specific) |

### daemon.ts internal seams
- `createHub` / `DaemonOptions` / `Daemon` — session registry & options — `daemon.ts:556`
- Auth wiring (password file, token check) — `daemon.ts:1226-1299`
- HTTP route dispatch (login/logout/snapshot/command/stream/approvals/download/file/static/health) — `daemon.ts:1226-1390`
- Command authorization via `commandAllowed(capabilities)` — `daemon.ts:1347-1378`
- SSE stream (`text/event-stream`) — inside `daemon.ts:1299-1347`
- Extension unix-socket server + `liveOwner` + `commitHello` — `daemon.ts:776-880`
- `handleFrame` extension-frame dispatch — `daemon.ts:879-1036`
- Approvals init (pass gate subscription) — `daemon.ts:776-853`
- No `child_process`/`spawn` — pi processes run externally and connect in.

## 2. Browser API

Auth: POST login (password → opaque bearer token in daemon memory), token held in
`sessionStorage` (per-tab, matches "only in that tab"), sent as `Authorization: Bearer`.
Idle 15 min / max age 48 h (`auth.ts`, `daemon.ts` login routes).

HTTP endpoints (`daemon.ts:1226-1390`, `docs/PROTOCOL.md:5`):
- `GET /` — serves `frontend/static/index.html` (+ `main.js`, `styles.css`)
- `POST /api/login`, `POST /api/logout`
- `GET /api/snapshot` → `Snapshot`; `POST /api/command` → `Command`
- `GET /api/stream` → SSE of `ServerEvent` frames
- approvals: `GET /api/approvals`, `POST /api/approval` (Allow/Deny)
- files/downloads: `GET /api/file/:session/:id`, `GET /api/download/:ticket`

`Snapshot` — `protocol.ts:189-199`. `SessionMeta` (id, name, model, thinking,
capabilities) — `protocol.ts:81-114`. `WireMessage`/`Block` — `protocol.ts:114-189`.

`SessionCapabilities` (8 booleans: `prompt steer followUp abort compact newSession
model thinking`), built by `capabilitiesFor` — `protocol.ts:24-56`. Elm hides UI
per flag; a read-only session has all false.

`Command` (discriminated `action`) — `protocol.ts:211-228`:
`prompt(text) | abort | compact(text?) | clearQueue | new | model(model) | thinking(level)`.

## 3. Extension <-> daemon wire

- Transport: **unix socket**; path = `PI_WEBCHAT_SOCK` else `defaultSocketPath()`
  (`~/.local/state/pi-webchat/agent.sock`) — `protocol.ts:12`, `extension.ts:73`.
- Framing: **newline-delimited JSON** (`encodeExtensionFrame` = `JSON.stringify+'\n'`,
  `decodeFrameLine` = `JSON.parse`) — `protocol.ts:769-783`; `MAX_FRAME_BYTES` 8 MiB `protocol.ts:8`.
- pi side connects with `net.createConnection` — `extension.ts:1,202`; reads utf8,
  splits on `\n` (`extension.ts:208-232`).
- `ExtensionFrame` ops — `protocol.ts:228-244`: `hello{session,snapshotProtocol}`,
  `snapshot`, `snapshotStart/Chunk/End`, `tasks`, `queue`, `agents`, `approval`,
  `event`, `command`, plus file ops `fileOpen/fileNext/fileClose` and `fileMeta/Chunk/End/Error`.
- Reconnect: exponential backoff 500 ms → 10 s, reset after 5 s stable —
  `extension.ts:79-83, scheduleReconnect:connect`.
- Handshake: extension sends `hello` with `SessionMeta`; daemon `commitHello`
  binds socket↔session — `daemon.ts:776-880`.
- **Functions to extract for a durable control-socket adapter**: `encodeExtensionFrame`,
  `decodeFrameLine`, `decodeExtensionFrame`, `decodeCommand`, `commandAllowed`,
  `defaultSocketPath`, `truncateFields` (`protocol.ts`); socket connect/backoff
  loop from `extension.ts:connect` (lines 202-273) minus the pi-`ExtensionAPI`
  glue. These live wholly in `protocol.ts` + `extension.ts`.

## 4. Frontend

- Elm **0.19.2**, `source-directories: ["frontend/src"]`, entry `Main.elm` —
  `pi-webchat/elm.json`.
- `Main.elm` = ports + `Browser.element`; `PiWebchat.App` owns `Model/Msg/
  init/update/view/subscriptions` — `SPEC.md:180-185`.
- Wire decoding lives in `PiWebchat.Protocol.elm` (Command encoder, capability
  decoder, snapshot/wire decoders).
- Product-specific: model picker, approvals panel, tasks panel, files/downloads,
  thinking/compact/new toggles — all gated by `SessionCapabilities` flags
  (`capabilitiesFor`, `protocol.ts:24-56`).
- Slots: research toggle → `PiWebchat.Composer.elm` (Msg list + view, beside
  thinking/model controls). Rename/delete chat → `PiWebchat.App.elm` session
  drawer/`sessionRow` (currently `SelectSession`/`NewSession` only; add
  `RenameSession`/`DeleteSession` Msg + route). File download cards →
  `PiWebchat.Files.elm` viewer.

## 5. Build / packaging

- `pi-webchat/darwin.nix`: daemon = `writeShellApplication` running
  `node backend/src/daemon.ts --host 127.0.0.1 --port 8787 --sock $state/agent.sock
  --static frontend/static --password-file … --session-idle/--session-max-age
  --pass-scope/--pass-ssh-host` — `darwin.nix:16-40`; node = `nodejs_24 || nodejs_22`.
- `hash-password` CLI also packaged — `darwin.nix:42-55`.
- launchd user agent `org.nixos.pi-webchat`, kickstarted post-activation —
  `darwin.nix:100-135`.
- Extension staged via home-manager to `~/.pi/agent/extensions/pi-webchat.ts`,
  a 3-line wrapper importing `backend/src/extension.ts` — `darwin.nix:118-137`.
- **Elm is not built by nix**: `main.js` is produced by the dev with
  `ELM_HOME=$PWD/.elm-home elm make frontend/src/Main.elm --output=frontend/static/main.js`
  (`SPEC.md:192`, `README.md:44`); nix only serves the prebuilt file. No npm deps.
- Sibling `pi-durable-webchat/darwin.nix` needs: same `writeShellApplication`
  daemon pattern but a durable daemon + npm deps (`@earendil-works/pi-durable`,
  etc.) via `buildNpmPackage`/`pi-extensions.nix`-style lockfile; same launchd +
  password-file + static serving; its own extension stub. Classic assumptions to
  drop/rename: `pi-webchat/` path checks, `--pass-scope`/`--pass-ssh-host`, port 8787.

## 6. Minimal extraction plan

Suggested shared tree under `pi-webchat/shared/` (or a new top-level `shared/`):

```
shared/
  protocol.ts      <- protocol.ts (wire types, encode/decode, capabilities)
  auth.ts          <- auth.ts (scrypt + token sessions)  [already neutral]
  hash-password.ts <- hash-password.ts
  socket-client.ts <- new: extract connect/backoff/newline framing from extension.ts:connect
```

Interfaces to add (additive; classic behavior unchanged):
- authenticated connection binding: already `hello`+`commitHello`; make the
  durable adapter reuse `ExtensionFrame` unchanged.
- `research` toggle: new `Command` variant `{action:"research", level:string}` +
  a `SessionCapabilities.research` flag; classic sets it false.
- rename/delete chat: new `Command` variants (`rename`, `delete`) or dedicated
  HTTP routes; classic leaves them unadvertised (capability off).
- paging: `snapshotStart/Chunk/End` already support chunking (`protocol.ts:228-244`),
  add an offset/cursor field — backward compatible.

### pi customization sharing (terminal / classic / durable)
Shareable (product-neutral):
- `sandbox/sbpl.nix` — pure SBPL DSL (`render/allow/deny/subpath/literal/regex`), no pi deps.
- `sandbox/seatbelt-sandbox.nix` + `bwrap-sandbox.nix` — generic containment
  builders (process/fs/env); reuse the base, drop credential/network allow-lists.
- `pi-webchat/backend/src/protocol.ts`, `auth.ts`, `hash-password.ts` — as above.
- `pi/extensions-check.nix` — reusable pattern (tsc `--experimental-strip-types`
  test harness) for type-checking *any* extension dir; swap the `piMonorepo`
  path for the durable runtime's `.d.ts`.

Must NOT be shared:
- `pi/extensions/*.ts` (`write-gate.ts`, `pi-magit.ts`) and the `gherkin-qa.ts`
  vendored extension — they import `@earendil-works/pi-coding-agent` /
  `@earendil-works/pi-tui`; **pi coding-agent extensions do not load in
  pi-durable**. The durable extension stub must target
  `@earendil-works/pi-durable`, not `pi-coding-agent`.
- `pi/package.nix` (vendored pi-coding-agent buildNpmPackage), `pi/pp.nix`
  (handoff tool), `harness/pi-code-darwin.nix`, `harness/pi-panes.nix`,
  `harness/pi-remote-control-patch.mjs`, `sandbox/agent-linux.nix` — pi-TUI/harness-specific.
- `pass-sandbox/` gate/ssh pieces are credential-specific; only the approval
  *record* shape is reusable, not the pass store plumbing.

### Elm decision
**One Elm build, driven by server capabilities per chat — no separate classic/
durable artifact.** The Elm compiler does not force a split: capabilities already
gate every product-specific control, so durable is just a capabilities set
(`research:true`, `model:false`, etc.). A second artifact would need a second
`elm.json`, a second `Main.elm`, and duplicated modules for no gain. Nix adds no
awkwardness because nix does not build Elm at all today (main.js is prebuilt and
served) — the only friction would be *introducing* `elm make` into nix, which is
optional either way. One build is simpler.

## 7. Five riskiest unknowns

1. **Durable runtime extension API ≠ pi-coding-agent API.** The classic extension
   imports `@earendil-works/pi-coding-agent` and private `AgentSession` capture
   (`extension.ts:1-19`, `queue.ts`); pi-durable has a different surface. File to
   check first: `extension.ts:1-19` + `queue.ts` (AgentSession capture).
2. **Session identity/model differs.** `SessionMeta`/capabilities assume one
   model + thinking per session (`protocol.ts:81-114`); durable's multi-model /
   research model may not map. See `protocol.ts:211-228` (Command) + `24-56`.
3. **Daemon↔extension ownership inversion.** Classic daemon never spawns pi;
   pi connects in. Durable may want the daemon to *own* the durable worker.
   Rework site: `daemon.ts:776-880` (socket server + `liveOwner`).
4. **SSE/snapshot shape for paged transcripts.** Chunking exists
   (`snapshotStart/Chunk/End`, `protocol.ts:228-244`) but is untested for cursor
   paging; `Snapshot` (`protocol.ts:189-199`) has no pagination field.
5. **Nix npm-dep packaging.** Classic has zero npm deps; durable adds
   `@earendil-works/pi-durable` etc. The proven pattern is `harness/pi-extensions.nix`
   + `pi/package.nix` (`buildNpmPackage`), but wiring it into a sibling
   `darwin.nix` is unproven. See `pi-webchat/darwin.nix:16-40` vs `pi/package.nix`.
