# Darwin Claude Code: sandboxed Claude (macOS Seatbelt) + shared on-demand
# Chrome via chrome-ctl + the cdp-mcp-sock shim; skills staged by
# skills/default.nix.
#
# Returns { claude-sandbox, homeManagerModule }.
#
# Chrome is NOT auto-launched: the agent runs `chrome-ctl start` on demand and
# `stop` when done; idle reap + the EXIT trap (last agent out) are backstops.
#
# Linux sandbox lives in harness/home.nix (bubblewrap).
#
# Network: SBPL can't domain-allowlist, so egress is all-or-nothing — allowed
# (Anthropic API, loopback CDP). Containment is filesystem: deny-default
# outside the project dir, ~/.sandbox/claude, the nix store, runtime paths.
{ lib, nodejs, openssh
, writeShellApplication, writeText
, coreutils, gnugrep, gnused, gawk, findutils, gnutar, gzip, unzip, gnumake, python3, git, ripgrep, jq
, claude-code   # from nixpkgs-unstable — pass explicitly via callPackage override
, pass, gnupg, jira-cli-go, helix, nix, gh
, cdp-mcp                        # from browser/chrome-devtools-mcp.nix
, cdp-mcp-sock                   # from browser/chrome-devtools-mcp.nix — unix-socket MCP shim
, chrome-ctl                     # from browser/chrome-ctl.nix — on-demand Chrome lifecycle
, skillFiles                     # from skills/default.nix
, calendar ? { sandbox = { packages = [ ]; rules = [ ]; }; }
, graft ? null
, pass-shim                      # from pass-sandbox/pass-sandbox.nix — `pass` resolves to pass-sandbox
, sandboxSshDir
, pkgs                             # for the pass-sandbox gate build
, jira ? null
, workspaceDir ? null
, skillsDir ? null
}:

let
  sbpl = import ../sandbox/sbpl.nix { inherit lib; };

  # Shared chrome-ctl root/socket/rules (one daemon for all agent types).
  chrome = import ../browser/chrome-agent-common.nix { inherit lib; };

  # Dedicated gpg keyring + pass store for sandboxed agents (pass-sandbox.nix).
  # Host-side gpg-agent + pinentry-mac gate every secret access behind the
  # user's passphrase; the sandbox never sees the key or the passphrase.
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

  # Small entrypoint wrapper so the --mcp-config flag expands $HOME at runtime
  # without tripping shellcheck inside seatbelt-sandbox.nix's generated script.
  claude-sandbox-entry = writeShellApplication {
    name = "claude-sandbox-entry";
    runtimeInputs = [ claude-code ];
    text = ''
      exec ${claude-code}/bin/claude --mcp-config="$HOME/.sandbox/claude/mcp.json" "$@"
    '';
  };

  makeSeatbeltSandbox = import ../sandbox/seatbelt-sandbox.nix {
    inherit lib writeShellApplication coreutils gnugrep gnused gawk findutils gnutar gzip unzip gnumake python3 git ripgrep jq nix;
  };

  # ── Inner sandbox: pure Seatbelt wrapper around Claude Code ──────────────
  # Chrome management lives in the outer claude-sandbox wrapper so the EXIT
  # trap survives the exec sandbox-exec that terminates this script.
  # Only the OAuth token fetch stays here — it needs ENV_ARGS access.
  claude-sandbox-inner = makeSeatbeltSandbox {
    name = "claude-sandbox-inner";
    package = claude-sandbox-entry;
    binary = "${claude-sandbox-entry}/bin/claude-sandbox-entry";
    configDir = "$HOME/.sandbox/claude";
    configDirEnvVar = "CLAUDE_CONFIG_DIR";
    runtimeInputs = [ cdp-mcp nodejs pass-shim gnupg chrome-ctl sandboxPass.gh-shim gh sandboxPass.pass-sandbox sandboxPass.gate sandboxPass.git-shim ]
      ++ lib.optionals (jira != null) [ jira-cli-go jira-shim ]
      ++ lib.optionals (graft != null) [ graft ]
      ++ calendar.sandbox.packages;
    # ssh is a gate request: the harness's gate-aware shim, not the module's
    # config-reading wrapper (see sshWrapper in seatbelt-sandbox.nix).
    sshShim = sandboxPass.ssh-shim;
    inherit helix;
    loadFlakeDevEnv = true;
    inherit sandboxSshDir openssh;
    jiraShim = jira-shim;
    extraSandboxRules = with sbpl; [
      (allow [ "file-read*" ] (
        [
          (subpath "$HOME/Desktop")
          (subpath "$HOME/Downloads")
        ]
        ++ lib.optionals (workspaceDir != null) [ (subpath workspaceDir) ]
      ))
    ] ++ lib.optionals (skillsDir != null) [
      # Shared skills source of truth — allow editing.
      (allow [ "file-read*" "file-write*" ] [
        (subpath skillsDir)
      ])
    ] ++ calendar.sandbox.rules ++ chrome.chromeSocketRules ++ sandboxPass.rules;
    # Per-scope pass store: defines $PASS_STORE etc. before the profile is
    # written, so the pass rules above expand to THIS directory's store.
    scopeEnv = sandboxPass.scopeEnv;
    extraEnvVars = lib.optionalAttrs (jira != null) {
      JIRA_LOGIN_EMAIL = jira.email;
    } // chrome.chromeEnvVars;
    preSandboxHook = ''
      # Per-scope pass store: reconcile this launch directory's granted entries
      # and bring its per-scope gpg-agent up under its cache policy. No-op
      # unless the directory has a scope manifest.
      ${sandboxPass.pass-sandbox}/bin/pass-sandbox scope prepare --for "$PROJECT_DIR" >/dev/null 2>&1 || true

      # Pull the Claude OAuth token from pass so the sandboxed process can
      # authenticate without needing direct Keychain access. This runs outside
      # the sandbox, so gpg/pass have access to the user's password store.
      # Silent if the entry/gpg is unavailable; leaves the var empty so Claude
      # prompts for /login instead.
      CLAUDE_CODE_OAUTH_TOKEN="$(pass show claude/oauth-token 2>/dev/null || true)"
      if [ -n "$CLAUDE_CODE_OAUTH_TOKEN" ]; then
        ENV_ARGS+=("CLAUDE_CODE_OAUTH_TOKEN=$CLAUDE_CODE_OAUTH_TOKEN")
      fi

      # jira: nothing injected at launch — the in-sandbox `jira` shim resolves
      # the token at call time and generates its config on first use.

      PGPASSWORD="$(pass show eae-db-password 2>/dev/null || true)"
      if [ -n "$PGPASSWORD" ]; then
        ENV_ARGS+=("PGPASSWORD=$PGPASSWORD")
      fi
    '' + sandboxPass.ensureHook;
    logName = "claude-sandbox";
  };

  # ── Outer wrapper: Chrome daemon + instance tracking ──────────────────────
  # Ensures the chrome-ctl daemon runs (Chrome itself starts on demand via
  # `chrome-ctl start`), writes mcp.json, tracks live agents in agents/; the
  # EXIT trap stops all Chrome instances once none remain (stale entries are
  # pruned via kill -0).
  claude-sandbox = writeShellApplication {
    name = "claude-sandbox";
    runtimeInputs = [ chrome-ctl coreutils];
    text = ''
      CHROME_ROOT="${chrome.chromeRoot}"
      export CHROME_ROOT
      CHROME_SOCKET="${chrome.chromeSocket}"
      export CHROME_SOCKET
      CHROME_IDLE_TIMEOUT="${chrome.chromeIdleTimeout}"
      export CHROME_IDLE_TIMEOUT
      AGENTS_DIR="$CHROME_ROOT/agents"
      mkdir -p "$AGENTS_DIR"

      # Spawn the chrome-ctl daemon (host side) if needed; non-fatal.
      chrome-ctl ensure || echo "claude-sandbox: warning: could not start chrome-ctl daemon" >&2

      mkdir -p "$HOME/.sandbox/claude"
      cat > "$HOME/.sandbox/claude/mcp.json" <<EOF
      {"mcpServers":{"chrome-devtools":{"type":"stdio","command":"${cdp-mcp-sock}/bin/cdp-mcp-sock","args":${chrome.chromeMcpArgsJson}}}}
      EOF

      # Register this instance; EXIT trap stops Chrome when none remain.
      AGENT_FILE="$(mktemp "$AGENTS_DIR/XXXXXX")"
      echo $$ > "$AGENT_FILE"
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
          chrome-ctl stop all >/dev/null 2>&1 || {
            # Daemon unreachable — sweep pid files directly.
            for pf in "$CHROME_ROOT"/instances/*/chrome.pid "$CHROME_ROOT"/profiles/*/chrome.pid; do
              [ -f "$pf" ] && kill "$(cat "$pf" 2>/dev/null)" 2>/dev/null
            done
          }
          echo "claude-sandbox: Chrome stopped (no active agents)" >&2
        fi
      }
      trap cleanup EXIT

      exec ${claude-sandbox-inner}/bin/claude-sandbox-inner "$@"
    '';
  };

  # ── home-manager module — Darwin Claude Code user config ─────────────────
  # Imported directly in flake.nix alongside darwin.nix; captures claude-code
  # and claude-sandbox from this file's scope so no extra extraSpecialArgs needed.
  homeManagerModule = {
    # Install the deny-default sandbox wrapper on PATH.
    home.packages = [ claude-sandbox ];

    # claude-bare (unconfined): cautious — tool use gated, secret reads denied.
    programs.claude-code = {
      enable = true;
      package = claude-code;
      settings = {
        includeCoAuthoredBy = false;
        permissions.deny = [
          "Read(./.env)"
          "Read(./.env.*)"
          "Read(./**/*.pem)"
          "Read(./**/secrets/**)"
        ];
      };
    };

    # Skills are staged only into the sandbox config (claude-sandbox uses
    # CLAUDE_CONFIG_DIR=~/.sandbox/claude). The bare/unconfined `claude`
    # must not load ~/.claude, so nothing is staged there.
    home.file = {".sandbox/claude/settings.json".text = builtins.toJSON {
      "$schema" = "https://json.schemastore.org/claude-code-settings.json";
      includeCoAuthoredBy = false;
    };}
      // skillFiles ".sandbox/claude/skills";
  };

in {
  inherit claude-sandbox homeManagerModule;
}
