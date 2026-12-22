# Linux bubblewrap sandbox for Claude Code.
{ pkgs, lib, ... }:

{
  home.packages = [
    (pkgs.writeShellScriptBin "claude-sandbox" ''
      set -euo pipefail

      PROJECT_DIR="$(pwd)"
      CLAUDE_DIR="$HOME/.claude"
      mkdir -p "$CLAUDE_DIR"

      echo "claude-sandbox: project=$PROJECT_DIR" >&2
      exec ${lib.getExe pkgs.bubblewrap} \
        --ro-bind /nix /nix \
        --ro-bind-try /usr /usr \
        --ro-bind-try /bin /bin \
        --ro-bind-try /sbin /sbin \
        --ro-bind-try /lib /lib \
        --ro-bind-try /lib64 /lib64 \
        --ro-bind /etc /etc \
        --ro-bind-try /run /run \
        --ro-bind-try /sys /sys \
        --dev-bind /dev /dev \
        --proc /proc \
        --tmpfs /tmp \
        --dir "$HOME" \
        --ro-bind-try "$HOME/.nix-profile" "$HOME/.nix-profile" \
        --ro-bind-try "$HOME/.local/share/nix" "$HOME/.local/share/nix" \
        --ro-bind-try "$HOME/.config/nix" "$HOME/.config/nix" \
        --ro-bind-try "$HOME/.zshrc" "$HOME/.zshrc" \
        --ro-bind-try "$HOME/.zshenv" "$HOME/.zshenv" \
        --ro-bind-try "$HOME/.profile" "$HOME/.profile" \
        --ro-bind-try "$HOME/.bashrc" "$HOME/.bashrc" \
        --ro-bind-try "$HOME/.gitconfig" "$HOME/.gitconfig" \
        --ro-bind-try "$HOME/.ssh" "$HOME/.ssh" \
        --bind "$CLAUDE_DIR" "$CLAUDE_DIR" \
        --bind "$PROJECT_DIR" "$PROJECT_DIR" \
        --share-net \
        -- claude "$@"
    '')
  ];
}
