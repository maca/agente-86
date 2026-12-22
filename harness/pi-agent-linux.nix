# A sandboxed pi on Linux — the counterpart of pi-code-darwin.nix, assembled from
# the shared pieces instead of written a second time: bwrap containment
# (agent-linux.nix), the gate/scope contract (pass-sandbox.nix), the browser
# tooling (chrome-ctl + cdp-mcp + agent-browser) and the split-pane editor and
# window-label scripts (pi-panes.nix — the very scripts the Mac runs).
#
# The macOS file needs an outer wrapper for four things; three are already
# handled here, so pi-sandbox *is* the launcher rather than a wrapper around it:
# bwrap-sandbox.nix ensures the chrome daemon (the darwin wrapper's job),
# mcp.json is installed by home-manager instead of rewritten at every launch,
# and a headless server has no laptop theme for `--use-theme` to follow. The
# fourth — noticing when the last agent exits and stopping Chrome — is covered by
# chrome-ctl's idle reap, which is the backstop the macOS side relies on too.
{
  lib, pkgs, writeShellApplication
, pi-coding-agent
, passSandbox
, chrome, chromeCtl
, cdp-mcp, cdp-mcp-sock, agent-browser
, skillFiles                 # skills/default.nix's installer
, helix                      # the Helix the home module installs (stock on lean)
, rex ? null                 # Rex CLI on hosts that run a Rex server
, configDir ? "$HOME/.pi/agent"
, configDirRel ? ".pi/agent"
, agentsMd ? ../pi/AGENTS.md
, themesDir ? null
, extensionsDir ? null
, settingsFile ? null
, modelsConfig ? null
, gherkinQa ? null
}:

let
  pane = import ./pi-panes.nix {
    inherit writeShellApplication;
    inherit (pkgs) coreutils tmux jq;
    inherit helix;
    rex = rex;
    # Where a sandboxed pi's editor file lands: the inner launcher's per-session
    # TMPDIR (bwrap-sandbox.nix), which the host sees at the same path.
    promptPattern = "/tmp/pi-sandbox-inner.*/pi-editor-*/prompt.md";
  };

  pi-sandbox-inner = pkgs.callPackage ../sandbox/agent-linux.nix {
    name = "pi-sandbox-inner";
    agent = pi-coding-agent;
    program = "${pi-coding-agent}/bin/pi";
    inherit configDir passSandbox chrome chromeCtl;
    # The sandbox mounts this directory read-write and exports it: pi's sessions,
    # logs and caches live here, exactly as on the Macs.
    configDirEnvVar = "PI_CODING_AGENT_DIR";
    # Ctrl-g opens the split-pane editor, the same wrapper the Macs use.
    editor = "pi-pane-edit";
    # nodejs: pi installs the packages settings.json names with npm, on the
    # first start after one is added - as on the Macs (pi-code-darwin.nix).
    # The pane rendezvous the outer wrapper makes under tmux (below).
    shareEnvDirs = [ "PI_PANE_RDV" ];
    # Rex's Program Resume token; pi consumes and unsets it at startup.
    dynamicEnvPrefixes = [ "OSC7577_TOKEN" ];
    extraRuntimeInputs = [ pkgs.nodejs chromeCtl cdp-mcp-sock agent-browser pane.pi-pane-edit ];
    extraEnvVars = {
      # npm's cache in the config dir, which is mounted read-write ($HOME is not).
      npm_config_cache = "$CFG_DIR/npm-cache";
      # Extensions name pi itself (@earendil-works/pi-coding-agent, …) as peers,
      # and pi provides those at load time. npm >= 7 installs peers on its own,
      # which puts a second pi into npm/ and fails outright where two extensions
      # want different majors (pi-rlm: ^0.85, the rest: 1.x). The Macs' tree has
      # no peers in it; this resolves the same way.
      npm_config_legacy_peer_deps = "true";
    };
  };

  # The outer wrapper, as on the Macs: the split-pane editor and the window label
  # need host-side watchers (pi-panes.nix), which only something outside the
  # sandbox can start. Under tmux it makes the rendezvous (two FIFOs for ctrl-g,
  # one for the label), starts pane-watcher and pane-status with the pane tmux
  # named ($TMUX_PANE) and pi's pid; under Rex it starts pane-watcher-rex
  # anchored at $REX_BLOCK. Then it runs the sandbox in the foreground.
  pi-sandbox = writeShellApplication {
    name = "pi-sandbox";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      status_pid=""
      # pane-status clears the label when TERMed; pane-watcher notices pi's
      # pid is gone and removes the rendezvous itself. (Called from the trap.)
      # shellcheck disable=SC2329
      stop_status() {
        if [ -n "$status_pid" ]; then kill "$status_pid" 2>/dev/null || true; fi
      }
      trap stop_status EXIT

      pane_host=""
      if [ -n "''${TMUX:-}" ] && [ -n "''${TMUX_PANE:-}" ]; then
        pane_host=tmux
      elif [ "''${TERM_PROGRAM:-}" = rex ] && [ -n "''${REX_BLOCK:-}" ]; then
        pane_host=rex
      fi
      if [ -n "$pane_host" ]; then
        if pane_rdv="$(mktemp -d /tmp/pi-pane.XXXXXX)" \
           && mkfifo "$pane_rdv/req" "$pane_rdv/ack" "$pane_rdv/status"; then
          PI_PANE_RDV="$pane_rdv"
          PI_PANE_CWD="$PWD"
          PI_PANE_PID=$$
          export PI_PANE_RDV PI_PANE_CWD PI_PANE_PID
          if [ "$pane_host" = tmux ]; then
            ${pane.pane-watcher}/bin/pane-watcher >"$pane_rdv/log" 2>&1 &
            ${pane.pane-status}/bin/pane-status >/dev/null 2>&1 &
            status_pid=$!
          else
            ${pane.pane-watcher-rex}/bin/pane-watcher-rex >"$pane_rdv/log" 2>&1 &
          fi
        else
          echo "pi-sandbox: warning: split-pane editor and window label unavailable" >&2
          if [ -n "''${pane_rdv:-}" ]; then rm -rf "$pane_rdv"; fi
        fi
      fi

      trap 'exit 129' HUP
      trap 'exit 130' INT
      trap 'exit 143' TERM
      status=0
      ${pi-sandbox-inner}/bin/pi-sandbox-inner "$@" || status=$?
      exit "$status"
    '';
  };

  # The unconfined entry point, for the times a sandbox is in the way (both
  # share one config dir, as on macOS; `pi` is aliased to pi-sandbox in zsh).
  pi-bare = writeShellApplication {
    name = "pi-bare";
    runtimeInputs = [ pi-coding-agent ];
    text = ''
      export PI_CODING_AGENT_DIR="${configDir}"
      exec ${pi-coding-agent}/bin/pi "$@"
    '';
  };

  # OSC 7577 reports argv, not the zsh alias: a terminal restart needs `pi`
  # to resolve to the sandbox in a non-interactive environment too.
  piCommand = pkgs.runCommand "pi-sandbox-command" { } ''
    mkdir -p $out/bin
    ln -s ${pi-sandbox}/bin/pi-sandbox $out/bin/pi
  '';

  # The VPS is a server, so the model list is the cloud providers only: the Macs'
  # generated models.json also carries omlx-local (their local oMLX server), which
  # the vps target deliberately does not have, and pi/agent/models.json is
  # git-ignored (generated), so a flake cannot read it.
  # Same kimi-coding override as pi-code-darwin.nix's piModelsConfig — the two
  # belong in one shared file the next time the local-LLM split is touched.
  defaultModels = {
    providers."kimi-coding".modelOverrides."k3.1-pro" = {
      name = "Kimi K3.1 Pro (1M ctx, coding)";
      maxTokens = 131072;
    };
  };
  modelsJson = builtins.toJSON (if modelsConfig != null then modelsConfig else defaultModels);
  productExtensionFiles = import ../pi/product-extensions.nix { inherit lib gherkinQa; };
  personalExtensionFiles = if extensionsDir == null then { } else
    lib.mapAttrs'
      (name: _: lib.nameValuePair "${configDirRel}/extensions/${name}" {
        source = extensionsDir + "/${name}";
      })
      (lib.filterAttrs
        (name: type: lib.hasSuffix ".ts" name && type == "regular")
        (builtins.readDir extensionsDir));

  # The MCP servers a sandboxed agent gets. Same shape as the macOS registry,
  # minus graft: the symbol graph is a workstation tool, and the vps target does
  # not carry it.
  piMcpConfig = builtins.toJSON {
    mcpServers.chrome-devtools = {
      command = "${cdp-mcp-sock}/bin/cdp-mcp-sock";
      args = builtins.fromJSON chrome.chromeMcpArgsJson;
    };
  };
in
{
  inherit pi-sandbox pi-sandbox-inner pi-bare;
  inherit (pane) pi-pane-edit pane-watcher pane-status;

  # Imported from home/nixos.nix. The config tree is the Macs' arrangement,
  # adapted to a machine with no checkout at ~/nix: immutable files come from the
  # store, settings.json is copied in once, and npm/ is pi's own.
  homeManagerModule = { config, ... }: {
    home.packages = [ piCommand pi-sandbox pi-bare ];

    home.file = {
      "${configDirRel}/AGENTS.md".source = agentsMd;
      "${configDirRel}/models.json".text = modelsJson;
      "${configDirRel}/mcp.json".text = piMcpConfig;
    }
    // lib.optionalAttrs (themesDir != null) { "${configDirRel}/themes".source = themesDir; }
    // personalExtensionFiles
    // productExtensionFiles "${configDirRel}/extensions"
    // skillFiles "${configDirRel}/skills";

    # Older generations linked the whole extensions directory to the store;
    # replace it with a real directory before home.file links files into it.
    home.activation.piExtensionsUnlink = config.lib.dag.entryBefore [ "linkGeneration" ] ''
      if [ -L "$HOME/${configDirRel}/extensions" ]; then
        $DRY_RUN_CMD rm -f "$HOME/${configDirRel}/extensions"
      fi
    '';

    home.activation.piConfig = config.lib.dag.entryAfter [ "writeBoundary" ] ''
      $DRY_RUN_CMD mkdir -p "${configDir}"

      # settings.json: pi rewrites it from /settings, so a store symlink would
      # make the first write fail. Copied on first run, after which it is pi's
      # own file.
      if [ ! -e "${configDir}/settings.json" ]; then
        ${lib.optionalString (settingsFile != null) ''
        $DRY_RUN_CMD install -m 644 ${settingsFile} "${configDir}/settings.json"
        ''}
      fi

      # pi's packages: pi installs what settings.json names into npm/ itself,
      # with npm from the registry, exactly as on the Macs (whose npm/ is a
      # live tree, not the store's pi-extensions-npm). The tree this used to
      # seed was an older set whose package.json points at tarballs it did not
      # include, so every later `npm install` failed; drop it where it is the
      # one left (no lockfile, file: dependencies), and pi starts afresh.
      npm="${configDir}/npm"
      if [ -e "$npm/package.json" ] && [ ! -e "$npm/package-lock.json" ] \
         && grep -q '"file:\./' "$npm/package.json"; then
        $DRY_RUN_CMD rm -rf "$npm"
      fi
    '';
  };
}
