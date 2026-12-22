# Shared chrome-ctl constants + Seatbelt rules for the agent sandboxes.
# One daemon serves all agents under $HOME/.sandbox/chrome; instances are
# addressed by unix socket. SBPL network rules get literal paths only
# (unverifiable offline otherwise), so the instance sockets are enumerated:
# "default" + the i-1..i-8 slots from EXTRA_NAMES in chrome-ctl.nix.
{ lib }:

let
  sbpl = import ../sandbox/sbpl.nix { inherit lib; };

  chromeRoot = "$HOME/.sandbox/chrome";
  instanceNames = [ "default" ] ++ map (i: "i-${toString i}") (lib.range 1 8);

in {
  inherit chromeRoot;

  chromeSocket = "${chromeRoot}/control.sock";
  # Idle reap backstop (no chrome-ctl traffic, no CDP target changes).
  chromeIdleTimeout = "900";

  # chrome-ctl resolves CHROME_ROOT/CHROME_SOCKET from its own defaults; only
  # the cdp-mcp-sock shim needs a pointer (the default instance's socket).
  chromeEnvVars = {
    CHROME_INSTANCE_SOCK = "${chromeRoot}/sock/default.sock";
  };

  chromeSocketRules = with sbpl;
    [ (allow [ "network-outbound" ] [ (remoteUnixSocketAt "${chromeRoot}/control.sock") ]) ]
    ++ map (n: allow [ "network-outbound" ]
                     [ (remoteUnixSocketAt "${chromeRoot}/sock/${n}.sock") ])
           instanceNames;

  # chrome-devtools-mcp args shared by every harness: compact WebP screenshots
  # (~3-5x smaller than PNG), drop unused emulation/performance tool
  # categories, and disable Google usage-statistics + CrUX URL egress.
  chromeMcpArgsJson = builtins.toJSON [
    "--screenshotFormat=webp"
    "--screenshotQuality=60"
    "--screenshotMaxWidth=1280"
    "--categoryPerformance=false"
    "--categoryEmulation=false"
    "--usageStatistics=false"
    "--performanceCrux=false"
  ];
}
