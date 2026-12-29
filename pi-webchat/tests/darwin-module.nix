# Evaluates darwin.nix against stub nix-darwin options and checks the launch
# script it generates: the password and session flags reach the daemon, and
# the module refuses what the daemon would refuse.
{ pkgs }:

let
  inherit (pkgs) lib;

  stubs = { lib, ... }: {
    options = {
      assertions = lib.mkOption { type = lib.types.listOf lib.types.unspecified; default = [ ]; };
      environment.systemPackages = lib.mkOption { type = lib.types.listOf lib.types.package; default = [ ]; };
      launchd.user.agents = lib.mkOption { type = lib.types.attrsOf lib.types.unspecified; default = { }; };
      system.primaryUser = lib.mkOption { type = lib.types.str; default = "tester"; };
      system.activationScripts = lib.mkOption { type = lib.types.attrsOf lib.types.unspecified; default = { }; };
    };
  };

  eval = settings: (lib.evalModules {
    modules = [
      stubs
      ../darwin.nix
      { _module.args = { inherit pkgs; }; local.piWebchat = { enable = true; } // settings; }
    ];
  }).config;

  failing = config: map (a: a.message) (lib.filter (a: !a.assertion) config.assertions);
  launcher = config: builtins.head config.launchd.user.agents.pi-webchat.serviceConfig.ProgramArguments;

  configured = eval {
    passwordFile = "/var/run/age/pi-webchat-password";
    session = { idleTimeout = 60; maxAge = 7200; };
    passScopes = [ "/work" ];
    sshHost = "host.tail.internal";
  };
  defaults = eval { };

  refused = {
    approvalsWithoutPassword = failing (eval { passScopes = [ "/work" ]; sshHost = "h"; });
    idleOverMaxAge = failing (eval { session = { idleTimeout = 100; maxAge = 99; }; });
  };
in
assert failing configured == [ ];
assert failing defaults == [ ];
assert refused.approvalsWithoutPassword == [ "pi-webchat approvals need local.piWebchat.passwordFile" ];
assert refused.idleOverMaxAge == [ "local.piWebchat.session.idleTimeout must not exceed session.maxAge" ];
pkgs.runCommand "pi-webchat-darwin-module" { } ''
  configured=${launcher configured}
  defaults=${launcher defaults}
  expect() { grep -qF -- "$2" "$1" || { echo "missing in $1: $2" >&2; exit 1; }; }
  refuse() { if grep -qF -- "$2" "$1"; then echo "unexpected in $1: $2" >&2; exit 1; fi; }

  expect "$configured" "--listen-socket \"$state/http.sock\""
  refuse "$configured" "--port"
  expect "$configured" "--password-file /var/run/age/pi-webchat-password"
  expect "$configured" "--session-idle 60"
  expect "$configured" "--session-max-age 7200"
  expect "$configured" "--pass-scope /work"
  refuse "$configured" "--no-password"

  expect "$defaults" "--no-password"
  expect "$defaults" "--session-idle 900"
  expect "$defaults" "--session-max-age 172800"
  refuse "$defaults" "token"
  touch "$out"
''
