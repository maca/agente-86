# Implementation contract

How the parts of pi-durable-webchat fit together. The design and its reasons are in
`~/nix/flake/docs/pi-durable-webchat.md`; pi-durable API notes are in `spike.md` and a working
example in `../spike/spike.mjs`. Where this file and the design differ, this file wins.

## Processes

```
browser -- HTTP/SSE --> classic startDaemon() (pi-webchat/backend/src/daemon.ts), in-process
                            ^ classic ExtensionFrame JSONL over <state>/daemon/agent.sock
                        supervisor (pi-durable-webchat/backend/src/)
                            |-- <state>/r/<short>/control.sock   filtered frames
                            |-- <state>/r/<short>/model.sock     ModelRelay
                            `-- <state>/r/<short>/research.sock  ResearchSocket, only while on
                        launcher (Seatbelt/bwrap) -> worker.ts, one per running chat
```

The daemon has no npm dependencies and runs from the checkout. The worker runs from the Nix
store, because its sandbox cannot read the checkout.

## Launch

`<launcher> --root DIR --state DIR --scratch DIR --sock-dir DIR`

- root: the instance directory. state: `<state>/chats/<id>`. scratch: `<state>/scratch/<id>`.
- The environment is scrubbed by the launcher, which sets HOME, TMPDIR, SCRATCH, PATH, LANG.
- Everything else arrives as one JSON line on stdin, after which stdin is closed:

```
{ "chatId", "credential", "title", "model",
  "systemPrompt",              // base.md + the instance prompt, placeholders still in place
  "environment": { K: V } }    // instance environment, for tools
```

The worker adds to the tools' environment `OPENAI_BASE_URL=unix://<sock-dir>/model.sock` and
`XDG_CACHE_HOME=<scratch>/.cache`. The credential never reaches a tool, file or log.

## Control socket

Newline-delimited JSON. The first line from the worker is `{"op":"auth","chatId","credential"}`.
After that both directions carry classic `ExtensionFrame`s unchanged (`pi-webchat/backend/src/protocol.ts`),
with `sessionId` equal to the chat id. Frame size limit: the classic `MAX_FRAME_BYTES`.

The supervisor drops the connection on a bad credential, a foreign session id, or any op other than
`hello snapshot snapshotStart snapshotChunk snapshotEnd queue event` and the file reply ops. It
overwrites, in `hello` and in events that carry session metadata, everything the daemon owns:
title, research state, capabilities.

Commands to the worker are classic `command` frames; the worker handles at least prompt (including
steer and follow-up), abort and compact, plus `fileOpen`, `fileNext` and `fileClose`.

## Chats and processes

- A chat is always listed. While no worker runs, the supervisor owns its session towards the classic
  daemon, so it stays visible.
- A worker starts when the chat is opened, on a command, or at daemon startup if it had unfinished
  work. It stops after 15 idle minutes. A crash restarts it with backoff; after 5 crashes in a row the
  chat shows an error and waits for the user.
- Commands received while a worker starts are queued in order and delivered once it is ready.

## HTTP

Behind the classic login and origin checks, added through one hook in `DaemonOptions`; with no hook
the classic product behaves exactly as before.

| Request | Body | Reply |
|---|---|---|
| `GET /api/durable` | | `{"durable":true,"name"}`; anything else means a classic server |
| `POST /api/durable/chats` | `{}` | `201 {"id"}` |
| `POST /api/durable/chats/:id/open` | `{}` | `204` |
| `PATCH /api/durable/chats/:id` | `{"title"?, "research"?}` | `204` |
| `DELETE /api/durable/chats/:id` | | `204` |

Errors are `{"error": "message"}` with a 4xx status.

`SessionMeta` gains an optional `research: boolean`. `SessionCapabilities` gains optional
`research`, `rename` and `delete`. All are absent for classic sessions.

## Files and tests

- Tests use `node:test`. Unix sockets are refused under `/tmp` in the agent sandbox and paths are
  limited to 104 bytes, so create temporary directories in the package directory and remove them.
- `sandbox-exec` cannot run inside the agent sandbox. Never report a sandbox property as tested.
