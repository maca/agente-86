# pi-webchat

A cleanroom web interface for pi coding sessions: an idiomatic Elm front end
and a small Node daemon. Attach to running terminal sessions, watch them live
(streaming text, thinking, tool cards, diffs, code highlighting), and drive
them (prompt, steer/follow-up, abort, compact, model and thinking pickers).

The feature set follows scottjab/pi-websession; the implementation is original
and the wire protocol is ours (see `docs/PROTOCOL.md`). Queued steer/follow-up
messages are shown with their real pi content, order and delivery lifecycle;
the extension adapter observes `AgentSession.subscribe`/`queue_update` and uses
`getSteeringMessages`, `getFollowUpMessages` and `clearQueue` from the public
session API.

## Layout

```
frontend/src/Main.elm              Browser.element + SSE port
frontend/src/PiWebchat/App.elm     page state, sessions, commands
frontend/src/PiWebchat/Protocol.elm  wire types, decoders, command encoders
frontend/src/PiWebchat/Session.elm   opaque session state reducer
frontend/src/PiWebchat/Approvals.elm pass-sandbox prompts (Allow/Deny, cold SSH)
frontend/src/PiWebchat/Auth.elm      password sign-in, bearer headers, sign-out
frontend/src/PiWebchat/Transcript.elm, Tool.elm, Composer.elm
frontend/src/PiWebchat/Markdown.elm, Highlight.elm, Diff.elm, Ansi.elm
frontend/src/PiWebchat/Internal/   implementation modules behind the public ones
frontend/static/                   index.html shell, styles.css, built main.js
backend/src/daemon.ts              host daemon: HTTP + SSE + unix-socket ingest
backend/src/auth.ts                password hash, in-memory sessions, login backoff
backend/src/hash-password.ts       pi-webchat-hash-password: prints a hash line
backend/src/extension.ts           pi extension attached to a running session
backend/src/extension-core.ts      event mapping, bounded queue, command dispatch
backend/src/protocol.ts            shared wire types and validation
tests/                             elm-test suites; darwin-module.nix checks the launch script
docs/                              PROTOCOL.md, STYLE.md, VM.md
```

## Build and test

Elm (0.19.2) and Node 24 are enough; no npm dependencies.

```sh
export ELM_HOME=$PWD/.elm-home
elm make frontend/src/Main.elm --output=frontend/static/main.js
elm-test
node --test backend/tests/*.test.ts
```

Run the Elm and Node commands from this directory (`pi-webchat/pi-webchat`
inside the umbrella repo). The Linux VM used for review runs the same
commands; see `docs/VM.md`.

## Run

On coatlicue the daemon runs as a launchd user agent (nix-darwin
`local.piWebchat.enable`; the module is `pi-webchat/darwin.nix` and `checkout`
names the repo root). The page asks for a password; `passwordFile` holds its
hash line, made by `pi-webchat-hash-password` (on the PATH with the module), and
must stay unreadable from sandboxes. A login lasts until 15 idle minutes or 48
hours pass (`session.idleTimeout`, `session.maxAge`, in seconds), and only in
that tab. The darwin module installs the pi extension into pi's extensions directory and it
connects to `~/.local/state/pi-webchat/agent.sock`.

Manual run:

```sh
node backend/src/hash-password.ts > /tmp/pi-webchat-password
node backend/src/daemon.ts --password-file /tmp/pi-webchat-password --static frontend/static
```

Approving pass-sandbox prompts from the browser is off unless both are given:

```sh
  --pass-scope /Users/maca/nix           # repeatable; the only scopes served
  --pass-ssh-host coatlicue.tail.internal  # host in the cold-cache SSH command
  --pass-scope-salt NAME                   # PASS_SANDBOX_SCOPE those scopes use
  --pass-gate-sock PATH                    # default ~/.pass-sandbox/gate.sock
```

The daemon subscribes to each scope on the gate's management socket. A
warm-cache prompt is answered with Allow/Deny; a cold cache shows
`ssh -t HOST 'cd DIR && pass-sandbox unlock ENTRY -t 900'` for the user to run,
then retry. The browser never sees a secret or a passphrase field, and the
daemon refuses to enable approvals without a password file.

Prompts appear as cards in the transcript of the session whose pi process ran
the command (matched on the kernel's process ancestry the gate reports; see
`docs/PROTOCOL.md`), with a badge in the sessions drawer and a jump link when
one is out of view. Once resolved, a prompt stays in that transcript as a
one-line record kept in pi's session file.

## Style

The reference is maca/form-toolkit: explicit exposing lists, `@docs` groups,
small public modules with internals under `PiWebchat.Internal`, type
annotations everywhere, and tests at the public API. See `docs/STYLE.md`.

## Known limits

- Custom terminal views (`ctx.ui.custom`, e.g. pi-magit, `/procs`) are not
  mirrored; dialogs from other extensions only show a "terminal is waiting"
  status.
- Cold-cache unlocks need a terminal: the browser only shows the SSH command.
- A prompt is linked to a pi process, not a session within it: sessions sharing
  one process (in-process subagents) all point at the outermost of them. A pi
  in a Linux sandbox with its own pid namespace cannot be matched; its prompts
  fall back to the sessions working inside the scope, marked unattributed.
- Headless `pi --mode rpc` sessions are not started by the daemon; it only
  attaches to running sessions.
- `new` from the browser needs a terminal command context (run `/webchat` in
  the session once).
- Nested pi-subagents children (spawned by a subagent) and workflow-owned
  agents are not linked unless they appear as top-level `subagents:*`
  lifecycle events; top-level children link by the `#<agentIdPrefix>` session
  name suffix (`linkage:"inferred"`). Exact nested/workflow linkage needs
  pi-subagents to expose child metadata or nested lifecycle events to
  extensions, and resuming a finished agent from the browser needs an upstream
  resume API.
- pi's extension API does not forward `queue_update` to `pi.on` handlers and
  does not expose `AgentSession` on `ExtensionContext`. The bundled extension
  adapter captures the session through `AgentSession.prototype.bindExtensions`
  and bridges its public queue methods; if that private capture ever breaks,
  queue changes are omitted rather than invented. The browser can clear queued
  messages (`clearQueue`) but cannot open pi's TUI "edit all queued messages"
  editor, which is InteractiveMode-private.
