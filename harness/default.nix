# Agent harness builders (pi, claude, kimi) and the shared split-pane tools.
let
  pkg = path: { pkgs, ... }@args:
    pkgs.callPackage path (builtins.removeAttrs args [ "pkgs" ]);
in {
  piCodeDarwin = pkg ./pi-code-darwin.nix;
  piAgentLinux = pkg ./pi-agent-linux.nix;
  piPanes = pkg ./pi-panes.nix;
  piExtensions = pkg ./pi-extensions.nix;
  claudeCodeDarwin = pkg ./claude-code-darwin.nix;
  kimiCodeDarwin = pkg ./kimi-code-darwin.nix;
  kimiCode = pkg ./kimi-code.nix;
}
