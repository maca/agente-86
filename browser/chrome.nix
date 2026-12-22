# Headless browser for e2e tests: one implementation, per-platform configuration.
#
# "Launch a browser with CDP ready and leave a pid/port behind" is the same job
# on every platform; only the browser binary and its flags differ. So this
# module owns the behaviour (profile/pid/port files, readiness polling, the
# detach-from-stdio dance that lets the caller's subprocess wait finish) and the
# caller supplies the platform's browser.
#
# The contract chrome-ctl.nix drives (unchanged on either platform):
#   env  CHROME_PROFILE_DIR  profile directory
#   env  CDP_PORT            fixed CDP port, or 0 for a kernel-chosen one
#   env  KEEP_CHROME=1       exit once CDP answers, leaving the browser running
#   writes $CHROME_PROFILE_DIR/chrome.pid and $CHROME_PROFILE_DIR/cdp.port
#   exits 0 only once CDP is answering (so the caller may connect immediately)
{ lib, pkgs, writeShellApplication, coreutils, curl }:

# Per-platform configuration:
#   browser        derivation providing the browser (chromium, chrome-headless-shell, …)
#   browserBinary  path to the executable inside it (default: browser/bin/<pname>)
#   browserArgs    platform flags (headless mode, sandbox/gpu/dev-shm handling)
#   cdpFlag        flag that sets the CDP port
#   profileFlag    flag that sets the profile directory
{ browser
, browserBinary ? "${browser}/bin/${browser.pname or "chromium"}"
, browserArgs ? [ ]
, cdpFlag ? "--remote-debugging-port"
, profileFlag ? "--user-data-dir"
, name ? "chrome-launcher"
, extraEnv ? { }
}:

let
  launcher = writeShellApplication {
    inherit name;
    runtimeInputs = [ coreutils curl ];
    text = ''
      PROFILE_DIR="''${CHROME_PROFILE_DIR:-$HOME/.sandbox/chrome/default}"
      PID_FILE="$PROFILE_DIR/chrome.pid"
      PORT_FILE="$PROFILE_DIR/cdp.port"
      mkdir -p "$PROFILE_DIR"

      if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
        echo "${name}: already running (pid $(cat "$PID_FILE"))" >&2
        exit 0
      fi
      rm -f "$PORT_FILE" "$PROFILE_DIR/DevToolsActivePort"

      # Honour a requested port: the caller relays its unix socket to exactly
      # that port, so choosing another one would leave the relay pointing at
      # nothing. With no request (CDP_PORT=0) the kernel chooses.
      PORT="''${CDP_PORT:-0}"
      # Detached from our stdio: the browser outlives this script, and the
      # caller waits on this process (a pipe would never see EOF).
      ${browserBinary} \
        ${cdpFlag}="$PORT" \
        ${profileFlag}="$PROFILE_DIR" \
        ${lib.concatStringsSep " \\\n        " browserArgs} \
        >>"$PROFILE_DIR/chrome.log" 2>&1 &
      BROWSER_PID=$!
      printf '%s\n' "$BROWSER_PID" > "$PID_FILE"

      # Readiness. With a kernel-chosen port the browser publishes the port it
      # bound (line 1 of DevToolsActivePort); with a requested port it does not,
      # so CDP is asked directly. Either way the port that actually answers is
      # what lands in cdp.port.
      # The budget stays under the caller's (chrome-ctl waits 90s), so a browser
      # that never comes up is an error, not a timeout.
      READY=0
      for _ in $(seq 1 750); do
        if [ "$PORT" = "0" ]; then
          if [ -s "$PROFILE_DIR/DevToolsActivePort" ]; then
            PORT="$(head -n 1 "$PROFILE_DIR/DevToolsActivePort")"
            READY=1
          fi
        elif curl -sf -o /dev/null "http://127.0.0.1:$PORT/json/version" 2>/dev/null; then
          READY=1
        fi
        if [ "$READY" = "1" ]; then
          printf '%s\n' "$PORT" > "$PORT_FILE"
          echo "${name}: pid $BROWSER_PID on :$PORT" >&2
          exit 0
        fi
        kill -0 "$BROWSER_PID" 2>/dev/null || {
          echo "${name}: exited early (see $PROFILE_DIR/chrome.log)" >&2
          tail -3 "$PROFILE_DIR/chrome.log" >&2 2>/dev/null || true
          exit 1
        }
        sleep 0.1
      done
      echo "${name}: CDP did not come up in 75s (see $PROFILE_DIR/chrome.log)" >&2
      exit 1
    '';
    meta.description = "Launch one headless browser with CDP ready";
  };

  # The control plane is platform-neutral: a singleton daemon owns instances and
  # relays a per-instance unix-socket CDP endpoint (agents never see a TCP port).
  chrome-ctl = (pkgs.callPackage ./chrome-ctl.nix { chrome-launcher = launcher; }).chrome-ctl;
in
{
  chrome-launcher = launcher;
  inherit chrome-ctl;
  inherit browser browserBinary;
}
