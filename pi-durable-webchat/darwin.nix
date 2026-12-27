# pi-durable-webchat: a supervisor daemon per named instance, serving durable
# chats confined to the instance's directory. Everything an instance writes
# lives under `<stateDirectory>/<name>/`; chats reach the model and the web only
# through the daemon over unix sockets. Secrets are referenced by path and read
# by the daemon, never placed in argv or the store.
{ config, lib, pkgs, ... }:

let
  cfg = config.local.piDurableWebchat;
  user = if cfg.user != null then cfg.user else config.system.primaryUser;
  home = "/Users/${user}";
  src = ../.;

  root = if cfg.checkout != null then cfg.checkout else toString src;

  expandHome = path:
    if path == "~" then home
    else if lib.hasPrefix "~/" path then home + lib.removePrefix "~" path
    else path;

  stateDirectory = expandHome cfg.stateDirectory;

  modelIds = {
    qwen4 = "Qwen4-35B-A3B-oQ8e-mtp";
    nemo = "NemoChonk-Nano-95B-A7B-Preview-oQ4e-mtp";
  };

  instanceNames = builtins.attrNames cfg.instances;
  hasInstances = instanceNames != [ ];

  nodejs = pkgs.nodejs_24 or pkgs.nodejs_22;

  isAbsolute = path: lib.hasPrefix "/" path;

  noHiddenComponents = path:
    builtins.all
      (part: part == "" || lib.substring 0 1 part != ".")
      (lib.splitString "/" path);

  overlaps = a: b:
    a == b || lib.hasPrefix (a + "/") b || lib.hasPrefix (b + "/") a;

  daemonFor = name:
    let
      inst = cfg.instances.${name};
      instState = "${stateDirectory}/${name}";
    in
    pkgs.writeShellApplication {
      name = "pi-durable-webchat-daemon-${name}";
      runtimeInputs = [ nodejs pkgs.coreutils ] ++ inst.packages;
      text = ''
        root=${lib.escapeShellArg root}
        if [ ! -f "$root/pi-durable-webchat/backend/src/daemon.ts" ]; then
          echo "pi-durable-webchat: $root is not checked out; daemon not started" >&2
          exit 0
        fi
        umask 077
        state=${lib.escapeShellArg instState}
        mkdir -p "$state/logs"
        exec node "$root/pi-durable-webchat/backend/src/daemon.ts" \
          --name ${lib.escapeShellArg name} \
          --host 127.0.0.1 \
          --port ${toString inst.port} \
          --state "$state" \
          --directory ${lib.escapeShellArg inst.directory} \
          --prompt ${lib.escapeShellArg (toString inst.systemPrompt)} \
          --model ${lib.escapeShellArg modelIds.${cfg.model}} \
          --embedding-model ${lib.escapeShellArg cfg.embeddingModel} \
          --llm-base-url ${lib.escapeShellArg cfg.llm.baseUrl} \
          --llm-key-file ${lib.escapeShellArg cfg.llm.apiKeyFile} \
          --password-file ${lib.escapeShellArg inst.passwordFile} \
          ${lib.concatMapStrings (path: "--read-only ${lib.escapeShellArg path} \\\n          ") inst.readOnlyPaths}--checkout ${lib.escapeShellArg root}
      '';
    };

  instanceAssertions = name:
    let
      inst = cfg.instances.${name};
    in
    [
      {
        assertion = builtins.match "^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$" name != null;
        message = "pi-durable-webchat: instance name `${name}` is not a DNS label";
      }
      {
        assertion = isAbsolute inst.directory && inst.directory != "/" && inst.directory != home;
        message = "pi-durable-webchat: instance `${name}` directory must be an absolute path other than `/` and the user's home";
      }
      {
        assertion = noHiddenComponents inst.directory;
        message = "pi-durable-webchat: instance `${name}` directory must not have hidden path components";
      }
      {
        assertion = !(overlaps inst.directory stateDirectory);
        message = "pi-durable-webchat: instance `${name}` directory must not overlap stateDirectory";
      }
      {
        assertion = builtins.all isAbsolute inst.readOnlyPaths;
        message = "pi-durable-webchat: instance `${name}` readOnlyPaths must be absolute paths";
      }
      {
        assertion = builtins.stringLength "${stateDirectory}/${name}/r/x.sock" <= 104;
        message = "pi-durable-webchat: instance `${name}` socket path exceeds 104 bytes";
      }
      {
        assertion = inst.passwordFile != "";
        message = "pi-durable-webchat: instance `${name}` passwordFile must not be empty";
      }
    ];

  portCounts = lib.foldl'
    (acc: name:
      let port = toString cfg.instances.${name}.port;
      in acc // { ${port} = (acc.${port} or 0) + 1; })
    { }
    instanceNames;

  duplicatePorts = lib.filter (port: portCounts.${port} > 1) (builtins.attrNames portCounts);
in
{
  options.local.piDurableWebchat = {
    user = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "User whose launchd session runs the instances (default: system.primaryUser).";
    };
    model = lib.mkOption {
      type = lib.types.enum [ "qwen4" "nemo" ];
      description = "Chat model served by oMLX; one per machine because both do not fit in memory together.";
    };
    llm = {
      baseUrl = lib.mkOption {
        type = lib.types.str;
        description = "oMLX OpenAI-compatible endpoint, e.g. http://host.tail.internal:60000/v1.";
      };
      apiKeyFile = lib.mkOption {
        type = lib.types.str;
        description = "Runtime path of the inference-only oMLX API key, read only by the daemon.";
      };
    };
    embeddingModel = lib.mkOption {
      type = lib.types.str;
      default = "Qwen3-VL-Embedding-8B-8bit-mlx";
      description = "Embedding model used by oMLX retrieval.";
    };
    checkout = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Working tree to run the daemon from instead of the flake's store copy.";
    };
    stateDirectory = lib.mkOption {
      type = lib.types.str;
      default = "~/pi-durable-webchat";
      description = "Root of per-instance state, logs and sockets; its path components must not be hidden.";
    };
    instances = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          port = lib.mkOption {
            type = lib.types.port;
            description = "Loopback TCP port the instance serves on.";
          };
          directory = lib.mkOption {
            type = lib.types.str;
            description = "Absolute working directory shared by the instance's chats (a string, never a Nix path).";
          };
          systemPrompt = lib.mkOption {
            type = lib.types.path;
            description = "System prompt file for the instance's chats.";
          };
          packages = lib.mkOption {
            type = lib.types.listOf lib.types.package;
            default = [ ];
            description = "Packages placed on the instance's PATH for its daemon and chats.";
          };
          environment = lib.mkOption {
            type = lib.types.attrsOf lib.types.str;
            default = { };
            description = "Environment variables for the instance's daemon and chats.";
          };
          readOnlyPaths = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Additional absolute paths readable by the instance's chats.";
          };
          passwordFile = lib.mkOption {
            type = lib.types.str;
            description = "Runtime path of the login password's scrypt hash line.";
          };
        };
      });
      default = { };
      description = "Named instances; defining one enables it.";
    };
  };

  config = lib.mkIf hasInstances {
    assertions = [
      {
        assertion = isAbsolute stateDirectory && noHiddenComponents stateDirectory;
        message = "pi-durable-webchat: stateDirectory must be an absolute path with no hidden components";
      }
      {
        assertion = cfg.llm.baseUrl != "";
        message = "pi-durable-webchat: local.piDurableWebchat.llm.baseUrl is required when instances are configured";
      }
      {
        assertion = cfg.llm.apiKeyFile != "";
        message = "pi-durable-webchat: local.piDurableWebchat.llm.apiKeyFile is required when instances are configured";
      }
      {
        assertion = duplicatePorts == [ ];
        message = "pi-durable-webchat: instances must use unique ports (duplicated: ${lib.concatStringsSep ", " duplicatePorts})";
      }
    ] ++ lib.concatMap instanceAssertions instanceNames;

    launchd.user.agents = lib.listToAttrs (map (name:
      let
        inst = cfg.instances.${name};
        daemon = daemonFor name;
        log = "${stateDirectory}/${name}/logs/daemon.log";
      in
      {
        name = "pi-durable-webchat-${name}";
        value.serviceConfig = {
          ProgramArguments = [ "${daemon}/bin/pi-durable-webchat-daemon-${name}" ];
          EnvironmentVariables = inst.environment // { HOME = home; };
          RunAtLoad = true;
          KeepAlive = true;
          ThrottleInterval = 10;
          StandardOutPath = log;
          StandardErrorPath = log;
        };
      }) instanceNames);

    system.activationScripts.postActivation.text = lib.concatMapStrings (name:
      let
        instState = "${stateDirectory}/${name}";
      in
      ''
        state=${lib.escapeShellArg instState}
        mkdir -p "$state/logs"
        chown ${lib.escapeShellArg user} "$state" "$state/logs" 2>/dev/null || true
        launchctl kickstart -k "gui/$(id -u ${user})/org.nixos.pi-durable-webchat-${name}" 2>/dev/null ||
          echo "pi-durable-webchat: no GUI session for ${user}; instance ${name} starts at the next login" >&2
      '') instanceNames;
  };
}
