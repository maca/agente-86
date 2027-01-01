# Darwin Pi Coding Agent: sandboxed Pi (macOS Seatbelt) + shared on-demand
# Chrome via chrome-ctl (browser/chrome-ctl.nix) and the chrome-devtools
# MCP shim (browser/chrome-devtools-mcp.nix).
#
# Returns { pi-sandbox, pi-bare, pi-extensions, homeManagerModule, pane-status }.
#
# Chrome is NOT auto-launched: the agent runs `chrome-ctl start` on demand and
# `stop` when done (see skills/chrome-headless); idle reap + the EXIT trap
# (last agent out) are the backstops.
#
# Network: SBPL can't domain-allowlist, so egress is all-or-nothing — allowed
# (model APIs, loopback CDP). Containment is filesystem: deny-default outside
# the project dir, ~/nix/pi/agent, the nix store, and minimal runtime paths.
{ lib, nodejs, openssh, pkgs, gh
, writeShellApplication, writeText
, coreutils, gnugrep, gnused, gawk, findutils, gnutar, gzip, unzip, gnumake, python3, git, ripgrep, jq
, pi-coding-agent   # from nixpkgs-unstable — pass explicitly via callPackage override
, claude-code       # from nixpkgs-unstable — plain `claude` binary for pi-fabric runner:"claude"
, pass, gnupg, jira-cli-go, helix, nix, cacert, ffmpeg
, cdp-mcp              # from browser/chrome-devtools-mcp.nix
, cdp-mcp-sock         # from browser/chrome-devtools-mcp.nix — unix-socket MCP shim
, chrome-ctl           # from browser/chrome-ctl.nix — on-demand Chrome lifecycle
, agent-browser        # from browser/agent-browser.nix — CDP CLI (shim pins --cdp to chrome-ctl)
, calendar ? { sandbox = { packages = [ ]; rules = [ ]; }; }
, powerdraw ? null     # AppleSmartBattery power telemetry
, keepawake ? null     # sleep-prevention CLI (host-side tool)
, graft ? null         # tree-sitter symbol graph CLI + `graft mcp` server
, pass-shim            # from pass-sandbox/pass-sandbox.nix — `pass` resolves to pass-sandbox
, tmux                 # the HOST-side client for the split-pane editor and window label
, rexApp               # the HOST-side Rex client for the same ctrl-g split
, sandboxSshDir
, configDir ? "$HOME/.pi/agent"
, configDirRel ? ".pi/agent"
, workspaceDir ? null
, skillsDir ? null
, modelsConfig ? { }
, ambientTheme ? null
, jira ? null
, gherkinQa ? null
, gherkinSkill ? null
}:

let
  sbpl = import ../sandbox/sbpl.nix { inherit lib; };

  # Pre-built, audited extensions — pulled from npm with pinned integrity
  # and fully-resolved dependency tree in the nix store (see harness/pi-extensions.nix).
  pi-extensions = import ./pi-extensions.nix { inherit pkgs; };

  productSkills = pkgs.callPackage ../skills { inherit gherkinSkill; };
  productExtensionFiles = import ../pi/product-extensions.nix { inherit lib gherkinQa; };

  # Dedicated gpg keyring + pass store for sandboxed agents (pass-sandbox.nix).
  # A host-side gpg-agent + pinentry-mac prompt gates every secret access
  # behind the user's passphrase; the sandbox never sees the key or the
  # passphrase, and the private-key dir is denied outright.
  sandboxPass = import ../pass-sandbox/pass-sandbox.nix { inherit lib pkgs writeShellApplication writeText pass gnupg coreutils gawk openssh gh; };

  # `jira` inside the sandboxes: resolve the token at CALL time from the scope
  # store (one pinentry per call, like `pass show`), and generate the CLI
  # config into $SANDBOX_TMP on first use. Nothing is injected at launch.
  jira-shim = if jira == null then null else writeShellApplication {
    name = "jira";
    runtimeInputs = [ sandboxPass.pass-sandbox ];
    text = ''
      # No `[ -f "$PASSWORD_STORE_DIR/…" ]` guard: the scope store is sealed to
      # the sandbox, so a stat on it answers "no" whatever the truth is — that
      # guard read as "not granted" and the token was silently never fetched.
      # `show` decides instead, and fails cleanly (no dialog) when the entry is
      # not granted to this directory.
      if [ -z "''${JIRA_API_TOKEN:-}" ]; then
        # Names this invocation in the pinentry dialog and the audit log.
        PINENTRY_USER_DATA="''${PINENTRY_USER_DATA:+''${PINENTRY_USER_DATA} | }jira $*"
        export PINENTRY_USER_DATA
        JIRA_API_TOKEN="$(${sandboxPass.pass-sandbox}/bin/pass-sandbox show ${jira.entry} 2>/dev/null | head -n 1 || true)"
        export JIRA_API_TOKEN
      fi
      export JIRA_CONFIG_FILE="''${JIRA_CONFIG_FILE:-$SANDBOX_TMP/jira-config.yml}"
      if [ ! -f "$JIRA_CONFIG_FILE" ]; then
        ${jira-cli-go}/bin/jira init \
          --installation cloud \
          --server ${jira.server} \
          --login ${lib.escapeShellArg jira.email} \
          --project ${lib.escapeShellArg jira.project} \
          --board ${lib.escapeShellArg jira.board} \
          -c "$JIRA_CONFIG_FILE" \
          --force >/dev/null 2>&1 || true
      fi
      exec ${jira-cli-go}/bin/jira "$@"
    '';
  };

  # The split-pane editor and the window-label reporter, shared with Linux
  # (harness/pi-panes.nix owns the scripts and the protocol; what is macOS
  # here is where a sandboxed pi's editor file lands).
  paneTools = import ./pi-panes.nix {
    inherit writeShellApplication coreutils helix tmux jq;
    rex = rexApp;
    promptPattern = "/private/tmp/pi-sandbox-inner.*/pi-editor-*/prompt.md";
  };
  inherit (paneTools) pi-pane-edit pane-watcher pane-watcher-rex pane-status;

  # Shared chrome-ctl root/socket/rules (one daemon for all agent types).
  chrome = import ../browser/chrome-agent-common.nix { inherit lib; };

  # MCP server registry written to $PI_CODING_AGENT_DIR/mcp.json at launch
  # (the `mcpServers` shape shared by MCP clients: command/args or url). Pi's
  # built-in MCP extension reads this file directly and registers each server's
  # tools. Server env is NOT set in an "env" block here — that would be literal
  # text with no shell expansion; the sandbox-wide vars in extraEnvVars below
  # are inherited by any server spawned from this shell.
  piMcpConfig = writeText "pi-mcp.json" (builtins.toJSON {
    mcpServers = {
      chrome-devtools = {
        command = "${cdp-mcp-sock}/bin/cdp-mcp-sock";
        args = builtins.fromJSON chrome.chromeMcpArgsJson;
      };
    } // lib.optionalAttrs (graft != null) {
      # Graft's symbol graph. The server resolves the repository itself —
      # `graft mcp [dir]` defaults to the nearest ancestor holding a graft/
      # index — so the cwd pi was started in is the right one and no per-project
      # config is needed; in a repo with no graph the tools report nothing
      # (build one with `graft build`).
      #
      # exposure = "direct" declares the six tools in the model's tool list
      # instead of leaving them at the built-in MCP default ("codemode", where
      # they are only callable from codemode scripts). Other values:
      # codemode | codemode-deferred | deferred | hidden. All six schemas total
      # ~3.5 KB (~880 tokens) of standing context — worth it here: behind
      # codemode a session has to spend a discovery step before it can use them,
      # and a tool that needs discovering does not get used.
      graft = {
        command = "${graft}/bin/graft";
        args = [ "mcp" ];
        exposure = "direct";
      };
    };
  });

  nodeCaBundle = "${cacert}/etc/ssl/certs/ca-bundle.crt";

  piModelsConfig = writeText "pi-models.json" (builtins.toJSON modelsConfig);

  makeSeatbeltSandbox = import ../sandbox/seatbelt-sandbox.nix {
    inherit lib writeShellApplication coreutils gnugrep gnused gawk findutils gnutar gzip unzip gnumake python3 git ripgrep jq nix;
  };

  # ── Inner sandbox: pure Seatbelt wrapper around Pi ───────────────────────
  # Chrome management lives in the outer pi-sandbox wrapper so the EXIT
  # trap survives the exec sandbox-exec that terminates this script.
  # Unlike claude-sandbox, no entry wrapper is needed: Pi auto-discovers
  # MCP servers from "$PI_CODING_AGENT_DIR/mcp.json" (no CLI flag).
  pi-sandbox-inner = makeSeatbeltSandbox {
    name = "pi-sandbox-inner";
    package = pi-coding-agent;
    inherit configDir;
    configDirEnvVar = "PI_CODING_AGENT_DIR";
    # NOTE: the sandbox PATH is exactly these runtimeInputs plus the standard
    # /usr/bin:/bin:/usr/sbin:/sbin — home-manager packages (which land in
    # /etc/profiles/per-user/<user>/bin) are NOT on it. Any host tool an
    # extension execs must be listed here, not merely installed via
    # home.packages; powerdraw is here for the power-hud extension.
    priorityInputs = [ pass-shim sandboxPass.gh-shim sandboxPass.pass-sandbox sandboxPass.gate sandboxPass.git-shim ];
    runtimeInputs = [ cdp-mcp nodejs pass-shim gnupg chrome-ctl agent-browser claude-code sandboxPass.gh-shim gh sandboxPass.pass-sandbox sandboxPass.gate sandboxPass.git-shim ffmpeg pi-pane-edit ]
      ++ lib.optionals (jira != null) [ jira-cli-go jira-shim ]
      ++ lib.optionals (powerdraw != null) [ powerdraw ]
      ++ lib.optionals (keepawake != null) [ keepawake ]
      ++ lib.optionals (graft != null) [ graft ]
      ++ calendar.sandbox.packages;
    # ssh is a gate request: the harness's gate-aware shim, not the module's
    # config-reading wrapper (see sshWrapper in seatbelt-sandbox.nix).
    sshShim = sandboxPass.ssh-shim;
    # Forward host ANTHROPIC_* env vars (API key / auth token) into the sandbox,
    # so pi-claude-bridge can authenticate Claude Code via an API key as an
    # alternative to the pass-stored OAuth token injected in preSandboxHook.
    # PI_PANE_RDV is the rendezvous dir the outer wrapper makes for the
    # split-pane editor: the dodge needs the path to it, and nothing else.
    # (TMUX/TMUX_PANE stay host-side — only the watcher uses those.)
    # PI_RC_* overrides /rc's endpoint and token (pi-remote-control-patch.mjs).
    # OSC7577_TOKEN lets pi register its resume command with Rex; pi consumes
    # and unsets it before starting extensions or other child processes.
    dynamicEnvPrefixes = [ "ANTHROPIC" "PI_PANE_RDV" "PI_RC_" "OSC7577_TOKEN" "PI_TIMING=" ];
    inherit helix;
    loadFlakeDevEnv = true;
    inherit sandboxSshDir openssh;
    jiraShim = jira-shim;
    extraSandboxRules = with sbpl; [
      (allow [ "file-read*" ] (
        [
          (subpath "$HOME/Desktop")
          (subpath "$HOME/Downloads")
          (subpath "$HOME/Library/Application Support/rex/uploads")
        ]
        ++ lib.optionals (workspaceDir != null) [ (subpath workspaceDir) ]
      ))
      # Version-controlled pi config (global config dir) — allow editing.
      (allow [ "file-read*" "file-write*" ] [
        (subpath configDir)
      ])
      # Shared skills source of truth — allow editing.
    ] ++ lib.optionals (skillsDir != null) [
      (allow [ "file-read*" "file-write*" ] [
        (subpath skillsDir)
      ])
    ] ++ [
      # Claude Code via pi-claude-bridge: the Agent SDK spawns a native
      # `claude` binary out of the extension tree, and CC persists its
      # sessions/credentials under $CLAUDE_CONFIG_DIR. `process-exec` is not
      # implied by `file-read*`, so grant the config dir explicitly.
      (allow [ "process-exec" ] [
        (subpath configDir)
      ])
      # Shared Claude Code config dir (same one claude-sandbox uses) so a
      # single Claude login / OAuth token covers both harnesses.
      (allow [ "file-read*" "file-write*" ] [
        (subpath "$HOME/.sandbox/claude")
      ])
      # pi-intercom broker socket (deny-default blocks unix-socket outbound).
      (allow [ "network-outbound" ] [
        (remoteUnixSocketAt "${configDir}/intercom/broker.sock")
      ])
      # pi-webchat daemon socket (deny-default blocks unix-socket outbound); a
      # fixed path under $HOME, not /tmp, so no sandbox can squat it.
      (allow [ "network-outbound" ] [
        (remoteUnixSocketAt "$HOME/.local/state/pi-webchat/agent.sock")
      ])
      # agent-browser (pi-agent-browser-native): state dir (cookies/sessions).
      (allow [ "file-read*" "file-write*" ] [
        (subpath "$HOME/.agent-browser")
      ])
      (allow [ "network-outbound" ] [
        (remoteUnixSocketPrefix "/private/tmp/piab/")
      ])
      # oMLX (local MLX inference server, :60000). Everything the agent needs
      # to tune it lives under ~/.omlx: settings.json (global + per-model
      # settings, incl. expert-offload residency and ctx), logs/server.log,
      # models/, and the SSD caches (paged KV, PLE/n-gram). Read+write so
      # settings can be inspected and changed and logs read when debugging.
      # NOTE: ~/.omlx/models/** is model WEIGHTS — treat as data, never edit;
      # the grant is deliberately whole-tree because per-model configs live
      # inside the model dirs.
      (allow [ "file-read*" "file-write*" ] [
        (subpath "$HOME/.omlx")
      ])
      # realpath() lstats every path component, so $HOME itself needs metadata
      # access for tools that resolve ~/.omlx/... (same reason as the block
      # above). Metadata only — no listing, no content.
      (allow [ "file-read-metadata" ] [
        (literal "$HOME")
      ])
      # ── Local compute: Metal (MLX training) and Postgres (evaluation) ────
      # GPU user clients — Metal reaches the accelerator through the AGX*,
      # IOGPU* and legacy IOAccel* families, and needs IOSurface for its
      # buffer backing. `-regex` is the only prefix form the syntax offers,
      # so each family is its own pattern rather than plain `(allow
      # iokit-open)`. This is device access, not file access, and it is the
      # floor for talking to the GPU (IOAccelerator is a registry class
      # whose user clients are the IOAccel* ones).
      (allow [ "iokit-open" ] [
        (iokitUserClientClassRegex "^AGX")
        (iokitUserClientClassRegex "^IOGPU")
        (iokitUserClientClassRegex "^IOAccel")
        (iokitUserClientClass "IOSurfaceRootUserClient")
      ])
      # Metal compiles kernels in an XPC service, so whatever the prebuilt
      # metallib does not already contain is compiled there on first use.
      (allow [ "mach-lookup" ] [
        (globalName "com.apple.MTLCompilerService")
        (globalNamePrefix "com.apple.Metal")
      ])
      # SysV shared memory and semaphores: Postgres allocates one segment for
      # its main shared memory and a semaphore set for the shmem locks, then
      # attaches to both (shmget/shmat, semget/semctl/semop) before it does
      # anything else. POSIX shm — Metal buffers, Postgres DSM — is already in
      # the base profile, minus the unlink below.
      (allow [ "ipc-sysv-shm" "ipc-sysv-sem" ] [])
      # Postgres' DSM control segment is created and unlinked immediately
      # (shm_open + shm_unlink), so it lives only while mapped.
      (allow [ "ipc-posix-shm-write-unlink" ] [])
      # Project-local IPC: the Postgres socket directory and PostgREST's
      # .run/postgrest.sock are unix sockets inside $PROJECT_DIR, which the
      # base profile's blanket unix-socket deny cuts off.
      (allow [ "network-outbound" ] [
        (remoteUnixSocketPrefix "$PROJECT_DIR")
      ])
    ] ++ calendar.sandbox.rules ++ chrome.chromeSocketRules ++ sandboxPass.rules;
    # Per-scope pass store: defines $PASS_STORE etc. before the profile is
    # written, so the pass rules above expand to THIS directory's store.
    scopeEnv = sandboxPass.scopeEnv;
    extraEnvVars = {
      # Ctrl-g and anything else that wants an editor. Set here, not in
      # settings.json: it has to ship in the same rebuild as the scripts.
      EDITOR = "pi-pane-edit";
      # Pin agent-browser's daemon socket under one fixed dir so the seatbelt
      # path-prefix rule covers every dynamic session name (piab-r2-<hash>,
      # piab-script-<uuid>). Keep it OUTSIDE ~/.agent-browser: the extension
      # blocks any file-operand env var whose path contains ".agent-browser"
      # (it could carry authenticated cookies/storage).
      PI_AGENT_BROWSER_SOCKET_DIR = "/private/tmp/piab";
      AGENT_BROWSER_SOCKET_DIR = "/private/tmp/piab";
      NODE_EXTRA_CA_CERTS = nodeCaBundle;
      SSL_CERT_FILE = nodeCaBundle;
      npm_config_cache = "$CFG_DIR/npm-cache";
      # Claude Code (spawned by pi-claude-bridge) defaults to ~/.claude, which
      # the deny-default profile blocks. Point it at the shared sandbox config
      # dir instead, mirroring claude-sandbox (claude-code-darwin.nix).
      CLAUDE_CONFIG_DIR = "$HOME/.sandbox/claude";
      # pi-claude-bridge debug: per-query usage (in/cacheRead/cacheWrite),
      # syncResult rebuild lines, and per-query CC CLI logs. DEBUG_PATH must
      # live under a sandbox-writable dir — the extension's default ~/.pi/agent
      # is outside the deny-default profile. pi/agent/.gitignore covers *.log.
      CLAUDE_BRIDGE_DEBUG     = "1";
      CLAUDE_BRIDGE_DEBUG_PATH = "$CFG_DIR/claude-bridge.log";
    } // lib.optionalAttrs (jira != null) { JIRA_LOGIN_EMAIL = jira.email; }
      // chrome.chromeEnvVars;
    preSandboxHook = ''
      if [ "''${PI_TIMING:-}" = "1" ]; then
        launch_step "[pi] PI_TIMING=1 forwarded; Pi startup timings print before the UI starts"
      fi

      # Provider credentials are managed by Pi itself under $CFG_DIR.

      # Claude Code (spawned by pi-claude-bridge) keeps its own login, which
      # the seatbelt profile cannot read from the macOS Keychain. Host side,
      # pass-sandbox reads the vault, so no per-directory unlock is needed.
      CLAUDE_CODE_OAUTH_TOKEN="$(${sandboxPass.pass-sandbox}/bin/pass-sandbox show claude/oauth-token 2>/dev/null || true)"
      if [ -n "$CLAUDE_CODE_OAUTH_TOKEN" ]; then
        ENV_ARGS+=("CLAUDE_CODE_OAUTH_TOKEN=$CLAUDE_CODE_OAUTH_TOKEN")
      else
        launch_step "[secrets] claude/oauth-token not read from the pass-sandbox vault; Claude Code may need a login"
      fi

      # jira: nothing injected at launch — the in-sandbox `jira` shim
      # resolves the token at call time and generates its config on first use.
      rm -f "$CFG_DIR/jira-config.yml"   # legacy token-bearing config cleanup
    '' + sandboxPass.launchEnsureHook;
    logName = "pi-sandbox";
  };

  # ── Outer wrapper: Chrome daemon + instance tracking ──────────────────────
  # Ensures the chrome-ctl daemon runs (Chrome itself starts on demand via
  # `chrome-ctl start`), writes mcp.json, tracks live agents in agents/; the
  # EXIT trap stops all Chrome instances once none remain (stale entries are
  # pruned via kill -0).

  # Ambient theme policy for the wrappers below: every interactive run starts
  # in the terminal's light/dark pair, so a pick in pi's /settings can pin at
  # most the current session and the next launch follows the laptop again. The
  # same pair sits in settings.json as the fallback for a launch that bypasses
  # these wrappers.
  themeArgs = if ambientTheme != null then ''--use-theme "${ambientTheme}"'' else "";

  pi-sandbox = writeShellApplication {
    name = "pi-sandbox";
    runtimeInputs = [ chrome-ctl coreutils pane-watcher pane-status ];
    text = ''
      launch_step() {
        printf 'pi-sandbox: [outer] %s\n' "$*" >&2
      }

      CHROME_ROOT="${chrome.chromeRoot}"
      export CHROME_ROOT
      CHROME_SOCKET="${chrome.chromeSocket}"
      export CHROME_SOCKET
      CHROME_IDLE_TIMEOUT="${chrome.chromeIdleTimeout}"
      export CHROME_IDLE_TIMEOUT
      AGENTS_DIR="$CHROME_ROOT/agents"
      mkdir -p "$AGENTS_DIR"
      chrome_ensure_pid=""

      # Spawn the chrome-ctl daemon (host side) if needed. Non-fatal: pi still
      # starts; `chrome-ctl start` surfaces the error if the browser is needed.
      launch_step "[chrome] ensuring chrome-ctl daemon in background"
      chrome-ctl ensure &
      chrome_ensure_pid=$!

      # MCP server registry (see piMcpConfig above). Written as a real file,
      # not a store symlink, so it stays writable for whatever reads it.
      # cdp-mcp-sock connects lazily, so this is valid before any Chrome
      # instance exists.
      mkdir -p "${configDir}"
      install -m 644 ${piMcpConfig} "${configDir}/mcp.json"
      launch_step "[mcp] wrote ${configDir}/mcp.json"

      # Register this instance; EXIT trap stops Chrome when none remain.
      AGENT_FILE="$(mktemp "$AGENTS_DIR/XXXXXX")"
      echo $$ > "$AGENT_FILE"
      launch_step "[agent] registered wrapper pid $$"
      cleanup() {
        rm -f "$AGENT_FILE"
        remaining=0
        for f in "$AGENTS_DIR"/*; do
          [ -f "$f" ] || continue
          p=$(cat "$f" 2>/dev/null) || continue
          [ -n "$p" ] || { rm -f "$f"; continue; }
          if kill -0 "$p" 2>/dev/null; then
            remaining=$((remaining + 1))
          else
            rm -f "$f"
          fi
        done
        if [ "$remaining" -eq 0 ]; then
          [ -z "$chrome_ensure_pid" ] || wait "$chrome_ensure_pid" 2>/dev/null || true
          chrome-ctl stop all >/dev/null 2>&1 || {
            # Daemon unreachable — sweep pid files directly.
            for pf in "$CHROME_ROOT"/instances/*/chrome.pid "$CHROME_ROOT"/profiles/*/chrome.pid; do
              [ -f "$pf" ] && kill "$(cat "$pf" 2>/dev/null)" 2>/dev/null
            done
          }
          echo "pi-sandbox: Chrome stopped (no active agents)" >&2
        fi
      }
      trap 'cleanup; stop_status' EXIT

      # The window label's watcher (pane-status) clears its options when TERMed.
      status_pid=""
      stop_status() {
        if [ -n "$status_pid" ]; then
          kill "$status_pid" 2>/dev/null || true
        fi
      }

      # Ambient theme: prepend the light/dark pair so pi always launches
      # following the terminal, regardless of what a previous /settings pick
      # wrote to settings.json. Subcommands must stay argv[0] — pi's dispatch
      # reads args[0] before flag parsing — so they pass through bare;
      # --use-theme there would become a stray positional. An explicit
      # --use-theme from the user comes later and wins (last one parsed).
      case "''${1:-}" in
        install|uninstall|remove|update|list|config|auth)
          launch_step "[handoff] subcommand $1; exec pi-sandbox-inner"
          exec ${pi-sandbox-inner}/bin/pi-sandbox-inner "$@" ;;
        *)
          # The watcher must be unsandboxed to reach tmux or Rex, so it is
          # forked here; pi runs below as a foreground child. Never `cmd &` for
          # pi: with job control off, an async command gets stdin from /dev/null
          # and SIGINT/SIGQUIT ignored, which kills an interactive TUI at its
          # first read.
          pane_host=""
          if [ -n "''${TMUX:-}" ] && [ -n "''${TMUX_PANE:-}" ]; then
            pane_host=tmux
          elif [ "''${TERM_PROGRAM:-}" = rex ] && [ -n "''${REX_BLOCK:-}" ]; then
            pane_host=rex
          fi
          if [ -n "$pane_host" ]; then
            # Guarded because this is under `set -e` on the path that must
            # always reach pi: degrade to the in-pane editor, never abort.
            if pane_rdv="$(mktemp -d /tmp/pi-pane.XXXXXX)" \
               && mkfifo "$pane_rdv/req" "$pane_rdv/ack" "$pane_rdv/status"; then
              PI_PANE_RDV="$pane_rdv"
              PI_PANE_CWD="$PWD"
              # Lives as long as pi (this shell waits for it): what the watcher
              # polls to know it should reap itself and its rendezvous dir.
              PI_PANE_PID=$$
              export PI_PANE_RDV PI_PANE_CWD PI_PANE_PID
              if [ "$pane_host" = tmux ]; then
                ${pane-watcher}/bin/pane-watcher >"$pane_rdv/log" 2>&1 &
                ${pane-status}/bin/pane-status >/dev/null 2>&1 &
                status_pid=$!
              else
                ${pane-watcher-rex}/bin/pane-watcher-rex >"$pane_rdv/log" 2>&1 &
              fi
              launch_step "[panes] started $pane_host watchers (rdv=$pane_rdv)"
            else
              echo "pi-sandbox: warning: split-pane editor and window label unavailable" >&2
              if [ -n "''${pane_rdv:-}" ]; then
                rm -rf "$pane_rdv"
              fi
            fi
          else
            launch_step "[panes] no tmux/Rex host pane; skipping host watchers"
          fi

          # Not `exec`: the shell outlives the session so the EXIT trap above can
          # stop Chrome. The signal traps make that trap reachable when a signal,
          # rather than a normal exit, ends the session.
          trap 'exit 129' HUP
          trap 'exit 130' INT
          trap 'exit 143' TERM
          launch_step "[handoff] starting pi-sandbox-inner (theme: ${if ambientTheme != null then ambientTheme else "default"})"
          status=0
          ${pi-sandbox-inner}/bin/pi-sandbox-inner ${themeArgs} "$@" || status=$?
          launch_step "[cleanup] inner exited with status $status; running outer cleanup"
          exit "$status" ;;
      esac
    '';
  };

  pi-bare = writeShellApplication {
    name = "pi-bare";
    runtimeInputs = [ pi-coding-agent ];
    text = ''
      export PI_CODING_AGENT_DIR="${configDir}"
      # Keep pi-bare's claude-bridge debug behavior identical to pi-sandbox's
      # (see extraEnvVars above). Un-sandboxed, the host dir is writable.
      export CLAUDE_BRIDGE_DEBUG=1
      export CLAUDE_BRIDGE_DEBUG_PATH="${configDir}/claude-bridge.log"
      # See ambientTheme above: same pair, same subcommand guard.
      case "''${1:-}" in
        install|uninstall|remove|update|list|config|auth)
          exec pi "$@" ;;
        *)
          exec pi ${themeArgs} "$@" ;;
      esac
    '';
  };

  # OSC 7577 reports argv, not the zsh alias: a terminal restart needs `pi`
  # to resolve to the sandbox in a non-interactive environment too.
  piCommand = pkgs.runCommand "pi-sandbox-command" { } ''
    mkdir -p $out/bin
    ln -s ${pi-sandbox}/bin/pi-sandbox $out/bin/pi
  '';

  # ── home-manager module — Darwin Pi Coding Agent user config ─────────────
  # Imported directly in flake.nix alongside darwin.nix; captures pi-coding-agent
  # and pi-sandbox from this file's scope so no extra extraSpecialArgs needed.
  homeManagerModule = { config, ... }: {
    # Install the deny-default sandbox wrapper plus the bare (unsandboxed)
    # `pi-bare` binary. The raw `pi` binary is deliberately NOT on PATH:
    # both entry points share the same config dir, and the zsh alias
    # `pi` → `pi-sandbox` covers interactive shells.
    home.packages = [ piCommand pi-sandbox pi-bare ];

    home.file =
      {
        "${configDirRel}/models.json".source = piModelsConfig;
        "${configDirRel}/AGENTS.md".source = ../pi/AGENTS.md;
      }
      // productSkills.skillFiles "${configDirRel}/skills"
      // productExtensionFiles "${configDirRel}/extensions";
    # Live exceptions (NOT nix-managed): settings.json is a real tracked file
    # (editable without a rebuild), personal extensions/ live in the repo.

    # Pre-built extension tree: seed it into a writable directory once.
    # Using `home.file` would symlink `npm/` to the nix store (read-only),
    # which makes pi's `ensureNpmProject` fail with EPERM when it tries to
    # write `.gitignore`. Copying only when the directory is absent leaves pi
    # free to manage `npm/` while still skipping the initial install for the
    # audited packages.
    home.activation.piNpmExtensions = config.lib.dag.entryAfter [ "writeBoundary" ] ''
      $DRY_RUN_CMD mkdir -p "${configDir}"
      if [ ! -e "${configDir}/npm" ]; then
        $DRY_RUN_CMD cp -rL ${pi-extensions.pi-extensions-npm} "${configDir}/npm"
        $DRY_RUN_CMD chmod -R u+w "${configDir}/npm"
      fi
      # pi owns npm/ after the seed, so the patched file is restored here;
      # settings.json pins the version it was written for.
      prc="${configDir}/npm/node_modules/@mipsel64/pi-remote-control/extensions"
      if [ -d "$prc" ]; then
        $DRY_RUN_CMD cp -f ${pi-extensions.pi-extensions-npm}/node_modules/@mipsel64/pi-remote-control/extensions/remote-control.ts "$prc/"
      fi
    '';
  };
in {
  inherit pi-sandbox pi-bare pi-extensions homeManagerModule;
  # For the window label check (home/programs/tests/tmux-status.nix).
  inherit pane-status;
}
