# Linux configuration of the shared browser module (browser/chrome.nix).
#
# Chrome for Testing publishes no linux-arm64 build, so the browser is nixpkgs'
# chromium. Everything above it — launcher behaviour, chrome-ctl's daemon, the
# per-instance unix-socket CDP endpoints — is the shared implementation.
{ pkgs, ... }:
(pkgs.callPackage ./chrome.nix { }) {
  browser = pkgs.chromium;
  browserBinary = "${pkgs.chromium}/bin/chromium";
  browserArgs = [
    # --no-sandbox: the sandbox is bwrap's job; Chromium's own namespace
    #   sandbox cannot nest inside it.
    "--headless=new"
    "--no-sandbox"
    "--disable-gpu"
    # A small /dev/shm must not abort the renderer.
    "--disable-dev-shm-usage"
    "--no-first-run"
    "--no-default-browser-check"
    "--disable-background-networking"
    "--disable-sync"
    "--disable-extensions"
  ];
}
