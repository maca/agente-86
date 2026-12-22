# The pass-sandbox gate and per-scope gpg agents as systemd user services; the
# Linux counterpart of the launchd agents in pass-sandbox/home.nix.
# Imported by a machine that runs sandboxed agents.
{ pkgs, lib, ... }:

let
  passSandbox = pkgs.callPackage ./pass-sandbox.nix { };
in
{
  systemd.user.services.pass-sandbox-gate = {
    description = "pass-sandbox gate (host-side gate for sandboxed agents' key use)";
    wantedBy = [ "default.target" ];
    after = [ "default.target" ];
    environment = passSandbox.gate.runtimeEnv;
    serviceConfig = {
      # -pass-sandbox: the CLI the gate runs to clear a scope after its last
      # session (pass-sandbox/gate/cmd/pass-sandbox-gate/leases.go).
      ExecStart = "${passSandbox.gate}/bin/pass-sandbox-gate -pass-sandbox ${passSandbox.pass-sandbox}/bin/pass-sandbox";
      Restart = "on-failure";
      RestartSec = 2;
    };
  };

  # Each directory scope gets its own gpg-agent, composed by apply_agent_conf
  # through `scope refresh`. A oneshot at boot means a sandbox launched in a
  # fresh directory finds its scope agent ready instead of "no gpg-agent socket
  # ... check the keyring".
  systemd.user.services.pass-sandbox-scopes = {
    description = "pass-sandbox: compose the per-scope gpg agents";
    wantedBy = [ "default.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${passSandbox.pass-sandbox-agent-start}/bin/pass-sandbox-agent-start";
      RemainAfterExit = true;
    };
  };
}
