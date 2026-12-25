# The web UI aspect: its nix-darwin module. The Node/Elm sources are run or
# built from the checkout/aspect directory itself.
{
  darwinModule = ./darwin.nix;
  darwinModuleCheck = import ./tests/darwin-module.nix;
}
