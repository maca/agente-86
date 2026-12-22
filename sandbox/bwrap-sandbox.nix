# Reusable Linux sandbox (bubblewrap) for terminal AI agents — the counterpart
# of seatbelt-sandbox.nix, with the same caller interface.
#
# Where Seatbelt says "allow these paths, deny everything else", bwrap mounts a
# private filesystem and *only* what is mounted exists. Deny-by-default is then
# free: there is no rule list to get subtly wrong, and a path that is not bound
# cannot be opened at all (no EPERM to interpret — it is simply absent). No
# root is needed: user namespaces do the work.
#
# Equivalence is behavioural, not textual. What maps:
#   process-exec allowlist   -> the mount table (only mounted binaries can run)
#   deny kern.proc* sysctls  -> --unshare-pid (private PID namespace)
#   $MY_TTY only             -> --dev-bind of that one pty (ttyPinning)
#   network rules            -> --unshare-net, or the host network (default)
#   the gate's two sockets   -> those socket directories, bound rw, and nothing
#                               else under ~/.pass-sandbox
# What has no Linux counterpart (mach services, IOKit, AppleEvents, sysctl by
# name, regex path predicates) is deliberately absent rather than approximated:
# those objects do not exist here, so nothing is lost by their absence.
{ lib, writeShellApplication
, bubblewrap, coreutils, bash, gnugrep, gnused, gawk, findutils, gnutar, gzip, unzip, gnumake, python3, git, ripgrep, jq
, nix
}:

# makeBwrapSandbox :: {
#   name :: str,                        # wrapper derivation name
#   package :: derivation,              # package containing the binary to wrap
#   binary ? "${package}/bin/${package.meta.mainProgram or package.pname}",
#   configDir :: str,                   # shell expression, e.g. "$HOME/.sandbox/kimi"
#   configDirEnvVar ? null,             # env var to set to configDir
#   runtimeInputs ? [],                 # extra packages added to PATH inside sandbox
#   extraEnvVars ? {},                  # attrset NAME -> shell expression
#   dynamicEnvPrefixes ? [],            # collect host env vars starting with these
#   extraArgs ? [],                     # extra args passed after the binary
#   readOnly ? [],                      # extra shell paths mounted read-only (if they exist)
#   readWrite ? [],                     # extra shell paths mounted read-write (if they exist)
#   hide ? [],                          # paths to mask with an empty tmpfs (deny inside an allow)
#   network ? "host",                   # "host" (egress allowed, like the seatbelt policy)
#                                       #   or "none"
#   scopeEnv ? "",                      # shell snippet defining the per-scope PASS_*/gate paths
#                                       #   BEFORE the mounts are computed (see pass-sandbox.nix)
#   passSandbox ? true,                 # bind the scope's gate sockets rw + the scope store ro
#   scopeRefresh ? null,                # binary run before scopeEnv: composes/repairs the
#                                       #   per-scope agents (the macOS harness runs its
#                                       #   ensureHook at every launch for exactly this)
#   preSandboxHook ? "",                # shell snippet run after the mounts, before exec
#   helix ? null,                       # helix to expose as $EDITOR inside the sandbox
#   loadFlakeDevEnv ? false,            # prepend the flake devShell env (nix print-dev-env)
#   logName ? name,                     # prefix for the startup log line
#   allowProcInspection ? false,        # false: private PID namespace (ps sees only this sandbox)
#   ttyPinning ? true,                  # bind only the launching tty (not all of /dev/pts)
#   sandboxSshDir ? null,               # sandbox ssh dir (config + known_hosts) to expose
#   openssh ? null,                     # required when sandboxSshDir is set
#   shareEnvDirs ? [],                  # env vars naming host dirs to bind rw and pass in
#                                       #   (pi-sandbox: PI_PANE_RDV, its pane rendezvous)
#   jiraShim ? null,                    # optional `jira` wrapper (token at call time)
#   sshShim ? null,                     # optional gate-aware `ssh` wrapper
# } -> derivation
{ name, package
, binary ? "${package}/bin/${package.meta.mainProgram or package.pname}"
, configDir, configDirEnvVar ? null
, runtimeInputs ? []
, extraEnvVars ? {}
# chrome-ctl's facts (browser/chrome-agent-common.nix). With these set the
# sandbox gets the daemon's control and instance sockets and nothing else under
# its root; the daemon itself is started here, on the host, since Chrome cannot
# nest inside the sandbox and must outlive the session.
, chrome ? null
, chromeCtl ? null     # chrome-ctl to ensure with; required when chrome is set
, dynamicEnvPrefixes ? []
, extraArgs ? []
, readOnly ? []
, readWrite ? []
, hide ? []
, network ? "host"
, scopeEnv ? ""
, passSandbox ? true
, scopeRefresh ? null
, preSandboxHook ? ""
, helix ? null
, editor ? (if helix != null then "hx" else null)   # what $EDITOR points at
, loadFlakeDevEnv ? false
, logName ? name
, allowProcInspection ? false
, ttyPinning ? true
, sandboxSshDir ? null
, openssh ? null
, shareEnvDirs ? [ ]
, jiraShim ? null
, sshShim ? null
, extraShims ? [ ]      # extra gate-aware wrappers placed first on PATH
}:

let
  # Bounds on the flake devShell evaluation, shared with the macOS wrapper
  # (sandbox/seatbelt-sandbox.nix explains them). `timeout` is coreutils,
  # which is in this wrapper's runtimeInputs.
  devEnvOfflineTimeout = "20";
  devEnvTimeout = "45";

  # The wrapped package and everything the caller wants on PATH, plus the basics
  # a shell needs. Shims come first, so they shadow the real binaries.
  # Shims come first so they shadow the real binaries inside the sandbox:
  # pass/git/gh go through the gate, ssh likewise (sshShim), jira resolves its
  # token at call time. The named ones match the macOS caller's arguments.
  shims = extraShims
    ++ lib.optional (jiraShim != null) jiraShim
    ++ lib.optional (sshShim != null) sshShim;
  allRuntimeInputs = shims ++ runtimeInputs ++ [ package ];
  envLines = lib.mapAttrsToList (k: v: ''export ${k}="${v}"'') extraEnvVars;
  bindLine = f: p: ''${f} "${p}"'';
  pathList = f: ps: lib.concatMapStringsSep "\n    " (bindLine f) ps;
  dynamicCollect = lib.concatMapStringsSep "\n" (p: ''
    # The argument is NAME=value; this does not export a variable named NAME.
    # shellcheck disable=SC2163
    while IFS= read -r _v; do export "$_v"; done < <(env | grep '^${p}' || true)
  '') dynamicEnvPrefixes;

  script = ''
    PROJECT_DIR="$(pwd)"
    CFG_DIR="${configDir}"
    mkdir -p "$CFG_DIR"

    # This session's temp dir, the sandbox's TMPDIR. A host directory bound at
    # the same path rather than the private /tmp, so a file the agent hands to
    # the host by path (the ctrl-g editor's prompt file, pi-panes.nix) is the
    # same file on both sides - as /private/tmp/<name>.* is on macOS. Removed
    # when the session ends (the launcher waits for it below).
    SANDBOX_TMP="$(mktemp -d "/tmp/${name}.XXXXXX")"
    trap 'rm -rf "$SANDBOX_TMP"' EXIT

    # ── the browser daemon (chrome-ctl) ──────────────────────────────────────
    # Chrome runs OUTSIDE the sandbox (its own namespace sandbox cannot nest in
    # bwrap's, and the daemon has to outlive this session), so it is ensured
    # before the mount table below looks for its sockets. Non-fatal: the agent
    # still starts, and `chrome-ctl start` surfaces the error if it is needed.
    ${lib.optionalString (chrome != null) ''
    ${chromeCtl}/bin/chrome-ctl ensure 2>/dev/null || \
      echo "${name}: warning: could not start the chrome-ctl daemon" >&2
    ''}

    # ── per-scope pass store + gate (see pass-sandbox.nix) ────────────────────
    # Defaults for a bare profile; scopeEnv re-derives them per launch. Same
    # names as the macOS side, so one scope definition drives both.
    PASS_STORE="$HOME/.pass-sandbox/scopes/unscoped/pass"
    PASS_AGENT_HOME="$HOME/.pass-sandbox/scopes/unscoped/gnupg"
    PASS_AGENT_SOCK="$PASS_AGENT_HOME/S.gpg-agent"
    PASS_KEYS="$PASS_AGENT_HOME/private-keys-v1.d"
    PASS_SSH_AGENT_SOCK="$HOME/.pass-sandbox/scopes/unscoped/ssh-agent/agent.sock"
    PASS_GATE_CTL_SOCK="$HOME/.pass-sandbox/scopes/unscoped/gate/ctl.sock"
    PASS_GATE_SSH_SOCK="$HOME/.pass-sandbox/scopes/unscoped/gate/ssh.sock"
    PASS_SANDBOX_SCOPE_KEY=""
    PASS_SANDBOX_SCOPE_DIR="$PROJECT_DIR"

    # Compose this directory's scope agent before asking for its sockets: a
    # directory seen for the first time has no agent config yet, and
    # `scope prepare` (in scopeEnv below) fails without one.
    ${lib.optionalString (scopeRefresh != null) ''
    "${scopeRefresh}/bin/pass-sandbox-agent-start" >/dev/null 2>&1 || true
    ''}
    ${scopeEnv}

    # The tty we were launched on: only this one is exposed (the analogue of
    # the seatbelt $MY_TTY rules). Tools that need fresh ptys want
    # ttyPinning = false.
    MY_TTY="$(tty 2>/dev/null || true)"
    [ -e "$MY_TTY" ] || MY_TTY="/nonexistent-tty"

    # A git worktree keeps its object store and refs in the common dir, which
    # is outside the checkout: without it git cannot even commit.
    GIT_COMMON_DIR="/nonexistent-git-common-dir"
    GIT_MAIN_TREE="/nonexistent-git-main-tree"
    if git_common="$(git -C "$PROJECT_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    && git_dir="$(git -C "$PROJECT_DIR" rev-parse --path-format=absolute --git-dir 2>/dev/null)" \
    && [ -n "$git_common" ] && [ "$git_common" != "$git_dir" ]; then
      GIT_COMMON_DIR="$git_common"
      main_tree="$(git -C "$PROJECT_DIR" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | head -n 1)"
      [ -n "$main_tree" ] && GIT_MAIN_TREE="$main_tree"
    fi

    # ── the project's flake devShell, evaluated OUTSIDE the sandbox ──────────
    # `nix print-dev-env` evaluates the devShell without running shellHook, so
    # interactive side effects (npm install, exec zsh) never fire. Discovery is
    # upward from the project dir and bounded by $HOME; AGENT_FLAKE_DIR overrides.
    ${lib.optionalString loadFlakeDevEnv ''
    AGENT_FLAKE_DIR="''${AGENT_FLAKE_DIR:-}"
    if [ -n "$AGENT_FLAKE_DIR" ]; then
      AGENT_FLAKE_DIR="$(cd "$AGENT_FLAKE_DIR" 2>/dev/null && pwd -P)" || AGENT_FLAKE_DIR=""
    fi
    if [ -z "$AGENT_FLAKE_DIR" ]; then
      dir="$PROJECT_DIR"
      while [ -n "$dir" ] && [ "$dir" != "/" ]; do
        if [ -e "$dir/flake.nix" ]; then AGENT_FLAKE_DIR="$dir"; break; fi
        [ "$dir" = "$HOME" ] && break
        dir="$(dirname "$dir")"
      done
    fi
    shellenv_args=()
    if [ -n "$AGENT_FLAKE_DIR" ]; then
      # Absolute path: nix is only needed here, outside the sandbox, and must
      # not end up on the sandboxed PATH.
      # The dev shell is a convenience, so it cannot be allowed to hold the
      # launch: nix retries an unreachable binary cache for minutes, which on a
      # machine with no route to the internet is minutes of silence before the
      # agent starts. --offline is the store-only fast path (every input
      # already fetched, the steady state); the short connect timeout makes the
      # network attempt give up by itself rather than be cut off by `timeout`.
      _dev="$(timeout ${devEnvOfflineTimeout} ${nix}/bin/nix print-dev-env --offline --json "$AGENT_FLAKE_DIR" 2>/dev/null \
             || timeout ${devEnvTimeout} ${nix}/bin/nix print-dev-env --option connect-timeout 2 --json "$AGENT_FLAKE_DIR" 2>/dev/null)" || _dev=""
      if [ -n "$_dev" ]; then
        while IFS= read -r _k && IFS= read -r _v; do
          case "$_k" in
            # Anything about the store, the shell itself or the prompt is not
            # wanted inside; keep PATH/CFLAGS-like entries and the vars the
            # devShell intends to export.
            PATH|TMPDIR|PWD|OLDPWD|HOME|IN_NIX_SHELL|name|system|XDG_*) continue ;;
          esac
          shellenv_args+=( --setenv "$_k" "$_v" )
        done < <(printf '%s' "$_dev" | jq -r '.variables | to_entries[] | "\(.key)\n\(.value.value // "")"')
        # The new PATH is the devShell bin dirs plus our own.
        _devpath="$(printf '%s' "$_dev" | jq -r '.variables.PATH.value // ""')"
        [ -n "$_devpath" ] && DEVENV_PATH="$_devpath"
      else
        echo "${logName}: warning: could not evaluate the flake devShell in $AGENT_FLAKE_DIR" >&2
      fi
    fi
    ''}

    # ── mounts ───────────────────────────────────────────────────────────────
    # Collected first, so a missing optional path is simply not mounted.
    # if/fi rather than `test && ...`: under `set -e` a missing optional path
    # must not abort the launcher (/lib64 does not exist everywhere).
    binds=()
    ro() { if [ -e "$1" ]; then binds+=( --ro-bind "$1" "$1" ); fi; }
    rw() { if [ -e "$1" ]; then binds+=( --bind "$1" "$1" ); fi; }
    ${lib.optionalString (hide != [ ]) ''mask() { binds+=( --tmpfs "$1" ); }''}

    ro /nix/store
    ro /nix/var/nix/daemon-socket/socket
    ro /usr; ro /bin; ro /lib; ro /lib64
    # NixOS keeps /etc as symlinks into /etc/static; bind the target so the
    # individual files below resolve.
    ro /etc/static
    for f in resolv.conf hosts localtime nsswitch.conf passwd group services protocols \
             ssl ca-certificates ca-bundle.crt nix; do
      ro "/etc/$f"
    done

    # Devices: what a terminal program needs, and (with ttyPinning) only the
    # tty this sandbox was launched on.
    for d in null zero random urandom ptmx; do
      if [ -e "/dev/$d" ]; then binds+=( --dev-bind "/dev/$d" "/dev/$d" ); fi
    done
    ${if ttyPinning then ''
    if [ -e "$MY_TTY" ]; then binds+=( --dev-bind "$MY_TTY" "$MY_TTY" ); fi
    '' else ''
    if [ -d /dev/pts ]; then binds+=( --dev-bind /dev/pts /dev/pts ); fi
    ''}

    # Order matters here: the flake dir is the project dir in the common case, and
    # a mount table is last-wins (unlike Seatbelt's allow-lists, where granting
    # read on the flake dir cannot revoke write on the project). Read-only first.
    ${lib.optionalString loadFlakeDevEnv ''[ -n "''${AGENT_FLAKE_DIR:-}" ] && ro "$AGENT_FLAKE_DIR"''}
    rw "$PROJECT_DIR"
    rw "$CFG_DIR"
    rw "$GIT_COMMON_DIR"
    rw "$GIT_MAIN_TREE"

    # Git identity and editor config (read-only), as on the macOS side.
    ro "$HOME/.gitconfig"
    ro "$HOME/.sandbox/gitconfig"
    ro "$HOME/.config/git"
    ro "$HOME/.config/helix"
    rw "$HOME/.cache/helix"
    rw "$HOME/.cache/nix"
    rw "$HOME/.cache/go-build"
    ${lib.optionalString (sandboxSshDir != null) ''ro "${sandboxSshDir}"''}
    ${pathList "ro" readOnly}
    ${pathList "rw" readWrite}
    ${pathList "mask" hide}
    rw "$SANDBOX_TMP"

    # Host directories named by the caller's environment, bound read-write and
    # passed in under the same name - only when set and a directory.
    shared_env=()
    shared_names=( ${lib.escapeShellArgs shareEnvDirs} )
    for _name in "''${shared_names[@]}"; do
      _dir="''${!_name:-}"
      if [ -n "$_dir" ] && [ -d "$_dir" ]; then
        rw "$_dir"
        shared_env+=( --setenv "$_name" "$_dir" )
      fi
    done

    # The gate: exactly the two sockets a scope may reach, bound rw (a unix
    # socket needs write access to connect). The keyring, the vault store and
    # the private-key dir stay outside the sandbox entirely.
    ${lib.optionalString passSandbox ''
    rw "$(dirname "$PASS_GATE_CTL_SOCK")"
    rw "$(dirname "$PASS_GATE_SSH_SOCK")"
    ro "$PASS_STORE"
    ''}

    ${lib.optionalString (chrome != null) ''
    # chrome-ctl's endpoints, and nothing else under its root. Read-only on
    # purpose: connecting to a unix socket needs it to exist, not to be
    # writable, and an ro mount cannot be swapped for a socket of the sandbox's
    # own making. Both lines are skipped when the daemon is not up (ro() tests
    # for existence), so a sandbox without a browser still starts.
    ro "${chrome.chromeRoot}/sock"
    ro "${chrome.chromeSocket}"
    ''}

    # ── environment ─────────────────────────────────────────────────────────
    SANDBOX_PATH="${lib.makeBinPath (allRuntimeInputs ++ [ coreutils bash ])}"
    ${lib.optionalString loadFlakeDevEnv ''[ -n "''${DEVENV_PATH:-}" ] && SANDBOX_PATH="''${DEVENV_PATH}:$SANDBOX_PATH"''}

    ${lib.concatStringsSep "\n    " envLines}
    ${dynamicCollect}

    BASE_ENV=(
      HOME="$HOME"
      USER="''${USER:-}"
      LOGNAME="''${LOGNAME:-''${USER:-}}"
      SHELL="''${SHELL:-/bin/bash}"
      TERM="''${TERM:-xterm-256color}"
      COLORTERM="''${COLORTERM:-truecolor}"
      LANG="''${LANG:-en_US.UTF-8}"
      ${lib.optionalString (chrome != null) ''
      CHROME_ROOT="${chrome.chromeRoot}"
      CHROME_SOCKET="${chrome.chromeSocket}"
      CHROME_IDLE_TIMEOUT="${chrome.chromeIdleTimeout}"
      ${lib.concatStrings (lib.mapAttrsToList (k: v: ''${k}="${v}"
      '') chrome.chromeEnvVars)}
      ''}
      ${lib.optionalString (editor != null) ''EDITOR="${editor}"''}
      ${lib.optionalString (helix != null) ''HELIX_RUNTIME="${helix}/lib/helix/runtime"''}
      ${lib.optionalString (configDirEnvVar != null) ''${configDirEnvVar}="$CFG_DIR"''}
    )

    # The devShell may export anything, but these are the values the sandbox
    # exists to control: they are applied LAST, so a devShell cannot re-point
    # the gate or the keyring. (Same rule as protectedEnvNames on macOS.)
    PROTECTED_ENV=(
      PATH="$SANDBOX_PATH"
      TMPDIR="$SANDBOX_TMP"
      SANDBOX_TMP="$SANDBOX_TMP"
      SSH_AUTH_SOCK="$PASS_GATE_SSH_SOCK"
      PASS_GATE_CTL_SOCK="$PASS_GATE_CTL_SOCK"
      PASS_GATE_SSH_SOCK="$PASS_GATE_SSH_SOCK"
      PASS_SSH_AGENT_SOCK="$PASS_SSH_AGENT_SOCK"
      PASS_AGENT_HOME="$PASS_AGENT_HOME"
      PASS_AGENT_SOCK="$PASS_AGENT_SOCK"
      # A path, not a mount: the private-key dir itself is never inside the
      # sandbox (the keyring is host-side, behind the gate).
      PASS_KEYS="$PASS_KEYS"
      PASS_STORE="$PASS_STORE"
      PASSWORD_STORE_DIR="$PASS_STORE"
      PASS_SANDBOX_SCOPE_KEY="$PASS_SANDBOX_SCOPE_KEY"
      PASS_SANDBOX_SCOPE_DIR="$PASS_SANDBOX_SCOPE_DIR"
      PASS_SANDBOX_INSIDE="1"
      GNUPGHOME="$PASS_AGENT_HOME"
      GIT_CONFIG_GLOBAL="$HOME/.sandbox/gitconfig"
      ${lib.optionalString (sandboxSshDir != null) ''SANDBOX_SSH_DIR="${sandboxSshDir}"''}
      ${lib.optionalString (sshShim != null) ''GIT_SSH_COMMAND="${sshShim}/bin/ssh"''}
    )

    ${preSandboxHook}

    setenv_args=()
    ${lib.optionalString loadFlakeDevEnv ''setenv_args+=( "''${shellenv_args[@]}" )''}
    for kv in "''${BASE_ENV[@]}"; do setenv_args+=( --setenv "''${kv%%=*}" "''${kv#*=}" ); done
    for kv in "''${PROTECTED_ENV[@]}"; do setenv_args+=( --setenv "''${kv%%=*}" "''${kv#*=}" ); done
    setenv_args+=( "''${shared_env[@]}" )

    bwrap_args=(
      --die-with-parent
      --unshare-user --unshare-ipc --unshare-uts --unshare-cgroup-try
      ${lib.optionalString (!allowProcInspection) "--unshare-pid"}
      ${lib.optionalString (network == "none") "--unshare-net"}
      --cap-drop ALL
      --proc /proc
      --tmpfs /tmp
      # Chrome and anything else that expects a writable, well-sized /dev/shm.
      --tmpfs /dev/shm
      "''${binds[@]}"
      "''${setenv_args[@]}"
      --chdir "$PROJECT_DIR"
      -- "${binary}"
      ${lib.concatStringsSep " " extraArgs}
      "$@"
    )

    # SANDBOX_DUMP_ARGS=<path> writes the exact argv this launch would use, so a
    # failure can be reproduced (or reviewed) outside the sandbox.
    if [ -n "''${SANDBOX_DUMP_ARGS:-}" ]; then
      printf '%s\n' "''${bwrap_args[@]}" > "$SANDBOX_DUMP_ARGS"
      echo "${logName}: sandbox argv dumped to $SANDBOX_DUMP_ARGS" >&2
    fi

    echo "${logName}: project=$PROJECT_DIR (bwrap, deny-default)" >&2
    # Not `exec`: this shell outlives the session so the EXIT trap removes
    # SANDBOX_TMP; --die-with-parent still ends the sandbox with it. Foreground,
    # never `cmd &` (a TUI started async gets stdin from /dev/null), and the
    # signal traps keep the EXIT trap reachable - the seatbelt launcher's rules.
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    status=0
    ${bubblewrap}/bin/bwrap "''${bwrap_args[@]}" || status=$?
    exit "$status"
  '';
in
writeShellApplication {
  inherit name;
  runtimeInputs = [ bubblewrap coreutils ] ++ allRuntimeInputs;
  # The launcher is also readable as passthru.script, so the emitted mounts and
  # environment can be reviewed and diffed without running the wrapper.
  passthru.script = script;
  text = script;
}
