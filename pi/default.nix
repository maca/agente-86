# The pi coding agent package and its generic extensions/tooling.
let
  pkg = path: { pkgs, ... }@args:
    pkgs.callPackage path (builtins.removeAttrs args [ "pkgs" ]);
in {
  codingAgent = { pkgsUnstable }:
    pkgsUnstable.callPackage ./coding-agent.nix { };
  extensionsCheck = pkg ./extensions-check.nix;
  productExtensions = import ./product-extensions.nix;
}
