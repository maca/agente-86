# pi-webchat: a web UI for pi sessions, served on loopback (:8787) by a Node
# daemon. By default it runs from the flake's store copy; `checkout` points it
# (and the pi extension it installs) at a live working tree instead. Browsers
# sign in with a password whose scrypt hash (`pi-webchat-hash-password`) is in
# `passwordFile`; sessions are opaque tokens held in the daemon's memory. The
# extension's unix socket (~/.local/state/pi-webchat/agent.sock) stays under
# $HOME, where no sandbox can read or write it.
{ config, lib, pkgs, options, ... }:

let
  cfg = config.local.piWebchat;
  user = if cfg.user != null then cfg.user else config.system.primaryUser;
  home = "/Users/${user}";
  src = ../.;

  root = if cfg.checkout != null then cfg.checkout else toString src;

  daemon = pkgs.writeShellApplication {
    name = "pi-webchat-daemon";
    runtimeInputs = [ (pkgs.nodejs_24 or pkgs.nodejs_22) pkgs.coreutils ];
    text = ''
      root=${lib.escapeShellArg root}
      if [ ! -f "$root/pi-webchat/backend/src/daemon.ts" ]; then
        echo "pi-webchat: $root is not checked out; daemon not started" >&2
        exit 0
      fi
      umask 077
      state="$HOME/.local/state/pi-webchat"
      mkdir -p "$state"
      exec node "$root/pi-webchat/backend/src/daemon.ts" \
        --host 127.0.0.1 \
        --port 8787 \
        --sock "$state/agent.sock" \
        --static "$root/pi-webchat/frontend/static" \
        ${if cfg.passwordFile != null then "--password-file " + lib.escapeShellArg cfg.passwordFile else "--no-password"} \
        --session-idle ${toString cfg.session.idleTimeout} \
        --session-max-age ${toString cfg.session.maxAge} \
        ${lib.concatMapStrings (scope: "--pass-scope " + lib.escapeShellArg scope + " ") cfg.passScopes}${lib.optionalString (cfg.sshHost != null) ("--pass-ssh-host " + lib.escapeShellArg cfg.sshHost)}
    '';
  };

  hashPassword = pkgs.writeShellApplication {
    name = "pi-webchat-hash-password";
    runtimeInputs = [ (pkgs.nodejs_24 or pkgs.nodejs_22) ];
    text = ''
      exec node ${./backend/src}/hash-password.ts "$@"
    '';
  };
in
{
  options.local.piWebchat = {
    enable = lib.mkEnableOption "starting the pi-webchat daemon at login and on activation";
    passScopes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Directories whose pass-sandbox approval prompts the browser may answer.";
    };
    passwordFile = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "/.*");
      default = null;
      description = ''
        Runtime path (a string, never a Nix path: that would copy it into the
        store) of a file holding the login password's hash line, from
        `pi-webchat-hash-password`. Readable by `user`. Null serves the UI
        without a login, which approvals refuse.
      '';
    };
    session.idleTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 15 * 60;
      description = "Seconds without user activity after which a browser session ends; the event stream alone does not count.";
    };
    session.maxAge = lib.mkOption {
      type = lib.types.ints.positive;
      default = 48 * 60 * 60;
      description = "Seconds after sign-in at which a browser session ends however active it is.";
    };
    sshHost = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Tailnet host used by the deterministic cold-cache unlock command.";
    };
    checkout = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Working tree to run the daemon and pi extension from instead of the store copy.";
    };
    user = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "User whose launchd session runs the daemon (default: system.primaryUser).";
    };
    agentDir = lib.mkOption {
      type = lib.types.str;
      default = ".pi/agent";
      description = "pi config directory, relative to the user's home; the extension is installed under <agentDir>/extensions.";
    };
  };

  config = lib.mkIf cfg.enable ({
    assertions = [
      {
        assertion = (cfg.passScopes == [ ]) == (cfg.sshHost == null);
        message = "pi-webchat approvals need both passScopes and sshHost, or neither";
      }
      {
        assertion = cfg.passScopes == [ ] || cfg.passwordFile != null;
        message = "pi-webchat approvals need local.piWebchat.passwordFile";
      }
      {
        assertion = cfg.session.idleTimeout <= cfg.session.maxAge;
        message = "local.piWebchat.session.idleTimeout must not exceed session.maxAge";
      }
    ];
    environment.systemPackages = [ hashPassword ];

    launchd.user.agents.pi-webchat.serviceConfig = {
      ProgramArguments = [ "${daemon}/bin/pi-webchat-daemon" ];
      EnvironmentVariables.HOME = home;
      RunAtLoad = true;
      KeepAlive = { SuccessfulExit = false; };
      ThrottleInterval = 10;
      StandardOutPath = "${home}/Library/Logs/pi-webchat.log";
      StandardErrorPath = "${home}/Library/Logs/pi-webchat.log";
    };

    # Activation is root's; the agent lives in the user's GUI session, so it
    # is kicked there. No session (nobody logged in): the next login starts it.
    system.activationScripts.postActivation.text = ''
      launchctl kickstart -k "gui/$(id -u ${user})/org.nixos.pi-webchat" 2>/dev/null ||
        echo "pi-webchat: no GUI session for ${user}; the daemon starts at the next login" >&2
    '';
  } // lib.optionalAttrs (builtins.hasAttr "home-manager" options) {
    # Home-manager stages a single file, so a relative import would resolve
    # beside the staged copy instead of the backend. Point it at `root`.
    home-manager.users.${user}.home.file."${cfg.agentDir}/extensions/pi-webchat.ts".text = ''
      import { pathToFileURL } from "node:url";
      import { AgentSession, type ExtensionAPI } from "@earendil-works/pi-coding-agent";

      export default async function (pi: ExtensionAPI) {
        const mod = await import(pathToFileURL(${builtins.toJSON "${root}/pi-webchat/backend/src/extension.ts"}).href);
        return mod.default(pi, { AgentSession });
      }
    '';
  });
}
