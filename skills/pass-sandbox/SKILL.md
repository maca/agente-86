---
name: pass-sandbox
description: |
  Read and save passwords in the sandbox's gpg-encrypted pass store via the
  `pass-sandbox` CLI, and request the sandbox ssh identity (git/ssh) when it
  is needed. Use whenever the agent needs a credential the user has unlocked
  for this directory, must persist a credential it holds (API tokens, app
  passwords, ...), hits an ssh/git auth failure, or is asked what has been
  reading the user's credentials. Trigger phrases: "read the password", "get
  the token", "what's the password for", "list available credentials", "save
  this token", "store this password", "git push fails", "ssh authentication",
  "who read my password", "audit credential access".
metadata:
  version: "2.5.0"
allowed-tools: Bash
---

# pass-sandbox (read & save passwords, sandbox ssh key)

Credentials are granted per **launch directory**: a sandbox sees exactly what the
user unlocked for its own directory — the shared vault and other directories do
not exist for it. Decrypting prompts for the user's passphrase once per
5-minute window (the host-side agent caches it) — in this pane when it has a
tty (pinentry-tty in a tmux pane; the tmux statusbar shows ⚠ and the terminal
bell rings until answered) — so read what the task needs and group
reads together.

## Rule: if a required credential is inaccessible, STOP and tell the user

Never guess a secret, retry in a loop, fabricate credentials, or silently
improvise around a missing one. Report exactly what is missing and the host
command that fixes it:

- **Entry not in `pass-sandbox find ''`** (and nothing similar in `grep`) →
  find/grep list exactly what this directory can read. To see whether the entry
  exists at all, look at `pass-sandbox locked` (the whole vault catalog, names
  only) or `pass-sandbox ls` (🔒 = in the vault, not granted here). The refusal
  from `show` names the remedy too:
  - **locked here** (in the catalog, not granted) → the user runs, **in the
    project directory**, `pass-sandbox unlock <entry>` (the first unlock creates
    that directory's scope);
  - **nowhere** (`copy` in the refusal) → the user imports it on the host first:
    `pass-sandbox copy <host-entry>`.
  A locked entry is never readable from the sandbox — the unlock is what makes
  it readable, not a formality around a read you can force.
- **`pass-sandbox show <entry>` seems to hang** → a passphrase prompt is
  waiting (in a tmux pane or on the asking tty); they must approve or
  cancel it. The passphrase is then cached for an idle hour (a day at most,
  `max-cache-ttl`), but each *command*
  that reads a secret still gets its own Allow/Deny. To make a loop silent,
  ask the user to run `pass-sandbox gpg unlock` (host side, in the directory)
  once; for one specific entry, `pass-sandbox unlock <entry> -t <secs>` opens
  the same kind of window for just that entry (one pinentry at unlock time,
  then reads of it need neither passphrase nor approval until it lapses).
  Never retry in a loop.
- **`lock`/`unlock`/`copy` refuse with "from inside a sandbox"** → they are
  host-side commands. Ask the user to run them, and name the directory
  (`pass-sandbox scope` prints it).
- **`ls`/`scope` prints a `wiring  : STALE` block** → the agent for this directory
  was started by an older pass-sandbox build (a conf is read at agent start), so
  its pinentry dialog will be un-annotated or show a stale cache TTL. In a session
  that itself predates the build doing the reading, this can never clear — the
  comparison is against that session's own build — so do not chase it: the
  actionable line in the same header is `ssh: up, no key` / `up, key loaded`. For
  the agents themselves, relay the `pass-sandbox scope refresh --for <directory>`
  line it prints — host side.
- **`scope` prints `gpg: down` / `ssh: down`** → this directory's agents are not
  running (a reboot, a `clear`, or a session that outlived them). Host side:
  `pass-sandbox scope prepare --for <directory>` stages, starts both agents and
  asks the gate to reopen the sockets.
- **`ls ~/.pass-sandbox/scopes/<key>/gate` says "No such file or directory"** →
  inside a sandbox that tree is deny-by-default: the two sockets are reachable
  by path, not listable. It says nothing about the gate.
- **ssh/git auth failure** → ask the user to run `pass-sandbox ssh unlock`, on the
  **host**, in the directory this sandbox was *launched* from — read it off
  `pass-sandbox scope` (the one scope command that works inside a sandbox): its
  first line is `scope : <dir>`, the next says whether a key is loaded. Every
  directory has its own agent, so unlocking a parent checkout, or a submodule you
  happen to be working in, leaves this sandbox empty.
  - `ssh` inside a sandbox is itself a gate request (the command runs under the
    gate, which asks before forwarding a signature). `ssh-add -l` reaching the
    agent and printing "no identities" means the *scope's* agent is empty — never
    loaded for **this** directory, or its TTL ran out (1 h by default; `-t 0`
    keeps it until `pass-sandbox ssh lock`).
  - A loaded key is host-side **memory**, not a file: relaunching the sandbox
    changes nothing about it, and any restart of that directory's agent
    (`scope refresh` after a rebuild, `scope agent down|up`, `clear`) drops it.
    Asking for the unlock again is always the remedy.
- **`gh` says it is not authenticated** → the token is not granted to this
  directory. Ask the user to run, in the project directory,
  `pass-sandbox copy gh/github-token` (once, if the vault lacks it; the shim
  also accepts `github-token`) then
  `pass-sandbox unlock gh/github-token`. Every `gh` invocation reads the token
  like any other entry — one pinentry per invocation — so a hang means a dialog
  is waiting on the user's screen.

```bash
pass-sandbox <entry>              # read it: anything that is not a
                                      subcommand is an entry name
pass-sandbox show <entry>         # the same thing, spelled out
pass-sandbox ls                # scope, agents and entry tree for THIS directory
                               # (🔒 = in the vault, not granted here)
pass-sandbox show <entry>      # decrypt — prompts for the passphrase (tmux pane)
pass-sandbox grep <pattern>    # search entry names
pass-sandbox find <pattern>    # find readable entries by name
pass-sandbox locked            # the vault catalog, names only (sealed here)
pass-sandbox otp <entry>       # TOTP from a stored otpauth:// entry
pass-sandbox scope             # just the scope header (key, directory, agents)
```

**Listing for yourself:** `pass-sandbox find ''` — every entry this directory
can read, one bare name per line — or `grep <pattern>` to filter. The other
half of the picture is `pass-sandbox locked`: the vault catalog as bare names,
what is sealed here and needs an `unlock` before any read. `ls` and `scope` are
for the human: a decorated tree (🔒 = locked here) plus a scope/agent banner.
`find '*'` matches **one path segment** only, so it is not "all"; an empty
pattern is.

Host side, run these in a project directory to see what a sandbox there would
get; `pass-sandbox scope agent status` covers every directory at once.

## Saving (agents are allowed to do this)

```bash
pass-sandbox insert <entry>        # prompts on stdin; or:
printf '%s\n' "$secret" | pass-sandbox insert -m <entry>
pass-sandbox generate <entry> 32   # store a random 32-char password
```

Writes are public-key encrypted (no dialog) into this directory's store; the
user promotes one for other directories with `pass-sandbox scope sync --for
<dir>` plus an `unlock` there. Only save credentials meant for agent use.
`pass-sandbox edit` decrypts first → pinentry.

## Granting (host side; ask the user to run these)

```bash
pass-sandbox copy <host-entry>     # host store → vault (re-encrypted, sealed)
cd <dir> && pass-sandbox unlock <entry>   # grant THIS dir's sandboxes
cd <dir> && pass-sandbox lock <entry>     # revoke (deletes the scope copy)
pass-sandbox lock --vault <entry>  # delete the vault copy AND prune every scope
pass-sandbox clear [DIR ...]       # drop a directory's whole scope
```

- `unlock` copies out of the vault and leaves the vault's copy, so directories
  hold grants independently; `lock --vault` is recoverable by `copy`-ing again.
- `clear` drops one directory's entries and its gpg/ssh agents. The vault and
  the shared ssh identity are untouched, and an unknown directory is a no-op,
  so it is safe to call unconditionally (this is what `workmux rm` does).
  `scope forget --for DIR` is the same for a directory that still exists.
- Credential aliases: a vault entry `<entry>.<flavor>` is a parked profile;
  `unlock <entry> <flavor>` grants that flavour in a directory, and `locked`
  lists them.
- `--for DIR` on `lock`/`unlock`/`clear`/`scope` targets another directory.
- On the host, `ls|show|insert|edit` work on the **vault**, not
  `~/.password-store`: pass-sandbox ignores the shell's `PASSWORD_STORE_DIR`
  (plain `pass` still reads the host store).

## Starting over (host side, the user's call)

`pass-sandbox init --reset` makes a new gpg + ssh key and **drops every grant**
(it prints them first — they are the one thing the host store cannot rebuild);
the vault is re-`copy`d from `~/.password-store`. The user must then re-register
the identities (`ssh copy-id`, `sign-key --gh`).

## Prompts

Every dialog is host-derived and **leads with the action** — what the key is
being used for. That line is computed by the gate from the request itself (the
entry name, the commit object, the ssh host), so nothing anyone says about
themselves can change it.

```
pi-sandbox: /Users/maca/Code/eae
action:   read secret eae.atlassian.com/jira-token
from:     bash -c 'jira issue view EAE-474'
key:      CA6C7B66
gpg says: Please enter the passphrase to unlock …
```

- **`action:`** always first — `read secret X`, `hand secret X to the command
  as NAME`, `sign commit tree … parent … "subject"`, `authenticate to github.com
  with …`
- **`from:`** the tool call that led here (under pi/claude/kimi that is the
  `sh -c <command>` the harness ran)
- **`prog:`** the exec path of the command — kernel-owned, shown when it is not
  one of ours
- **`command:` / `running:`** the command as asked, and the process that
  actually made the request (git's signing child, a hook, a helper) — shown
  only when they are not `pass-sandbox-*`. The plumbing is left out so it
  cannot bury the answer.
- **`key:`** the key
- **`gpg says:`** gpg's own description of the key, flattened to one line

There is no claim line: nothing a sandbox supplies is rendered. Values are
flattened to one line and stripped of anything that could impersonate one of
these labels — so state things plainly, and never expect a label you type to
appear.

**A command is asked about at most once** (gpg and ssh separately). If the
passphrase cache is cold, the passphrase prompt *is* the dialog — answering it
approves the command. If it is warm, an Allow/Deny dialog with the same lines
appears instead. Either way one dialog per command, and a denial means the
secret is not handed over.

**Waiting is the point.** Never give a call that can prompt less than an hour:
`timeout: 3600`, or omit `timeout` entirely where that is allowed — under pi
the `bash` tool has no default, so no timer is the longest wait there is. That
covers a read, an `--env` hand-off, a signature, `ssh`: anything whose answer is
a person. A few minutes kills the tool *with the dialog still open*, so the
approval lands on a process that is gone and the work is re-run from the top.
The gate's own window is 4 hours, so the cap that ends the wait is the agent's,
not the gate's. Listing (`find`, `grep`, `ls`, `locked`, `scope`) never prompts
and needs no such allowance.

`pass-sandbox audit [-n N]` (host-only) prints the record: time, scope, kind,
object, and the command / running / via / result columns, newest last. Listing
through the gate is recorded too (kind `browse`), so the catalog was not
browsed in silence.

## Obtaining a key: `pass-sandbox-exec`

A secret can only be read, or a key used, from inside a command that runs
through `pass-sandbox-exec` — it is what starts the approved command whose tree
gets access, and the access lasts exactly as long as that command. Every store
operation rides on one of these commands, listings included: `pass-sandbox`
wraps its own store commands for you, and a bare `pass-sandbox-ctl` call is
refused.

```bash
pass-sandbox eae.atlassian.com/jira-token               # read it (see below)
pass-sandbox-exec --justify 'why this needs the key' -- git push origin main
pass-sandbox-exec --justify 'why' --env API_TOKEN=example/token -- some-tool
```

- **Every key use needs a reason.** A key use without a one- or two-sentence
  justification is refused. Pass `--justify '…'`, or set
  `PASS_SANDBOX_JUSTIFY='…'` on a command whose shim wraps itself (`git`,
  `gh`, `jira`, `ssh`, `pass`). It is shown in the dialog and kept
  in the audit — a claim, not evidence, but nothing is asked without it.
- **Give it an hour.** Every command on this list can stop at a dialog, so it
  takes `timeout: 3600` — or none at all. A `timeout:` or "aborted" in the
  result is not a slow command, it is a dialog you killed while the user was
  walking back to the terminal: re-run it with 3600 instead of re-planning.
- **`--script '<program>'`** runs a whole shell program (loops, pipelines) as
  one approved command and shows it as written; `-- bash -c '…'` works too but
  shows the wrapper.
- **When it refuses, the message names the missing piece — read it, don't work
  around it:**
  - `refused: no justification for this use of the key` — add `--justify '…'`
    (or `PASS_SANDBOX_JUSTIFY='…'`).
  - `pass-sandbox-exec: --justify: executable file not found` — this session's
    client predates the flag, so it cannot send a justification at all. Relaunch
    the sandbox from the current build; retrying, or dropping to `--`, is refused
    every time.
  - `agent refused operation` from a plain `git`/`ssh` — the gate declined the
    signature: no justification, no key loaded (`pass-sandbox ssh unlock`, host
    side), or a dialog left unanswered. It is not a network error.
  - `Permission denied (publickey)` while `ssh-add -l` lists the key — the
    server does not know the sandbox identity; the host side needs
    `pass-sandbox ssh copy-id <user@host>` once.
- **Don't hand the work to the host.** With a reason, and for ssh a loaded key,
  the sandbox runs the command itself. Falling back to host commands is only for
  the host-only operations listed at the end of this skill.

- **`pass-sandbox <entry>` reads it.** Anything that is not a subcommand is an
  entry name, exactly like `pass <entry>`.
- **`pass`, `gh`, `jira`, `git` and `ssh` wrap themselves.** They
  work as typed, and the dialog names them — `git push origin main`, `gh pr
  create …`. **Do not fetch their tokens yourself:** the `gh` and `jira` shims
  read the token from this directory's store at call time and hand it to the
  tool (`jira` needs no `JIRA_API_TOKEN` in your environment; setting one only
  bypasses the gate). Run `jira issue view EAE-1` and let the shim ask.
- **`--env NAME=entry`** hands a stored secret to the command's environment
  (the first line of the entry) instead of printing it. Prefer it to `show`
  whenever the consumer wants a variable: the value then never passes through
  your output. **`show` prints the secret**, so it lands wherever your output
  goes — use `--env` for anything you will then act on. (`gh`/`jira` already do
  this for themselves.)
- **Anything else** that needs a key is `pass-sandbox-exec --justify '…' -- <command>`.
- **A background process cannot use a key.** The grant lives as long as the
  command that was approved; when it exits, its children lose access.
- **`gpg --decrypt`, `--export-secret-keys`, `--output …`, `--pinentry-mode …`
  are refused** through `pass-sandbox-gpg`. `show` is the read path, and the
  dialog cannot be skipped by supplying a passphrase.
- **`ssh-add` cannot load or drop keys.** Loading is the user's
  `pass-sandbox ssh unlock`; only `ssh-add -l` (listing) is forwarded.
- **Entry files are not visible.** The store is behind the gate, so there is
  nothing to copy, and an encrypted copy kept from before a `lock` will not
  decrypt. `pass git` is gone for the same reason.

## ssh and commit signing

- **Reads can be pre-approved for a window.** `pass-sandbox gpg unlock
  [-t secs] [--for DIR]` (host side) spends one pinentry and opens a window
  (default, and capped at, `GPG_TTL` = one hour) in which reads in that scope
  show **no dialog at all** — neither the passphrase prompt nor the Allow/Deny.
  Without it, the passphrase is still cached while it keeps being used, up to a
  day, so it is not retyped, but the approval is once per command: every command that reads
  a secret asks. `pass-sandbox gpg lock` (host side) drops the window and the
  cache at once. Signing is **not** covered by the window — a `git commit`
  still pops its own dialog, because it uses the signing subkey.
- **Identities are named.** `pass-sandbox ssh init --name NAME` (host side) creates
  one: its own key, vault entry and host-store backup. `--name` is required;
  `default` is the identity `pass-sandbox init` makes. `--key NAME` on
  `unlock`/`lock`/`pubkey`/`copy-id` selects one, and without it they use
  `default`.
- `pass-sandbox ssh unlock [-t secs] [--key NAME]` (host side, in the directory)
  decrypts that identity's passphrase from the vault (pinentry) and loads the key
  into that directory's agent for `-t` seconds (default 3600; `0` = until
  `ssh lock`); `ssh lock` unloads it. Directories are independent, and `ls` shows
  whether a key is loaded and how long is left.
- **A loaded key is memory, not a file.** It survives time only with `-t 0`, and
  nothing else: `ssh lock`, `clear`, or any restart of that directory's agent
  (`pass-sandbox scope refresh` after a rebuild, `scope agent down|up`) drops it.
  So "it worked an hour ago" is expected, and the remedy is another `ssh unlock`
  on the host — not a relaunch of anything on this side.
- **What an ssh failure means** — report the line, do not improvise around it:
  - `Can't open user config file …/ssh/config: Operation not permitted` — this
    session predates the fix that took ssh off that sealed path: it needs a
    relaunch from a current build, not a credential.
  - `agent refused operation` — the gate declined the signature: no
    justification on the command, no key loaded (`pass-sandbox ssh unlock`, host
    side), or a dialog left unanswered. A raw store-path binary or a hand-rolled
    `-o` bypass is also not a session the gate recognises; plain `ssh`/`git`
    from PATH is.
  - `Permission denied (publickey)` *while* `ssh-add -l` lists the key — the
    server does not know the sandbox identity: the host side needs
    `pass-sandbox ssh copy-id <user@host>` once.
- **Host keys are the gate's business.** A sandbox keeps no known_hosts; the gate
  cross-checks the session's host key against the **host-side** one and names the
  result in the approval dialog, so ssh printing `Permanently added … to the list
  of known hosts` is expected, not something to report.
- The ssh key is transport only; commit signing uses the sandbox gpg signing
  subkey, so **every `git commit` pops a pinentry dialog**.
- `ssh pubkey [--key NAME]` prints a public key (works in a sandbox);
  `ssh copy-id <user@host>` (host side) installs one on a server with your host
  key; `sign-key` prints the gpg identity/public key (works in a sandbox), and
  `sign-key --gh` uploads it to GitHub (host side).

## Host-side only (unavailable from inside the sandbox)

`init` (incl. `--reset`), `copy`, `clear`, `audit`, `lock`/`unlock` (incl.
`--vault`), `gpg lock|unlock`, all `scope` subcommands except the bare
`pass-sandbox scope`, and `ssh lock|unlock|copy-id`. If one is needed, ask the
user to run it.
