# Darwin Kimi Code: sandboxed Kimi (macOS Seatbelt) + shared on-demand Chrome
# via chrome-ctl + the cdp-mcp-sock shim; skills staged by skills/default.nix.
#
# Returns { kimi-sandbox, sandbox-console, homeManagerModule }.
#
# Chrome is NOT auto-launched: the agent runs `chrome-ctl start` on demand and
# `stop` when done; idle reap + the EXIT trap (last agent out) are backstops.
{ lib, pkgs
, writeShellApplication, writeText
, coreutils, gnugrep, gnused, gawk, findutils, gnutar, gzip, unzip, gnumake, python3, git, ripgrep, curl, nodejs, jq
, bash, openssh
, kimi-code    # from the local kimi-code derivation — pass explicitly
, cdp-mcp      # from browser/chrome-devtools-mcp.nix — shared Chrome DevTools MCP server
, cdp-mcp-sock # from browser/chrome-devtools-mcp.nix — unix-socket MCP shim
, chrome-ctl   # from browser/chrome-ctl.nix — on-demand Chrome lifecycle
, skillFiles   # from skills/default.nix
, calendar ? { sandbox = { packages = [ ]; rules = [ ]; }; }
, graft ? null
, pass-shim    # from pass-sandbox/pass-sandbox.nix — `pass` resolves to pass-sandbox
, pass, gnupg
, gh
, jira-cli-go
, helix, nix
, sandboxSshDir
, jira ? null
, workspaceDir ? null
, skillsDir ? null
}:

let
  sbpl = import ../sandbox/sbpl.nix { inherit lib; };

  eaePreSandboxHook = ''
    # jira: nothing injected at launch — the in-sandbox `jira` shim resolves
    # the token at call time and generates its config on first use.

    PGPASSWORD="$(pass show eae-db-password 2>/dev/null || true)"
    if [ -n "$PGPASSWORD" ]; then
      ENV_ARGS+=("PGPASSWORD=$PGPASSWORD")
    fi
  '' + sandboxPass.ensureHook;

  # Per-scope pass store: reconcile this launch directory's granted entries and
  # bring its per-scope gpg-agent up. No-op unless the directory has a scope
  # manifest.
  eaeScopeStage = ''
    ${sandboxPass.pass-sandbox}/bin/pass-sandbox scope prepare --for "$PROJECT_DIR" >/dev/null 2>&1 || true
  '';

  makeSeatbeltSandbox = import ../sandbox/seatbelt-sandbox.nix {
    inherit lib writeShellApplication coreutils gnugrep gnused gawk findutils gnutar gzip unzip gnumake python3 git ripgrep jq nix;
  };

  kimiSandboxConfig = writeText "kimi-sandbox-config.toml" ''
    merge_all_available_skills = true
  '';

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

  chromeEnvVars = {
    KIMI_SHARE_DIR = "$CFG_DIR";
  } // lib.optionalAttrs (jira != null) { JIRA_LOGIN_EMAIL = jira.email; }
    // chrome.chromeEnvVars;

  # ── Inner sandbox: pure Seatbelt wrapper around Kimi Code ────────────────
  # Chrome management lives in the outer kimi-sandbox wrapper so the EXIT
  # trap survives the exec sandbox-exec that terminates this script.
  kimi-sandbox-inner = makeSeatbeltSandbox {
    name = "kimi-sandbox-inner";
    package = kimi-code;
    configDir = "$HOME/.sandbox/kimi";
    configDirEnvVar = "KIMI_CODE_HOME";
    runtimeInputs = [ nix cdp-mcp nodejs curl pass-shim gnupg chrome-ctl sandboxPass.gh-shim gh sandboxPass.pass-sandbox sandboxPass.gate sandboxPass.git-shim ]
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
      # Kimi's skill/agent discovery watches $HOME directly (filtered
      # internally to a few subpaths) — literal, not subpath, so this only
      # exposes $HOME's own filenames, not recursive content.
      (allow [ "file-read*" ] [ (literal "$HOME") ])
      # `/web` unpacks dist assets here at runtime.
      (allow [ "file-read*" "file-write*" ] (
        [ (subpath "$HOME/Library/Caches/kimi-code") ]
        ++ lib.optionals (skillsDir != null) [ (subpath skillsDir) ]
      ))
    ] ++ calendar.sandbox.rules ++ chrome.chromeSocketRules ++ sandboxPass.rules;
    extraEnvVars = chromeEnvVars;
    scopeEnv = sandboxPass.scopeEnv;
    preSandboxHook = eaeScopeStage + eaePreSandboxHook;
    dynamicEnvPrefixes = [ "KIMI_" ];
    logName = "kimi-sandbox";
  };

  # ── Sandboxed console: same environment as kimi-sandbox but launches a shell ──
  sandbox-console = makeSeatbeltSandbox {
    name = "sandbox-console";
    package = bash;
    binary = "${bash}/bin/bash";
    configDir = "$HOME/.sandbox/kimi";
    configDirEnvVar = "KIMI_CODE_HOME";
    runtimeInputs = [ nix cdp-mcp nodejs curl pass-shim gnupg chrome-ctl sandboxPass.gh-shim gh sandboxPass.pass-sandbox sandboxPass.gate sandboxPass.git-shim ]
      ++ lib.optionals (jira != null) [ jira-cli-go jira-shim ]
      ++ lib.optionals (graft != null) [ graft ]
      ++ calendar.sandbox.packages;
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
    ] ++ calendar.sandbox.rules ++ chrome.chromeSocketRules ++ sandboxPass.rules;
    extraEnvVars = chromeEnvVars;
    scopeEnv = sandboxPass.scopeEnv;
    preSandboxHook = eaeScopeStage + eaePreSandboxHook;
    dynamicEnvPrefixes = [ "KIMI_" ];
    logName = "sandbox-console";
  };

  # ── Outer wrapper: Chrome daemon + instance tracking ──────────────────────
  # Ensures the chrome-ctl daemon runs (Chrome itself starts on demand via
  # `chrome-ctl start`), writes mcp.json, tracks live agents in agents/; the
  # EXIT trap stops all Chrome instances once none remain.
  kimi-sandbox = writeShellApplication {
    name = "kimi-sandbox";
    runtimeInputs = [ chrome-ctl curl coreutils];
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
      chrome-ctl ensure || echo "kimi-sandbox: warning: could not start chrome-ctl daemon" >&2

      # Kimi Code reads MCP servers from $KIMI_CODE_HOME/mcp.json.
      mkdir -p "$HOME/.sandbox/kimi"
      cat > "$HOME/.sandbox/kimi/mcp.json" <<EOF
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
          echo "kimi-sandbox: Chrome stopped (no active agents)" >&2
        fi
      }
      trap cleanup EXIT

      exec ${kimi-sandbox-inner}/bin/kimi-sandbox-inner "$@"
    '';
  };

  homeManagerModule = {
    home.packages = [ kimi-sandbox sandbox-console ];

    # config.toml is Nix-managed; mcp.json is written at runtime by the
    # kimi-sandbox wrapper. Skills: bare config + kimi-sandbox.
    home.file = {".sandbox/kimi/config.toml".source = kimiSandboxConfig;}
      // skillFiles ".kimi-code/skills"
      // skillFiles ".sandbox/kimi/skills";
  };

in {
  inherit kimi-sandbox sandbox-console homeManagerModule;
}
