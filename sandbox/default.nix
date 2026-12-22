# Containment builders: the caller supplies pkgs (this flake has no nixpkgs).
let
  pkg = path: { pkgs, ... }@args:
    pkgs.callPackage path (builtins.removeAttrs args [ "pkgs" ]);
in {
  sbpl = { lib }: import ./sbpl.nix { inherit lib; };
  nixbin = pkg ./nixbin.nix;
  seatbeltSandbox = pkg ./seatbelt-sandbox.nix;
  bwrapSandbox = pkg ./bwrap-sandbox.nix;
  agentLinux = pkg ./agent-linux.nix;
}
