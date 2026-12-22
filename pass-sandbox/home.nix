# Host-side install of the sandbox password tooling (see
# pass-sandbox/pass-sandbox.nix for the full design).
#
# After `nix-rebuild`, `pass-sandbox` is on PATH (host + inside every sandbox):
#   • pass-sandbox init [--email …]   one-time: key + vault + ssh key (idempotent)
#   • pass-sandbox copy <host-entry>… host store → vault (sealed; re-encrypted)
#   • cd <dir> && pass-sandbox unlock <entry>   grant THIS dir's sandboxes
#   • pass-sandbox lock <entry> / lock --vault <entry>   revoke dir / everywhere
#   • pass-sandbox audit [-n N]             prompts the pinentry proxy recorded
#   • cd <dir> && pass-sandbox clear               drop that dir's scope entirely
#     (entries + gpg/ssh agents; the vault and the shared ssh key stay) — this
#     is what `workmux rm` calls when it retires a worktree.
#   • pass-sandbox show/insert/…       passes through to pass against the scope
#     store (in a sandbox) or the vault (on the host)
{ config, pkgs, lib, ... }:

let
  isDarwin = pkgs.stdenv.isDarwin;
  sandboxPass = import ./pass-sandbox.nix {
    inherit pkgs;
    inherit (pkgs) lib writeShellApplication writeText pass gnupg coreutils gawk openssh gh;
    pinentryPaneSize = config.programs.pass-sandbox.pinentryPaneSize;
  };
in
{
  options.programs.pass-sandbox.pinentryPaneSize = lib.mkOption {
    type = lib.types.str;
    default = "35%";
    example = "10";
    description = ''
      Size of the split the passphrase prompt draws in, as
      `tmux split-window -l` takes it: a percentage of the asking pane ("35%")
      or a row count ("10"). Under Rex a row count becomes a share of the
      asking pane's current height. Larger panes show more of the annotation;
      smaller ones leave more of the asking pane visible.
    '';
  };

  config = {
    home.packages = [
      sandboxPass.pass-sandbox
      sandboxPass.pass-sandbox-agent-start
      sandboxPass.sallyport
      # The gate and its client names, so the host can run
      # `pass-sandbox-exec -- …` itself and `pass-sandbox-gpg` is resolvable.
      sandboxPass.gate
    ];

    # zsh completion for pass-sandbox (subcommands + entry paths).
    # Registered after compinit via autoload+compdef, so it works with oh-my-zsh.
    home.file.".config/pass-sandbox/completions/_pass-sandbox".source =
      ./pass-sandbox-completions/_pass-sandbox;

    programs.zsh.initContent = ''
      fpath=($HOME/.config/pass-sandbox/completions $fpath)
      autoload -Uz _pass-sandbox
      compdef _pass-sandbox pass-sandbox
    '';

    # Plant the keyring config and start the host gpg-agent on every rebuild
    # (idempotent). Runs after the write boundary, like the pass-store clone in
    # programs/pass.nix; `nix store` is the source of truth, so the planted
    # gpg-agent.conf is refreshed whenever the sandbox pinentry is rebuilt.
    home.activation.ensureSandboxGpgAgent = config.lib.dag.entryAfter [ "writeBoundary" ] ''
      ${sandboxPass.ensureHook}
    '';

    # The gate runs for the logged-in user, always: it is what stands between a
    # sandbox and the keys, and a sandbox that reached it before it was up would
    # find every key use refused, so KeepAlive rather than RunAtLoad alone.
    # launchd is macOS-only — on Linux the same service is declared as a systemd
    # user unit in systems/vps/default.nix.
    #
    # mkIf, not `// lib.optionalAttrs isDarwin`: `//` has to evaluate both sides
    # while the module body is collected, which forces pkgs before the config it
    # is defined in exists — the "module argument `pkgs'" infinite recursion.
    # A condition inside an option is only looked at when that option is merged.
    launchd.agents.pass-sandbox-gate = lib.mkIf isDarwin {
      enable = true;
      config = {
        # -pass-sandbox: the CLI the gate runs to clear a scope after its last
        # session (pass-sandbox/gate/cmd/pass-sandbox-gate/leases.go).
        ProgramArguments = [ "${sandboxPass.gate}/bin/pass-sandbox-gate" "-pass-sandbox" "${sandboxPass.pass-sandbox}/bin/pass-sandbox" ];
        EnvironmentVariables = sandboxPass.gate.runtimeEnv;
        RunAtLoad = true;
        KeepAlive = true;
        ProcessType = "Background";
      };
    };
  };
}
