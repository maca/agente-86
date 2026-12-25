# The one pi for every target: the Macs and the Linux targets each called their
# own nixpkgs input's pi-coding-agent, and the inputs disagreed (0.99.1 vs
# 0.75.4) - each pinned by flake.lock, just not to the same thing. Every caller
# goes through this file, with nixpkgs-unstable's package set.
#
# Latest release: package.nix, until nixpkgs carries it or something newer; then
# this returns nixpkgs' package and the vendored recipe is dead weight to delete.
{ lib, callPackage, pi-coding-agent }:

let
  vendored = callPackage ./package.nix { };
in
if lib.versionAtLeast pi-coding-agent.version vendored.version then pi-coding-agent
else vendored
