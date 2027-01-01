# Reusable macOS Seatbelt (sandbox-exec) wrapper for terminal AI agents.
#
# Returns a function `makeSeatbeltSandbox` that builds a writeShellApplication
# wrapping the given package with a deny-default Seatbelt profile.
{ lib, writeShellApplication
, coreutils, gnugrep, gnused, gawk, findutils, gnutar, gzip, unzip, gnumake, python3, git, ripgrep, jq
, nix
}:

# makeSeatbeltSandbox :: {
#   name :: str,                        # wrapper derivation name
#   package :: derivation,              # package containing the binary to wrap
#   binary ? "${package}/bin/${package.meta.mainProgram or package.pname}",
#   configDir :: str,                   # shell expression, e.g. "$HOME/.sandbox/kimi"
#   configDirEnvVar ? null,             # env var to set to configDir
#   runtimeInputs ? [],                 # extra packages added to PATH inside sandbox
#   priorityInputs ? [],                # security shims that must precede a flake's PATH
#   extraEnvVars ? {},                  # attrset NAME -> shell expression for static env vars
#   dynamicEnvPrefixes ? [],            # collect host env vars starting with these prefixes
#   extraArgs ? [],                     # extra args passed after the binary
#   extraSandboxRules ? [],             # additional SBPL rules appended to the profile
#   scopeEnv ? "",                     # shell snippet that defines $PASS_STORE /
#                                       #   $PASS_AGENT_SOCK / $PASS_KEYS BEFORE the
#                                       #   profile is written, so per-scope paths
#                                       #   expand per launch (see pass-sandbox.nix)
#   preSandboxHook ? "",                # shell snippet run before entering sandbox-exec
#   helix ? null,                       # helix editor to expose as $EDITOR inside sandbox
#   logName ? name,                     # prefix for the startup log line
#   loadFlakeDevEnv ? false,            # prepend flake devShell PATH into the sandbox
#                                       #   host env AGENT_FLAKE_DIR=<dir> pins an explicit flake
#                                       #   (any location); otherwise discovery walks up from cwd
#   allowProcInspection ? false,        # allow ps-style process introspection (kern.proc.* sysctls)
#   sandboxSshDir ? null,               # path to sandbox SSH dir (config + known_hosts); adds ssh wrapper
#   openssh ? null,                     # required when sandboxSshDir is set
#   jiraShim ? null,                    # optional `jira` wrapper, placed before the real binary
#   sshShim ? null,                     # optional gate-aware `ssh` wrapper; replaces the ssh
#                                       #   wrapper above, which cannot be used once the
#                                       #   ssh dir is sealed (see sshWrapper)
# } -> derivation
{ name, package
, binary ? "${package}/bin/${package.meta.mainProgram or package.pname}"
, configDir, configDirEnvVar ? null
, runtimeInputs ? []
, priorityInputs ? []
, extraEnvVars ? {}
, dynamicEnvPrefixes ? []
, extraArgs ? []
, extraSandboxRules ? []
, scopeEnv ? ""
, preSandboxHook ? ""
, helix ? null
, logName ? name
, loadFlakeDevEnv ? false
, allowProcInspection ? false
, sandboxSshDir ? null
, openssh ? null
, jiraShim ? null           # optional `jira` wrapper (token from the scope store at call time)
, sshShim ? null            # optional `ssh` wrapper (the gate-aware one: it hands the command
                            #   to the gate, so the HOST side reads the ssh config)
}:

let
  sbpl = import ./sbpl.nix { inherit lib; };

  flakeEnv = import ./flake-env.nix {
    inherit writeShellApplication coreutils gnugrep findutils gnutar git jq nix;
  };

  # `nixbin` — name -> /nix/store resolver for agents inside the sandbox.
  # Home-manager tools land in /etc/profiles/per-user/<user>/bin, which is
  # neither on the sandbox PATH nor readable under deny-default, so agents hit
  # "command not found" on tools that work fine in the host shell. /nix/store
  # is readable and process-exec allowed, so nixbin just does the lookup.
  nixbin = import ./nixbin.nix { inherit writeShellApplication coreutils findutils; };

  # Fixed AF_UNIX sockets under /tmp used by dev tooling, whitelisted by path
  # prefix (the base profile denies outbound unix sockets wholesale).
  # /tmp is a symlink to /private/tmp, which is the real path Seatbelt matches.
  tmpDevSocketPrefixes = [
    "/private/tmp/elm_test-"  # elm-test worker IPC (node-test-runner)
    "/private/tmp/eae-"       # EAE dev services (Postgres, PostgREST, …)
    "/private/tmp/paver-"
    "/private/tmp/departer-"
  ];

  # Env vars the wrapper owns — never overwritten by the flake dev shell.
  # PATH is handled separately (flake entries are prepended, not replaced).
  protectedEnvNames = lib.concatStringsSep "|" (
    [ "HOME" "USER" "LOGNAME" "SHELL" "TMPDIR" "TERM" "LANG" "EDITOR" ]
    ++ lib.optional (configDirEnvVar != null) configDirEnvVar
    ++ [ "SSH_AUTH_SOCK" ]
    ++ lib.optional (sandboxSshDir != null) "SANDBOX_SSH_DIR"
    ++ lib.optional (sandboxSshDir != null) "GIT_SSH_COMMAND"
    # pass-sandbox-owned: sandboxed gpg keyring + the sandbox git identity file.
    ++ [ "GNUPGHOME" "GIT_CONFIG_GLOBAL" ]
  );

  # A harness that brings its own `ssh` — pass-sandbox's gate-aware shim, which
  # puts the invocation inside an approved command, so the gate can name it and
  # grant the signature — must be the ssh that runs. The wrapper below stays for a
  # harness with none of its own; either way, see the comment on it: nothing may
  # read ~/.pass-sandbox/ssh from inside.
  sshWrapper = if sandboxSshDir != null && sshShim == null then
    writeShellApplication {
      name = "ssh";
      # It must NOT pass `-F <sandboxSshDir>/config`: pass-sandbox seals that tree
      # with a deny emitted AFTER this module's allows, and SBPL is
      # last-match-wins — so `-F` there fails with EPERM before authentication
      # ("Can't open user config file"), which is what killed ssh in every
      # sandbox since the seal landed. What the file set is two options, so they
      # go inline, and the trust decision it stood for lives host-side in the
      # gate: it cross-checks the session's host key against the host-side
      # known_hosts and names the result in the approval dialog. The trust file
      # here is therefore per-launch, not the shared one.
      text = ''
        exec ${openssh}/bin/ssh \
          -o UserKnownHostsFile="''${TMPDIR:-/tmp}/known_hosts" \
          -o StrictHostKeyChecking=accept-new \
          -o AddKeysToAgent=no \
          "$@"
      '';
    }
  else null;

  # PATH order, and why it is exactly this: the harness's own entries come
  # first — they ARE the wrappers (`git`/`ssh` → the gate-aware shims, `pass` →
  # pass-sandbox), and a wrapper that loses to the binary it wraps is not a
  # wrapper at all — then this module's convenience wrappers, then the stock
  # tools. openssh belongs to the last group precisely so that its own `ssh`
  # cannot shadow a harness shim.
  allRuntimeInputs = priorityInputs ++ runtimeInputs
    ++ lib.optional (sshShim != null) sshShim
    ++ lib.optional (sshWrapper != null) sshWrapper
    ++ lib.optional (jiraShim != null) jiraShim
    ++ [ package nix coreutils gnugrep gnused gawk findutils gnutar gzip unzip gnumake python3 git ripgrep jq nixbin ]
    ++ lib.optional (helix != null) helix
    ++ lib.optional (sandboxSshDir != null) openssh;
  runtimePath = lib.makeBinPath allRuntimeInputs;
  priorityPath = lib.makeBinPath (priorityInputs ++ lib.optional (sshShim != null) sshShim);

  dynamicPrefixGrep =
    if dynamicEnvPrefixes == [ ] then
      "true"
    else
      "env | grep -E '${lib.concatStringsSep "|" (map (p: "^${p}") dynamicEnvPrefixes)}'";

  # ── Deny-default Seatbelt profile ────────────────────────────────────────
  # Shell variables ($PROJECT_DIR, $CFG_DIR, $HOME, $MY_TTY, $SANDBOX_TMP)
  # appear as string atoms and are expanded by the shell heredoc at runtime.
  sandboxProfile = with sbpl; render ([
    version1
    denyDefault

    # Process control
    (allow [ "process-fork" ] [])
    (allow [ "signal"       ] [])

    # sysctls: broad read. By default also deny the process-snooping
    # OIDs that expose argv+envp of any host-UID process (KERN_PROCARGS2).
    (allow [ "sysctl-read" ] [])
  ] ++ lib.optionals (!allowProcInspection) [
    # Agents that need argv/start-time introspection (process lifecycle
    # management) set allowProcInspection=true to opt out of this deny.
    (deny  [ "sysctl-read" ] [
      (sysctlName      "kern.procargs")
      (sysctlName      "kern.procargs2")
      (sysctlNameRegex "^kern\\.proc\\.")
    ])
  ] ++ [

    # Process execution — nix store, standard tool dirs, project CWD.
    # exec does NOT grant file-read, so this doesn't loosen secret containment.
    (allow [ "process-exec" ] [
      (subpath "/nix/store")
      (subpath "/usr")
      (subpath "/bin")
      (subpath "/System")
      (subpath "$PROJECT_DIR")
      (subpath "$GIT_COMMON_DIR")
      (subpath "$GIT_MAIN_TREE")
    ])

    # Mach IPC — system services, security framework, FSEvents
    (allow [ "mach-lookup" ] [
      (globalNamePrefix "com.apple.system.")
      (globalNamePrefix "com.apple.SystemConfiguration.")
      (globalName "com.apple.securityd.xpc")
      (globalName "com.apple.SecurityServer")
      (globalName "com.apple.trustd.agent")
      (globalName "com.apple.FSEvents")
      (globalName "com.apple.diagnosticd")
    ])
    (allow [ "mach-register"              ] [])
    (allow [ "ipc-posix-shm-read-data"    ] [])
    (allow [ "ipc-posix-shm-write-data"   ] [])
    (allow [ "ipc-posix-shm-write-create" ] [])

    # Network — open egress for APIs; unix-socket outbound denied
    # (blocks ssh-agent, docker.sock, etc.) except the DNS resolver socket.
    (allow [ "network*"         ] [])
    (deny  [ "network-outbound" ] [ remoteUnixSocket ])
    (allow [ "network-outbound" ] [ (remoteUnixSocketAt "/private/var/run/mDNSResponder") ])
    # Tool sockets under /tmp, shared across every sandboxed harness — see
    # tmpDevSocketPrefixes above (elm-test worker IPC, EAE dev services).
    (allow [ "network-outbound" ] (map remoteUnixSocketPrefix tmpDevSocketPrefixes))
  ] ++ lib.optionals loadFlakeDevEnv [
    (allow [ "file-read*" ] [
      (literal "/nix/var/nix/daemon-socket/socket")
      (literal "/var/run/nix-daemon.socket")
      (literal "/private/var/run/nix-daemon.socket")
    ])
    (allow [ "network-outbound" ] [
      (remoteUnixSocketAt "/nix/var/nix/daemon-socket/socket")
      (remoteUnixSocketAt "/var/run/nix-daemon.socket")
      (remoteUnixSocketAt "/private/var/run/nix-daemon.socket")
    ])
  ] ++ [
    (allow [ "file-read*" ] [
      (literal "/dev/null")
      (literal "/dev/urandom")
      (literal "/dev/random")
      (literal "/dev/zero")
      (literal "/dev/ptmx")
      (literal "/private/var/select/sh")
    ])
    (allow [ "file-write*" ] [ (literal "/dev/null") ])
    # /dev/tty, /dev/ptmx, and the specific pts need read+write+ioctl so that
    # TUI apps can open the controlling terminal in raw mode.
    (allow [ "file-read*" "file-write*" ] [
      (literal "/dev/ptmx")
      (literal "/dev/tty")
      (regex "^/dev/fd/")
      (regex "^/dev/ttys")
      (literal "$MY_TTY")
    ])
    (allow [ "file-ioctl" ] [
      (literal "/dev/ptmx")
      (literal "/dev/tty")
      (regex "^/dev/ttys")
      (literal "$MY_TTY")
    ])
    (allow [ "file-read-metadata" ] [
      (literal "/dev/stdout")
      (literal "/dev/stderr")
      (literal "/dev/stdin")
      (literal "/dev/dtracehelper")
    ])

    # System libraries & frameworks — NOT /Library/Preferences (host-identifying
    # plists) and NOT /System/Volumes (the full data volume).
    (allow [ "file-read*" ] [
      (subpath "/usr/lib")
      (subpath "/usr/bin")
      (subpath "/usr/share")
      (subpath "/bin")
      (subpath "/System")
    ])
    (deny [ "file-read*" ] [ (subpath "/System/Volumes") ])

    # DNS, TLS & name resolution
    (allow [ "file-read*" ] [
      (literal "/private/etc/resolv.conf")
      (literal "/private/var/run/resolv.conf")
      (subpath "/private/etc/ssl")
      (literal "/private/etc/localtime")
      (subpath "/private/etc/static")
      (literal "/private/etc/hosts")
      (literal "/private/etc/bashrc")
    ])

    # Security framework — system keychains & trust databases (read-only)
    (allow [ "file-read*" ] [
      (subpath "/private/var/db/mds")
      (subpath "/Library/Keychains")
      (literal "/private/var/run/systemkeychaincheck.done")
    ])

    # Temp — /tmp-based sandbox TMPDIR only
    (allow [ "file-read*" "file-write*" ] [
      (subpath "/tmp")
      (subpath "/private/tmp")
      (subpath "$SANDBOX_TMP")
    ])
    # The unsandboxed pi-webchat daemon writes and prunes here; a symlink
    # planted by an agent would redirect it.
    (deny [ "file-write*" ] [ (subpath "/private/tmp/pi-webchat-uploads") ])

    # Nix store — full read so store symlinks resolve; exec granted above
    (allow [ "file-read-metadata" ] [ (literal "/nix") (literal "/nix/store") ])
    (allow [ "file-read*"         ] [ (subpath "/nix/store") ])

    # Filesystem traversal — stat() on parent dirs so deep allowed paths resolve
    (allow [ "file-read*"         ] [ (literal "/") ])
    (allow [ "file-read-metadata" ] [
      (literal "/var")
      (literal "/dev")
      (literal "/etc")
      (literal "/private")
      (literal "/private/var")
      (literal "/private/var/db")
      (literal "/Users")
      (literal "$HOME")
    ])

    # Timezone
    (allow [ "file-read*" ] [ (subpath "/private/var/db/timezone") ])

    (allow [ "file-read*" "file-write*" ] [
      (subpath "$PROJECT_DIR")
      (subpath "$CFG_DIR")
      (subpath "$GIT_COMMON_DIR")
      (subpath "$GIT_MAIN_TREE")
    ])

    # Nothing here grants ~/.pass-sandbox/ssh: the sandbox-side ssh used to read
    # `config` + `known_hosts` from it, but the tree is sealed by pass-sandbox
    # (deny rules are emitted after this module's allows, and SBPL is
    # last-match-wins), so those reads answered EPERM anyway. ssh now takes its
    # options inline (see sshWrapper) and the trust decision belongs to the gate,
    # host side.
  ] ++ [

    # Git config (read-only): the pass-sandbox identity file replaces the host
    # ~/.gitconfig inside sandboxes (GIT_CONFIG_GLOBAL), so commits sign with
    # the sandbox gpg key. Helix editor config (read-only) and cache
    # (read+write) so the agent can use hx as $EDITOR with the user's settings
    # and themes. ~/.ssh is NOT granted — the agent cannot read keys or push
    # over SSH.
    (allow [ "file-read*" ] [
      (literal "$HOME/.gitconfig")
      (literal "$HOME/.sandbox/gitconfig")
      (subpath "$HOME/.config/git")
      (subpath "$HOME/.config/helix")
    ])
    (allow [ "file-read*" "file-write*" ] [
      (subpath "$HOME/.cache/helix")
    ])
    # nix's own cache (nix build/nix-prefetch-url/flake eval cache).
    (allow [ "file-read*" "file-write*" ] [
      (subpath "$HOME/.cache/nix")
    ])
  ] ++ extraSandboxRules);

in
writeShellApplication {
  inherit name;
  text = ''
    launch_step() {
      printf '%s: %s\n' "${logName}" "$*" >&2
    }

    PROJECT_DIR="$(pwd)"
    CFG_DIR="${configDir}"
    mkdir -p "$CFG_DIR"

    # ── Per-scope pass store (v2) ────────────────────────────────────────
    # Defaults for a bare profile; scopeEnv re-derives them per launch. Must
    # precede the profile heredoc.
    PASS_STORE="$HOME/.pass-sandbox/scopes/unscoped/pass"
    PASS_AGENT_HOME="$HOME/.pass-sandbox/scopes/unscoped/gnupg"
    PASS_AGENT_SOCK="$PASS_AGENT_HOME/S.gpg-agent"
    PASS_KEYS="$PASS_AGENT_HOME/private-keys-v1.d"
    PASS_SSH_AGENT_SOCK="$HOME/.pass-sandbox/scopes/unscoped/ssh-agent/agent.sock"
    # The gate's two sockets (pass-sandbox.nix `rules`). These are the only
    # things under ~/.pass-sandbox a sandbox may reach.
    PASS_GATE_CTL_SOCK="$HOME/.pass-sandbox/scopes/unscoped/gate/ctl.sock"
    PASS_GATE_SSH_SOCK="$HOME/.pass-sandbox/scopes/unscoped/gate/ssh.sock"
    PASS_SANDBOX_SCOPE_KEY=""
    launch_step "[scope] resolving per-directory pass scope"
    ${scopeEnv}
    launch_step "[scope] key=''${PASS_SANDBOX_SCOPE_KEY:-unscoped} dir=''${PASS_SCOPE_DIR:-$PROJECT_DIR}"

    # Optional explicit flake devShell location (see loadFlakeDevEnv below):
    # host env AGENT_FLAKE_DIR=<dir with flake.nix> overrides the upward walk
    # from $PROJECT_DIR — use it when the flake lives in a subdirectory of the
    # launch dir (or anywhere else). Canonicalized here so the seatbelt rules
    # below and the discovery block agree on one absolute path.
    AGENT_FLAKE_DIR="''${AGENT_FLAKE_DIR:-}"
    if [ -n "$AGENT_FLAKE_DIR" ]; then
      AGENT_FLAKE_RAW="$AGENT_FLAKE_DIR"
      AGENT_FLAKE_DIR="$(cd "$AGENT_FLAKE_DIR" 2>/dev/null && pwd -P)" || AGENT_FLAKE_DIR=""
      [ -n "$AGENT_FLAKE_DIR" ] || echo "${logName}: warning: AGENT_FLAKE_DIR=$AGENT_FLAKE_RAW unusable; using upward discovery" >&2
    fi

    SANDBOX_TMP="$(mktemp -d /tmp/${name}.XXXXXX)"

    # Reap earlier sessions that died without the EXIT trap (SIGKILL, crash):
    # only pid-marked dirs whose pid is gone, so a live TMPDIR is never touched.
    for stale in /tmp/${name}.*; do
      [ -d "$stale" ] || continue
      if [ "$stale" = "$SANDBOX_TMP" ]; then continue; fi
      stale_pid="$(cat "$stale/.pid" 2>/dev/null || true)"
      [ -n "$stale_pid" ] || continue
      if ! kill -0 "$stale_pid" 2>/dev/null; then
        rm -rf "$stale" 2>/dev/null || true
      fi
    done
    printf '%s\n' "$$" > "$SANDBOX_TMP/.pid"

    # Pin pty access to the single tty we were launched on.
    MY_TTY="$(tty 2>/dev/null || true)"
    [ -e "$MY_TTY" ] || MY_TTY="/nonexistent-tty"

    GIT_COMMON_DIR="/nonexistent-git-common-dir"
    GIT_MAIN_TREE="/nonexistent-git-main-tree"
    if git_common="$(git -C "$PROJECT_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    && git_dir="$(git -C "$PROJECT_DIR" rev-parse --path-format=absolute --git-dir 2>/dev/null)" \
    && [ -n "$git_common" ] && [ "$git_common" != "$git_dir" ]; then
      GIT_COMMON_DIR="$git_common"
      main_tree="$(git -C "$PROJECT_DIR" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | head -n 1)"
      [ -n "$main_tree" ] && GIT_MAIN_TREE="$main_tree"
    fi

    SANDBOX_PROFILE="$(mktemp /tmp/${name}.XXXXXX.sb)"
    trap 'rm -f "$SANDBOX_PROFILE"; rm -rf "$SANDBOX_TMP"' EXIT

    cat > "$SANDBOX_PROFILE" <<SBPL
    ${sandboxProfile}
    SBPL

    for dir in "$PROJECT_DIR" "$CFG_DIR" "$GIT_COMMON_DIR" "$GIT_MAIN_TREE"; do
      case "$dir" in /nonexistent*) continue ;; esac
      while [ -n "$dir" ] && [ "$dir" != "/" ]; do
        escaped="$(printf '%s' "$dir" | sed 's/[\\"]/\\&/g')"
        printf '(allow file-read-metadata (literal "%s"))\n' "$escaped" >> "$SANDBOX_PROFILE"
        dir="$(dirname "$dir")"
      done
    done

    # AGENT_FLAKE_DIR outside the project tree: grant traversal metadata on
    # its ancestors and full read of the dir itself so `nix print-dev-env` can
    # reach flake.nix/flake.lock and the git store before deny-default kicks in.
    if [ -n "$AGENT_FLAKE_DIR" ]; then
      dir="$AGENT_FLAKE_DIR"
      while [ -n "$dir" ] && [ "$dir" != "/" ]; do
        escaped="$(printf '%s' "$dir" | sed 's/[\\"]/\\&/g')"
        printf '(allow file-read-metadata (literal "%s"))\n' "$escaped" >> "$SANDBOX_PROFILE"
        dir="$(dirname "$dir")"
      done
      escaped="$(printf '%s' "$AGENT_FLAKE_DIR" | sed 's/[\\"]/\\&/g')"
      printf '(allow file-read* (subpath "%s"))\n' "$escaped" >> "$SANDBOX_PROFILE"
    fi

    # Debug aid: SANDBOX_DUMP_PROFILE=<path> copies the fully-expanded profile
    # (base rules + this launch's appended ancestry rules) somewhere readable
    # from the host, so a failure can be reproduced outside the sandbox:
    #   SANDBOX_DUMP_PROFILE=/tmp/sb.sb pi-sandbox --version
    #   sandbox-exec -f /tmp/sb.sb /nix/store/...-some-tool/bin/some-tool
    # The dump is taken after every rule is appended, so it is exactly what
    # this launch would have entered with. Note that a profile can only ever
    # be RE-applied outside the sandbox — nesting sandbox-exec is denied
    # (sandbox_apply: EPERM), so this cannot be used to probe from inside.
    if [ -n "''${SANDBOX_DUMP_PROFILE:-}" ]; then
      cp "$SANDBOX_PROFILE" "$SANDBOX_DUMP_PROFILE"
      echo "${logName}: sandbox profile dumped to $SANDBOX_DUMP_PROFILE" >&2
    fi

    launch_step "[profile] project=$PROJECT_DIR sandbox_tmp=$SANDBOX_TMP"
    if [ "$GIT_COMMON_DIR" != "/nonexistent-git-common-dir" ]; then
      launch_step "[profile] linked git worktree: common=$GIT_COMMON_DIR main=$GIT_MAIN_TREE"
    fi
    launch_step "[profile] Seatbelt profile ready (deny-default): $SANDBOX_PROFILE"

    # Build the environment inside the wrapper so a pre-sandbox hook can append
    # values before we scrub and re-export for the sandboxed process.
    ENV_ARGS=(
      HOME="$HOME"
      USER="''${USER:-}"
      LOGNAME="''${LOGNAME:-''${USER:-}}"
      SHELL="''${SHELL:-/bin/bash}"
      PATH="${runtimePath}:/usr/bin:/bin:/usr/sbin:/sbin"
      TMPDIR="$SANDBOX_TMP"
      TERM="''${TERM:-xterm-256color}"
      COLORTERM="''${COLORTERM:-truecolor}"
      LANG="''${LANG:-en_US.UTF-8}"
      EDITOR="hx"
      ${lib.optionalString (configDirEnvVar != null) ''${configDirEnvVar}="$CFG_DIR"''}
      # The key material is on the host side of the gate. SSH_AUTH_SOCK points
      # at the GATE's ssh-agent socket: listing keys is free, a signature needs
      # an approved command (see pass-sandbox/gate/). SSH_AUTH_SOCK is in
      # protectedEnvNames above, so a flake dev shell cannot re-point it.
      SSH_AUTH_SOCK="$PASS_GATE_SSH_SOCK"
      PASS_GATE_CTL_SOCK="$PASS_GATE_CTL_SOCK"
      PASS_GATE_SSH_SOCK="$PASS_GATE_SSH_SOCK"
      PASS_SSH_AGENT_SOCK="$PASS_SSH_AGENT_SOCK"
      ${lib.optionalString (sandboxSshDir != null) ''SANDBOX_SSH_DIR="${sandboxSshDir}"''}
      ${lib.optionalString (sshWrapper != null) ''GIT_SSH_COMMAND="${sshWrapper}/bin/ssh"''}
      # Sandbox gpg: nothing. The sandbox has no keyring and no agent to talk
      # to — git signs and verifies through pass-sandbox-gpg, which is a gate
      # request. GNUPGHOME still points at the scope home so a stray `gpg`
      # fails on it rather than inventing a keyring of its own.
      GNUPGHOME="$PASS_AGENT_HOME"
      PASS_AGENT_HOME="$PASS_AGENT_HOME"
      PASS_AGENT_SOCK="$PASS_AGENT_SOCK"
      GIT_CONFIG_GLOBAL="$HOME/.sandbox/gitconfig"
      # Per-scope pass store: `pass` inside the sandbox resolves the scope's
      # visible store, so scoping is transparent to the agent (no flags).
      PASSWORD_STORE_DIR="$PASS_STORE"
      PASS_STORE="$PASS_STORE"
      PASS_SANDBOX_SCOPE_KEY="$PASS_SANDBOX_SCOPE_KEY"
      # The launch directory, so `pass-sandbox scope` can tell a blocked agent
      # the exact `--for DIR` argument to hand the user.
      PASS_SANDBOX_SCOPE_DIR="$PASS_SCOPE_DIR"
      # Marks the INNER env: pass-sandbox refuses scope-granting commands here.
      PASS_SANDBOX_INSIDE="1"
    )

    launch_step "[secrets] running host credential and scope hooks (pass/pinentry may prompt)"
    ${preSandboxHook}
    launch_step "[secrets] host credential and scope hooks finished"

    ${lib.optionalString loadFlakeDevEnv ''
    FLAKE_DIR=""
    if [ -n "$AGENT_FLAKE_DIR" ] && [ -f "$AGENT_FLAKE_DIR/flake.nix" ]; then
      FLAKE_DIR="$AGENT_FLAKE_DIR"
    fi
    if [ -z "$FLAKE_DIR" ]; then
      search_dir="$PROJECT_DIR"
      while true; do
        if [ -f "$search_dir/flake.nix" ]; then
          FLAKE_DIR="$search_dir"
          break
        fi
        [ "$search_dir" = "$HOME" ] && break
        [ "$search_dir" = "/" ] && break
        parent="$(dirname "$search_dir")"
        [ "$parent" = "$search_dir" ] && break
        search_dir="$parent"
      done
    fi

    if [ -n "$FLAKE_DIR" ]; then
      launch_step "[flake] using flake dir: $FLAKE_DIR"
      FLAKE_ENV_FILE="$(mktemp "$SANDBOX_TMP/flake-env.XXXXXX")"
      ${flakeEnv}/bin/agent-flake-env load --config-dir "$CFG_DIR" \
        --flake-dir "$FLAKE_DIR" --log-name "${logName}" > "$FLAKE_ENV_FILE"
      FLAKE_EXTRA_ARGS=()
      FLAKE_PATH=""
      while IFS= read -r -d ''' entry; do
        varname="''${entry%%=*}"
        varvalue="''${entry#*=}"
        case "$varname" in
          ${protectedEnvNames}) ;;
          PATH) FLAKE_PATH="$varvalue" ;;
          *) FLAKE_EXTRA_ARGS+=("$varname=$varvalue") ;;
        esac
      done < "$FLAKE_ENV_FILE"
      rm -f "$FLAKE_ENV_FILE"
      if [ -n "$FLAKE_PATH" ]; then
        FLAKE_EXTRA_ARGS+=("PATH=${priorityPath}:$FLAKE_PATH:${runtimePath}:/usr/bin:/bin:/usr/sbin:/sbin")
      fi
      ENV_ARGS+=("''${FLAKE_EXTRA_ARGS[@]}")
      launch_step "[flake] cached devShell environment merged into launch env"
    else
      launch_step "[flake] no flake.nix found walking up from $PROJECT_DIR; skipping devShell"
    fi
    ''}

    # Collect prefixed host env vars so API keys and agent-specific config
    # (e.g. KIMI_API_KEY) reach the sandboxed process.
    DYNAMIC_ENV_ARGS=()
    ${lib.optionalString (dynamicEnvPrefixes != [ ]) ''
    while IFS='=' read -r name value; do
      DYNAMIC_ENV_ARGS+=("$name=$value")
    done < <(${dynamicPrefixGrep} || true)
    ''}
    ENV_ARGS+=("''${DYNAMIC_ENV_ARGS[@]}")

    # extraEnvVars are appended last so explicit static settings override
    # dynamic host values.
    ${lib.concatStringsSep "\n    " (lib.mapAttrsToList (n: v: ''ENV_ARGS+=("${n}=${v}")'') extraEnvVars)}

    # Not `exec`: the shell must outlive the sandboxed process for the EXIT trap
    # above to remove SANDBOX_TMP and the profile — exec discards the trap, which
    # leaked ~15 MB per launch. Foreground child, never `cmd &`: with job control
    # off, an async command gets stdin from /dev/null and SIGINT/SIGQUIT ignored,
    # which kills an interactive TUI. The signal traps keep the EXIT trap
    # reachable when a signal, rather than a normal exit, ends the session.
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    launch_step "[env] environment assembled (''${#ENV_ARGS[@]} entries); entering sandbox-exec"
    status=0
    /usr/bin/sandbox-exec -f "$SANDBOX_PROFILE" \
      /usr/bin/env -i "''${ENV_ARGS[@]}" \
      ${binary} ${lib.escapeShellArgs extraArgs} "$@" || status=$?
    launch_step "[exit] sandboxed process exited with status $status"
    exit "$status"
  '';
}
