# pass-sandbox v2: a dedicated gpg keyring + per-sandbox pass stores.
#
# Layout — one root:
#   ~/.pass-sandbox/vault            shared, SEALED catalog (copy lands here)
#   ~/.pass-sandbox/gnupg            shared keyring (private-keys-v1.d denied)
#   ~/.pass-sandbox/scopes/<key>/    per launch directory:
#     manifest                       grants (source of truth, host-only)
#     pass/                          the ONLY store that dir's sandboxes read
#     gnupg/                         the scope's own gpg-agent (ttl 0)
# The ssh identity lives at ~/.pass-sandbox/ssh (see sandbox-ssh.nix), not the
# old ~/.sandbox/ssh — home/shell/ssh.nix sends `Host sandbox-*` there too.
#
# Semantics: `copy` (host-only) re-encrypts host entries into the vault.
# `unlock`/`lock` run IN a directory and grant/delete entries for that
# directory's scope. Availability is per sandbox; the passphrase is cached by
# the agent for one window (gpgCacheTtl), and pinentry-mac's keychain checkbox
# is disabled so nothing can silently defeat that.
#
# Threat model: mistakes, not malice. A runaway agent reading N entries
# produces N dialogs on the user's screen.
#
# Usage: every operation that names a scope or an entry stamps the file it acts
# on (`touch`): a scope's manifest mtime is its last use, an entry's .gpg mtime
# its last access. Reads count. A stamp never fails the operation it rides on.
# `clear [--for DIR] [DIR ...]` retires a directory's whole scope (that is the
# hook `workmux rm` calls); the vault and the shared ssh identity stay.
#
# Recovery: nothing here is irreplaceable — `copy` re-encrypts vault entries
# from the host store, the ssh key can be re-made and re-registered, and a
# scope's store re-stages from the vault.


{ lib, pkgs, writeShellApplication, writeText, pass, gnupg, coreutils, gawk, openssh, gh
, pinentryTerminal ? pkgs.pinentry-tty       # draws in the prompt pane (tmux or Rex)
, pinentryFallback ? pinentryTerminal      # no GUI: a terminal on the asking tty
, guiFirst ? false                          # legacy opt-in for callers that supply a GUI backend
, pinentryPaneSize ? "35%"                   # that pane's size, as tmux split-window -l takes it
}:

let
  sbpl = import ../sandbox/sbpl.nix { inherit lib; };
  inherit (sbpl) allow deny subpath literal regex remoteUnixSocketAt;

  visibleBrowser = import ../browser/visible-browser.nix { inherit lib pkgs; };

  # The host-side gate (gate/): the one process that can reach a key. What a
  # sandbox gets is two sockets for its own directory, and nothing else — see
  # `rules` below.
  gatePkgs = import ./gate.nix {
    inherit (pkgs) buildGoModule;
    inherit lib gnupg pass pinentryTerminal pinentryFallback guiFirst;
    sallyport = visibleBrowser.daemon;
  };
  gateExec = "${gatePkgs}/bin/pass-sandbox-exec";
  gateGpg = "${gatePkgs}/bin/pass-sandbox-gpg";
  gateCtl = "${gatePkgs}/bin/pass-sandbox-ctl";
  realGit = "${pkgs.git}/bin/git";

  # Sandbox ssh identity paths (sandbox-ssh.nix) — one shared key; the
  # per-scope AGENTS live in scopes/<key>/ssh-agent/ and are managed here.
  sandboxSsh = import ./sandbox-ssh.nix { inherit lib writeShellApplication coreutils openssh; };
  sshDir       = sandboxSsh.sandboxSshDir;
  sshKey       = sandboxSsh.agentKey;

  # ── Per-scope store resolution ──────────────────────────────────────────
  # The Seatbelt profile is written through an UNQUOTED heredoc, so a bare
  # $VAR in a rule below is expanded by the LAUNCHER, per launch. scopeEnv
  # (spliced in by seatbelt-sandbox.nix before the profile is written) defines
  # those variables; when it is absent these defaults point at an empty
  # "unscoped" store so the rule table still resolves.
  gpgHome   = "$PASS_AGENT_HOME";      # default: $HOME/.pass-sandbox/scopes/unscoped/gnupg
  storeDir  = "$PASS_STORE";           # default: $HOME/.pass-sandbox/scopes/unscoped/pass
  keyDir    = "$PASS_KEYS";            # default: $gpgHome/private-keys-v1.d
  agentSock = "$PASS_AGENT_SOCK";      # default: $gpgHome/S.gpg-agent
  sshSock   = "$PASS_SSH_AGENT_SOCK";  # default: .../scopes/unscoped/ssh-agent/agent.sock
  gateCtlSock = "$PASS_GATE_CTL_SOCK"; # this directory's control socket at the gate
  gateSshSock = "$PASS_GATE_SSH_SOCK"; # ... and its ssh-agent socket at the gate

  # Spliced into the sandbox launcher (seatbelt-sandbox.nix `scopeEnv`) BEFORE
  # the profile heredoc is written. Pure shell — no pass-sandbox binary needed
  # at launch time, so there is no dependency cycle and no cost when unused.
  #
  # v2: EVERY launch gets its own scope store under ~/.pass-sandbox/scopes/.
  # A scope is the launch directory (pwd -P), salted by PASS_SANDBOX_SCOPE
  # (host env, optional) so two sandboxes in one directory can hold different
  # grants. The store starts empty until entries are unlocked in that
  # directory; `scope prepare` (also run by the harness preSandboxHook)
  # stages the granted entries and starts the scope's gpg-agent.
  scopeEnv = ''
    PASS_SANDBOX_SCOPE="''${PASS_SANDBOX_SCOPE:-}"
    PASS_SCOPE_DIR="$(cd "''${PROJECT_DIR:-$PWD}" 2>/dev/null && pwd -P || printf '%s' "''${PROJECT_DIR:-$PWD}")"
    PASS_SCOPE_KEY=""
    if command -v sha256sum >/dev/null 2>&1; then
      PASS_SCOPE_KEY="$(printf '%s\0%s' "$PASS_SCOPE_DIR" "$PASS_SANDBOX_SCOPE" | sha256sum | cut -c1-12)"
    fi
    [ -n "$PASS_SCOPE_KEY" ] || PASS_SCOPE_KEY="unscoped"
    PASS_STORE="$HOME/.pass-sandbox/scopes/$PASS_SCOPE_KEY/pass"
    PASS_AGENT_HOME="$HOME/.pass-sandbox/scopes/$PASS_SCOPE_KEY/gnupg"
    PASS_SANDBOX_SCOPE_KEY="$PASS_SCOPE_KEY"
    # Resolved, not assumed: see agent_sock_dir in the CLI (same rule).
    PASS_AGENT_SOCK="$(GNUPGHOME="$PASS_AGENT_HOME" gpgconf --list-dirs socketdir 2>/dev/null || printf '%s' "$PASS_AGENT_HOME")/S.gpg-agent"
    PASS_KEYS="$PASS_AGENT_HOME/private-keys-v1.d"
    PASS_SSH_AGENT_SOCK="$HOME/.pass-sandbox/scopes/$PASS_SCOPE_KEY/ssh-agent/agent.sock"
    # The gate's two sockets for THIS directory. The sandbox may reach these
    # and nothing else under ~/.pass-sandbox (see `rules`): the agent sockets,
    # the keyring and the store are all outside its reach.
    PASS_GATE_CTL_SOCK="$HOME/.pass-sandbox/scopes/$PASS_SCOPE_KEY/gate/ctl.sock"
    PASS_GATE_SSH_SOCK="$HOME/.pass-sandbox/scopes/$PASS_SCOPE_KEY/gate/ssh.sock"
    # Safety net for launchers that splice scopeEnv but skip preSandboxHook.
    # --holder $$: this launcher lives as long as the session (the Seatbelt
    # wrapper waits on sandbox-exec, the bwrap launcher execs bwrap), so its
    # lease is what keeps the directory's grants; they are cleared a minute
    # after the last session here ends (the gate's leases.go).
    "${pass-sandbox}/bin/pass-sandbox" scope prepare --for "$PASS_SCOPE_DIR" --holder "$$" >/dev/null 2>&1 || true
  '';

  # v2 policy: prompt on EVERY secret op; pinentry-mac's keychain checkbox is
  # disabled by init so a stray tick can't silently cache the passphrase.
  # No pinentry-program line here: apply_agent_conf/ensureHook compose it,
  # because the dialog names the asking scope and that can only travel in the
  # program's PATH (gpg-agent execs pinentry-program as argv[0] and hands the
  # child a filtered environment).
  # no-allow-external-cache keeps caching a property of the agent rather than of
  # pinentry-mac's keychain checkbox: pinentry-mac reads the login keychain when
  # an external cache is allowed, and an answer from a stale/absent keychain item
  # shows up as an empty passphrase.
  #
  # The TTL is the length of one unlock: the first prompt fills the cache, later
  # operations reuse it until it lapses (max-cache-ttl caps the window even under
  # continuous use).  While a cache entry lives, every secret operation in that
  # scope is silent — including ciphertext a sandbox kept from before a `lock`
  # — so this trades per-decrypt approval for a per-window one.  The cap is a day
  # and not the TTL: the window has to end on its own, not only when someone
  # remembers to lock it.
  gpgCacheTtl = 3600;
  gpgCacheTtlMax = 86400;
  gpgAgentConfBase = writeText "gpg-agent.conf" ''
    no-allow-external-cache
    # Match the answering window agents allow; gpg-agent otherwise gives up after two minutes.
    pinentry-timeout 3600
    default-cache-ttl ${toString gpgCacheTtl}
    max-cache-ttl ${toString gpgCacheTtlMax}
  '';

  # ── Pinentry proxy: annotate dialogs, record every prompt ────────────────
  # apply_agent_conf points each agent's pinentry-program at
  # ~/.pass-sandbox/pinentry/<role>/pinentry — a symlink to this script — so the
  # dialog can name the asking scope (or the host keyring) and every prompt lands
  # in ~/.pass-sandbox/audit.log. Trust model: the script's header.
  # A pinentry package's program is its own pname (pinentry-curses, pinentry-mac,
  # pinentry-tty): the caller passes the package, not a path.
  pinentryBin = p: "${p}/bin/${p.pname or "pinentry"}";

  pinentryWrapper = writeShellApplication {
    name = "pass-sandbox-pinentry";
    # jq and ps find a Rex prompt pane's block (resolve_rex).
    runtimeInputs = [ coreutils pkgs.jq pkgs.unixtools.ps ];
    text = builtins.replaceStrings
      [ "@pinentry_terminal@" "@pinentry_fallback@" "@pinentry_pane_size@" "@gui_first@" ]
      [ "${pinentryBin pinentryTerminal}" "${pinentryBin pinentryFallback}" pinentryPaneSize (if guiFirst then "1" else "0") ]
      (builtins.readFile ./pass-sandbox-pinentry.sh);
  };

  # ── The pass-sandbox CLI ─────────────────────────────────────────────────
  pass-sandbox = writeShellApplication {
    name = "pass-sandbox";
    runtimeInputs = [ pass gnupg coreutils gawk openssh ];
    text = ''
      set -euo pipefail

      GPGHOME="''${PASS_AGENT_HOME:-$HOME/.pass-sandbox/gnupg}"
      # In a sandbox the launcher exports PASS_STORE + PASS_AGENT_HOME; on the
      # host they are unset and the vault is the working store.
      ROOT="$HOME/.pass-sandbox"
      # The shared keyring regardless of PASS_AGENT_HOME: host-side code that says
      # "the host agent" must not be redirectable by a leaked sandbox variable.
      HOSTHOME="$ROOT/gnupg"
      VAULT="$ROOT/vault"
      SCOPES="$ROOT/scopes"
      # The store is OURS to pick: the launcher's PASS_STORE inside a sandbox, the
      # vault on the host. An inherited PASSWORD_STORE_DIR is deliberately
      # ignored — home-manager exports the HOST store there for every shell
      # (home/programs/pass.nix), and honoring it would point pass at
      # ~/.password-store while GNUPGHOME below is the sandbox keyring: gpg then
      # looks for the host store's recipient there, misses, falls back to WKD and
      # every write dies with "encryption failed: General error".
      STORE="''${PASS_STORE:-$VAULT}"
      # Sandbox ssh identity (paths shared with sandbox-ssh.nix). The AGENT is per
      # scope, not shared: a sandbox reaches only its own scope's agent, through that
      # scope's gate socket.
      SSH_DIR="${sshDir}"
      SSH_KEY="${sshKey}"
      SSH_PUB="$SSH_KEY.pub"
      SSH_ENTRY="sandbox/ssh/id_ed25519"       # HOST pass-store backup of the passphrase
      SSH_VAULT_ENTRY="ssh/id_ed25519"         # vault entry: the operational source
      SSH_NAME="default"                       # selected by ssh_identity/--key
      export GNUPGHOME="$GPGHOME"
      export PASSWORD_STORE_DIR="$STORE"
      # Never let a sandboxed gpg spawn its own (keyless) agent if the socket
      # is missing — fail loudly instead.
      export GPG="gpg --no-autostart"
      # The base agent policy; the pinentry-program line is per agent (see
      # apply_agent_conf).
      CONF_BASE=${gpgAgentConfBase}
      GPG_TTL=${toString gpgCacheTtl}
      # The pinentry proxy and its per-role symlink tree (see pinentryWrapper).
      PINENTRY_WRAPPER=${pinentryWrapper}/bin/pass-sandbox-pinentry
      PINENTRY_DIR="$ROOT/pinentry"
      AUDIT_LOG="$ROOT/audit.log"
      # `ls` is pass's own tree; this marks the vault entries it cannot read.
      # No U+FE0E: the text-presentation form renders as a broken box.
      LOCK_MARK='🔒'
      # Color on a terminal only, and never under NO_COLOR (no-color.org). The
      # same tty test gates the multi-line wiring banner, so redirected output
      # is one line and escape-free.
      if [ -t 1 ]; then TTY=1; else TTY=0; fi
      if [ "$TTY" -eq 1 ] && [ -z "''${NO_COLOR+x}" ]; then COLOR=1; else COLOR=0; fi

      usage() {
        echo "pass-sandbox — sandbox gpg keyring + per-sandbox pass stores (v2)"
        echo
        echo "  pass-sandbox init [--name NAME] [--email EMAIL] [--reset]"
        echo "      Guided setup — keyring, vault, ssh key, sandbox git identity; also"
        echo "      disables the pinentry keychain checkbox. Re-running repairs (nothing"
        echo "      wiped); --reset starts over instead: it prints the grants it is"
        echo "      dropping, moves the root and the v1 leftovers aside as"
        echo "      .bak-<timestamp>, and sets everything up fresh."
        echo "  pass-sandbox copy <host-entry> [...]        (host-only)"
        echo "      Copy from the HOST pass store into the vault (re-encrypted)."
        echo "      The vault is sealed — grant per directory with 'unlock' below."
        echo "      (NOTE: 'pass-sandbox cp' is rejected — it would otherwise mean"
        echo "       'pass cp', i.e. a copy inside the store, not this import.)"
        echo "  pass-sandbox unlock [-t secs] <entry> [...] (host-only, IN a directory)"
        echo "  pass-sandbox lock   <entry> [...]         (host-only, IN a directory)"
        echo "      Grant/revoke entries for the CURRENT DIRECTORY's sandbox scope."
        echo "      First unlock creates the scope. unlock copies vault→scope store;"
        echo "      lock deletes the scope copy. With a second argument, <flavor>"
        echo "      grants the parked profile <entry>.<flavor> (see 'pass-sandbox locked')."
        echo "      With -t, unlock also opens a read window for those entries: one"
        echo "      pinentry now, then reads need neither passphrase nor approval until"
        echo "      it lapses ('lock' or 'gpg lock' ends it early). Without -t, every"
        echo "      read asks, as before."
        echo "  pass-sandbox lock --vault <entry> [...]     (host-only)"
        echo "      Global off-switch: delete the vault copy AND prune every scope."
        echo "  pass-sandbox clear [--for DIR] [DIR ...]    (host-only)"
        echo "      Drop a directory's whole scope: its entries, its gpg-agent and its"
        echo "      ssh-agent. The vault and the shared ssh IDENTITY are untouched."
        echo "      Matching goes through the directory recorded in each manifest, so it"
        echo "      still finds the scope once the directory itself is gone — this is"
        echo "      what 'workmux rm' calls when it retires a worktree. Idempotent: an"
        echo "      unknown directory is a no-op, not an error."
        echo "  pass-sandbox scope list|init|prepare|stage|sync|forget [--for DIR]"
        echo "  pass-sandbox scope agent up|down|status|reap [--for DIR]"
        echo "  pass-sandbox scope refresh [--for DIR]"
        echo "      Per-directory bookkeeping (host-only; bare 'scope' works in a"
        echo "      sandbox and reports the current scope). 'prepare' stages the"
        echo "      store and starts the directory's gpg-agent — every launch runs"
        echo "      it. stage and agent default to the current directory; --for DIR"
        echo "      targets another one, and init, prepare, sync and forget need it."
        echo "      'refresh' re-composes and restarts every agent whose wiring is"
        echo "      older than this build — the host keyring and each scope — which is"
        echo "      how a rebuild reaches sandboxes that are already running."
        echo "  pass-sandbox gpg unlock [-t secs] [--for DIR]   (host-only)"
        echo "  pass-sandbox gpg lock [--for DIR]               (host-only)"
        echo "      unlock opens a read window: one pinentry now, then no dialog at"
        echo "      all (neither passphrase nor approval) for ''${GPG_TTL}s. lock closes"
        echo "      it at once. A directory with nothing granted has no scope cache to"
        echo "      warm, so unlock warms the SHARED keyring instead (what copy and the"
        echo "      host-side pass-through spend pinentries on); -t does not apply there."
        echo "  pass-sandbox browser setup                    (host-only)"
        echo "      Print the unpacked extension path and pairing secret for daily Chromium."
        echo "  pass-sandbox browser unlock [-t secs] [--for DIR]   (host-only)"
        echo "  pass-sandbox browser lock [--for DIR]             (host-only)"
        echo "  pass-sandbox browser status [--for DIR]"
        echo "      unlock leases this directory's visible-Chromium client for secs"
        echo "      (default 900); lock disconnects it immediately. Domains are managed"
        echo "      in the Sallyport extension's global allowlist."
        echo "  pass-sandbox ssh init --name NAME [--force]"
        echo "      Create an ssh identity: its own key, vault entry and host-store"
        echo "      backup.  NAME is required; 'default' is the identity"
        echo "      'pass-sandbox init' creates.  --key NAME (unlock/lock/pubkey/"
        echo "      copy-id) selects an identity; without it the 'default' one."
        echo "  pass-sandbox ssh unlock [-t secs] [--key NAME] [--for DIR]"
        echo "  pass-sandbox ssh lock [--key NAME] [--for DIR]"
        echo "      unlock = decrypt the passphrase from the vault (pinentry) and"
        echo "      load that identity into THIS directory's ssh agent for -t seconds"
        echo "      (default 3600; 0 = until lock); lock = remove it from that agent."
        echo "  pass-sandbox ssh pubkey [--key NAME]   print the public key (works in a sandbox)"
        echo "  pass-sandbox ssh copy-id <user@host>   install an identity's pubkey on a server,"
        echo "      authenticated with your HOST ssh key (host-only)"
        echo "      Legacy aliases: gpg-lock/gpg-unlock, ssh-lock/ssh-unlock."
        echo "  pass-sandbox locked"
        echo "      List the vault entries (the grantable catalog)."
        echo "  pass-sandbox audit [-n N]"
        echo "      Prompts the pinentry proxy has seen (time, scope, key, kind, result,"
        echo "      and the sandbox's own claim), newest last. The prompt itself shows"
        echo "      the same facts: everything except 'sandbox claim' is derived host-side."
        echo "  pass-sandbox ls"
        echo "      This directory's scope and agent state, then pass's own tree view of"
        echo "      its entries, with a lock on every vault entry the directory cannot"
        echo "      read. With arguments it is pass's ls itself."
        echo "  pass-sandbox sign-key [--gh]"
        echo "      Print the gpg signing identity + public key (verified commits)."
        echo "      --gh: upload the key to GitHub via gh + check commit-email state."
        echo "  pass-sandbox show|insert|edit|generate|mv|rm|... <pass args>"
        echo "      Anything else passes through to pass against the scope store"
        echo "      (in a sandbox) or the vault (on the host)."
      }

      die() { echo "pass-sandbox: $*" >&2; exit 1; }

      has_key() {
        gpg --batch --list-secret-keys --with-colons 2>/dev/null | awk -F: '$1=="sec"{found=1} END{if (found) exit 0; exit 1}'
      }

      fprs() {
        gpg --batch --list-secret-keys --with-colons | awk -F: '$1=="fpr"{print $10}'
      }

      # $1 = agent homedir, $2 = its role (a scope key, or `host` for the shared
      # keyring), $3 = the directory that role stands for (empty for `host`).
      # The pinentry-program line is composed here so the proxy learns its role
      # from its own path, and the directory is written next to that symlink:
      # gpg-agent hands pinentry a FILTERED environment and the manifest may not
      # exist (an entry written inside a sandbox never needs an `unlock`), so a
      # file the harness writes at every launch is the only reliable channel.
      apply_agent_conf() {
        local home="''${1:-$GPGHOME}" role="''${2:-host}" dir="''${3:-}"
        mkdir -p "$home"
        chmod 700 "$home"
        mkdir -p "$PINENTRY_DIR/$role"
        chmod 700 "$PINENTRY_DIR" "$PINENTRY_DIR/$role"
        ln -sf "$PINENTRY_WRAPPER" "$PINENTRY_DIR/$role/pinentry"
        printf '%s\n' "$dir" > "$PINENTRY_DIR/$role/where"
        chmod 600 "$PINENTRY_DIR/$role/where"
        {
          printf 'pinentry-program %s\n' "$PINENTRY_DIR/$role/pinentry"
          cat "$CONF_BASE"
        } > "$home/gpg-agent.conf"
        chmod 600 "$home/gpg-agent.conf"
      }

      scope_pinentry_rm() { rm -rf "''${PINENTRY_DIR:?}/''${1:?}"; }

      # Is this agent wired the way THIS build wires it? False means the agent was
      # started by an older build (a conf is read at agent start, and the role
      # symlink can point into an older store path) or its role dir predates the
      # `where` file the proxy reads. Re-pointing a symlink DOES reach a running
      # agent — gpg-agent execs the configured path per prompt — but the TTL and
      # the pinentry path only take effect on restart, so a mismatch restarts.
      conf_current() {  # HOME ROLE
        local conf="$1/gpg-agent.conf" expected
        [ -r "$conf" ] || return 1
        [ -e "$PINENTRY_DIR/$2/where" ] || return 1
        [ "$(readlink "$PINENTRY_DIR/$2/pinentry" 2>/dev/null)" = "$PINENTRY_WRAPPER" ] || return 1
        expected="$(printf 'pinentry-program %s\n' "$PINENTRY_DIR/$2/pinentry"; cat "$CONF_BASE")"
        [ "$(cat "$conf")" = "$expected" ]
      }

      conf_make_current() {  # HOME ROLE [DIR] — compose the conf and restart
        local home="$1" role="$2" dir="''${3:-}"
        link_shared_keyring "$home"
        apply_agent_conf "$home" "$role" "$dir"
        GNUPGHOME="$home" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
        if ! GNUPGHOME="$home" gpgconf --launch gpg-agent >/dev/null 2>&1; then
          GNUPGHOME="$home" gpg-agent --daemon >/dev/null 2>&1 || true
        fi
      }

      # The shared keyring's agent, same composition with the `host` role.
      host_agent_up() { conf_make_current "$HOSTHOME" host; }

      # ── Per-scope gpg-agents (one socket + config per scope) ────────────
      scope_agent_home()   { printf '%s/%s/gnupg' "$SCOPES" "$1"; }
      scope_agent_marker() { printf '%s/%s/unlocked' "$SCOPES" "$1"; }
      scope_agent_conf()   { printf '%s/gpg-agent.conf' "$(scope_agent_home "$1")"; }

      # Where a GNUPGHOME's agent socket actually is. It is NOT always
      # <home>/S.gpg-agent: Linux GnuPG relocates sockets to the extra socket
      # dir (…/gnupg/d.<hash>) to keep paths short, while macOS (no
      # XDG_RUNTIME_DIR) keeps them in the homedir. gpgconf knows; ask it.
      agent_sock_dir() {  # GNUPGHOME
        local d
        d="$(GNUPGHOME="$1" gpgconf --list-dirs socketdir 2>/dev/null)"
        printf '%s' "''${d:-$1}"
      }

      # The agent needs the public keyring; the SECRET key is reached through a
      # symlink back to the shared keydir so there is exactly one copy of the
      # secret material, and the sandbox's deny on that path still covers it.
      link_shared_keyring() {
        local home="$1" f
        mkdir -p "$home"
        chmod 700 "$home"
        # pubring + the keydir are shared. The trustdb is NOT: the shared copy is
        # read-only inside a sandbox, so a symlink to it makes every sandboxed gpg
        # listing die with EPERM on the update, while a scope's own trustdb (which
        # gpg rebuilds on demand) is writable there.
        for f in pubring.kbx private-keys-v1.d; do
          [ -e "$GPGHOME/$f" ] || continue
          if [ ! -e "$home/$f" ] && [ ! -L "$home/$f" ]; then
            ln -s "$GPGHOME/$f" "$home/$f"
          fi
        done
        # Clear the trustdb symlink older launches left behind.
        if [ -L "$home/trustdb.gpg" ]; then rm -f "$home/trustdb.gpg"; fi
      }

      # Restart so the conf on disk is in force. --keep leaves an agent already
      # running the current conf alone: every launch runs `scope prepare`, which
      # would otherwise wipe a `gpg unlock` window.
      scope_agent_up() {  # KEY [DIR] [--keep]
        local key="$1" dir="''${2:-}" keep="''${3:-}"
        local home; home="$(scope_agent_home "$key")"
        if [ "$keep" = "--keep" ] && scope_agent_running "$key" && conf_current "$home" "$key"; then
          return 0
        fi
        conf_make_current "$home" "$key" "$dir"
        [ -S "$(agent_sock_dir "$home")/S.gpg-agent" ] \
          || die "scope agent up: no gpg-agent socket in $home — check the keyring"
      }

      scope_agent_down() {
        local home
        home="$(scope_agent_home "$1")"
        GNUPGHOME="$home" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
        GNUPGHOME="$home" gpg-connect-agent 'KILLAGENT' /bye >/dev/null 2>&1 || true
      }

      scope_agent_running() {
        local home
        home="$(scope_agent_home "$1")"
        [ -S "$(agent_sock_dir "$home")/S.gpg-agent" ] || return 1
        GNUPGHOME="$home" gpg-connect-agent 'NOP' /bye >/dev/null 2>&1
      }

      # Drop agents whose scope no longer exists, so forgotten scopes (and the
      # scoped tree as a whole) cannot leak idle agents.
      scope_agent_reap() {
        local d key
        shopt -s nullglob
        for d in "$SCOPES"/*/gnupg; do
          key="$(basename "$(dirname "$d")")"
          if [ -f "$(scope_manifest "$key")" ]; then continue; fi
          scope_agent_down "$key"
          scope_ssh_agent_down "$key"
          scope_pinentry_rm "$key"
          rm -rf "''${SCOPES:?}/''${key:?}"
        done
      }

      # One line per scope: directory, agent states, ssh contents. The scope key
      # is an opaque hash and is deliberately not shown: the directory is the
      # identifier a human can act on.
      scope_agent_status() {
        local key="$1" state
        if scope_agent_running "$key"; then state="up"; else state="down"; fi
        printf 'agent=%s  ssh=%s  policy=%s  conf=%s' "$state" "$(scope_ssh_key_state "$key")" \
          "$([ "$GPG_TTL" -gt 0 ] && printf 'cache-%ss' "$GPG_TTL" || printf 'prompt-per-decrypt')" \
          "$(scope_conf_state "$key")"
      }

      # ── Per-scope ssh-agents ─────────────────────────────────────────────
      scope_ssh_dir()     { printf '%s/%s/ssh-agent' "$SCOPES" "$1"; }
      scope_ssh_sock()    { printf '%s/agent.sock' "$(scope_ssh_dir "$1")"; }
      scope_ssh_pidfile() { printf '%s/agent.pid' "$(scope_ssh_dir "$1")"; }

      # One ssh-agent per scope, started by `scope prepare` and stopped by
      # forget/reap. `ssh unlock` adds the shared key with a TTL, so a grant
      # decays on its own.
      scope_ssh_agent_up() {
        local key="$1" dir sock pidf out pid
        dir="$(scope_ssh_dir "$key")"; sock="$(scope_ssh_sock "$key")"; pidf="$(scope_ssh_pidfile "$key")"
        mkdir -p "$dir"
        if [ ! -S "$sock" ] || [ ! -f "$pidf" ] || ! kill -0 "$(cat "$pidf" 2>/dev/null)" 2>/dev/null; then
          rm -f "$sock" "$pidf"
          out="$(ssh-agent -s -a "$sock")" || die "scope ssh agent up: ssh-agent failed to start"
          pid="$(printf '%s\n' "$out" | sed -n 's/^SSH_AGENT_PID=\([0-9]*\);.*/\1/p' | head -1)"
          [ -n "$pid" ] || die "scope ssh agent up: could not read SSH_AGENT_PID"
          printf '%s\n' "$pid" > "$pidf"
        fi
      }

      scope_ssh_agent_down() {
        local pidf; pidf="$(scope_ssh_pidfile "$1")"
        if [ -f "$pidf" ]; then
          kill "$(cat "$pidf" 2>/dev/null)" 2>/dev/null || true
        fi
        rm -rf "$(scope_ssh_dir "$1")"
      }

      scope_ssh_deadline() { printf '%s/ssh-deadline' "$(scope_agent_home "$1")"; }

      # What a scope's ssh agent holds, for `status`. No [ -S ] test: inside a
      # sandbox the socket's directory is denied, so stat answers "no" while
      # connecting to the socket works — ssh-add's exit code carries it instead:
      # 0 = the key is loaded, 1 = reachable but empty, 2 = no agent there. The
      # deadline lives beside the gpg agent's files because the ssh-agent dir
      # itself is denied to the sandbox (that tree IS granted rw on launch).
      scope_ssh_key_state() {  # KEY [SOCKET]  (socket defaults to that scope's)
        local key="$1" sock="''${2:-}" rc=0 d left
        [ -n "$sock" ] || sock="$(scope_ssh_sock "$key")"
        SSH_AUTH_SOCK="$sock" ssh-add -l >/dev/null 2>&1 || rc=$?
        case "$rc" in
          0) ;;
          1) printf 'up, no key'; return 0 ;;
          *) printf 'down'; return 0 ;;
        esac
        d="$(scope_ssh_deadline "$key")"
        if [ -f "$d" ]; then
          left=$(( $(cat "$d" 2>/dev/null || echo 0) - $(date +%s) ))
          if [ "$left" -gt 0 ]; then
            printf 'up, key loaded (%dm left)' "$(( (left + 59) / 60 ))"
            return 0
          fi
        fi
        printf 'up, key loaded'
      }

      # Start over. `init --reset` calls this: nothing under the root is a source
      # of truth (vault entries re-`copy` from the host store), so this is the one
      # destructive path — and the granted directories are the one thing that
      # cannot be rebuilt, so it prints them first. Everything is moved aside as
      # .bak-<timestamp>, never deleted.
      reset_state() {
        local key d m ts
        shopt -s nullglob
        local -a manifests=( "$SCOPES"/*/manifest )
        if [ ''${#manifests[@]} -gt 0 ]; then
          echo "pass-sandbox: grants being dropped (re-grant with 'pass-sandbox unlock' after):"
          for m in "''${manifests[@]}"; do
            key="$(basename "$(dirname "$m")")"
            printf '  %s  <- %s\n' "$(scope_manifest_dir "$key")" "$(scope_entries "$key" | tr '\n' ' ')"
          done
        fi
        # Agents first: a live agent keeps the old secret key in memory even after
        # the files behind it are gone.
        for d in "$SCOPES"/*/gnupg; do
          key="$(basename "$(dirname "$d")")"
          scope_agent_down "$key" || true
          scope_ssh_agent_down "$key" || true
        done
        GNUPGHOME="$GPGHOME" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
        # The whole root, so strays from older layouts go with it, plus the v1
        # leftovers it never held.
        ts="$(date +%Y%m%d-%H%M%S)"
        local -a targets=( "$ROOT" "$HOME/.sandbox/gnupg" "$HOME/.sandbox/pass" "$HOME/.sandbox/ssh" "$HOME/.sandbox/ssh-agent" )
        for d in "''${targets[@]}"; do
          [[ -e "$d" ]] || continue
          mv "$d" "$d.bak-$ts"
          echo "pass-sandbox: moved aside: $d -> $d.bak-$ts"
        done
        # Data fetched with the key being dropped: the gh CLI cache (writable in
        # a sandbox, so it can hold API responses).
        rm -rf "$HOME/.cache/gh"
        env -u GNUPGHOME -u PASSWORD_STORE_DIR -u GPG pass rm -f sandbox/gnupg-backup >/dev/null 2>&1 || true
      }

      cmd_init() {
        local reset=0
        local name="pass-sandbox (sandboxed agents)"
        local name_set=0
        local email="maca@aelita.io"
        local email_set=0
        local primary=""
        while [[ $# -gt 0 ]]; do
          case "$1" in
            --reset) reset=1 ;;
            --name) name="$2"; shift; name_set=1 ;;
            --email) email="$2"; shift; email_set=1 ;;
            -h|--help) usage; exit 0 ;;
            *) die "init: unknown option '$1' (try --name/--email/--reset)" ;;
          esac
          shift
        done

        # Host-only: it rewrites the keys and the root that sandboxes are denied,
        # and `--reset` moves the whole root aside.
        refuse_if_inside "init"

        # Guided flow: a plain `pass-sandbox init` on an existing setup asks
        # before replacing it. Answering no falls through to repair mode below
        # (keep the identity, only fill gaps — nothing is wiped or asked).
        if [[ $reset -eq 0 ]] && has_key; then
          local ans=""
          if [[ -t 0 ]]; then
            read -rp "An existing pass-sandbox setup was found. Replace it with a new identity and passphrase? [y/N] " ans
          fi
          if [[ "$ans" == "y" || "$ans" == "Y" ]]; then
            reset=1
          else
            echo "pass-sandbox: keeping the existing setup (repair mode) — pass --reset to replace non-interactively"
          fi
        fi

        # `--reset` is the start-over path: agents off, the root and the v1
        # leftovers moved aside, the grant list printed.
        if [[ $reset -eq 1 ]]; then
          reset_state
        fi

        # v2 policy: no keychain caching of the passphrase.
        defaults write org.gpgtools.pinentry-mac DisableKeychain -bool true 2>/dev/null || true

        echo "pass-sandbox: keyring=$GPGHOME vault=$VAULT"
        mkdir -p "$GPGHOME" "$VAULT"
        chmod 700 "$GPGHOME" "$VAULT"

        if has_key; then
          # ── idempotent re-run: keep the existing key, never ask again ──
          primary="$(fprs | awk 'NR==1{print}')"
          [[ -n "$primary" ]] || die "init: found a key but could not read its fingerprint"
          echo "pass-sandbox: gpg key already exists ($primary) — keeping it"
        else
          # ── fresh keyring: the ONLY time a passphrase is asked ──
          # Identity name + email: asked (unless given via --name/--email) so
          # re-inits don't silently reuse the old identity. Empty keeps default.
          if [[ $name_set -eq 0 || $email_set -eq 0 ]]; then
            local ans
            if [[ $name_set -eq 0 ]]; then
              read -rp "Name for the new key identity [$name]: " ans
              if [[ -n "$ans" ]]; then
                name="$ans"
              fi
            fi
            if [[ $email_set -eq 0 ]]; then
              read -rp "Email for the new key identity [$email]: " ans
              if [[ -n "$ans" ]]; then
                email="$ans"
              fi
            fi
          fi
          # Passphrase + confirmation (hidden input). No recovery if mistyped.
          read -rsp "New passphrase for the sandbox gpg key: " P1
          echo
          read -rsp "Confirm passphrase:                    " P2
          echo
          if [[ -z "$P1" ]]; then
            die "empty passphrase"
          fi
          if [[ "$P1" != "$P2" ]]; then
            die "passphrases do not match"
          fi
          TMP="$(mktemp "''${TMPDIR:-/tmp}/pass-sandbox-init.XXXXXX")"
          chmod 600 "$TMP"
          printf '%s' "$P1" > "$TMP"
          P1=
          P2=

          cleanup() {
            rm -f "$TMP"
            apply_agent_conf
            gpgconf --kill gpg-agent >/dev/null 2>&1 || true
            GNUPGHOME="$GPGHOME" gpgconf --launch gpg-agent >/dev/null 2>&1 || true
          }
          trap cleanup EXIT INT TERM

          # Temporary agent config: loopback pinentry + long cache so the whole
          # init runs silently off the typed passphrase file.
          {
            echo "pinentry-program ${pinentryBin pinentryFallback}"
            echo "allow-loopback-pinentry"
            echo "default-cache-ttl 86400"
            echo "max-cache-ttl 86400"
          } > "$GPGHOME/gpg-agent.conf"
          chmod 600 "$GPGHOME/gpg-agent.conf"
          gpgconf --kill gpg-agent >/dev/null 2>&1 || true
          if ! gpgconf --launch gpg-agent; then
            die "could not start the sandbox gpg-agent (see errors above) — try 'pass-sandbox-agent-start'"
          fi

          GPG_BASE=( --no-autostart --batch --pinentry-mode loopback --passphrase-file "$TMP" )
          # pass honors $GPG (word-split on purpose); direct gpg calls use the array.
          export GPG="gpg ''${GPG_BASE[*]}"

          echo "pass-sandbox: generating key: $name <$email> (ed25519 cert primary)"
          gpg "''${GPG_BASE[@]}" --quick-generate-key "$name <$email>" ed25519 cert 0

          primary="$(fprs | awk 'NR==1{print}')"
          [[ -n "$primary" ]] || die "key generation failed"

          echo "pass-sandbox: adding ed25519 signing subkey (future git commit signing)"
          gpg "''${GPG_BASE[@]}" --quick-add-key "$primary" ed25519 sign 0
          echo "pass-sandbox: adding cv25519 encryption subkey (pass)"
          gpg "''${GPG_BASE[@]}" --quick-add-key "$primary" cv25519 encr 0
        fi

        # ── vault: ensure .gpg-id (public-key op — no passphrase needed) ──
        if [[ ! -f "$VAULT/.gpg-id" ]]; then
          env PASSWORD_STORE_DIR="$VAULT" pass init "$primary" >/dev/null || die "init: 'pass init' failed"
          echo "pass-sandbox: vault initialized for $primary"
        else
          # A vault carried over from an older keyring keeps encrypting to ITS
          # key: init never rewrites .gpg-id, and a key this keyring does not hold
          # fails deep inside gpg with a bare "No public key" — so say it here.
          local r missing=()
          while IFS= read -r r; do
            [[ -n "$r" ]] || continue
            gpg --batch --list-keys "$r" >/dev/null 2>&1 || missing+=( "$r" )
          done < "$VAULT/.gpg-id"
          if [[ ''${#missing[@]} -gt 0 ]]; then
            echo
            echo "pass-sandbox: WARNING — the vault encrypts to a key this keyring does not hold:"
            for r in "''${missing[@]}"; do echo "                 $r"; done
            echo "              Every vault write (copy/insert/edit) will fail with 'No public key'."
            echo "              Import that key, or re-key the vault to the live one and re-copy:"
            echo "                GNUPGHOME=$GPGHOME PASSWORD_STORE_DIR=$VAULT pass init $primary"
            echo "                pass-sandbox copy <entry> ...   # re-encrypts from the host store"
          fi
        fi

        # ── sandbox ssh identity (public-op bootstrap; never asks a passphrase) ──
        # `default` keeps the paths this has always used; `pass-sandbox ssh init
        # --name` makes further identities with the same helper.
        ssh_create_identity default "$name <$email>"

        # Make sure the host gpg-agent is up (no-op if already running, so an
        # existing gpg-unlock cache survives re-runs).
        GNUPGHOME="$GPGHOME" gpgconf --launch gpg-agent >/dev/null 2>&1 || true

        echo
        # Sandboxed git reads this via GIT_CONFIG_GLOBAL: identity + signing
        # subkey of the key we just made, so init leaves nothing for a later
        # launch to fix up. (Every launch refreshes it too — `scope prepare` — and
        # it is the only writer of that file, hence no CLI command of its own.)
        ensure_git_config

        echo "=== pass-sandbox ready ==="
        echo "keyring : $GPGHOME"
        echo "vault   : $VAULT   (sealed from sandboxes)"
        echo "primary : $primary"
        echo "ssh key : $SSH_KEY   (passphrase: vault '$SSH_VAULT_ENTRY' + HOST store backup)"
        if [[ -f "$SSH_PUB" ]]; then
          echo
          echo "ssh public key — register it wherever the agents need access"
          echo "(forge SSH keys, authorized_keys, ...):"
          cat "$SSH_PUB"
        fi
        echo
        echo "Grant the agents access (host side):"
        echo "  pass-sandbox copy <host-entry>      # host store → vault (sealed)"
        echo "  cd <project> && pass-sandbox unlock <entry>   # grant THIS directory's sandboxes"
        echo "  pass-sandbox ssh unlock            # load the ssh key into the shared agent"
        echo "Reverse: lock <entry> (in the dir) / lock --vault <entry> / ssh lock"
      }

      cmd_copy() {
        [[ $# -ge 1 ]] || die "copy: usage: pass-sandbox copy <host-entry> [...]"
        refuse_if_inside "copy"
        has_key || die "copy: no key in $GPGHOME — run 'pass-sandbox init' first"
        [[ -f "$VAULT/.gpg-id" ]] || die "copy: vault not initialized ($VAULT/.gpg-id missing) — run 'pass-sandbox init'"
        local e val tmp hosterr
        for e in "$@"; do
          # Host-store read + re-encrypt to the vault's key. The vault is sealed,
          # so this never widens any sandbox's access. The host store may not have
          # the entry at all: entries written inside a sandbox (insert + `scope
          # sync`) live in the vault only — so "not in host store" is not the only
          # possible verdict, and the real reason must not be swallowed.
          hosterr="$(mktemp "''${TMPDIR:-/tmp}/pass-sandbox-copy.XXXXXX")"
          val="$(env -u GNUPGHOME -u PASSWORD_STORE_DIR -u GPG pass show "$e" 2>"$hosterr" || true)"
          if [[ -z "$val" ]]; then
            if [[ -f "$VAULT/$e.gpg" ]]; then
              echo "pass-sandbox: '$e' is already in the vault (sealed) — grant it with:" >&2
              echo "                pass-sandbox unlock $e      # run in the project directory" >&2
            else
              echo "pass-sandbox: '$e' not readable from the HOST pass store (~/.password-store):" >&2
              sed 's/^/                /' "$hosterr" >&2 2>/dev/null || true
              echo "                copy imports host → vault; 'insert -m $e' creates a new entry" >&2
            fi
            rm -f "$hosterr"
            continue
          fi
          rm -f "$hosterr"
          # Encrypt to a scratch entry, then swap it in: re-copying must not stop
          # at pass's overwrite prompt (stdin is the value), a failed encrypt must
          # not cost the copy it replaces, and its error must not be swallowed
          # (an unresolvable vault .gpg-id only whispers "No public key").
          tmp="$e.psbx-new"
          mkdir -p "$(dirname "$VAULT/$e.gpg")"
          if ! printf '%s\n' "$val" | env PASSWORD_STORE_DIR="$VAULT" GNUPGHOME="$GPGHOME" pass insert -m "$tmp" >/dev/null 2>&1; then
            echo "pass-sandbox: copy: could not encrypt '$e' into the vault — does '$VAULT/.gpg-id' name a key in $GPGHOME?" >&2
            continue
          fi
          rm -f "$VAULT/$e.gpg"
          mv -f "$VAULT/$tmp.gpg" "$VAULT/$e.gpg"
          echo "pass-sandbox: copied '$e' → vault (sealed — run 'pass-sandbox unlock $e' IN the project dir to grant access)"
        done
        exit 0
      }

      # List entry paths (relative, without .gpg) under a store dir.
      list_store() {
        local d="$1"
        shopt -s nullglob globstar
        for f in "$d"/**/*.gpg; do
          realpath --relative-to="$d" "$f" | awk '{sub(/\.gpg$/,""); print}'
        done | sort
      }

      # ── Per-scope stores ─────────────────────────────────────────────────
      # Manifest = tab-separated, one record per line:
      #   dir<TAB>/abs/launch/dir        e<TAB>entry/path
      #   x<TAB>canonical<TAB>flavor     (parked-flavor activation)
      scope_dir_of() { ( cd "$1" 2>/dev/null && pwd -P ) || printf '%s' "$1"; }
      # Canonical path of a `clear` target. Unlike scope_dir_of this tolerates a
      # directory that is already gone (a removal path may delete the tree
      # first and call us after), falling back to the caller's spelling,
      # absolutised.
      clear_dir_of() {
        local d="$1"
        if [ -d "$d" ]; then ( cd "$d" && pwd -P )
        elif command -v realpath >/dev/null 2>&1; then realpath -m -- "$d"
        else printf '%s' "$d"; fi
      }
      scope_key() {
        printf '%s\0%s' "$(scope_dir_of "$1")" "''${PASS_SANDBOX_SCOPE:-}" \
          | sha256sum | cut -c1-12
      }
      scope_manifest() { printf '%s/%s/manifest' "$SCOPES" "$1"; }
      # Canonical names only — a parked flavor collapses onto its entry.
      scope_entries() {
        local m; m="$(scope_manifest "$1")"
        [ -f "$m" ] || return 0
        awk -F'\t' '$1=="e"{print $2} $1=="x"{print $2}' "$m" | sort -u
      }
      scope_has() {
        local m; m="$(scope_manifest "$1")"
        [ -f "$m" ] || return 1
        awk -F'\t' -v e="$2" '$1=="e" && $2==e {f=1} END{exit !f}' "$m"
      }
      scope_manifest_dir() {
        local m; m="$(scope_manifest "$1")"
        [ -f "$m" ] && awk -F'\t' '$1=="dir"{print $2; exit}' "$m"
      }

      # The directory a scope stands for, as the harness recorded it at launch
      # (`scope prepare`), then as the pinentry role dir records it, then from the
      # manifest.  The first two exist even for a scope with no manifest — an
      # entry written INSIDE a sandbox never needs an unlock — and only the first
      # two are readable by a process the sandbox did not start.
      scope_where_set() {  # KEY DIR
        mkdir -p "$SCOPES/$1"
        printf '%s\n' "$2" > "$SCOPES/$1/where"
        chmod 600 "$SCOPES/$1/where"
      }

      scope_where_get() {  # KEY -> directory, empty when unknown
        local key="$1" w
        for w in "$SCOPES/$key/where" "$PINENTRY_DIR/$key/where"; do
          if [ -r "$w" ]; then head -n 1 "$w"; return 0; fi
        done
        scope_manifest_dir "$key"
      }
      # What to call a scope in output.  $1 = key, $2 = a path to prefer when the
      # manifest has no directory (e.g. a directory just passed on the command
      # line).  Falls back to the key only when nothing better is known — the one
      # case being an unknown scope in an error.
      scope_label() {  # KEY [FALLBACK]
        local d
        d="$(scope_where_get "$1")"
        printf '%s' "''${d:-''${2:-$1}}"
      }
      scope_src() {
        if [ -f "$VAULT/$1.gpg" ]; then printf '%s' "$VAULT/$1.gpg"; fi
      }
      scope_init_manifest() {  # KEY DIR
        local m; m="$(scope_manifest "$1")"
        mkdir -p "$(dirname "$m")"
        [ -f "$m" ] || printf 'dir\t%s\n' "$(scope_dir_of "$2")" > "$m"
      }
      scope_grant() {  # KEY DIR ENTRY
        local m; scope_init_manifest "$1" "$2"; m="$(scope_manifest "$1")"
        if awk -F'\t' -v e="$3" '$1=="e" && $2==e {f=1} END{exit !f}' "$m"; then
          echo "pass-sandbox: $(scope_label "$1" "$2") already has '$3'"
          return 0
        fi
        printf 'e\t%s\n' "$3" >> "$m"
        if [ -z "$(scope_src "$3")" ]; then
          echo "pass-sandbox: $(scope_label "$1" "$2") <- '$3' (NOT in the vault — 'pass-sandbox copy $3' from the host store first)" >&2
        else
          echo "pass-sandbox: $(scope_label "$1" "$2") <- '$3'"
        fi
      }
      scope_grant_flavor() {  # KEY DIR CANONICAL FLAVOR
        local m; scope_init_manifest "$1" "$2"; m="$(scope_manifest "$1")"
        awk -F'\t' -v c="$3" '!($1=="x" && $2==c)' "$m" > "$m.tmp" && mv "$m.tmp" "$m"
        printf 'x\t%s\t%s\n' "$3" "$4" >> "$m"
        echo "pass-sandbox: $(scope_label "$1" "$2") <- '$3' flavor '$4'"
      }
      scope_revoke() {  # KEY ENTRY
        local m; m="$(scope_manifest "$1")"
        [ -f "$m" ] || { echo "pass-sandbox: scope $1: unknown scope" >&2; return 1; }
        awk -F'\t' -v e="$2" '!($1=="e" && $2==e)' "$m" > "$m.tmp" && mv "$m.tmp" "$m"
        echo "pass-sandbox: $(scope_label "$1") -| '$2'"
      }
      # Materialize grants, delete anything not granted — revocation is immediate.
      scope_stage() {  # KEY
        local key="$1" m store kind a b rel f e src
        m="$(scope_manifest "$key")"
        [ -f "$m" ] || return 0
        store="$(scope_store_dir "$key")"
        mkdir -p "$store"
        # The vault's .gpg-id is the authority (see `scope prepare`).
        cp -f "$VAULT/.gpg-id" "$store/.gpg-id" 2>/dev/null || true
        while IFS=$'\t' read -r kind a b; do
          case "$kind" in
            e) src="$(scope_src "$a")"; [ -n "$src" ] || continue
               mkdir -p "$(dirname "$store/$a.gpg")"; cp -f "$src" "$store/$a.gpg" ;;
            x) src="$VAULT/$a.$b.gpg"; [ -f "$src" ] || continue
               mkdir -p "$(dirname "$store/$a.gpg")"; cp -f "$src" "$store/$a.gpg" ;;
          esac
        done < "$m"
        shopt -s nullglob globstar
        for f in "$store"/**/*.gpg; do
          rel="$(realpath --relative-to="$store" "$f")"
          e="''${rel%.gpg}"
          scope_has "$key" "$e" || rm -f "$f"
        done
        # Glob order isn't deepest-first, so sweep until nothing is removed.
        local d removed
        local -a kids
        shopt -s nullglob globstar
        for _ in 1 2 3 4 5; do
          removed=0
          for d in "$store"/**/; do
            [ "$d" != "$store/" ] || continue
            kids=( "$d"* )
            if [ "''${#kids[@]}" -eq 0 ] && rmdir "$d" 2>/dev/null; then removed=1; fi
          done
          [ "$removed" -eq 1 ] || break
        done
      }
      scope_store_dir() { printf '%s/%s/pass' "$SCOPES" "$1"; }

      # ── Usage stamps ─────────────────────────────────────────────────────
      # Every op that names a scope or an entry touches the file it acts on, so
      # a later walk can tell used from unused: a scope's manifest mtime is its
      # last use, an entry's .gpg mtime its last access (reads included). The
      # stamp is best-effort by design — inside a sandbox the manifest is not
      # writable at all, and stamping must never be the reason an op fails.
      stamp() {
        [ -n "''${1:-}" ] || return 0
        # touch would CREATE the file, and a manifest that exists says this
        # directory has a scope: stamping must not be how one is born.
        [ -e "$1" ] || return 0
        touch -- "$1" 2>/dev/null || true
      }
      scope_stamp() {  # KEY — the scope manifest is the marker
        [ -n "''${1:-}" ] || return 0
        stamp "$(scope_manifest "$1")"
      }
      # Stamp every entry named on the command line (passthrough ops): the
      # <entry>.gpg file, or a store directory. Flags and non-entry arguments
      # (git subcommands, fingerprints, patterns) simply match nothing.
      stamp_entries() {  # STORE ARGS...
        local store="$1"; shift
        local a
        for a in "$@"; do
          case "$a" in -*) continue ;; esac
          if [ -f "$store/$a.gpg" ]; then stamp "$store/$a.gpg"
          elif [ -d "$store/$a" ]; then stamp "$store/$a"
          fi
        done
      }
      # Adds to the (client-supplied, unverified) claim shown for this operation;
      # appending rather than replacing keeps an outer shim's context.
      set_claim() { export PINENTRY_USER_DATA="''${PINENTRY_USER_DATA:+''${PINENTRY_USER_DATA} | }$*"; }

      # Strip `--for DIR` / `--for=DIR` out of an argument list.
      FOR_DIR=""; REST=()
      parse_for() {
        FOR_DIR=""; REST=()
        while [ $# -gt 0 ]; do
          case "$1" in
            --for) [ $# -ge 2 ] || die "--for requires a directory"; FOR_DIR="$2"; shift 2 ;;
            --for=*) FOR_DIR="''${1#--for=}"; shift ;;
            *) REST+=( "$1" ); shift ;;
          esac
        done
        # A grant for a path that is not a directory can never match a launch
        # directory, so it would silently strand the entry in a dead scope.
        [ -z "$FOR_DIR" ] || [ -d "$FOR_DIR" ] || die "--for: not a directory: $FOR_DIR"
      }

      # Scope-granting is a host operation: a sandboxed process must not be able
      # to widen its own grant (PASS_SANDBOX_INSIDE is set by the launcher's
      # inner env, unlike PASS_SANDBOX_SCOPE_KEY which the HOST launcher also
      # sets while preparing the profile).
      refuse_if_inside() {
        [ -z "''${PASS_SANDBOX_INSIDE:-}" ] || die "$1: refusing to touch the pass-sandbox setup from inside a sandbox"
      }

      cmd_lock() {
        local vault_mode=0
        local -a args=()
        while [ $# -gt 0 ]; do
          case "$1" in
            --vault) vault_mode=1; shift ;;
            *) args+=( "$1" ); shift ;;
          esac
        done
        parse_for "''${args[@]}"
        set -- ''${REST[@]+"''${REST[@]}"}
        refuse_if_inside "lock"

        # Global off-switch: delete the vault copy and prune every scope holding it.
        if [ "$vault_mode" -eq 1 ]; then
          [ $# -ge 1 ] || die "lock --vault: usage: pass-sandbox lock --vault <entry> [...]"
          local rc=0 m key
          for item in "$@"; do
            if [ -f "$VAULT/$item.gpg" ]; then
              rm -f "$VAULT/$item.gpg"
              echo "pass-sandbox: deleted '$item' from the vault"
            else
              echo "pass-sandbox: lock --vault: not in the vault: '$item'" >&2
              rc=1
            fi
            shopt -s nullglob
            for m in "$SCOPES"/*/manifest; do
              key="$(basename "$(dirname "$m")")"
              if scope_has "$key" "$item"; then
                scope_revoke "$key" "$item"
                scope_stage "$key"
                # Close the entry's read window at the gate, if one is open.
                "${gateCtl}" --host entryunlock "$key" "$item" 0 >/dev/null 2>&1 || true
              fi
            done
          done
          exit $rc
        fi

        [ $# -ge 1 ] || die "lock: usage: pass-sandbox lock [--for DIR] <entry> [...]"
        local dir="''${FOR_DIR:-$PWD}"
        local lkey; lkey="$(scope_key "$dir")"
        [ -f "$(scope_manifest "$lkey")" ] || die "lock: no scope for $(scope_dir_of "$dir") — nothing has been unlocked there"
        local rc=0
        for item in "$@"; do
          scope_revoke "$lkey" "$item" || rc=1
          # Close the entry's read window at the gate, if one is open.
          "${gateCtl}" --host entryunlock "$lkey" "$item" 0 >/dev/null 2>&1 || true
        done
        scope_stage "$lkey"
        scope_stamp "$lkey"
        echo "pass-sandbox: $(scope_label "$lkey" "$PWD"): re-staged, $(scope_entries "$lkey" | wc -l | tr -d ' ') entries"
        exit $rc
      }

      # Drop a directory's whole scope: its entries, its gpg-agent and its
      # ssh-agent. The vault and the shared ssh identity are untouched. Matching
      # goes through the directory in each manifest, so it still finds a scope
      # whose directory is gone, whatever salt created it; an unknown directory
      # is a no-op, so a removal path can call it unconditionally (workmux rm).
      cmd_clear() {
        refuse_if_inside "clear"
        local -a dirs=()
        while [ $# -gt 0 ]; do
          case "$1" in
            --for) [ $# -ge 2 ] || die "clear: --for requires a directory"; dirs+=( "$2" ); shift 2 ;;
            --for=*) dirs+=( "''${1#--for=}" ); shift ;;
            --) shift; break ;;
            -h|--help) usage; exit 0 ;;
            -*) die "clear: unknown option '$1' — usage: pass-sandbox clear [--for DIR] [DIR ...]" ;;
            *) dirs+=( "$1" ); shift ;;
          esac
        done
        while [ $# -gt 0 ]; do dirs+=( "$1" ); shift; done
        [ ''${#dirs[@]} -gt 0 ] || dirs+=( "$PWD" )

        # Resolve targets to keys: the hash for this shell's salt (covers a
        # scope whose manifest was lost), plus every manifest naming that
        # directory (covers other salts, and the deleted-directory case where
        # our hash no longer matches the one computed at launch).
        local d want md key m n found=0
        local -a keys=()
        shopt -s nullglob
        for d in "''${dirs[@]}"; do
          want="$(clear_dir_of "$d")"
          keys+=( "$(scope_key "$want")" )
          for m in "$SCOPES"/*/manifest; do
            key="$(basename "$(dirname "$m")")"
            md="$(scope_manifest_dir "$key")"
            # Compare normalised on BOTH sides: a gone directory cannot be
            # canonicalised by the same route its launcher used, so the /tmp →
            # /private/tmp kind of symlink has to be applied evenly or the
            # manifest never matches.
            if [ "$md" = "$want" ] || [ "$(clear_dir_of "$md")" = "$want" ]; then
              keys+=( "$key" )
            fi
          done
        done

        local -a seen=()
        for key in "''${keys[@]}"; do
          # Never let anything but a real scope key reach the rm -rf below.
          case "$key" in
            unscoped|[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
            *) continue ;;
          esac
          case " ''${seen[*]} " in *" $key "*) continue ;; esac
          [ -d "$SCOPES/$key" ] || continue
          seen+=( "$key" )
          n="$(scope_entries "$key" | wc -l | tr -d ' ')"
          # Agents first: a live agent keeps the secret key in memory even after
          # the files behind it are gone (same reason as reset_state).
          scope_agent_down "$key"
          scope_ssh_agent_down "$key"
          scope_pinentry_rm "$key"
          # Tell the gate. It holds the scope in memory, and `prepare` returns
          # early for a scope it already has — so without this the sockets
          # deleted just below are never re-opened and every later key use
          # fails on a missing ctl.sock.
          "${gateCtl}" --host clear "$key" >/dev/null 2>&1 || true
          rm -rf "''${SCOPES:?}/''${key:?}"
          found=1
          echo "pass-sandbox: cleared $(scope_label "$key" "$want") — $n entries, gpg+ssh agents stopped"
        done
        [ "$found" -eq 1 ] || echo "pass-sandbox: nothing to clear"
        exit 0
      }

      # In-sandbox: report the current scope (the only scope verb allowed inside).
      scope_current() {
        print_scope_state
        printf 'store   : %s\n' "$STORE"
        printf 'note    : one prompt fills a %ss cache; every secret op in that\n' "$GPG_TTL"
        printf '          window is silent (drops on its own, or: gpg lock)\n'
        printf 'grant   : pass-sandbox unlock <entry>   (host side, in this directory)\n'
      }

      cmd_scope() {
        local sub="''${1:-}"; shift || true
        # No arguments inside a sandbox means "what scope am I in?" — answer it
        # instead of refusing; everything else here is host-only.
        if [ -z "$sub" ] && [ -n "''${PASS_SANDBOX_INSIDE:-}" ]; then
          scope_current
          return 0
        fi
        refuse_if_inside "scope"
        local key m dir
        case "$sub" in
          list|"")
            shopt -s nullglob
            if [ -z "$(ls -A "$SCOPES" 2>/dev/null)" ]; then
              echo "pass-sandbox: no scopes yet — unlock an entry in a directory to create one"
              return 0
            fi
            printf '%-7s %s\n' ENTRIES DIRECTORY
            for m in "$SCOPES"/*/manifest; do
              key="$(basename "$(dirname "$m")")"
              printf '%-7s %s\n' "$(scope_entries "$key" | wc -l | tr -d ' ')" "$(scope_label "$key")"
            done
            ;;
          init)
            parse_for "$@"
            [ -n "$FOR_DIR" ] || die "scope init: usage: pass-sandbox scope init --for DIR"
            key="$(scope_key "$FOR_DIR")"
            scope_init_manifest "$key" "$FOR_DIR"
            scope_where_set "$key" "$(scope_dir_of "$FOR_DIR")"
            echo "pass-sandbox: $(scope_dir_of "$FOR_DIR"): scope created"
            ;;
          prepare)
            # What every launch runs: store dir (+.gpg-id), stage if a manifest
            # exists, agent up. Idempotent.
            parse_for "$@"
            [ -n "$FOR_DIR" ] || die "scope prepare: usage: pass-sandbox scope prepare --for DIR [--holder PID]"
            key="$(scope_key "$FOR_DIR")"
            # --holder: the launcher that lives as long as this session. The
            # gate keeps the scope while some holder lives, and clears it (grants
            # and all) once none has for a minute - see the gate's leases.go.
            # Taken FIRST: the gate makes a lease wait for a clear of this scope
            # already under way, so nothing below stages into a scope being
            # removed. No gate, no lease: the scope is then simply kept.
            local holder="" i
            for (( i = 0; i < ''${#REST[@]}; i++ )); do
              case "''${REST[i]}" in
                --holder) holder="''${REST[i+1]:-}" ;;
                --holder=*) holder="''${REST[i]#--holder=}" ;;
              esac
            done
            if [ -n "$holder" ]; then
              "${gateCtl}" --host lease "$key" "$(scope_dir_of "$FOR_DIR")" "$holder" >/dev/null 2>&1 \
                || echo "pass-sandbox: warning: no lease for $FOR_DIR; its scope will outlive this session" >&2
            fi
            scope_stamp "$key"
            scope_where_set "$key" "$(scope_dir_of "$FOR_DIR")"
            local pstore
            pstore="$(scope_store_dir "$key")"
            mkdir -p "$pstore"
            # The vault's .gpg-id is the authority, re-synced every launch: a
            # scope encrypting to a key the vault no longer uses is exactly the
            # "No public key" failure, and it is invisible until a write.
            cp -f "$VAULT/.gpg-id" "$pstore/.gpg-id" 2>/dev/null || true
            # Sandboxed git's identity and signing key, refreshed with the store:
            # the keyring can have changed under us between launches.
            ensure_git_config >/dev/null 2>&1 || true
            [ -f "$(scope_manifest "$key")" ] && scope_stage "$key"
            # --keep: a launch must not wipe a `gpg unlock` window.
            scope_agent_up "$key" "$FOR_DIR" --keep
            scope_ssh_agent_up "$key"
            # Open this directory's two sockets at the gate (idempotent). The
            # gate is a launchd agent; if it is not up, say so rather than
            # leaving every later key use to fail obscurely.
            if ! "${gateCtl}" --host prepare "$key" "$(scope_dir_of "$FOR_DIR")" >/dev/null 2>&1; then
              echo "pass-sandbox: warning: the pass-sandbox gate is not running" >&2
              echo "  start it with: launchctl kickstart -k gui/$(id -u)/org.nix-community.home.pass-sandbox-gate" >&2
            fi
            ;;
          agent)
            local what="''${1:-status}"; shift || true
            case "$what" in
              up)
                parse_for "$@"
                dir="$(scope_dir_of "''${FOR_DIR:-$PWD}")"
                key="$(scope_key "$dir")"
                scope_stamp "$key"
                # Starting an agent by hand is the repair path for a directory
                # whose grants are gone, so name the scope the way `prepare`
                # does: the where file is what a prompt and `scope status` read.
                scope_where_set "$key" "$dir"
                link_shared_keyring "$(scope_agent_home "$key")"
                scope_agent_up "$key" "$dir"
                echo "pass-sandbox: $(scope_label "$key" "$dir"): agent up  [$(scope_agent_status "$key")]"
                ;;
              down)
                parse_for "$@"
                dir="$(scope_dir_of "''${FOR_DIR:-$PWD}")"
                key="$(scope_key "$dir")"
                scope_stamp "$key"
                scope_agent_down "$key"
                echo "pass-sandbox: $(scope_label "$key" "$dir"): agent stopped"
                ;;
              reap)
                scope_agent_reap
                echo "pass-sandbox: reaped agents of no-longer-existing scopes"
                ;;
              status)
                shopt -s nullglob
                for m in "$SCOPES"/*/manifest; do
                  key="$(basename "$(dirname "$m")")"
                  printf '%-7s %s  %s\n' "$(scope_entries "$key" | wc -l | tr -d ' ')" "$(scope_manifest_dir "$key")" "$(scope_agent_status "$key")"
                done
                [ -n "$(ls -A "$SCOPES" 2>/dev/null)" ] || echo "pass-sandbox: no scopes defined"
                ;;
              *) die "scope agent: usage: pass-sandbox scope agent up|down|status|reap [--for DIR]" ;;
            esac
            ;;
          refresh)
            # What a rebuild runs (ensureHook) and what a launch runs cheaply:
            # every agent on this machine was started with the conf the PREVIOUS
            # build composed, and a conf is read at agent start, so a running
            # sandbox would otherwise keep the old pinentry — no annotation, old
            # TTL — until it was relaunched. Restarting only the agents whose
            # wiring actually differs keeps this safe to run at every launch and
            # loses no live cache.
            refuse_if_inside "scope refresh"
            parse_for "$@"
            local n=0 changed=0
            if [ -n "$FOR_DIR" ]; then
              key="$(scope_key "$FOR_DIR")"
              dir="$(scope_dir_of "$FOR_DIR")"
              if conf_current "$(scope_agent_home "$key")" "$key"; then
                printf 'pass-sandbox: %s: agent current\n' "$dir"
              else
                conf_make_current "$(scope_agent_home "$key")" "$key" "$dir"
                printf 'pass-sandbox: %s: agent refreshed\n' "$dir"
              fi
              return 0
            fi
            for dir in "$SCOPES"/*/gnupg; do
              [ -d "$dir" ] || continue
              key="$(basename "$(dirname "$dir")")"
              n=$((n + 1))
              conf_current "$dir" "$key" && continue
              # Not scope_agent_up: one broken scope must not abort the sweep, and
              # this path has nothing to tell a human mid-activation.
              conf_make_current "$dir" "$key" "$(scope_where_get "$key")"
              printf 'pass-sandbox: %s: agent refreshed\n' "$(scope_label "$key")"
              changed=$((changed + 1))
            done
            if ! conf_current "$HOSTHOME" host; then
              host_agent_up
              printf 'pass-sandbox: host keyring: agent refreshed\n'
              changed=$((changed + 1))
            fi
            [ "$changed" -gt 0 ] || printf 'pass-sandbox: %s scope(s) + host keyring: all current\n' "$n"
            ;;
          stage)
            parse_for "$@"
            if [ -n "$FOR_DIR" ]; then
              export PASS_SANDBOX_SCOPE="''${PASS_SANDBOX_SCOPE:-}"
              key="$(scope_key "$FOR_DIR")"
              scope_stamp "$key"
              scope_stage "$key"
              echo "pass-sandbox: $(scope_label "$key" "$FOR_DIR"): staged, $(scope_entries "$key" | wc -l | tr -d ' ') entries"
            elif [ $# -ge 1 ]; then
              # A directory (what you have in front of you) or, for scripts, a
              # scope key — the key is what the older form took.
              if [ -d "$1" ]; then key="$(scope_key "$1")"; else key="$1"; fi
              scope_stage "$key"
              scope_stamp "$key"
              echo "pass-sandbox: $(scope_label "$key" "$1"): staged, $(scope_entries "$key" | wc -l | tr -d ' ') entries"
            else
              shopt -s nullglob
              for m in "$SCOPES"/*/manifest; do
                scope_stage "$(basename "$(dirname "$m")")"
              done
              echo "pass-sandbox: all scopes staged"
            fi
            ;;
          # Promote agent-written entries into the vault; grant via `unlock`.
          sync)
            parse_for "$@"
            [ -n "$FOR_DIR" ] || die "scope sync: usage: pass-sandbox scope sync --for DIR"
            key="$(scope_key "$FOR_DIR")"
            scope_stamp "$key"
            local s f rel e n=0
            s="$(scope_store_dir "$key")"
            shopt -s nullglob globstar
            [ -d "$s" ] || { echo "pass-sandbox: $(scope_label "$key" "$FOR_DIR"): no visible store yet"; return 0; }
            for f in "$s"/**/*.gpg; do
              rel="$(realpath --relative-to="$s" "$f")"; e="''${rel%.gpg}"
              case "$e" in .gpg-id) continue ;; esac
              if [ ! -f "$VAULT/$e.gpg" ]; then
                mkdir -p "$(dirname "$VAULT/$e.gpg")"
                cp -f "$f" "$VAULT/$e.gpg"
                echo "pass-sandbox: promoted '$e' -> vault (sealed — run 'pass-sandbox unlock $e' in a directory to grant it)"
                n=$((n+1))
              fi
            done
            [ "$n" -gt 0 ] || echo "pass-sandbox: $(scope_label "$key" "$FOR_DIR"): nothing new to promote"
            ;;
          # Manifest + visible store + agent. The vault is untouched.
          forget)
            # --key: the gate clearing a scope whose last session ended. It
            # knows the key, not the salt the launch used, so it cannot go
            # through --for. A scope with no manifest (nothing ever granted)
            # still has agents to stop.
            if [ "''${1:-}" = "--key" ]; then
              key="''${2:-}"
              case "$key" in
                unscoped|[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
                *) die "scope forget: bad key '$key'" ;;
              esac
              [ -d "$SCOPES/$key" ] || return 0
              local label
              label="$(scope_label "$key")"
              scope_agent_down "$key"
              scope_ssh_agent_down "$key"
              scope_pinentry_rm "$key"
              rm -rf "''${SCOPES:?}/''${key:?}"
              echo "pass-sandbox: forgot $label — its last session ended"
              return 0
            fi
            parse_for "$@"
            [ -n "$FOR_DIR" ] || die "scope forget: usage: pass-sandbox scope forget --for DIR"
            key="$(scope_key "$FOR_DIR")"
            m="$(scope_manifest "$key")"
            [ -f "$m" ] || die "scope forget: unknown scope $key"
            scope_agent_down "$key"
            scope_ssh_agent_down "$key"
            scope_pinentry_rm "$key"
            rm -rf "''${SCOPES:?}/''${key:?}"
            echo "pass-sandbox: forgot $(scope_label "$key" "$FOR_DIR") — $(scope_dir_of "$FOR_DIR") now has an empty store until entries are unlocked there"
            ;;
          *) die "scope: usage: pass-sandbox scope [list]|init --for DIR|prepare --for DIR [--holder PID]|stage [--for DIR]|sync --for DIR|forget --for DIR|--key KEY|agent up|down|status|reap [--for DIR]" ;;
        esac
      }

      # ── ssh identities ──────────────────────────────────────────────────
      # An identity is a name.  `default` is the one `pass-sandbox init`
      # creates and it keeps the paths that existed before names did, so
      # nothing needs migrating; any other name gets its own directory, vault
      # entry and host-store backup.  The passphrase stays random and held in
      # the vault (see ssh_create_identity) — `ssh unlock` decrypts it, which
      # is what pops pinentry.
      ssh_identity() {  # NAME
        local n="''${1:-default}"
        case "$n" in
          ""|*[!A-Za-z0-9._-]*) die "ssh: invalid identity name '$n' (use letters, digits, . _ -)" ;;
        esac
        if [ "$n" = default ]; then
          SSH_KEY_DIR="$SSH_DIR"; SSH_KEY="$SSH_DIR/id_ed25519"
          SSH_VAULT_ENTRY="ssh/id_ed25519"; SSH_ENTRY="sandbox/ssh/id_ed25519"
        else
          SSH_KEY_DIR="$SSH_DIR/$n"; SSH_KEY="$SSH_DIR/$n/id_ed25519"
          SSH_VAULT_ENTRY="ssh/$n"; SSH_ENTRY="sandbox/ssh/$n"
        fi
        SSH_PUB="$SSH_KEY.pub"
        SSH_NAME="$n"
      }

      # The ssh config the sandboxed `ssh` wrapper forces (-F), plus known_hosts.
      ssh_seed_dir() {
        mkdir -p "$SSH_DIR"; chmod 700 "$SSH_DIR"
        if [ ! -f "$SSH_DIR/config" ]; then
          cat > "$SSH_DIR/config" <<'EOF'
Host *
    UserKnownHostsFile ~/.pass-sandbox/ssh/known_hosts
    AddKeysToAgent no
EOF
        fi
        touch "$SSH_DIR/known_hosts"
      }

      # Create (or keep) one identity.  $1 = name, $2 = key comment,
      # $3 = 1 to replace an existing identity.  Host side only in practice:
      # it writes the vault and ~/.password-store.
      ssh_create_identity() {  # NAME COMMENT [FORCE]
        local name="$1" comment="$2" force="''${3:-0}" pw
        ssh_identity "$name"
        if [ "$force" != 1 ] && [ -f "$SSH_KEY" ] && [ -f "$SSH_PUB" ] \
           && { [ -f "$HOME/.password-store/$SSH_ENTRY.gpg" ] || [ -f "$VAULT/$SSH_VAULT_ENTRY.gpg" ]; }; then
          echo "pass-sandbox: ssh identity '$SSH_NAME' already present ($SSH_KEY) — keeping it"
          return 0
        fi
        ssh_seed_dir
        mkdir -p "$SSH_KEY_DIR"; chmod 700 "$SSH_KEY_DIR"
        # Clear half-state for THIS identity: the key, any vault/host copy of a
        # replaced key's passphrase, and — for `default` — the v1 leftovers.
        rm -f "$SSH_KEY" "$SSH_PUB" "$VAULT/$SSH_VAULT_ENTRY.gpg"
        if [ "$SSH_NAME" = default ]; then rm -f "$VAULT/sandbox/ssh/id_ed25519.gpg"; fi
        env PASSWORD_STORE_DIR="$VAULT" pass rm -f "$SSH_VAULT_ENTRY" >/dev/null 2>&1 || true
        env -u GNUPGHOME -u PASSWORD_STORE_DIR -u GPG pass rm -f "$SSH_ENTRY" >/dev/null 2>&1 || true

        # Random strong passphrase: stored (encrypted) in the vault as the
        # operational source and in the host pass store as the backup, never
        # typed by a human.  Both writes are public-key encrypt — no prompt.
        pw="$(head -c 33 /dev/urandom | base64 | tr -d '\n')"
        [[ -n "$pw" ]] || die "ssh init: could not generate a random passphrase"
        echo "pass-sandbox: generating ssh identity '$SSH_NAME': $SSH_KEY"
        if ! ssh-keygen -q -t ed25519 -N "$pw" -C "$comment" -f "$SSH_KEY"; then
          die "ssh init: ssh-keygen failed"
        fi
        # Prove the passphrase decrypts the key before we forget it.
        if ! ssh-keygen -y -P "$pw" -f "$SSH_KEY" >/dev/null 2>&1; then
          rm -f "$SSH_KEY" "$SSH_PUB"
          die "ssh init: ssh key passphrase verification failed"
        fi
        if ! printf '%s\n' "$pw" | env PASSWORD_STORE_DIR="$VAULT" GNUPGHOME="$GPGHOME" pass insert -m "$SSH_VAULT_ENTRY" >/dev/null 2>&1; then
          rm -f "$SSH_KEY" "$SSH_PUB"
          die "ssh init: could not store the passphrase in the vault"
        fi
        # The backup needs a host pass store, which a server may not have (the
        # personal store is not cloned where there is no key for it). The vault
        # copy is the one `ssh unlock` reads, so without one this only warns.
        local backup="host store '$SSH_ENTRY'"
        if [ -f "$HOME/.password-store/.gpg-id" ]; then
          if ! printf '%s\n' "$pw" | env -u GNUPGHOME -u PASSWORD_STORE_DIR -u GPG pass insert -m "$SSH_ENTRY" >/dev/null 2>&1; then
            rm -f "$SSH_KEY" "$SSH_PUB"
            die "ssh init: could not store the passphrase in the HOST pass store"
          fi
        else
          backup="none: no host pass store here, the vault holds the only copy"
          echo "pass-sandbox: warning: no host pass store (~/.password-store); the passphrase is only in the vault" >&2
        fi
        pw=
        echo "pass-sandbox: ssh identity '$SSH_NAME' ready — pubkey $SSH_PUB"
        echo "              passphrase: vault '$SSH_VAULT_ENTRY' (backup: $backup)"
        echo "              'pass-sandbox ssh unlock --key $SSH_NAME' loads it into this directory's agent"
      }

      cmd_ssh_init() {
        local name="" force=0
        while [ $# -gt 0 ]; do
          case "$1" in
            --name) [ $# -ge 2 ] || die "ssh init: --name requires a name"; name="$2"; shift 2 ;;
            --name=*) name="''${1#--name=}"; shift ;;
            --force) force=1; shift ;;
            -h|--help) ssh_usage; exit 0 ;;
            *) die "ssh init: unknown option '$1'" ;;
          esac
        done
        # No --name: print the options rather than guessing one.
        [ -n "$name" ] || { ssh_usage >&2; exit 2; }
        ssh_identity "$name"   # validates the name
        refuse_if_inside "ssh init"

        # Key comment: the gpg identity, so commits and ssh agree on the email.
        local primary uid comment="$USER@$HOSTNAME"
        primary="$(pub_fprs | awk 'NR==1{print}')"
        uid="$primary"
        if [ -n "$primary" ]; then
          uid="$(gpg --batch --list-keys --with-colons "$primary" 2>/dev/null | awk -F: '$1=="uid"{print $10; exit}')"
        fi
        [ -n "$uid" ] && comment="$uid"

        ssh_create_identity "$name" "$comment" "$force"
        echo
        echo "Register it where this identity needs access (forge, authorized_keys):"
        cat "$SSH_PUB"
      }

      ssh_usage() {
        echo "usage: pass-sandbox ssh init --name NAME [--force]"
        echo
        echo "  Creates one ssh identity (key + vault entry).  --name is required:"
        echo "  each identity is its own key, passphrase, vault entry and host-store"
        echo "  backup.  'default' is the identity 'pass-sandbox init' creates, kept"
        echo "  at ~/.pass-sandbox/ssh/id_ed25519; any other NAME lives in"
        echo "  ~/.pass-sandbox/ssh/NAME/.  --force replaces an existing identity."
        echo
        echo "  The passphrase is random and stored in the vault: host-side"
        echo "  'pass-sandbox ssh unlock [--key NAME]' decrypts it (pinentry) and loads"
        echo "  the key into the current directory's agent — see 'pass-sandbox ssh'."
      }

      cmd_unlock() {
        # -t also opens a read window at the gate: one pinentry now, then reads
        # of the entry need neither passphrase nor approval until it lapses.
        # Without it every read asks, as before.
        local ttl=""
        local -a uargs=()
        while [ $# -gt 0 ]; do
          case "$1" in
            -t|--ttl) [ $# -ge 2 ] || die "unlock: $1 requires seconds"; ttl="$2"; shift 2 ;;
            -t*) ttl="''${1#-t}"; shift ;;
            *) uargs+=( "$1" ); shift ;;
          esac
        done
        parse_for "''${uargs[@]}"
        set -- ''${REST[@]+"''${REST[@]}"}
        refuse_if_inside "unlock"
        [ $# -ge 1 ] || die "unlock: usage: pass-sandbox unlock [--for DIR] [-t secs] <entry> [<flavor>]"
        if [ -n "$ttl" ]; then
          case "$ttl" in
            *[!0-9]*) die "unlock: ttl must be whole seconds, got '$ttl'" ;;
          esac
          [ "$ttl" -gt 0 ] || die "unlock: ttl must be positive seconds, got '$ttl'"
          if [ "$ttl" -gt "$GPG_TTL" ]; then
            echo "pass-sandbox: unlock: after ''${GPG_TTL}s idle the passphrase cache lapses and one pinentry returns mid-window" >&2
          fi
        fi
        # Default dir = cwd; first unlock in a dir creates the scope. The
        # vault keeps its copy, so grants are independent per directory.
        local dir="''${FOR_DIR:-$PWD}"
        local key; key="$(scope_key "$dir")"
        local -a granted=()
        # Two-arg form with a matching parked profile -> grant that flavor
        # there. Anything else is one entry per argument.
        if [ $# -eq 2 ] && [ -f "$VAULT/$1.$2.gpg" ]; then
          scope_grant_flavor "$key" "$dir" "$1" "$2"
          granted+=( "$1" )
        else
          local item
          for item in "$@"; do scope_grant "$key" "$dir" "$item"; granted+=( "$item" ); done
        fi
        scope_stage "$key"
        scope_stamp "$key"
        echo "pass-sandbox: $(scope_label "$key" "$dir"): staged, $(scope_entries "$key" | wc -l | tr -d ' ') entries — visible only to sandboxes launched there"
        if [ -n "$ttl" ]; then
          # The window lives in the gate and warming it needs the scope's
          # agent; prepare covers a gate restarted since this scope opened.
          scope_agent_running "$key" || scope_agent_up "$key" "$dir"
          "${gateCtl}" --host prepare "$key" "$(scope_dir_of "$dir")" >/dev/null 2>&1 || true
          local item
          for item in "''${granted[@]}"; do
            "${gateCtl}" --host entryunlock "$key" "$item" "$ttl" \
              || die "unlock: the gate refused the window for '$item' — is the pass-sandbox gate running?"
          done
          echo "pass-sandbox: reads of ''${granted[*]} need no approval for ''${ttl}s ('lock' or 'gpg lock' ends this early)"
        fi
        exit 0
      }

      # Group namespaces: `pass-sandbox gpg lock|unlock` and `pass-sandbox ssh
      # lock|unlock`. Legacy spellings (gpg-lock/..., lock gpg/...) still
      # dispatch here or to the alias cases below.
      cmd_gpg() {
        local sub="''${1:-}"
        if [[ -z "$sub" || "$sub" == "-h" || "$sub" == "--help" || "$sub" == "help" ]]; then
          die "gpg: usage: pass-sandbox gpg lock|unlock (see 'pass-sandbox help')"
        fi
        case "$sub" in
          lock) shift; cmd_gpg_lock "$@" ;;
          unlock) shift; cmd_gpg_unlock "$@" ;;
          *) die "gpg: unknown subcommand '$sub' — try 'lock' or 'unlock'" ;;
        esac
      }

      cmd_ssh() {
        local sub="''${1:-}"
        if [[ -z "$sub" || "$sub" == "-h" || "$sub" == "--help" || "$sub" == "help" ]]; then
          die "ssh: usage: pass-sandbox ssh unlock|lock|pubkey|copy-id (see 'pass-sandbox help')"
        fi
        case "$sub" in
          init) shift; cmd_ssh_init "$@" ;;
          lock) shift; cmd_ssh_lock "$@" ;;
          unlock) shift; cmd_ssh_unlock "$@" ;;
          pubkey|key) shift; cmd_ssh_pubkey "$@" ;;
          copy-id|copyid) shift; cmd_ssh_copy_id "$@" ;;
          *) die "ssh: unknown subcommand '$sub' — try 'init', 'unlock', 'lock', 'pubkey' or 'copy-id'" ;;
        esac
      }

      # Pull `--key NAME` (default: the `default` identity) out of an argument
      # list and select that identity's paths.
      ssh_key_arg() {  # ARGS...  -> sets REST
        REST=()
        local name=default
        while [ $# -gt 0 ]; do
          case "$1" in
            --key) [ $# -ge 2 ] || die "--key requires a name"; name="$2"; shift 2 ;;
            --key=*) name="''${1#--key=}"; shift ;;
            *) REST+=( "$1" ); shift ;;
          esac
        done
        ssh_identity "$name"
      }

      # Does an agent still hold the wiring THIS code expects?  A conf is read at
      # agent start, so a session that predates a rebuild keeps the old pinentry
      # (no annotation, old TTL) until the agent is restarted — and inside a
      # sandbox only the user can do that.  "stale" is what answers "do I have to
      # reload?", so it is printed where the agent will see it (ls/scope) and in
      # the host-side status line.
      scope_conf_state() {  # KEY -> current | stale | missing
        local home; home="$(scope_agent_home "$1")"
        [ -r "$home/gpg-agent.conf" ] || { printf 'missing'; return 0; }
        if conf_current "$home" "$1"; then printf 'current'; else printf 'stale'; fi
      }

      # What this directory's sandboxes may read, as one header: which scope they
      # get and whether its two agents are up. `ls` prints it above the entries;
      # bare `pass-sandbox scope` inside a sandbox is nothing but this.
      print_scope_state() {
        local key="''${PASS_SANDBOX_SCOPE_KEY:-}" dir="''${PASS_SANDBOX_SCOPE_DIR:-$PWD}" sock=""
        if [ -z "$key" ] && [ -z "''${PASS_SANDBOX_INSIDE:-}" ]; then
          key="$(scope_key "$PWD")"
          dir="$(scope_dir_of "$PWD")"
          if [ ! -f "$(scope_manifest "$key")" ]; then
            printf 'scope   : none here — nothing granted to %s\n' "$dir"
            printf 'to grant: pass-sandbox unlock <entry>  (in this directory)\n'
            return 0
          fi
        fi
        # Inside a sandbox, SSH_AUTH_SOCK IS this scope's agent; on the host the
        # scope's own socket is the only one that matters.
        [ -n "''${PASS_SANDBOX_INSIDE:-}" ] && sock="''${SSH_AUTH_SOCK:-}"
        # Reading this scope is using it (in a sandbox the manifest stamp just
        # fails quietly — the launch-time prepare already stamped it).
        scope_stamp "$key"
        printf 'scope   : %s\n' "$dir"
        printf 'gpg     : %s · ssh: %s\n' \
          "$(scope_agent_running "$key" && printf up || printf down)" "$(scope_ssh_key_state "$key" "$sock")"
        if [ "$(scope_conf_state "$key")" != current ]; then
          if [ "$TTY" -eq 1 ]; then
            printf 'wiring  : STALE — the agent for this directory predates the current pass-sandbox\n'
            printf '          (no annotation, old cache TTL). Only the user can fix it, with:\n'
            printf '          pass-sandbox scope refresh --for %s\n' "$dir"
          else
            printf 'wiring  : STALE — fix: pass-sandbox scope refresh --for %s\n' "$dir"
          fi
        fi
      }

      # `pass ls`' tree, redrawn so a lock can ride along: same glyphs, same blue
      # directories, same order — per level by on-disk name, so a directory (and
      # its subtree) prints above a file of the same name, as pass prints them.
      # Input: "path<TAB>K|L", sorted; K readable here, L sealed in the vault.
      print_tree() {
        awk -F'\t' -v color="$COLOR" '
          { n++; entry[n] = $1; lock[$1] = ($2 == "L") ? "  '"$LOCK_MARK"'" : "" }
          function parent_of(p, d,   c, j, out) {
            out = ""; split(p, c, "/")
            for (j = 1; j < d; j++) out = (j == 1) ? c[j] : out "/" c[j]
            return out
          }
          END {
            for (i = 1; i <= n; i++) {
              p = entry[i]; files[p] = 1
              split(p, comp, "/")
              prefix = ""
              for (j = 1; j < length(comp); j++) {
                prefix = (j == 1) ? comp[j] : prefix "/" comp[j]
                dirs[prefix] = 1
              }
            }
            # Sort as `pass ls` walks: per level, a directory as its own name and a
            # file as `<name>.gpg`, with the level separator sorting below the `.gpg`
            # suffix — so a directory and its whole subtree print before a file that
            # shares its name (which is what pass prints, in that order).
            for (p in dirs) { t = p; gsub("/", "\001", t); all[t] = "d" SUBSEP p }
            for (p in files) { t = p; gsub("/", "\001", t); all[t ".gpg"] = "f" SUBSEP p }
            PROCINFO["sorted_in"] = "@ind_str_asc"
            m = 0
            for (k in all) seq[++m] = k
            for (i = 1; i <= m; i++) {
              split(all[seq[i]], a, SUBSEP)
              kind = a[1]; p = a[2]
              depth = split(p, c, "/")
              parent = parent_of(p, depth)
              last = 1
              for (j = i + 1; j <= m; j++) {
                split(all[seq[j]], b, SUBSEP)
                d2 = split(b[2], c2, "/")
                if (d2 > depth) continue
                if (d2 < depth) break
                if (parent_of(b[2], d2) == parent) last = 0
                break
              }
              pre = ""
              for (j = 1; j < depth; j++) pre = pre (stack[j] ? "    " : "│   ")
              name = c[depth]
              if (kind == "d" && color == 1) name = "\033[01;34m" name "\033[0m"
              printf "%s%s%s%s\n", pre, (last ? "└── " : "├── "), name, (kind == "f" ? lock[p] : "")
              stack[depth] = last
            }
          }
        '
      }

      cmd_ls() {
        local e store lines k_lines="" l_lines=""
        # `ls <dir>` names a target; a bare `ls` lists everything, which must not
        # stamp the whole store (that would erase the used/unused distinction).
        [ $# -eq 0 ] || { stamp_entries "$STORE" "$@"; set_claim "pass ls $*"; exec pass ls "$@"; }
        print_scope_state
        echo
        if [ -n "''${PASS_SANDBOX_INSIDE:-}" ]; then
          # Both stores are sealed here, so the whole view is the gate's answer:
          # granted names (K) and the vault catalog, which stays locked (L).
          # Names only — a listing never opens an entry.
          if ! k_lines="$("${gateCtl}" list 2>&1)"; then
            printf 'pass-sandbox: listing failed:\n%s\n' "$k_lines" >&2
            return 1
          fi
          if ! l_lines="$("${gateCtl}" locked 2>&1)"; then
            printf 'pass-sandbox: locked failed:\n%s\n' "$l_lines" >&2
            return 1
          fi
          lines="$(
            {
              printf '%s\n' "$k_lines" | while IFS= read -r e; do [ -n "$e" ] && printf '%s\tK\n' "$e"; done
              printf '%s\n' "$l_lines" | while IFS= read -r e; do [ -n "$e" ] && printf '%s\tL\n' "$e"; done
            } | awk -F'\t' '!seen[$1]++' | sort)"
        else
          printf 'vault   : %s entries (sealed, not readable here)  %s\n' \
            "$(list_store "$VAULT" | wc -l | tr -d ' ')" "$VAULT"
          echo
          store="$(scope_store_dir "$(scope_key "$PWD")")"
          lines="$(
            {
              list_store "$store" | while IFS= read -r e; do [ -n "$e" ] && printf '%s\tK\n' "$e"; done
              list_store "$VAULT" | while IFS= read -r e; do
                [ -n "$e" ] || continue
                [ -f "$store/$e.gpg" ] && continue
                printf '%s\tL\n' "$e"
              done
            } | sort)"
        fi
        if [ -z "$lines" ]; then
          echo "pass-sandbox: nothing here yet — 'pass-sandbox copy <host-entry>' (host side) fills the vault"
          return 0
        fi
        printf '%s\n' "$lines" | print_tree
      }

      cmd_locked() {
        local out
        if [ -n "''${PASS_SANDBOX_INSIDE:-}" ]; then
          # The vault is sealed here; the gate lists its names and opens none.
          if ! out="$("${gateCtl}" locked 2>&1)"; then
            die "locked: $out"
          fi
        else
          out="$(list_store "$VAULT")"
        fi
        if [[ -z "$out" ]]; then
          echo "pass-sandbox: vault is empty — 'pass-sandbox copy <host-entry>' to fill it"
        else
          printf '%s\n' "$out"
        fi
      }

      # Tab-separated, eight columns — the same shape the gate writes, so the
      # two interleave:  ts | scope | kind | object | command | running | via | result
      # command is the approved command, running the process that made the
      # request, via the tool call that led to it. There is no column for what
      # a sandbox said about itself: nothing a sandbox says reaches this log.
      cmd_audit() {
        local n=50
        while [ $# -gt 0 ]; do
          case "$1" in
            -n|--lines) [ $# -ge 2 ] || die "audit: -n requires a count"; n="$2"; shift 2 ;;
            *) die "audit: usage: pass-sandbox audit [-n N]" ;;
          esac
        done
        refuse_if_inside "audit"
        [ -f "$AUDIT_LOG" ] || { echo "pass-sandbox: no prompts recorded yet ($AUDIT_LOG)"; return 0; }
        printf 'pass-sandbox: %s (last %s lines)\n' "$AUDIT_LOG" "$n"
        printf '%-20s %-28s %-10s %-18s %s\n' TIME SCOPE KIND OBJECT "COMMAND / RUNNING / VIA / RESULT"
        tail -n "$n" "$AUDIT_LOG" | awk -F'\t' '{
          c = $5; r = $6; v = $7
          rest = (r == "" && v == "") ? c : c "  -> " r
          if (v != "") rest = rest "  (via " v ")"
          printf "%-20s %-28s %-10s %-18s %s [%s]\n", $1, $2, $3, $4, rest, $8
        }'
      }

      # `edit` is two gate calls around an editor: read, edit, write back. It
      # needs no extra privilege — the read is the key use and the write is
      # public-key only.
      cmd_edit_gate() {
        [ $# -ge 1 ] || die "edit: usage: pass-sandbox edit <entry>"
        local entry="$1" tmp
        tmp="$(mktemp "''${TMPDIR:-/tmp}/pass-sandbox-edit.XXXXXX")"
        chmod 600 "$tmp"
        "${gateCtl}" show "$entry" > "$tmp" 2>/dev/null || true
        "''${EDITOR:-hx}" "$tmp"
        "${gateCtl}" insert "$entry" < "$tmp"
        rm -f "$tmp"
      }

      # A directory with nothing granted has no scope cache, so the only cache
      # that can be warmed is the shared keyring's — the one `copy` and the
      # host-side pass-through spend pinentries on. Its lifetime is the agent's
      # own cache, not a gate window: there is no lease to shorten it, which is
      # why -t cannot apply. `gpg lock` restarts that same agent.
      host_gpg_unlock() {  # DIR TTL
        local dir="$1" ttl="$2" entry=""
        # -t 0 is the same request as `lock`: close the window, do not open one.
        if [ "$ttl" = 0 ]; then
          host_agent_up
          printf 'pass-sandbox: %s has nothing granted — the shared keyring cache is cleared\n' "$dir"
          return 0
        fi
        # read, not `| head -n 1`: an early close would SIGPIPE the sort and
        # pipefail would make that the script's exit status.
        read -r entry < <(list_store "$VAULT" 2>/dev/null) || true
        [ -n "$entry" ] || die "gpg unlock: $dir has nothing granted and the vault is empty — nothing to warm"
        # Only a stale agent is restarted: a restart would drop the very cache
        # this fills.
        conf_current "$HOSTHOME" host || host_agent_up
        if [ "$ttl" != "$GPG_TTL" ]; then
          echo "pass-sandbox: gpg unlock: -t does not apply to the shared keyring — its cache window is ''${GPG_TTL}s" >&2
        fi
        set_claim "gpg unlock: fill the shared keyring's cache"
        GNUPGHOME="$HOSTHOME" gpg --batch --decrypt "$VAULT/$entry.gpg" >/dev/null 2>&1 \
          || die "gpg unlock: the shared keyring could not open '$entry' — check 'pass-sandbox init'"
        printf 'pass-sandbox: %s has nothing granted — warmed the SHARED keyring instead (silent for %ss)\n' \
          "$dir" "$GPG_TTL"
        printf '          to grant it here: pass-sandbox unlock <entry>   to drop the cache: gpg lock\n'
      }

      # Open a read window: one pinentry now, then no dialog at all until it
      # lapses. Host side, because it IS the approval. The gate warms the cache
      # (decrypts one granted entry) and records the window only after that
      # pinentry is answered; it is capped at GPG_TTL, which is also the cache's
      # max lifetime, so the two end together.
      cmd_gpg_unlock() {
        local ttl="$GPG_TTL"
        local -a uargs=()
        while [ $# -gt 0 ]; do
          case "$1" in
            -t|--ttl) [ $# -ge 2 ] || die "gpg unlock: $1 requires seconds"; ttl="$2"; shift 2 ;;
            -t*) ttl="''${1#-t}"; shift ;;
            *) uargs+=( "$1" ); shift ;;
          esac
        done
        parse_for "''${uargs[@]}"
        refuse_if_inside "gpg unlock"
        case "$ttl" in
          *[!0-9]*|"") die "gpg unlock: ttl must be whole seconds, got '$ttl'" ;;
        esac
        if [ "$ttl" -gt "$GPG_TTL" ]; then
          echo "pass-sandbox: gpg unlock: the passphrase cache caps at ''${GPG_TTL}s; using ''${GPG_TTL}s" >&2
          ttl="$GPG_TTL"
        fi
        local dir="''${FOR_DIR:-$PWD}" key
        key="$(scope_key "$dir")"
        if [ ! -f "$(scope_manifest "$key")" ]; then
          host_gpg_unlock "$(scope_dir_of "$dir")" "$ttl"
          return 0
        fi
        # This scope's agent, not the shared keyring's: it is the cache the gate
        # decrypts against. Start it if a reboot left it down; leave a running
        # one alone so a cache already warm is not dropped.
        scope_agent_running "$key" || scope_agent_up "$key" "$dir"
        # prepare is idempotent and covers a gate that was restarted since this
        # scope was last opened.
        "${gateCtl}" --host prepare "$key" "$(scope_dir_of "$dir")" >/dev/null 2>&1 || true
        "${gateCtl}" --host gpgunlock "$key" "$ttl" \
          || die "gpg unlock: the gate refused the window — is the pass-sandbox gate running?"
        echo "pass-sandbox: $(scope_dir_of "$dir") — reads are silent for ''${ttl}s (one pinentry spent; 'gpg lock' drops it)"
      }

      # Drop the cache and the window at once. Host side: it restarts the agent.
      cmd_gpg_lock() {
        refuse_if_inside "gpg lock"
        parse_for "$@"
        local dir="''${FOR_DIR:-$PWD}" key
        key="$(scope_key "$dir")"
        # Close the window FIRST, so nothing after this returns is served by it.
        "${gateCtl}" --host gpgunlock "$key" 0 >/dev/null 2>&1 || true
        if [ -f "$(scope_manifest "$key")" ]; then
          scope_agent_up "$key" "$dir"
          echo "pass-sandbox: cache cleared ($(scope_dir_of "$dir"), agent restarted)"
        else
          host_agent_up
          echo "pass-sandbox: cache cleared (shared keyring agent restarted)"
        fi
      }

      cmd_browser() {
        local sub="''${1:-status}"; shift || true
        case "$sub" in
          setup)
            refuse_if_inside "browser setup"
            local secret="$HOME/.pass-sandbox/gate/browser/secret"
            mkdir -p "$(dirname "$secret")"
            chmod 700 "$(dirname "$secret")"
            cat <<EOF
pass-sandbox: visible Chromium setup

1. Open chrome://extensions in the DAILY Chromium profile.
2. Enable Developer mode, choose 'Load unpacked', and select:

   ${visibleBrowser.extension}

3. Open the Sallyport popup and paste this pairing secret:

EOF
            "${visibleBrowser.daemon}/bin/sallyport-daemon" --secret-file "$secret" --show-secret
            cat <<'EOF'

4. Add the sites agents may use to Sallyport's allowlist. The list starts
   empty and is shared by all browser clients. Leave JavaScript evaluation
   disabled unless a task specifically needs it; pass-sandbox refuses the
   evaluate tool regardless.

This pairing is local. No Kimi/Claude account and no remote-debugging flag is
required. The headless chrome-ctl stack is not involved.
EOF
            ;;
          unlock)
            local ttl=900
            local -a uargs=()
            while [ $# -gt 0 ]; do
              case "$1" in
                -t|--ttl) [ $# -ge 2 ] || die "browser unlock: $1 requires seconds"; ttl="$2"; shift 2 ;;
                -t*) ttl="''${1#-t}"; shift ;;
                *) uargs+=( "$1" ); shift ;;
              esac
            done
            parse_for "''${uargs[@]}"
            refuse_if_inside "browser unlock"
            case "$ttl" in
              *[!0-9]*|"") die "browser unlock: ttl must be positive whole seconds, got '$ttl'" ;;
            esac
            [ "$ttl" -gt 0 ] || die "browser unlock: ttl must be positive whole seconds"
            local dir="''${FOR_DIR:-$PWD}" key
            key="$(scope_key "$dir")"
            cmd_scope prepare --for "$dir"
            "${gateCtl}" --host browserunlock "$key" "$ttl" \
              || die "browser unlock: the gate refused the lease — is the pass-sandbox gate running?"
            echo "pass-sandbox: $(scope_dir_of "$dir") — visible Chromium unlocked for ''${ttl}s ('browser lock' drops it)"
            ;;
          lock)
            parse_for "$@"
            refuse_if_inside "browser lock"
            local dir="''${FOR_DIR:-$PWD}" key
            key="$(scope_key "$dir")"
            "${gateCtl}" --host browserlock "$key" \
              || die "browser lock: the gate refused — is the pass-sandbox gate running?"
            echo "pass-sandbox: $(scope_dir_of "$dir") — visible Chromium locked"
            ;;
          status)
            parse_for "$@"
            local dir="''${FOR_DIR:-$PWD}" key
            key="$(scope_key "$dir")"
            if [ -n "''${PASS_SANDBOX_INSIDE:-}" ]; then
              "${gateCtl}" browserstatus
            else
              "${gateCtl}" --host browserstatus "$key"
            fi
            ;;
          *) die "browser: usage: pass-sandbox browser setup|unlock|lock|status" ;;
        esac
      }

      cmd_ssh_unlock() {
        local ttl=3600
        local -a uargs=()
        while [ $# -gt 0 ]; do
          case "$1" in
            -t|--ttl) [ $# -ge 2 ] || die "ssh unlock: $1 requires seconds"; ttl="$2"; shift 2 ;;
            -t*) ttl="''${1#-t}"; shift ;;
            *) uargs+=( "$1" ); shift ;;
          esac
        done
        ssh_key_arg "''${uargs[@]}"
        parse_for "''${REST[@]}"
        refuse_if_inside "ssh unlock"
        [[ -f "$SSH_KEY" ]] || die "ssh unlock: no identity '$SSH_NAME' ($SSH_KEY) — run 'pass-sandbox ssh init --name $SSH_NAME'"
        [[ -r "$SSH_KEY" ]] || die "ssh unlock: cannot read $SSH_KEY — host-side command, run it outside a sandbox"
        local dir="''${FOR_DIR:-$PWD}" key
        key="$(scope_key "$dir")"
        scope_stamp "$key"
        set_claim "ssh unlock: read the sandbox ssh passphrase from the vault"
        scope_ssh_agent_up "$key"

        # Operational passphrase source: a VAULT entry (sandbox key) — every
        # unlock pops pinentry, exactly like a pass decrypt. The HOST store
        # entry is the backup.
        local pw=""
        gpgconf --launch gpg-agent >/dev/null 2>&1 || true
        if [ -f "$VAULT/$SSH_VAULT_ENTRY.gpg" ]; then
          pw="$(gpg -d "$VAULT/$SSH_VAULT_ENTRY.gpg" 2>/dev/null || true)"
        fi
        if [[ -z "$pw" ]]; then
          # v1 fallback: passphrase only in the HOST store (or under the old
          # vault path) — copy it into the vault once, then use it.
          pw="$(env -u GNUPGHOME -u PASSWORD_STORE_DIR -u GPG pass show "$SSH_ENTRY" 2>/dev/null || true)"
          local legacy="$VAULT/sandbox/ssh/id_ed25519.gpg"
          if [[ -z "$pw" && -f "$legacy" ]]; then
            pw="$(gpg -d "$legacy" 2>/dev/null || true)"
          fi
          if [[ -n "$pw" ]]; then
            mkdir -p "$(dirname "$VAULT/$SSH_VAULT_ENTRY.gpg")"
            printf '%s\n' "$pw" | env PASSWORD_STORE_DIR="$VAULT" GNUPGHOME="$GPGHOME" pass insert -m "$SSH_VAULT_ENTRY" >/dev/null 2>&1 || true
            rm -f "$legacy"
            rmdir "$(dirname "$legacy")" "$VAULT/sandbox" 2>/dev/null || true
            echo "pass-sandbox: moved the ssh passphrase into the vault ('$SSH_VAULT_ENTRY')"
          fi
        fi
        [[ -n "$pw" ]] || die "ssh unlock: no ssh passphrase anywhere (vault '$SSH_VAULT_ENTRY', host '$SSH_ENTRY') — run 'pass-sandbox init' again"

        # ssh-add into THIS scope's agent only, with a TTL (0 = until lock).
        local ask rc
        ask="$(mktemp "''${TMPDIR:-/tmp}/pass-sandbox-sshask.XXXXXX")"
        chmod 600 "$ask"
        cat > "$ask" <<'EOF'
#!/bin/sh
printf '%s' "$PSBX_SSH_PASSPHRASE"
EOF
        chmod 700 "$ask"
        rc=0
        if [ "$ttl" -gt 0 ] 2>/dev/null; then
          SSH_ASKPASS="$ask" SSH_ASKPASS_REQUIRE=force PSBX_SSH_PASSPHRASE="$pw" \
            SSH_AUTH_SOCK="$(scope_ssh_sock "$key")" ssh-add -t "$ttl" "$SSH_KEY" || rc=$?
        else
          SSH_ASKPASS="$ask" SSH_ASKPASS_REQUIRE=force PSBX_SSH_PASSPHRASE="$pw" \
            SSH_AUTH_SOCK="$(scope_ssh_sock "$key")" ssh-add "$SSH_KEY" || rc=$?
        fi
        rm -f "$ask"
        pw=
        [[ $rc -eq 0 ]] || die "ssh unlock: ssh-add failed (rc $rc)"
        # Record the deadline so `status` can report the time left (ssh-agent
        # does not expose the ttl it was given). 0 = until ssh lock.
        if [ "$ttl" -gt 0 ] 2>/dev/null; then
          # The agent home is made by the scope's first launch; an unlock in a
          # directory no sandbox has started in yet must not trip over it.
          mkdir -p "$(dirname "$(scope_ssh_deadline "$key")")"
          printf '%s' "$(( $(date +%s) + ttl ))" > "$(scope_ssh_deadline "$key")"
          echo "pass-sandbox: ssh identity '$SSH_NAME' loaded into the agent for $(scope_dir_of "$dir") — $ttl s"
        else
          rm -f "$(scope_ssh_deadline "$key")"
          echo "pass-sandbox: ssh identity '$SSH_NAME' loaded into the agent for $(scope_dir_of "$dir") until 'ssh lock'"
        fi
      }

      # Install the SANDBOX public key on a server, authenticating with the
      # HOST ssh identity (host keys/agent — unreachable from inside a sandbox,
      # so this is host-only). Idempotent: skips if the key is already there.
      cmd_ssh_copy_id() {
        local -a cargs=("$@")
        ssh_key_arg "''${cargs[@]}"
        set -- ''${REST[@]+''${REST[@]}}
        refuse_if_inside "ssh copy-id"
        [[ -f "$SSH_PUB" ]] || die "ssh copy-id: no identity '$SSH_NAME' ($SSH_PUB) — run 'pass-sandbox ssh init --name $SSH_NAME'"
        [ $# -ge 1 ] || die "ssh copy-id: usage: pass-sandbox ssh copy-id <user@host> [user@host ...]"
        local target rc=0
        for target in "$@"; do
          if ssh "$target" 'umask 077; mkdir -p ~/.ssh; touch ~/.ssh/authorized_keys; key=$(cat); grep -qF "$key" ~/.ssh/authorized_keys || printf "%s\n" "$key" >> ~/.ssh/authorized_keys; chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys' < "$SSH_PUB"; then
            echo "pass-sandbox: sandbox pubkey installed on $target (authenticated with your HOST key)"
          else
            echo "pass-sandbox: ssh copy-id: failed for $target" >&2
            rc=1
          fi
        done
        exit $rc
      }

      cmd_ssh_pubkey() {
        ssh_key_arg "$@"
        [[ -f "$SSH_PUB" ]] || die "ssh pubkey: no identity '$SSH_NAME' ($SSH_PUB) — run 'pass-sandbox ssh init --name $SSH_NAME'"
        cat "$SSH_PUB"
      }

      cmd_ssh_lock() {
        local -a largs=("$@")
        ssh_key_arg "''${largs[@]}"
        parse_for "''${REST[@]}"
        refuse_if_inside "ssh lock"
        local dir="''${FOR_DIR:-$PWD}" key sock
        key="$(scope_key "$dir")"; sock="$(scope_ssh_sock "$key")"
        scope_stamp "$key"
        if [[ -S "$sock" ]]; then
          # Removes just this identity; another identity in the same scope stays
          # loaded (the deadline file records only the last unlock).
          SSH_AUTH_SOCK="$sock" ssh-add -d "$SSH_PUB" >/dev/null 2>&1 || true
          rm -f "$(scope_ssh_deadline "$key")"
          echo "pass-sandbox: ssh identity '$SSH_NAME' removed from the agent for $(scope_dir_of "$dir") — sandboxed git/ssh there fails until 'pass-sandbox ssh unlock --key $SSH_NAME'"
        else
          echo "pass-sandbox: ssh lock: $(scope_dir_of "$dir") has no agent (nothing to remove)"
        fi
      }

      # Public-key listing helpers — no secret access, so they work on the host
      # AND inside the sandbox. In --with-colons output each fpr record follows
      # its key/subkey record; capabilities live in field 12.
      pub_fprs() {
        mkdir -p "$GPGHOME" 2>/dev/null || true
        gpg --batch --list-keys --with-colons 2>/dev/null | awk -F: '$1=="fpr"{print $10}'
      }

      sign_subkey_fpr() {
        mkdir -p "$GPGHOME" 2>/dev/null || true
        # Public listing: signing subkeys are 'sub' records whose capabilities
        # (field 12) contain lowercase 's'; their fingerprint is the 'fpr'
        # record that follows.
        gpg --batch --list-keys --with-colons 2>/dev/null | awk -F: '
          $1=="sub" && $12 ~ /s/ {want=1}
          $1=="fpr" && want {print $10; exit}
        '
      }

      cmd_sign_key() {
        # Print the sandbox gpg signing identity: the SIGN subkey (used by git)
        # and the armored public key to register on GitHub/forges for Verified.
        # With --gh, upload the key to the authenticated GitHub account via gh
        # (and check the commit email's verification state).
        local gh_upload=0
        if [[ "''${1:-}" == "--gh" ]]; then
          gh_upload=1
          shift
        fi
        [[ $# -eq 0 ]] || die "sign-key: usage: pass-sandbox sign-key [--gh]"

        local primary sign uid
        primary="$(pub_fprs | awk 'NR==1{print}')"
        sign="$(sign_subkey_fpr)"
        if [[ -z "$sign" ]]; then
          sign="$(fprs | awk 'NR==2{print}')"   # fallback: key layout created by init
        fi
        if [[ -z "$primary" || -z "$sign" ]]; then
          die "sign-key: no sandbox gpg key — run 'pass-sandbox init' first"
        fi
        uid="$(gpg --batch --list-keys --with-colons "$primary" 2>/dev/null | awk -F: '$1=="uid"{print $10; exit}')"

        if [[ $gh_upload -eq 1 ]]; then
          sign_key_upload_gh "$primary" "$uid"
          return 0
        fi

        echo "pass-sandbox: sandbox gpg signing identity"
        [[ -n "$uid" ]] && echo "  uid   : $uid"
        echo "  sign  : $sign   (SIGN subkey — git 'user.signingkey')"
        echo
        echo "Register the PUBLIC key below on GitHub (Settings → SSH and GPG keys →"
        echo "New GPG key), or run 'pass-sandbox sign-key --gh' to upload it via gh:"
        echo
        gpg --batch --armor --export "$primary"
        echo
        echo "In every repo whose commits must be signed (run there, host or sandbox):"
        echo "  git config user.signingkey $sign"
        echo "  git config user.email <email>    # must equal an email verified on your GitHub account"
        echo "  git config commit.gpgsign true"
        echo
        echo "Then verify:  git log --show-signature"
      }

      sign_key_upload_gh() {
        # Register the sandbox gpg PUBLIC key on the gh-authenticated GitHub
        # account (idempotent) and report the uid email's verification state —
        # GitHub only badges commits Verified when the signing key is registered
        # AND the commit email is a verified address on that account.
        local primary="$1" uid="$2"
        command -v gh >/dev/null 2>&1 || die "sign-key --gh: 'gh' not found — install gh and run 'gh auth login' on the host"

        local keyfile keytext existing email=""
        keyfile="$(mktemp "''${TMPDIR:-/tmp}/pass-sandbox-gpgkey.XXXXXX")"
        chmod 600 "$keyfile"
        gpg --batch --armor --export "$primary" > "$keyfile"
        keytext="$(cat "$keyfile")"

        echo "pass-sandbox: checking GitHub for an existing registration…"
        existing="$(gh api user/gpg_keys --jq '.[].armored_public_key' 2>/dev/null || true)"
        if [[ -n "$existing" && "$existing" == *"$keytext"* ]]; then
          echo "pass-sandbox: public key already registered on this GitHub account — nothing to upload"
        else
          echo "pass-sandbox: uploading the sandbox gpg public key to GitHub (gh)…"
          local out rc
          out="$(gh api --method POST user/gpg_keys -F "armored_public_key=@$keyfile" --jq '.key_id' 2>&1)"
          rc=$?
          if [[ $rc -ne 0 ]]; then
            if [[ "$out" == *"Not Found"* || "$out" == *"404"* || "$out" == *"scope"* ]]; then
              die "sign-key --gh: GitHub rejected the request (404) — your gh token lacks the gpg-key scopes. Re-auth with:  gh auth refresh -h ''${GH_HOST:-github.com} -s write:gpg_key,read:gpg_key   then retry 'pass-sandbox sign-key --gh'"
            fi
            die "sign-key --gh: upload failed: $out"
          fi
          echo "pass-sandbox: uploaded (GitHub key id $out) — GitHub now verifies commits signed by the sandbox gpg key"
        fi
        rm -f "$keyfile"
        email="''${uid##*<}"
        email="''${email%%>*}"
        if [[ -n "$email" ]]; then
          local er
          er="$(gh api user/emails --jq ".[] | select(.email == \"$email\") | .verified" 2>/dev/null | head -1)"
          case "$er" in
            true)  echo "pass-sandbox: commit email <$email> is verified on this account — commits will show Verified" ;;
            false) echo "pass-sandbox: <$email> is added but NOT verified yet — click the confirmation GitHub emailed to $email" ;;
            *)     echo "pass-sandbox: <$email> is not on this GitHub account — add it (Settings → Emails) and verify it, else commits stay 'Unverified'" ;;
          esac
        fi
      }

      ensure_git_config() {
        # (Re)generate the sandbox-global git config (~/.sandbox/gitconfig):
        # identity + signing subkey of the CURRENT sandbox gpg key, with commit
        # signing on. Sandboxed git is pointed here via GIT_CONFIG_GLOBAL, so
        # commits sign with the sandbox key while the host config is untouched.
        # Not a command of its own: `init` writes it and every launch refreshes it
        # (scope prepare), the only two moments the key can have moved. Sandboxes
        # get the file read-only, so this is host-side in practice.
        local out="$HOME/.sandbox/gitconfig"
        local primary sign uid name="" email=""
        primary="$(pub_fprs | awk 'NR==1{print}')"
        sign="$(sign_subkey_fpr)"
        if [[ -z "$primary" || -z "$sign" ]]; then
          rm -f "$out"
          echo "pass-sandbox: git-config: no sandbox gpg key yet — skipped (run 'pass-sandbox init')" >&2
          return 0
        fi
        uid="$(gpg --batch --list-keys --with-colons "$primary" 2>/dev/null | awk -F: '$1=="uid"{print $10; exit}')"
        if [[ -n "$uid" && "$uid" == *"<"* && "$uid" == *">"* ]]; then
          name="''${uid%% <*}"
          email="''${uid##*<}"
          email="''${email%%>*}"
        else
          name="$uid"
        fi

        cat > "$out" <<EOF
# Sandbox git identity — written by 'pass-sandbox init' and refreshed on every
# sandbox launch. Sandboxed git is pointed here via GIT_CONFIG_GLOBAL; the host
# config is untouched. Edit the keyring, not this file.
[user]
    name = ''${name}
EOF
        if [[ -n "$email" ]]; then
          printf '    email = %s\n' "$email" >> "$out"
        fi
        cat >> "$out" <<EOF
    signingkey = ''${sign}
[commit]
    gpgsign = true
[gpg]
    # Every signature and verification goes through the gate, which is what
    # puts the command in the unlock dialog. Signing outside it has no key.
    program = ${gateGpg}
EOF
        chmod 600 "$out"
        echo "pass-sandbox: wrote $out (signing subkey $sign)"
      }

      cmd="''${1:-}"
      # Every store op becomes one approved command first: the gate refuses
      # them outside a session — ls and locked included.
      if [ -n "''${PASS_SANDBOX_INSIDE:-}" ] && [ -z "''${PASS_EXEC_SESSION:-}" ]; then
        case "$cmd" in
          show|insert|generate|edit|mv|rm|otp|find|grep|ls|locked)
            exec "${gateExec}" -- pass-sandbox "$@" ;;
        esac
      fi
      case "$cmd" in
        init) shift; cmd_init "$@" ;;
        copy) shift; cmd_copy "$@" ;;
        # 'cp' is the one pass subcommand whose name collides with a pass-sandbox
        # command, so the pass-through below would silently do the WRONG thing
        # (copy inside the scoped store) for anyone meaning 'import from the host
        # store'. Reject it and point at both spellings.
        cp) die "cp: did you mean 'pass-sandbox copy <host-entry>' (import from the host pass store) or 'pass cp' (copy within this store)?" ;;
        lock) shift; cmd_lock "$@" ;;
        unlock) shift; cmd_unlock "$@" ;;
        clear) shift; cmd_clear "$@" ;;
        locked) shift; cmd_locked ;;
        audit) shift; cmd_audit "$@" ;;
        ls) shift; cmd_ls "$@" ;;
        scope) shift; cmd_scope "$@" ;;
        gpg) shift; cmd_gpg "$@" ;;
        browser) shift; cmd_browser "$@" ;;
        ssh) shift; cmd_ssh "$@" ;;
        gpg-lock) shift; cmd_gpg_lock ;;             # legacy alias
        gpg-unlock) shift; cmd_gpg_unlock ;;         # legacy alias
        ssh-unlock) shift; cmd_ssh_unlock "$@" ;;   # legacy alias
        ssh-lock) shift; cmd_ssh_lock "$@" ;;       # legacy alias
        sign-key) shift; cmd_sign_key "$@" ;;
        help|-h|--help|--usage) usage ;;
        "") usage ;;
        *)
          # `pass-sandbox jev/token` reads `jev/token`, exactly like
          # `pass <entry>`: anything that is not a subcommand is an entry name.
          case "$cmd" in
            show|insert|generate|edit|mv|rm|otp|find|grep|copy|git|pass) ;;
            *) set -- show "$@" ;;
          esac
          # pass-through: show/insert/mv/rm/... (NOT cp — see above). Stamp what
          # it names — reads count as use — plus this launch's scope, and name it
          # in the pinentry dialog / audit log.
          #
          # Inside a sandbox none of that can happen here: the store is behind
          # the gate. So the command is first re-run through pass-sandbox-exec,
          # which makes it an approved command named exactly as the agent typed
          # it, and only then does the request go to the gate.
          if [ -n "''${PASS_SANDBOX_INSIDE:-}" ]; then
            if [ -z "''${PASS_EXEC_SESSION:-}" ]; then
              exec "${gateExec}" -- pass-sandbox "$@"
            fi
            case "''${1:-}" in
              edit) shift; cmd_edit_gate "$@" ;;
              show|insert|generate|mv|rm|otp|find|grep)
                exec "${gateCtl}" "$@" ;;
              *) die "$cmd: not available inside a sandbox — the store is behind the pass-sandbox gate" ;;
            esac
          fi
          stamp_entries "$STORE" "$@"
          scope_stamp "''${PASS_SANDBOX_SCOPE_KEY:-}"
          set_claim "pass $*"
          # GPG runs with --no-autostart, and a reboot leaves the agent down.
          gpgconf --launch gpg-agent >/dev/null 2>&1 || true
          exec pass "$@"
          ;;
      esac
    '';
  };

  # Idempotent root/agent setup, spliced into every wrapper's preSandboxHook
  # and home-manager activation.
  ensureHook = ''
    mkdir -p "$HOME/.pass-sandbox/gnupg" "$HOME/.pass-sandbox/vault" "$HOME/.pass-sandbox/scopes"
    chmod 700 "$HOME/.pass-sandbox/gnupg" "$HOME/.pass-sandbox/vault" "$HOME/.pass-sandbox/scopes"
    # Composition of an agent conf lives in ONE place — apply_agent_conf — reached
    # through `scope refresh`, which rewrites only what differs from this build:
    # the host keyring AND every scope agent. That is how a rebuild reaches
    # sandboxes that are already running; the offline `gpg-agent` needs no help.
    ${pass-sandbox}/bin/pass-sandbox scope refresh >/dev/null 2>&1 || true
  '';

  launchEnsureHook = ''
    launch_step "[secrets] refreshing scope agent configuration (5s cap)"
    timeout --kill-after=1s 5s ${pass-sandbox}/bin/pass-sandbox scope refresh --for "$PROJECT_DIR" >/dev/null 2>&1 || true
    launch_step "[secrets] scope agent configuration step finished"
  '';

  # Standalone host binary for manual runs (e.g. re-launching the agent after
  # a reboot when no sandbox has launched yet).
  pass-sandbox-agent-start = writeShellApplication {
    name = "pass-sandbox-agent-start";
    runtimeInputs = [ gnupg pass-sandbox coreutils ];
    text = ensureHook;
  };

  # `gh` inside the sandboxes. The token has to be materialised into gh's own
  # environment (there is no agent to delegate an HTTP request to, unlike gpg and
  # ssh), per invocation, from the scoped store — a shim is the only place that
  # can happen without exporting it session-wide. The throwaway config dir is
  # here rather than in the launcher because it is gh's requirement, not generic
  # sandbox plumbing: gh treats an unreadable ~/.config/gh (which holds the
  # user's OWN token) as fatal and would die before reading GH_TOKEN.
  # The entry name is not hardcoded: `gh/github-token` is the convention, but
  # `github-token` is accepted too, and an inherited GH_TOKEN wins outright.
  gh-shim = writeShellApplication {
    name = "gh";
    runtimeInputs = [ pass-sandbox ];
    text = ''
      export PATH="${gh}/bin:$PATH"
      export GH_CONFIG_DIR="''${GH_CONFIG_DIR:-''${SANDBOX_TMP:-''${TMPDIR:-/tmp}}/gh}"
      if [ -z "''${GH_TOKEN:-}" ] && [ -n "''${PASS_SANDBOX_INSIDE:-}" ] && [ -z "''${PASS_EXEC_SESSION:-}" ]; then
        # --env hands the token to gh's own environment instead of printing it
        # (the first line of the first entry this directory holds). The dialog
        # names both the command and the entry.
        exec ${gateExec} --env GH_TOKEN=gh/github-token,github-token -- gh "$@"
      fi
      exec ${gh}/bin/gh "$@"
    '';
  };

  # `pass` inside the sandboxes resolves to pass-sandbox, so configs that
  # hardcode `pass` read the sandbox store instead of the host
  # ~/.password-store. pass-sandbox's own script carries the real `pass` on ITS
  # PATH, so the passthrough keeps working.
  pass-shim = writeShellApplication {
    name = "pass";
    runtimeInputs = [ pass-sandbox ];
    text = ''
      # Wrapped on purpose: `pass show foo` becomes one approved command, and
      # the name in the unlock dialog is exactly `pass show foo`. Inside an
      # already-approved command (PASS_EXEC_SESSION) it just runs.
      if [ -n "''${PASS_SANDBOX_INSIDE:-}" ] && [ -z "''${PASS_EXEC_SESSION:-}" ]; then
        exec ${gateExec} -- pass "$@"
      fi
      exec ${pass-sandbox}/bin/pass-sandbox "$@"
    '';
  };

  # `git` is wrapped so a commit signature or an ssh push is covered by an
  # approved command named the way the agent typed it. A session that never
  # touches a key costs nothing, so wrapping all of git is harmless.
  git-shim = writeShellApplication {
    name = "git";
    text = ''
      if [ -n "''${PASS_SANDBOX_INSIDE:-}" ] && [ -z "''${PASS_EXEC_SESSION:-}" ]; then
        exec ${gateExec} -- git "$@"
      fi
      exec ${realGit} "$@"
    '';
  };

  # `ssh` likewise: ssh would never ask anything, so the gate asks before it
  # forwards a signature. GIT_SSH_COMMAND points here, so `git push` is covered
  # too — and lands inside the `git push` command when there is one.
  #
  # Both branches run inside the sandbox (pass-sandbox-exec execs the command in
  # place), and ~/.pass-sandbox/ssh is sealed — a deny emitted after the seatbelt
  # module's allows, and SBPL is last-match-wins — so ssh must not read `config`
  # from in there: `-F` on it fails with EPERM before authentication. The two
  # options that file set go inline, and the host-key decision it stood for is
  # the gate's (it cross-checks against the HOST-side known_hosts and names the
  # result in the dialog), so the trust file is per-launch rather than shared.
  ssh-shim = writeShellApplication {
    name = "ssh";
    text = ''
      if [ -n "''${PASS_SANDBOX_INSIDE:-}" ] && [ -z "''${PASS_EXEC_SESSION:-}" ]; then
        exec ${gateExec} -- ssh "$@"
      fi
      exec ${openssh}/bin/ssh \
        -o UserKnownHostsFile="''${TMPDIR:-/tmp}/known_hosts" \
        -o StrictHostKeyChecking=accept-new \
        -o AddKeysToAgent=no \
        "$@"
    '';
  };

  # Seatbelt rules. The design rule is one line: a sandbox can reach NOTHING
  # that can use a key except the gate's two sockets for its own directory.
  # Whether a request is inside an approved command, and showing the user what
  # that command is, all happen on the host side of those sockets — so
  # `pass-sandbox-exec` is not a convention here, it is the only road.
  #
  # Other scopes stay sealed by deny-default (no rule at all). Every deny below
  # is written down even though deny-default already covers it, so a later move
  # under an allowed tree cannot silently open one.
  # The rule table is two lists so the invariant below can be checked on the
  # half that opens anything. Denies alone never widen a boundary; allows do.
  sealedRules = [
    # ── sealed against every sandbox ────────────────────────────────────
    (deny  [ "file-read*" "file-write*" ] [ (subpath "$HOME/.pass-sandbox/vault") ])
    (deny  [ "file-read*" "file-write*" ] [ (subpath "$HOME/.pass-sandbox/gnupg") ])
    (deny  [ "file-read*" "file-write*" ] [ (subpath "$HOME/.pass-sandbox/gate") ])
    # LOAD-BEARING: the HOST gpg-agent execs these symlinks as its pinentry
    # program, so a sandbox able to rewrite one gets host code execution.
    (deny  [ "file-read*" "file-write*" ] [ (subpath "$HOME/.pass-sandbox/pinentry") ])
    (deny  [ "file-read*" "file-write*" ] [ (subpath sshDir) ])
    # This launch's own scope: the store it reads only through the gate, the
    # keyring that signs only through the gate, and the REAL ssh-agent that
    # `pass-sandbox ssh unlock` loads a key into.
    (deny  [ "file-read*" "file-write*" ] [ (subpath storeDir) ])
    (deny  [ "file-read*" "file-write*" ] [ (subpath gpgHome) ])
    (deny  [ "file-read*" "file-write*" ] [ (subpath keyDir) ])
    (deny  [ "file-read*" "file-write*" ] [ (subpath agentSock) ])
    (deny  [ "file-read*" "file-write*" ] [ (subpath sshSock) ])
  ];

  openRules = [
    # ── open, and this is all of it ─────────────────────────────────────
    # The gate's two sockets for THIS directory ($PASS_* from the launcher).
    (allow [ "network-outbound" ] [ (remoteUnixSocketAt gateCtlSock) ])
    (allow [ "network-outbound" ] [ (remoteUnixSocketAt gateSshSock) ])
    (allow [ "file-read*" "file-write*" ] [ (subpath "$HOME/.cache/gh") ])
    # The public half of an ssh identity is public (`pass-sandbox ssh pubkey`):
    # both the legacy path and one directory per named identity (`ssh init
    # --name`, whose names are runtime data and so cannot be spelled out here).
    (allow [ "file-read*" ] [ (literal "${sshDir}/id_ed25519.pub") ])
    (allow [ "file-read*" ] [ (regex "${sshDir}/[^/]+/id_ed25519\\.pub") ])
    # git's own identity + signing key, written by 'pass-sandbox init' and
    # refreshed on every launch. It NAMES the key; it holds none.
    (allow [ "file-read*" ] [ (literal "$HOME/.sandbox/gitconfig") ])
  ];

  # ── the invariant, asserted at EVALUATION time ──────────────────────────
  # The rules are the boundary, and a rule that quietly widens it is exactly
  # the bug this design exists to prevent. So the BUILD fails — not a test
  # somewhere, the build — if an allow ever reaches a sealed path, if a sealed
  # path loses its deny, or if the sockets allowed stop being the gate's two.
  # Checked against the RENDERED text, so a change in sbpl.nix cannot slip
  # past it either.
  sealedPaths = [
    "(subpath \"$HOME/.pass-sandbox/vault\")"
    "(subpath \"$HOME/.pass-sandbox/gnupg\")"
    "(subpath \"$HOME/.pass-sandbox/gate\")"
    "(subpath \"$HOME/.pass-sandbox/pinentry\")"
    "(subpath \"$HOME/.pass-sandbox/ssh\")"
    "(subpath \"$PASS_STORE\")"
    "(subpath \"$PASS_AGENT_HOME\")"
    "(subpath \"$PASS_KEYS\")"
    "(subpath \"$PASS_AGENT_SOCK\")"
    "(subpath \"$PASS_SSH_AGENT_SOCK\")"
  ];
  openText = sbpl.render openRules;
  sealedText = sbpl.render sealedRules;
  leaks = builtins.filter (p: lib.hasInfix p openText) sealedPaths;
  unwritten = builtins.filter (p: !(lib.hasInfix p sealedText)) sealedPaths;
  socketAllows = (builtins.length (lib.splitString "network-outbound" openText)) - 1;
  rulesChecked =
    if leaks != [ ] then
      throw "pass-sandbox rules: an allow reaches a sealed path: ${toString leaks}"
    else if unwritten != [ ] then
      throw "pass-sandbox rules: a sealed path lost its deny: ${toString unwritten}"
    else if socketAllows != 2 then
      throw "pass-sandbox rules: expected exactly 2 socket allows (the gate's), got ${toString socketAllows}"
    else if !(lib.hasInfix "PASS_GATE_CTL_SOCK" openText && lib.hasInfix "PASS_GATE_SSH_SOCK" openText) then
      throw "pass-sandbox rules: the gate's sockets are not what is allowed"
    else
      true;

  # Forced whenever `rules` is used, which every harness does.
  rules = builtins.seq rulesChecked (sealedRules ++ openRules);
in {
  inherit pass-sandbox pass-sandbox-agent-start pass-shim gh-shim git-shim ssh-shim ensureHook launchEnsureHook rules scopeEnv;
  sallyport = visibleBrowser.daemon;
  # The gate itself: for the launchd agent and the PATH entries the harnesses
  # put their wrappers behind.
  gate = gatePkgs;
  gateExecBin = gateExec;
  gateGpgBin = gateGpg;
  gateCtlBin = gateCtl;
}
