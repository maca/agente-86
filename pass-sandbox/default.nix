# The pass-sandbox CLI, the gate and the shared ssh identity.
let
  pkg = path: { pkgs, ... }@args:
    pkgs.callPackage path (builtins.removeAttrs args [ "pkgs" ]);
in {
  passSandbox = pkg ./pass-sandbox.nix;
  gate = pkg ./gate.nix;
  sandboxSsh = pkg ./sandbox-ssh.nix;
}
