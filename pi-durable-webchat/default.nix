# The durable webchat aspect: its nix-darwin module. The sources live beside the
# module and are run from the checkout or the flake's store copy.
{
  darwinModule = ./darwin.nix;
}
