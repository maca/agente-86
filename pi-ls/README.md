# pi-ls — pi as a language server

Helix can only be driven by an editor-initiated surface: `:pipe`/`:sh` give a
shell command the selection text and nothing else (no path, no range, no `%{}`
expansions), and there is no plugin API. A language server is the only channel
that knows *where* the cursor is, so this is a language server — not a wrapper,
not a daemon.

## What it does

Three roles, all from one binary:

| role | entry point | surface |
|---|---|---|
| code actions on a selection | `textDocument/codeAction` | rewrite, explain, fix diagnostic, apply the `// pi:` comment above the selection |
| spinner while pi works | `$/progress` | statusline (`editor.lsp.display-progress-messages = true`) |
| the conversation | `workspace/applyEdit` into `.pi/<lane>.md` | a buffer you open with `:vsplit .pi/main.md` |

The conversation is a buffer because helix can grow no other view: no popup, no
panel, no push channel into a window. Typing your next turn into the same buffer
and invoking `pi: send` is the multi-turn input.

## Process model

One resident `pi --mode rpc` child per conversation lane, spawned lazily on the
lane's first turn and reused after that:

    pi --mode rpc --session-id <lane> --session-dir <state>/sessions --name <lane>
    pi --mode rpc --no-session -nt                       # transform: one per turn

A turn is `prompt` → wait for `agent_settled` → `get_last_assistant_text`.
Tool calls surface in the statusline as `$/progress` reports. `--session-id`
is the memory on disk, so an editor restart, a `:lsp-restart` or a crashed
child costs at most one answer; a dead child is respawned on the next turn and
re-attaches to the same session. Turns are serialised per lane by a lock file,
which also guards the lane across two helix instances. `pi.abort` sends the
`abort` command and cancels the turn task; dropping the turn task mid-flight
sends `abort` too, so no detached run keeps burning tokens.

Deliberately absent: sockets/fan-out, ghost text (needs helix PR #14876), and
any attempt to own or observe pi's TUI — the TUI is a separate process that can
attach to the same session file (`pi --session <state>/sessions/<lane>.jsonl`)
when you want the full interface.

## Lanes

A lane is a conversation: `.pi/<lane>.md` for the transcript, `hx-<lane>` for the
session id. `main` is the default; `pi: fork` clones the session into a new lane
and transcript file. `--per-branch` scopes lanes to the git branch.

## Transcript protocol

The server owns the bytes below the last sentinel and nothing else:

    ## you
    …what you typed…
    ## pi
    …the answer…
    <!-- pi: tail -->

- **your turn** = everything after the last `<!-- pi: tail -->`
- **send** = that tail becomes the prompt; the server appends `## pi` + reply and
  a fresh sentinel
- editing history above a sentinel is legal and inert

`applyEdit` only ever touches the tail region or the selected code range, so the
buffer needs no reload and `u` is the review mechanism for code changes.

## Prompt channels

A language server gets no text input, so:

1. the comment above the selection is the instruction (`// pi: use the arena`),
2. fixed actions carry fixed prompts (`explain`, `rewrite`, `fix diagnostic`),
3. free text with no location is the planned `:pipe-to pi-ask …` door (not
   implemented yet: it needs a control socket, since the pipe cannot reach the
   running server).

## Status

Implemented and covered by `cargo test`: capabilities, full-sync document
store, `codeAction` (comment instruction, rewrite, explain, diagnostic fix),
`executeCommand`, `$/progress` begin/report/end, `applyEdit` into the code
range or the lane transcript, `pi.abort`, per-lane transcript creation,
per-lane process lock, `git status` diff for changed files, and the RPC client
itself (command/response correlation, event fan-out, dead-child detection) —
 exercised against scripted `pi --mode rpc` stand-ins in `tests/`.

Not yet: the control socket (`pi-ls ask`), fork lanes, `clone`/`fork` session
commands (the RPC supports them), multi-cursor batching, ghost text.

## Helix wiring

    [language-server.pi]
    command = "pi-ls"
    config = { command = "pi", model = "…", perBranch = false }

    [editor.lsp]
    display-progress-messages = true

Register `pi` as an extra server for every language (a `map` in
`home/programs/helix.nix`), and bind `:vsplit .pi/main.md`, `:reload-all`.

## Non-goals

Ghost-text completion, multi-cursor batches, and tool-call narration are all
deferred: the first needs a client patch, the other two need `--mode json`
parsing that a buffer view does not reward.
