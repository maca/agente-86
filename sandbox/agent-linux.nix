# A sandboxed coding agent on Linux — the counterpart of pi-code-darwin.nix.
#
# The macOS module is a 700-line composite (seatbelt profile, split-pane prompt
# editor, browser tooling, per-scope pass wiring, devShell); this one is small
# on purpose: bwrap-sandbox.nix already owns containment, and pass-sandbox.nix
# owns the scope/gate contract, so the caller only has to say *which* agent,
# where its config lives, and which shims sit in front of it.
{ lib, pkgs, agent
, name ? "pi-sandbox"
# NOT called `binary`: nixpkgs has an attribute of that name (a Rust crate), and
# callPackage would auto-fill it. This is the
# program inside the agent's package.
, program ? (if agent.meta ? mainProgram then lib.getExe agent else "${agent}/bin/${agent.pname or "pi"}")
, configDir ? "$HOME/.sandbox/${name}"
, configDirEnvVar ? null   # env var pointing at configDir (pi: PI_CODING_AGENT_DIR)
, editor ? null            # $EDITOR inside (see bwrap-sandbox.nix)
, passSandbox          # pass-sandbox.nix's output for this platform
, jiraShim ? null      # optional `jira` wrapper (token resolved at call time)
, chrome ? null        # chrome-ctl's facts (chrome-agent-common.nix): sockets in, daemon ensured
, chromeCtl ? null     # the chrome-ctl to ensure with, when chrome is set
, extraRuntimeInputs ? [ ]
, extraEnvVars ? { }   # NAME -> shell expression, set inside (see bwrap-sandbox.nix)
, shareEnvDirs ? [ ]    # env vars naming host dirs to bind and pass in (bwrap-sandbox.nix)
, dynamicEnvPrefixes ? [ ] # host env prefixes to pass in (see bwrap-sandbox.nix)
}:

let
  makeBwrapSandbox = pkgs.callPackage ./bwrap-sandbox.nix { };
in
makeBwrapSandbox {
  inherit name configDir configDirEnvVar editor jiraShim chrome chromeCtl shareEnvDirs dynamicEnvPrefixes;
  binary = program;

  package = agent;
  logName = name;

  # What an agent expects to find inside: version control, search, JSON,
  # archives. The agent itself and the shims are added by the launcher.
  runtimeInputs = with pkgs; [
    git
    ripgrep
    jq
    curl
    gnused
    gnugrep
    findutils
    gnutar
    gzip
    unzip
    gnumake
    python3
    # Agents build and evaluate: nix itself, and the CA bundle for fetches.
    nix
    cacert
    # The CLI itself (the shims above replace pass/git/gh; this is the
    # pass-sandbox command an agent runs to reach its scope store).
    passSandbox.pass-sandbox
  ] ++ extraRuntimeInputs;

  # The gate-aware wrappers, exactly as the macOS caller passes them: without
  # these an agent cannot reach the pass store or push over ssh at all.
  extraShims = [
    passSandbox.pass-shim
    passSandbox.git-shim
    passSandbox.gh-shim
  ];

  # The gate-aware ssh, and the same per-scope environment the macOS side sets:
  # one scope definition drives both platforms.
  sshShim = passSandbox.ssh-shim;
  scopeEnv = passSandbox.scopeEnv;
  # ensureHook at every launch (as the macOS harness does): composes/repairs the
  # per-scope agents, which is what makes a brand-new directory work.
  scopeRefresh = passSandbox.pass-sandbox-agent-start;

  # The project's own flake devShell (nix print-dev-env), so `run`, `stop`,
  # `database` and friends exist inside the sandbox.
  loadFlakeDevEnv = true;

  helix = pkgs.helix;

  # Only what the caller names: everything the sandbox needs to know about the
  # host arrives through the protected PASS_*/gate variables in the launcher.
  inherit extraEnvVars;
}
