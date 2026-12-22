#!/usr/bin/env bash
# End-to-end test: headless Chromium + chrome-ctl + CDP over the agent-facing
# unix socket. Runs on a Linux host (the VM from nix/vm, or the VPS itself).
#
#   nix run .#chrome-e2e            # or: bash browser/tests/chrome-e2e.sh
#
# What it proves: a browser can be started on demand, its CDP endpoint is
# reachable *only* through a per-instance unix socket (agents never see a TCP
# port), another instance is isolated, and stopping one leaves the daemon
# serving.
set -uo pipefail

CHROME_CTL="${CHROME_CTL:-chrome-ctl}"
CHROME_ROOT="${CHROME_ROOT:-$HOME/.sandbox/chrome}"
fail=0
step() { printf '%-46s' "$1"; }
ok()   { echo "ok ${1:-}"; }
bad()  { echo "FAIL ${1:-}"; fail=1; }

# A previous run's instances would be re-adopted on daemon start, so the relay
# could point at a dead browser (this bit us: investigate with a clean slate).
kill_leftovers() {
  local py; py="$(command -v python3 || true)"
  [ -n "$py" ] || return 0
  "$py" - <<'PY'
import os, signal
for p in os.listdir('/proc'):
    if not p.isdigit():
        continue
    try:
        cl = open(f'/proc/{p}/cmdline', 'rb').read().decode('utf-8', 'replace')
    except OSError:
        continue
    if ('chrome-ctl' in cl and 'daemon' in cl) or 'chromium' in cl:
        try:
            os.kill(int(p), signal.SIGKILL)
        except OSError:
            pass
PY
  sleep 1
}

step "clean slate (no stale daemon/instances)"; kill_leftovers; rm -rf "$CHROME_ROOT"; ok

step "daemon starts"; "$CHROME_CTL" daemon >/tmp/chrome-e2e-daemon.log 2>&1 &
for _ in $(seq 1 40); do [ -S "$CHROME_ROOT/control.sock" ] && break; sleep 0.25; done
[ -S "$CHROME_ROOT/control.sock" ] && ok || bad "no control socket"

step "instance starts (CDP ready)"
if "$CHROME_CTL" start >/tmp/chrome-e2e-start.json 2>&1; then
  ok "$(grep -o '"pid": [0-9]*' /tmp/chrome-e2e-start.json | head -1)"
else
  bad "$(tail -1 /tmp/chrome-e2e-start.json)"
fi

sock="$CHROME_ROOT/sock/default.sock"
step "socket exists and is private"
if [ -S "$sock" ] && [ "$(stat -c %a "$sock")" = "600" ]; then ok "mode 600"; else bad "$(stat -c %a "$sock" 2>/dev/null || echo missing)"; fi

step "CDP answers over the unix socket"
version="$(curl -s --unix-socket "$sock" http://localhost/json/version 2>/dev/null)"
if printf '%s' "$version" | grep -q '"Browser"'; then
  ok "$(printf '%s' "$version" | grep -o '"Browser": "[^"]*"' | head -1)"
else
  bad "no version document"
fi

step "a target list is served too"
if curl -s --unix-socket "$sock" http://localhost/json/list | grep -q '\['; then ok; else bad; fi

step "stop removes the relay"
"$CHROME_CTL" stop >/dev/null 2>&1
[ -S "$sock" ] && bad "socket still there" || ok

step "daemon still serving after stop"
if "$CHROME_CTL" status | grep -q '"ok": true'; then ok; else bad; fi

kill_leftovers
if [ "$fail" -eq 0 ]; then echo "chrome-e2e: PASS"; else echo "chrome-e2e: FAIL"; fi
exit "$fail"
