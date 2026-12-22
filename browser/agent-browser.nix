# agent-browser (Vercel Labs) — Rust CLI for agent-driven browser automation.
#
# The sandbox cannot launch Chromium itself (Seatbelt), so this derivation
# ships a shim that routes every `agent-browser` invocation to the existing
# chrome-ctl Chrome over CDP instead of launching a new browser:
#
#   * keeps a loopback TCP -> unix-socket relay alive for the default
#     chrome-ctl instance, and
#   * injects `--cdp PORT` (agent-browser's documented form) unless the
#     caller already passed `--cdp`.
#
# The relay is needed because agent-browser speaks TCP/WS CDP while the
# sandbox may only reach Chrome's unix socket (chrome-agent-common.nix).
#
# Upstream ships a prebuilt CLI per platform (the shim and the skill data are
# platform-neutral), so this is the same implementation with a per-platform
# binary — the same split as browser/chrome.nix.
#
# Returns { agent-browser, agent-browser-bin, agent-browser-skill-data }.
{ stdenvNoCC, fetchurl, lib, writeShellApplication, socat, coreutils }:

let
  version = "0.45.1";
  system = stdenvNoCC.hostPlatform.system;

  # Release assets, with the same version as the npm skill data below.
  binaries = {
    aarch64-darwin = {
      asset = "agent-browser-darwin-arm64";
      hash = "sha256-LQZvGNcV736J61vUAmzSombpUyyeHc0H/gGL34cYP8c=";
    };
    # The musl build, not agent-browser-linux-arm64: that one is linked against
    # the generic glibc loader (/lib64/...) which NixOS does not have, and a
    # static binary needs no patching and no glibc version to match.
    aarch64-linux = {
      asset = "agent-browser-linux-musl-arm64";
      hash = "sha256-41V+FFCdzbbL3BjYx0Ch3ZVHDhhdVO5VWuoowhZNjF0=";
    };
  };

  binary = binaries.${system} or (throw ''
    agent-browser ${version}: no prebuilt binary for ${system} in
    browser/agent-browser.nix (add the release asset here).
  '');

  # The npm tarball ships `skill-data/` (CLI skills + references) that the
  # GitHub release binary omits. Fetch the SAME pinned version so
  # `agent-browser skills get core` works and stays version-locked to the binary.
  agent-browser-skill-data = stdenvNoCC.mkDerivation {
    pname = "agent-browser-skill-data";
    inherit version;

    src = fetchurl {
      url = "https://registry.npmjs.org/agent-browser/-/agent-browser-${version}.tgz";
      sha256 = "09h58g712rg1kis84z5alw8xvp524bb19ni6axwyl2cpmky44cm5";
    };

    phases = [ "installPhase" ];

    installPhase = ''
      mkdir -p $out
      tar xzf $src -C $out package/skill-data --strip-components=1
    '';

    meta = with lib; {
      description = "agent-browser CLI skills (npm tarball), version-matched to agent-browser-bin";
      homepage = "https://agent-browser.dev";
      platforms = builtins.attrNames binaries;
    };
  };

  agent-browser-bin = stdenvNoCC.mkDerivation {
    pname = "agent-browser-bin";
    inherit version;

    src = fetchurl {
      url = "https://github.com/vercel-labs/agent-browser/releases/download/v${version}/${binary.asset}";
      inherit (binary) hash;
    };

    phases = [ "installPhase" ];

    installPhase = ''
      mkdir -p $out/bin
      cp $src $out/bin/agent-browser
      chmod +x $out/bin/agent-browser
    '';

    meta = with lib; {
      description = "agent-browser CLI (Rust) — vercel-labs";
      homepage = "https://agent-browser.dev";
      platforms = builtins.attrNames binaries;
      sourceProvenance = [ sourceTypes.binaryNativeCode ];
    };
  };

  agent-browser = writeShellApplication {
    name = "agent-browser";
    runtimeInputs = [ socat coreutils ];

    text = ''
      # Version-matched CLI skills (fixes `agent-browser skills get` with the
      # standalone release binary, which omits skill-data).
      export AGENT_BROWSER_SKILLS_DIR=${agent-browser-skill-data}/skill-data

      PORT="''${AGENT_BROWSER_CDP_PORT:-9222}"
      SOCK="''${CHROME_INSTANCE_SOCK:-$HOME/.sandbox/chrome/sock/default.sock}"

      # Idempotent loopback relay: TCP 127.0.0.1:PORT -> the default
      # chrome-ctl instance's unix socket. Detach so it survives this call.
      if ! socat -u /dev/null "TCP:127.0.0.1:''${PORT},connect-timeout=1" >/dev/null 2>&1; then
        ( socat "TCP-LISTEN:''${PORT},fork,reuseaddr" "UNIX-CONNECT:''${SOCK}" >/dev/null 2>&1 & ) &
        sleep 0.4
      fi

      # Non-browser commands don't need a CDP pin.
      case "$1" in
        --version|-h|--help|help|doctor|install|completions|skills|skill)
          exec ${agent-browser-bin}/bin/agent-browser "$@" ;;
      esac

      # Respect an explicit --cdp from the caller (e.g. an extra instance).
      for a in "$@"; do
        case "$a" in --cdp*) exec ${agent-browser-bin}/bin/agent-browser "$@" ;; esac
      done

      exec ${agent-browser-bin}/bin/agent-browser --cdp "''${PORT}" "$@"
    '';
  };
in {
  inherit agent-browser agent-browser-bin agent-browser-skill-data;
}
