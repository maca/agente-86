# The durable webchat aspect: its nix-darwin module, worker runtime and the
# shared sources run from the checkout or the flake's store copy.
{
  darwinModule = ./darwin.nix;
  worker = import ./worker.nix;
}
