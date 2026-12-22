# Chrome DevTools MCP server: pinned headless Chrome-for-Testing build, the
# chrome-devtools-mcp CDP bridge packaged offline, and a lifecycle manager to
# start/stop Chrome outside the agent's sandbox. Shared by
# harness/claude-code-darwin.nix and harness/kimi-code-darwin.nix.
#
# Returns { chrome-headless-shell, cdp-mcp, cdp-mcp-sock, chrome-launcher }.
{ stdenvNoCC, fetchzip, lib, pkgs, writeShellApplication, coreutils, curl }:

let
  # cdp-mcp + cdp-mcp-sock are platform-neutral (browser/cdp-mcp.nix); what
  # this file adds is the macOS configuration of the browser they talk to.
  cdp = pkgs.callPackage ./cdp-mcp.nix { };

  # ── Pinned Chrome-for-Testing headless shell (aarch64-darwin) ────────────
  # chrome-headless-shell is the lean (old-headless lineage) build and is
  # *always* headless — never pass --headless.
  # fetchzip strips the single root dir, so $src already holds the bundle.
  chrome-headless-shell = stdenvNoCC.mkDerivation {
    pname = "chrome-headless-shell";
    version = "159.0.8154.112";

    src = fetchzip {
      url = "https://storage.googleapis.com/chrome-for-testing-public/159.0.8154.112/mac-arm64/chrome-headless-shell-mac-arm64.zip";
      hash = "sha256-H9uWpC8AjW+mJ4nZNX2kegg34olqpQDysqiVZBjKFF4=";
    };

    # The binary loads sibling dylibs via @executable_path — keep the whole
    # tree under libexec and expose only a wrapper from bin.
    installPhase = ''
      runHook preInstall

      mkdir -p $out/libexec/chrome-headless-shell $out/bin
      cp -R $src/. $out/libexec/chrome-headless-shell/
      chmod +x $out/libexec/chrome-headless-shell/chrome-headless-shell

      /usr/bin/xattr -dr com.apple.quarantine \
        $out/libexec/chrome-headless-shell 2>/dev/null || true

      cat > $out/bin/chrome-headless-shell <<EOF
      #!${stdenvNoCC.shell}
      exec $out/libexec/chrome-headless-shell/chrome-headless-shell "\$@"
      EOF
      chmod +x $out/bin/chrome-headless-shell

      runHook postInstall
    '';

    # Already-built signed Mach-O binary; nix fixups would break the code
    # signature and dylib layout.
    dontFixup = true;

    meta = with lib; {
      description = "Pinned Chrome-for-Testing headless shell (mac-arm64)";
      homepage = "https://googlechromelabs.github.io/chrome-for-testing/";
      platforms = [ "aarch64-darwin" ];
      sourceProvenance = [ sourceTypes.binaryNativeCode ];
    };
  };

  # ── Chrome lifecycle manager ──────────────────────────────────────────────
  # Starts headless Chrome on a dedicated, non-default profile dir (required
  # since Chrome 136 for remote-debugging-port to be respected), polls CDP
  # readiness, and manages the PID file for teardown.
  # Chrome runs OUTSIDE the agent's sandbox — nesting Chrome's own Seatbelt
  # children inside sandbox-exec would break its internal sandbox.
  # The launcher itself lives in browser/chrome.nix, shared with Linux:
  # "profiles the browser, waits for CDP, leaves pid/port files" is the same job
  # on both platforms. What is macOS configuration is the browser and its flags.
  chrome = (import ./chrome.nix { inherit lib pkgs writeShellApplication coreutils curl; }) {
    browser = chrome-headless-shell;
    browserBinary = "${chrome-headless-shell}/bin/chrome-headless-shell";
    browserArgs = [ "--no-first-run" "--no-default-browser-check" "about:blank" ];
  };
  chrome-launcher = chrome.chrome-launcher;


in {
  inherit chrome-headless-shell chrome-launcher;
  inherit (cdp) cdp-mcp cdp-mcp-sock;
}
