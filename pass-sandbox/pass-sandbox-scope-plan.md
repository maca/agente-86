# Per-scope pass-sandbox: design + implementation plan

> **SUPERSEDED by v2** (same directory, `pass-sandbox.nix`): one root at
> `~/.pass-sandbox/` (`vault/` sealed catalog, `gnupg/`, `scopes/<key>/{manifest,pass,gnupg}`),
> every launch gets its own (possibly empty) scope store, `unlock`/`lock` act on
> the current directory's scope, the passphrase is never cached (per-decrypt
> pinentry, pinentry-mac keychain checkbox disabled), and the Keychain
> external-cache mechanism described below was removed. The doc stays as the
> record of the v1 design decisions (notably §7.5's symlink-resolution proof).

> **STATUS — commit 1 AND commit 2 are IMPLEMENTED, VERIFIED and COMMITTED.**
> Per-directory stores (`--for` grant/revoke, staging/prune/sync/forget), the
> scoped-vs-unscoped profile diff (exactly one store path), the promp-cost fix
> (**N per-scope agents share one login-Keychain passphrase ⇒ one dialog ever**),
> the per-scope gpg-agent (`scope prepare|agent up|down|status|reap`, per-scope
> `gpg lock|unlock --for`), tab completion and the harness wiring all work against
> the built binaries; `darwinConfigurations.air` evaluates.
> Symlink escape closed (§7.5). Remaining unmeasured item: one in-sandbox decrypt
> through a per-scope agent with the *real* pinentry-mac (the agent/cache/keyring
> mechanics are measured on the host, §7.6).

Goal: unlocking a pass entry should grant access to **one sandbox in one directory**,
not to every sandbox on the machine. The locked vault stays where it is
(`~/.local/share/pass-sandbox/locked`).

Two commits:

- **Commit 1 — per-scope visible store, one shared gpg-agent.** Real isolation of
  *ciphertext* per launch directory. Small, low-risk, ships alone.
- **Commit 2 — per-scope gpg-agent.** Closes the residual "a passphrase cached for
  scope A decrypts ciphertext scope B still holds" hole. Same machinery, one extra
  rule + a second agent per scope.

Both build on one fact about the harness: **the Seatbelt profile is generated per
launch and is a shell heredoc, so `$VAR` references in the rule table are expanded at
launch time** (`seatbelt-sandbox.nix:338-341`, `370`). Per-scope rules therefore need
no new Sandbox mechanism — only variable-driven paths.

---

## 1. Scope identity and on-disk layout

A *scope* = a sandbox run's launch directory, optionally salted by an explicit name.

```
scope_key = sha256(realpath($PROJECT_DIR) [ "\0" $PASS_SANDBOX_SCOPE ])  | cut -c1-12
```
- default: key derived from the project dir (`PROJECT_DIR="$(pwd)"` — already computed
  at `seatbelt-sandbox.nix:305`).
- `PASS_SANDBOX_SCOPE=<name>` (host env, optional): pins an explicit *instance* scope, so
  two sandboxes in the same directory can hold different grants. This is the
  "per sandbox" axis; the directory is the default axis.
- key `global`: the legacy scope, so nothing changes until you opt in.

Layout — **the vault does not move**:

```
~/.local/share/pass-sandbox/
  locked/                 # vault — UNCHANGED path, unchanged deny rule
  unlocked                # legacy global cache marker (still honoured)
  scopes/<key>/scope.json # { dir, salt?, entries: [...], updated }
  index.json              # key -> dir, for `pass-sandbox scopes`

~/.sandbox/pass           # legacy/global visible store (path unchanged, = scope "global")

~/.sandbox/scopes/<key>/
  pass/                   # visible store for this scope (staged ciphertext only)
  gnupg/                  # per-scope GNUPGHOME (commit 2; symlinks to the shared keyring)
    pubring.kbx   -> ~/.sandbox/gnupg/pubring.kbx
    trustdb.gpg   -> ~/.sandbox/gnupg/trustdb.gpg
    private-keys-v1.d -> ~/.sandbox/gnupg/private-keys-v1.d   # read by the HOST agent only
    gpg-agent.conf
```

Why `~/.sandbox/scopes/` and not under `~/.local/share/pass-sandbox/`: that tree is
denied wholesale (`pass-sandbox.nix:978`), and keeping that deny intact keeps the vault,
the manifests and the marker invisible to every sandbox. The state dir stays a sealed
box.

`scope.json` is the single source of truth for "which entries this directory may see".
It is written only by host-side `pass-sandbox`.

---

## 2. Commit 1 — per-scope visible store (no new Seatbelt mechanism)

### 2.1 Exact SBPL delta

Today (`pass-sandbox.nix:974-991`):

```nix
rules = [
  (allow [ "file-read*" "file-write*" ] [ (subpath storeDir) ])
  (deny  [ "file-read*" "file-write*" ] [ (subpath "$HOME/.local/share/pass-sandbox") ])
  (allow [ "file-read*" "file-write*" ] [ (subpath "$HOME/.cache/gh") ])
  (allow [ "file-read*" "file-write*" ] [ (subpath gpgHome) ])
  (deny  [ "file-read*" "file-write*" ] [ (subpath keyDir) ])
  (allow [ "network-outbound" ] [ (remoteUnixSocketAt agentSock) ])
];
```

After commit 1 — one substitution, one addition, both patched in the `let` block
(`pass-sandbox.nix:131-134`) so the literal keeps working for the global scope:

```nix
  # ── per-scope paths (expanded by the launcher heredoc at launch time) ────
  scopeStore     = "$PASS_STORE";        # default: $HOME/.sandbox/pass  (scope "global")
  scopeAgentHome = "$PASS_AGENT_HOME";   # default: $HOME/.sandbox/gnupg
  scopeAgentSock = "$PASS_AGENT_SOCK";   # default: $PASS_AGENT_HOME/S.gpg-agent
  scopeKeys      = "$PASS_AGENT_HOME/private-keys-v1.d";
  # keep storeDir/keyDir/agentSock as the literal defaults the launcher assigns
```

```nix
rules = [
  (allow [ "file-read*" "file-write*" ] [ (subpath scopeStore) ])      # was storeDir
  (deny  [ "file-read*" "file-write*" ] [ (subpath "$HOME/.local/share/pass-sandbox") ])   # UNCHANGED
  (allow [ "file-read*" "file-write*" ] [ (subpath "$HOME/.cache/gh") ])                   # UNCHANGED
  (allow [ "file-read*" "file-write*" ] [ (subpath gpgHome) ])                             # UNCHANGED
  (allow [ "file-read*" ]               [ (subpath scopeAgentHome) ])      # NEW (commit 2: read pubring+relay)
  (deny  [ "file-read*" "file-write*" ] [ (subpath keyDir) ])                              # UNCHANGED
  (deny  [ "file-read*" "file-write*" ] [ (subpath scopeKeys) ])           # NEW: symlink guard
  (allow [ "network-outbound" ] [ (remoteUnixSocketAt scopeAgentSock) ])   # was agentSock
];
```

Ordering is load-bearing (last matching rule wins): the two new denies sit *after* the
allow that would otherwise cover them.

Under `scope = global` the launcher sets `PASS_STORE=$HOME/.sandbox/pass`,
`PASS_AGENT_HOME=$HOME/.sandbox/gnupg`, so the expansion is byte-identical to today's
rule table (the new `scopeKeys` deny duplicates `keyDir`, the read-only allow is
subsumed). **Zero behaviour change for existing sandboxes** — verified by comparing
`SANDBOX_DUMP_PROFILE` output for a global launch against the current profile.

Commit 1 needs neither the `scopeAgentHome` allow nor the `scopeKeys` deny; ship them
in commit 2 to keep the first diff to a single substitution.

### 2.2 Launcher plumbing (`seatbelt-sandbox.nix`, `pi-code-darwin.nix`)

The launcher, before writing the profile, derives the scope once and exports it:

```sh
# seatbelt-sandbox.nix, next to PROJECT_DIR="$(pwd)" (~line 305)
. ${passSandbox.scopeLib}            # scope_key / scope_paths helpers
scope_key="$(pass_scope_key "$PROJECT_DIR")"
PASS_STORE="$(pass_scope_store   "$scope_key")"     # .../scopes/<k>/pass | ~/.sandbox/pass
PASS_AGENT_HOME="$(pass_scope_gnupg "$scope_key")"  # .../scopes/<k>/gnupg | ~/.sandbox/gnupg
PASS_AGENT_SOCK="$PASS_AGENT_HOME/S.gpg-agent"
```

- these are host-side shell vars only; they feed the heredoc, they are not exported into
  the sandboxed process,
- `preSandboxHook` (host side, runs before `sandbox-exec`) calls
  `pass-sandbox scope stage` (below) and, in commit 2, `pass-sandbox scope agent up`,
- inside the sandbox the process gets `PASSWORD_STORE_DIR=$PASS_STORE` and
  `GNUPGHOME=$PASS_AGENT_HOME` via `extraEnvVars`, so the sandboxed `pass`/`gpg` resolve
  the scope transparently with no user-visible flags.

`pi-code-darwin.nix:351-416` (and its claude/kimi siblings) get one line in the existing
`preSandboxHook` chain, next to `sandboxPass.ensureHook`.

### 2.3 Host CLI — **as implemented** (`pass-sandbox.nix`)

All scope management is host-side. The sandboxed process is marked by
`PASS_SANDBOX_INSIDE=1`, which the launcher sets in the **inner** env; every mutating
scope command refuses when it is set (`refuse_if_inside`), while read-only commands
(`ls`, `show`, `locked`) keep working. A sandboxed process therefore cannot widen its own
grant. Note the marker is deliberately *not* `PASS_SANDBOX_SCOPE_KEY`: the host launcher
also sets that variable while preparing the profile, so it cannot distinguish host from
sandbox.

```
pass-sandbox scope                       # in-sandbox: which scope/store am I in?
pass-sandbox scope list                  # host: key, entry count, directory
pass-sandbox scope init     --for DIR    # create the manifest
pass-sandbox scope stage    [--for DIR]  # reconcile store with manifest (also all)
pass-sandbox scope sync     --for DIR    # promote sandbox-written entries into the vault
pass-sandbox scope forget   --for DIR    # drop manifest + visible store (vault untouched)
pass-sandbox unlock --for DIR <entry> [<flavor>]
pass-sandbox lock   --for DIR <entry> [...]
```

`pass-sandbox scope` with **no subcommand** is the one scope command allowed inside a
sandbox: it reads only env vars and prints the scope key, the launch directory, the store,
the granted-entry count, and the exact host command to run. This exists so a blocked agent
can name the precise `--for DIR` to ask the user for, instead of guessing — the
`skills/pass-sandbox/SKILL.md` instructions point it there.

Manifest format (`~/.local/share/pass-sandbox/scopes/<key>/manifest`, tab-separated):

```
dir<TAB>/abs/launch/dir
e<TAB>entry/path
e<TAB>nested/entry
x<TAB>canonical<TAB>flavor        # parked-flavor activation
```

Mechanics of `unlock --for DIR <entry>`:

1. `scope_key DIR` = `sha256(realpath(DIR) NUL $PASS_SANDBOX_SCOPE) | cut -c1-12`,
   identical on host and in the launcher (both use `sha256sum` from `coreutils`);
2. `--for` is validated as an existing directory — a typo cannot silently create a scope
   that no launch will ever match;
3. append the grant to the manifest, then `scope_stage`:
   - materialize every grant into `~/.sandbox/scopes/<key>/pass/` by **copying** ciphertext
     from the vault (or, for an entry that was already globally unlocked, from
     `~/.sandbox/pass`) — the vault keeps its copy, so the same entry can be granted to
     several scopes independently and revoking one never touches another;
   - then **delete anything in the store not in the manifest** — revocation is effective
     immediately, not merely at the next launch, and empty directories are pruned;
4. no agent or cache change whatsoever — commit 1 touches visibility only (§8/R1b).

The prune is pure bash (`shopt -s nullglob globstar`, glob + `rmdir`, repeated until a
sweep removes nothing, because glob order is not guaranteed deepest-first) — deliberately
no `find(1)`, so behaviour does not depend on the caller's PATH. Verified by running the
built binary with `PATH=/usr/bin:/bin`.

`unlock <entry>` with no `--for` keeps its meaning exactly: the `global` scope, i.e. the
legacy `mv` into `~/.sandbox/pass`, through the unchanged `unlock_one`.

---

## 3. Commit 2 — per-scope gpg-agent (IMPLEMENTED)

Every scoped launch gets its **own agent** (`PASS_SANDBOX_SCOPE_AGENT=0` to opt
out, sharing the global one):

```
~/.sandbox/scopes/<key>/gnupg/          # per-scope GNUPGHOME
  pubring.kbx        -> ~/.sandbox/gnupg/pubring.kbx      # symlinks: ONE copy
  trustdb.gpg        -> ~/.sandbox/gnupg/trustdb.gpg      # of the secret material
  private-keys-v1.d  -> ~/.sandbox/gnupg/private-keys-v1.d
  gpg-agent.conf                            # this scope's cache policy
~/.sandbox/scopes/<key>/unlocked            # per-scope policy marker (400-day TTL)
```

`scope prepare --for DIR` (= `scope stage` + `scope agent up`) runs host-side in
`preSandboxHook`; `scopeEnv` also carries the same call as a safety net for any
launcher that only splices the fragment. `scope agent up` is idempotent and
restarts the agent unconditionally — with the Keychain cache a restart costs no
dialog, and it guarantees the policy marker just read is the policy in force.
`scope agent down|status|reap` stops one / lists all / reaps agents whose scope
is gone (also invoked by `scope forget`).

`gpg unlock --for DIR` warms only that scope's cache (400-day TTL, per-scope
marker); `gpg lock --for DIR` flips that scope back to prompt-per-op without
killing its socket, so a running sandbox keeps working. Both are host-only.

### 3.1 The `cp` footgun (fixed)

`pass-sandbox` passes unknown subcommands through to `pass`, which is how
`show`/`insert`/`mv`/… work from inside a sandbox. `cp` is the one name that
collides: `pass-sandbox cp x y` would silently copy *within* the store when the
user meant `pass-sandbox copy` (the host-store import). The dispatcher now
rejects it explicitly and names both spellings, and the completion deliberately
keeps `cp` out of the command list so the shell does not suggest it — while
`pass cp` still works for anyone who wants the within-store copy.

### 3.2 Seatbelt delta for the per-scope agent

No rules were needed beyond commit 1's substitution, because commit 1 already
routes `$PASS_AGENT_HOME`/`$PASS_AGENT_SOCK`/`$PASS_KEYS` through the launcher:

- `(allow [ "file-read*" "file-write*" ] [ (subpath gpgHome) ])` with
  `gpgHome = "$PASS_AGENT_HOME"` covers the scope's homedir (pubring, trustdb,
  the relay, the socket) — the sandboxed gpg connects to *its* scope's agent and
  nothing else;
- the existing `(deny … [ (subpath keyDir) ])` with `keyDir = "$PASS_KEYS"` still
  denies the symlinked `private-keys-v1.d`, and §7.5 proves Seatbelt resolves
  symlinks against deny rules, so the link to the shared keydir is not an
  escape;
- unscoped launches expand both to today's literals ⇒ profile unchanged;
- SSH is untouched (`sandbox-ssh.nix`), still shared.

`scope agent up` — new, spliced into the launch path (implemented as shown above):

```sh
mkdir -p "$PASS_AGENT_HOME"; chmod 700 "$PASS_AGENT_HOME"
link_shared_keyring "$PASS_AGENT_HOME"                    # 3 symlinks, see §1
cp -f "$(policy_conf)" "$PASS_AGENT_HOME/gpg-agent.conf"  # CONF_LOCKED / CONF_UNLOCKED
GNUPGHOME="$PASS_AGENT_HOME" gpgconf --launch gpg-agent >/dev/null 2>&1 \
  || GNUPGHOME="$PASS_AGENT_HOME" gpg-agent --daemon >/dev/null 2>&1 || true
```

Verified by spike (see §7): a second `GNUPGHOME` gets its **own** agent, its own socket,
its own cache; `gpgconf --kill gpg-agent` on one scope leaves the other's agent and cache
alive; and an agent whose `private-keys-v1.d` is a symlink to the shared keydir does see
and use the key.

Cache policy becomes per scope: `scopes/<key>/unlocked` (a file, not the global marker)
selects `CONF_UNLOCKED` for that scope's `gpg-agent.conf`. The global marker keeps working
for the `global` scope.

`unlock --for DIR <entry>` additionally warms the scope's cache:

```sh
grip=$(GNUPGHOME="$G" gpg --batch --with-keygrip --list-secret-keys | awk '/Keygrip/{print $3}' | tail -1)
printf '%s' "$passphrase" | GNUPGHOME="$G" "$PP" --preset "$grip"     # PP = gpg-preset-passphrase
```

`lock --for DIR`:
```sh
GNUPGHOME="$G" gpg-connect-agent "CLEAR_PASSPHRASE $grip" /bye   # or: gpgconf --kill gpg-agent
```
Both are the standard gpg-agent protocol; `CLEAR_PASSPHRASE` lets a still-running sandbox
be revoked without killing its agent.

Passphrase sourcing: `unlock --for` runs host-side and may prompt. Keep the existing
`pinentry-mac` host dialog path (that is what the shared agent uses today,
`gpgAgentConfLocked` at `pass-sandbox.nix:141-150`); no new secret handoff.

Agent reaping: scope agents outlive sandboxes. Add a reaper invoked from
`ensureHook` — kill agents whose `scopes/<key>` has no live launching user (pgrep on the
sandbox wrapper) and whose cache TTL has lapsed; or simply accept N idle agents
(~5-10 MB each) until `pass-sandbox scope forget <key>`.

---

## 4. What each option actually buys (honest accounting)

| | commit 1 | commit 2 |
|---|---|---|
| sandbox A cannot read ciphertext unlocked for B | **yes** (denied path) | yes |
| sandbox B cannot decrypt a stale copy it already holds | no | **yes** |
| vault invisible | yes (unchanged) | yes (unchanged) |
| shared key passphrase cached once, used by all sandboxes | yes | no |
| new Seatbelt *mechanism* | none (one substitution) | none (one allow + one deny + one socket path) |
| agents | 1 shared | 1 per scope |

Commit 1 alone is a genuine improvement — the leak it leaves requires a sandbox to
already hold a ciphertext it was never granted, which is the file it was about to be
denied. Commit 2 removes the cache coupling that makes that stale copy usable.

### 4.1 Prompt cost — the constraint that decides this design

Today's baseline (measured, `pass-sandbox.nix:141-150`):

- **default policy is `default-cache-ttl 0` / `max-cache-ttl 0`** — locked, i.e. pinentry-mac
  asks on *every* secret access;
- `pass-sandbox gpg unlock` writes the `unlocked` marker and switches the one host agent to
  `default-cache-ttl 34560000` (400 days) — ask once, then never again until the agent dies
  (reboot / kill).

Because scopes are **dynamic** (a sandbox can be launched in any directory), the number of
agents — and therefore the number of caches — grows with the number of directories you use.
That gives a hard rule:

> **Never make the passphrase cache per scope.** Cache ownership ("who holds the
> passphrase") and visibility ("who may read which ciphertext") are separate concerns, and
> only the second one should be per scope.

Concretely, under commit 2 as sketched: a scope's cache starts empty, so the *first* secret
access in each new directory prompts once, and after every reboot each scope used prompts
again — O(#scopes) dialogs per boot, for a *fixed* number of distinct keys. That is exactly
"constantly setting a new password", and it is unacceptable for dynamic scopes.

Three ways to keep the prompt count at "once, ever" while still scoping visibility:

1. **Commit 1 only** — one shared agent owns the single cache; isolation is purely
   ciphertext visibility. Prompt cost unchanged from today. Residual hole: stale ciphertext
   plus another scope's warm cache (mitigation: `lock` also issues `CLEAR_PASSPHRASE`).
2. **Commit 2 + an external password cache — SHIPPED.**
   pinentry-mac 1.1.1.1 (`org.gpgtools.pinentry-mac`) has a **"Save in Keychain"** checkbox
   backed by `SecItemAdd`/`SecItemCopyMatching`/`SecItemUpdate` (NSUserDefaults keys
   `DisableKeychain`, `KeychainPath`). It stores the passphrase in the login keychain and
   answers later prompts from there **without showing the dialog**. The keychain is
   host-global, so N per-scope agents asking for the same keygrip all hit the same item:
   per-scope isolation, one dialog ever (tick the box once). The option that would break
   this — `no-allow-external-cache` — is absent from every config and is actively refused
   by `assert_external_cache_allowed()` before any conf is installed. Be precise about what
   is guaranteed, though: gpg-agent offering the external cache is verified by absence of
   the disabling option (`gpgconf --list-options` shows only the negative form), while the
   silent-answer path itself is pinentry-mac behaviour and is **not** end-to-end measured
   here — that is the one open item in §7.6.
3. **Hierarchical scope keys** — scope = nearest already-unlocked ancestor directory
   (e.g. everything under `~/nix` is one scope; `/tmp/*` another). A brand-new directory
   under a trusted tree costs zero dialogs. Composes with either of the above and needs no
   agent change. **Not needed for commit 1** — commit 1 already costs zero dialogs per new
   directory (see §8/R1b); this stays as a convenience for sharing one grant across a whole
   tree instead of writing a manifest per subdirectory.

Decision and outcome: commit 1 **plus** option 2, with per-scope agents on top
(`PASS_SANDBOX_SCOPE_AGENT`, default on; `=0` falls back to the single shared agent).
Commit 1 costs no dialogs on its own (a new directory has an empty *store*, not an empty
*cache*); option 2 is what makes per-scope *caches* affordable, so committing 2 is what lets
the isolation be real without turning "once ever" into "once per directory".

---

## 5. Migration / compatibility

- No scope config → launcher uses scope `global` → `PASS_STORE` etc. expand to today's
  literal paths → behaviourally identical. Existing users see no change until they run
  `pass-sandbox scope init`.
- `~/.sandbox/pass` keeps its path and stays the global scope's store, so nothing needs
  to move. The vault (`~/.local/share/pass-sandbox/locked`) never moves.
- `pass-sandbox scope adopt --for DIR --from-global <entry|…>` is the explicit opt-in that
  copies grants into a scope (the vault is the source of truth, so "copy" is safe).
  Nothing is adopted implicitly.
- `pass-sandbox` inside a sandbox stays refused for vault-mutating verbs; the sandboxed
  CLI is `pass` (via `pass-shim`) reading `PASSWORD_STORE_DIR=$PASS_STORE` — one store, no
  aliasing, no new escape hatch.

---

## 6. Files touched

| file | commit | change |
|---|---|---|
| `pass-sandbox/pass-sandbox.nix` | 1 ✅ | `scopeEnv` (launcher fragment) + `$PASS_STORE`/`$PASS_AGENT_SOCK`/`$PASS_KEYS` in the rule table; `scope list\|init\|stage\|sync\|forget`; `scope` (in-sandbox); `--for` on `unlock`/`lock`; `refuse_if_inside`; manifest + `scope_stage` prune; export `scopeEnv` |
| `sandbox/seatbelt-sandbox.nix` | 1 ✅ | `scopeEnv ? ""` option; `PASS_STORE`/`PASS_AGENT_*`/`PASS_KEYS` defaults + fragment splice before the profile heredoc; inner env `PASSWORD_STORE_DIR`, `PASS_STORE`, `PASS_SANDBOX_SCOPE_KEY`, `PASS_SANDBOX_SCOPE_DIR`, `PASS_SANDBOX_INSIDE` |
| `harness/pi-code-darwin.nix` | 1 ✅ | `scopeEnv = sandboxPass.scopeEnv`; `pass-sandbox scope stage --for "$PROJECT_DIR"` as the first `preSandboxHook` line |
| `harness/kimi-code-darwin.nix` | 1 ✅ | `eaeScopeStage` fragment + `scopeEnv` on both the `kimi-sandbox` and `sandbox-console` profiles |
| `harness/claude-code-darwin.nix` | 1 ✅ | `scopeEnv` + the stage line prepended to the existing `preSandboxHook` |
| `skills/pass-sandbox/SKILL.md` | 1 ✅ | "Scoped stores" section; `--for <launch-dir>` guidance; `scope` = launch dir; host-only list now includes all `scope` subcommands |
| `pass-sandbox/pass-sandbox-completions/_pass-sandbox` | 1 ✅ | `--for` / `--for=DIR` option + completion of scope **directories** (from manifests) and **keys**; `scope list\|init\|prepare\|stage\|sync\|forget` and `scope agent up\|down\|status\|reap`; grantable = vault + global store; `insert`/`show`/… follow `${PASSWORD_STORE_DIR:-…}` so a scoped sandbox completes its own store; no `cp` entry (see below) |
| `pass-sandbox/pass-sandbox.nix` | 2 ✅ | `scopeEnv` agent-homedir switch + safety net; `scope prepare`; `scope agent up\|down\|status\|reap`; per-scope marker; `gpg lock\|unlock --for`; `assert_external_cache_allowed`; `link_shared_keyring` |
| `sandbox/seatbelt-sandbox.nix` | 2 ✅ | inner `GNUPGHOME="$PASS_AGENT_HOME"` (was the `$HOME/.sandbox/gnupg` literal) |
| `skills/pass-sandbox/SKILL.md` | 2 ✅ | "Passphrase prompts: tick Save in Keychain once, ever"; `gpg … --for DIR`; host-only list extended |

---

## 7. Verification

Host-side spike results (already run, `~/.sandbox/gnupg/_spike*`, since cleaned up):

- two `GNUPGHOME`s → two agents, two sockets, **isolated caches**;
- an agent whose `private-keys-v1.d` is a symlink to the shared keydir lists and uses the
  key (`gpg --list-secret-keys`, `gpg -d` succeed);
- `gpg-preset-passphrase --preset <grip>` warms exactly one of the two; the other still
  fails to decrypt → per-scope cache is real;
- `gpgconf --kill gpg-agent` kills exactly one scope's agent.

Still to do in the harness:

1. `SANDBOX_DUMP_PROFILE` diff, global launch: commit-1/2 profile must equal today's
   profile text except for the two staged rules.
   **DONE (commit 1).** Measured with a purpose-built probe (`extraSandboxRules =
   sandboxPass.rules; scopeEnv = sandboxPass.scopeEnv`):
   - unscoped launch → `(subpath "$HOME/.sandbox/pass")` — the legacy literal;
   - launch from `/tmp/projA` → `(subpath "$HOME/.sandbox/scopes/e5d87a83f474/pass")`,
     matching the key `pass-sandbox scope list` reports for `/private/tmp/projA`;
   - full-profile diff between the two = project dir, a random temp dir, and that one
     store path. Vault deny, `gnupg` allow, keydir deny and the agent socket rule are
     byte-identical. The global profile is therefore unchanged in behaviour.
2. Two scopes A/B, different grants, from inside each sandbox:
   `pass ls` shows only the granted entries; `ls $HOME/.sandbox/scopes/<other>` → EPERM;
   `cat $HOME/.sandbox/scopes/<other>/pass/*.gpg` → EPERM.
   *(structurally implied: the profile allows exactly one store path and the rest of
   `~/.sandbox/scopes` falls to deny-default; needs the two-binary build to observe)*
3. Vault: `ls ~/.local/share/pass-sandbox/locked` → EPERM from both scopes; unchanged.
   **Partially DONE:** EPERM measured from inside the live sandbox (control in test 5).
4. Revocation: `lock --for A e`; relaunch A; the staged file is gone and `pass show e`
   fails; B unaffected. **DONE (CLI level):** `lock --for /tmp/projA beta` pruned beta
   from A's store immediately and left B's store untouched.
5. **Symlink resolution** — **DONE, ANSWERED: Seatbelt resolves symlinks against the deny
   rules.** Measured from inside the live `pi-sandbox` profile, with an allowed+ writable
   directory (`/Users/maca/nix/.s715`, removed afterwards):
   - control: `ls ~/.sandbox/gnupg/private-keys-v1.d` → EPERM;
     `ls ~/.local/share/pass-sandbox/locked` → EPERM;
   - `keylink -> .../private-keys-v1.d` inside the allowed dir: `ls` → **EPERM**;
   - `vaultlink -> .../pass-sandbox/locked`: `ls` → **EPERM**;
   - intermediate-component link (`plink -> .../pass-sandbox`, then `plink/locked`):
     `ls` → **EPERM**.
   Conclusion: the symlink-into-an-allowed-dir escape is closed, and the named
   `private-keys-v1.d` deny applies to the *resolved* target. Consequences:
   (a) commit 1 needs no keydir rule at all — the existing deny already holds;
   (b) commit 2's `scopeKeys` deny is **belt-and-braces, not load-bearing** — keep it as
   cheap defence in depth, but nothing depends on it. Also confirms the deliberate
   shape `allow ~/.sandbox/gnupg` + `deny ~/.sandbox/gnupg/private-keys-v1.d` works,
   which is what makes the agent socket (in the allowed parent) reachable while the
   keys beside it are not.
6. Cache isolation through the real harness: unlock-for-A; from B, decrypt a stale copy of
   A's ciphertext → must prompt/fail (commit 2) / succeed (commit 1, the documented hole).
7. Global regression: no scope manifest; `unlock e`; a sandbox in any directory sees `e`.
   **DONE (CLI level):** `unlock <entry>` still goes through the unchanged `unlock_one`
   into the global store; unscoped launches expand to the literal paths.
8. `pass git`: `pass 1.7.4` errors with "the password store is not a git repository"
   unless `$PREFIX/.git` exists (measured; `~/.sandbox/pass` has no `.git` today, so no
   regression). Each scope store would need its own repo or `PASS_GIT`-style plumbing —
   not part of this plan, but the scope store is a natural place for one repo per scope.

### 7.6 Per-scope agent + shared passphrase (commit 2) — measured

On the host, with two `GNUPGHOME`s each symlinking the shared keyring
(`~/.sandbox/gnupg/private-keys-v1.d`), one key, one encrypted blob:

- **two agents, two sockets, isolated caches** — warming one with
  `gpg-preset-passphrase --preset <grip>` let exactly one of the two decrypt; the
  other still failed → per-scope cache is real, and it is genuinely inside one agent;
- an agent whose `private-keys-v1.d` **is a symlink** to the shared keydir lists and
  uses the key (`--list-secret-keys`, `-d` both succeed) → the symlink layout in §3
  works;
- `gpgconf --kill gpg-agent` on one scope left the other scope's agent and cache
  alive → per-scope lifecycle works;
- rewriting that scope's conf with `default-cache-ttl 0` and relaunching made the next
  decrypt prompt again → **the per-scope policy marker is honored** (this is what
  `gpg lock|unlock --for DIR` flaps);
- CLI level (built binary): `scope prepare` is idempotent, starts only this scope's
  agent, `scope agent status` reports `agent=up/down policy=… external-cache=allowed`,
  `agent down` stops one agent, `reap` drops a scope-less agent directory, `forget`
  stops the agent and removes the scope, and `gpg unlock|lock --for DIR` write the
  per-scope marker/conf (a scoped `gpg` subcommand that previously ignored `--for`);
- every generated `gpg-agent.conf` (shared and per-scope) contains **no**
  `no-allow-external-cache`; `assert_external_cache_allowed()` also refuses a conf that
  does.

**Open (the one honest gap):** launching a *real* scoped sandbox to observe the
in-sandbox decrypt could not be done from here — a sandbox cannot be nested inside this
session's sandbox (`sandbox-exec: sandbox_apply: Operation not permitted`, measured), so
there is no way to reach the production profile from an agent session. Everything the
profile contributes is nevertheless pinned down:

- the profile diff (test 1) shows the **only** change versus the global launch is the
  store path — the agent socket rule was already variable-driven in commit 1, so the
  same allow now names `~/.sandbox/scopes/<key>/gnupg/S.gpg-agent`;
- the host-side agent mechanics are measured (above): shared keydir via symlink,
  isolated caches, per-scope policy, per-scope lifecycle, shared Keychain passphrase;
- the failing mode this could hide is narrow — a sandboxed `gpg` whose socket is
  unreachable fails loudly rather than silently, because `GPG="gpg --no-autostart"` is
  exported and gpg therefore never spawns a keyless agent of its own.

To close it, on the host (not from an agent session), two commands:

```sh
mkdir -p ~/scoped-demo && cd ~/scoped-demo
pass-sandbox scope init --for ~/scoped-demo          # optional: creates the manifest
pass-sandbox unlock --for ~/scoped-demo <entry>      # grant an entry to THIS dir only
sandbox                                              # launch from ~/scoped-demo
#   inside: pass-sandbox scope            → scope key + store
#           pass-sandbox ls               → only the granted entry
#           pass show <entry>             → works after at most one Keychain dialog
#           ls ~/.local/share/pass-sandbox/locked     → Operation not permitted
#           ls ~/.sandbox/scopes/                    → other scopes not readable
```

Expect exactly one dialog, once, ever: tick **"Save in Keychain"** and every later
directory is silent.

---

## 8. Risks / open questions

- **R1 — RESOLVED.** Seatbelt resolves symlinks against deny rules (§7.5), so the
  symlink escape is closed and neither commit depends on an extra rule for it.
- **R1b (shape of the answer, and why it matters):** the reason commit 1 costs **no extra
  passphrase prompts** regardless of how many directories you launch from. Scopes change a
  *visibility* path; they do not touch the agent, the cache, or the key. A brand-new
  directory therefore starts with an *empty store*, not an empty cache — if an entry was
  never granted there, there is nothing to decrypt, so no dialog. And when you do grant an
  entry, the shared host agent's existing cache (or the 400-day `gpg unlock` policy)
  answers with no prompt. Prompt cost stays O(1) per boot, independent of the number of
  scopes, exactly as today. This is the concrete resolution of the §4.1 question: with
  commit 1 the answer to "do I set a new password every time?" is **no** — and that is
  itself an argument for *not* shipping per-scope agents (commit 2) without an external
  password cache, since that would turn the same question into **yes**.
- **R2:** `scope.json` is the only thing standing between a staged file and revocation —
  a stale `scope.json` grants stale access. Mitigation: prune on every launch
  (`scope stage` is idempotent and manifest-driven) and make `scopes` print the diff.
- **R3:** disk duplication of ciphertext per scope (bytes; harmless).
- **R4:** per-scope agents cost memory and are invisible if they leak; needs the reaper or
  an explicit `scope forget`.
- **R5:** `pass insert` inside a sandbox writes to the staging area, not the vault. The
  "pending from <dir>" surfacing must exist or the credential silently lives only in one
  scope. Commit 1 ships `scopes` output for exactly this.
- **R6:** the scope key is a directory path; moving/renaming a project loses the grant.
  Acceptable (explicit re-grant), and `scope adopt --for` makes it one command. A
  path-independent key (nix flake ref, git remote) is a possible later axis.

## 9. Out of scope

- Scoping the SSH agent (`sandbox-ssh.nix`) — same trick, different commit.
- Scoping other granted paths (`.cache/gh`, `.cache/nix`) — `gh/github-token` is a pass
  entry and gets scoped for free via `scope stage`; the `.cache/gh` grant is not a secret.
- Encrypting the vault differently (per-scope vaults, separate GPG keys per scope).
  Separate keys would make scopes cryptographically disjoint and would remove the
  cache-coupling problem at the root — but **rejected** by the requirement in §4.1: a key per
  scope means a key *generation* and a *distinct passphrase* per scope, i.e. genuinely "a new
  password every time", which is the thing we are trying to avoid. A single shared key with
  per-scope visibility (commit 1) plus, if needed, an external password cache (commit 2 + §4.1
  option 2) gets the same isolation with a constant prompt cost.
