# Sandbox ssh identity paths, shared one source of truth.
#
# The key ~/.pass-sandbox/ssh/id_ed25519 is created and passphrase-managed by
# `pass-sandbox init`. Per-scope AGENTS live in
# ~/.pass-sandbox/scopes/<key>/ssh-agent/ and are started by
# `pass-sandbox scope prepare`; `pass-sandbox ssh unlock/lock` (run in a
# directory) adds/removes the key in that scope's agent only.
# known_hosts lives in ~/.pass-sandbox/ssh/ for the GATE's host-key cross-check
# (host side); a sandbox never reads either file — its ssh takes the two options it
# needs inline — and the host's ~/.ssh stays out of reach.
{ lib, writeShellApplication
, coreutils, openssh
}:

let
  # Sandbox ssh dir (user-managed, not in the Nix store): config, known_hosts
  # and the shared sandbox key.
  sandboxSshDir = "$HOME/.pass-sandbox/ssh";

  # SSH key dedicated to sandboxed agents (user-managed, not in Nix store)
  agentKey = "${sandboxSshDir}/id_ed25519";

in {
  # Expose the path constants so callers (flake.nix,
  # sandbox/seatbelt-sandbox.nix, pass-sandbox/pass-sandbox.nix) share one
  # source of truth.
  inherit agentKey sandboxSshDir;
}
