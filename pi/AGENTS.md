# Global pi instructions

This file holds standing instructions that apply to every project where pi runs.

## Browser automation

Headless Chrome is available on demand via `chrome-ctl` (see the chrome-headless
skill, which all agent harnesses carry):

- Never launch Chrome yourself; use `chrome-ctl start` right before browser work
  and `chrome-ctl stop` as soon as you're done.
- Instances are per-profile: ephemeral by default, `start profile=NAME` for
  persistent cookies/logins, `start new` for an extra isolated browser.
- Instances idle-reap after 15 minutes, so a forgotten browser costs minutes of
  RAM, not hours — but `stop` is still the norm.

The `visible-browser` skill (real daily Chromium via Sallyport) is strictly
user-initiated: load it only when the user explicitly asks for Sallyport, a
visible browser, or to be shown something in a browser. Never choose it on your
own — when in doubt, use the headless path.

## Sandboxed shells: "command not found"

Sandboxed agents (`pi-sandbox`, `claude-sandbox`, `kimi-sandbox`) run under a
deny-default Seatbelt profile with a curated PATH: the harness's
`runtimeInputs`, the project flake's devShell, and
`/usr/bin:/bin:/usr/sbin:/sbin`. Nothing else. So a tool that works in the host
shell is "command not found" here — that is the sandbox working as designed, not
a broken install. Don't ask about it and don't conclude the tool is missing;
resolve it:

- `nixbin <tool> [args…]` resolves it from `/nix/store` and runs it. Try this
  first. `nixbin -l <tool>` lists candidates, newest first.
- `/nix/store` is readable and executable wholesale, so
  `ls -d /nix/store/*-<pkg>-*/bin/<tool>` also works.
- The usual reason for the miss: home-manager / nix-darwin installs land in
  `/etc/profiles/per-user/maca/bin`, which is off the sandbox PATH and not even
  readable inside it.
- To make a tool available permanently, add it to `runtimeInputs` in
  `harness/pi-code-darwin.nix` — that is how `gh`, `khal` and
  `powerdraw` are wired — then `git add` it: Nix reads the git tree, so
  untracked files are invisible to `nix build`.
- `/tmp` is not `process-exec`-allowed, so a script there cannot be run directly
  (`bad interpreter: Operation not permitted`). Run it through its interpreter
  (`bash /tmp/x.sh`) or from inside the project directory.

## Secrets: justify every key use

Inside the sandbox, secret access goes through `pass-sandbox-exec`: the store is
sealed, so a command that reaches for a key without a session fails. Wrap the
command you want to run, with a one- or two-sentence reason:

    pass-sandbox-exec --justify 'why this needs the key' -- <command>

For a script (more than one step), hand it over as a script — it reads as shell,
and the user approves the whole thing once:

    pass-sandbox-exec --justify '…' --script '
      for f in a b; do
        do-something-with "$f"
      done
    '

(`--script` is read by a shell; `-- bash -c '…'` also works but shows the
wrapper.)

`PASS_SANDBOX_JUSTIFY` does the same as `--justify`. The command and the reason
are shown in the prompt pane and travel with the audit line. The reason is a
claim, not evidence, but it is what the user reads before deciding; a key use
without one is refused.

A command that can prompt must be given an hour for the answer: `timeout:
3600`, or omit the bash tool's `timeout` entirely (it has no default under
pi). A few minutes kills the tool with the dialog still open — the gate would
have waited four hours.

## Comments

We want comments to be sparse and terse, and express what the code cannot
express by itself, if we need to explain maybe we can improve. Computer programs
are written for other people to read and only incidentaly for machines to
execute.

Comments carry only what the code cannot: a present-tense invariant, a
constraint imposed from outside, a magic value's origin, or a workaround whose
reason still holds. One line where one line does; prefer renaming or extracting
over commenting.

Never narrate the change — "previously", "now", "was", "no longer", "changed X
to Y", issue or PR numbers. It is true only until the next commit, after which
it is a lie the reader has to disprove; that history belongs in the commit
message. Do not restate the code or the function name. If a block needs a
paragraph to be understood, that is a design signal — say it to the user in
chat, not in the file.

File and module headers are the one place prose is allowed. Above all and most
importantly: never use a comment to point out obvious stuff.

## Commits

Same rule as Comments applies to commits, commits never should refer to coding
agent notes or transient tasks, a comment should be still be valid and
informative any time in the future. It is fine to have longer prose commit
messages but should be kept concise with an emphasis on clarity and relevance in
the future.
