#!/usr/bin/env bash
# End-to-end test: the agent *inside* the sandbox drives the browser.
#
#   bash browser/tests/chrome-in-sandbox-e2e.sh
#
# What it proves: the sandbox needs nothing from chrome-ctl's root except its
# sockets. The host-side launcher ensures the daemon (Chrome cannot nest inside
# bwrap, and the daemon must outlive the session), the control socket lets an
# agent start an instance itself, and agent-browser's relay reaches that
# instance's unix socket from inside — CDP answers, and the profile directory,
# where authenticated cookies live, stays outside the sandbox.
#
# The failure this guards against is silent: a missing socket mount means
# agent-browser reports a connection error only when an agent first asks it
# something, long after the configuration looked fine.
set -uo pipefail

PROBE="${SANDBOX_PROBE:-pi-sandbox-probe}"
CHROME_CTL="${CHROME_CTL:-chrome-ctl}"
fail=0
step() { printf '%-52s' "$1"; }
ok()   { echo "ok ${1:-}"; }
bad()  { echo "FAIL ${1:-}"; fail=1; }

step "the host daemon is up"
"$CHROME_CTL" ensure >/dev/null 2>&1 && ok || { bad "chrome-ctl ensure"; exit 1; }

step "inside: chrome-ctl starts an instance over the control socket"
out="$("$PROBE" -c 'chrome-ctl start 2>&1 | tail -1' 2>&1 | tail -1)"
"$CHROME_CTL" list >/dev/null 2>&1 && ok || { bad "start failed inside: $out"; }

# Ordered after the start: the instance socket only exists once an instance
# does. The directory is bind-mounted (read-only) rather than its entries, so a
# socket created on the host later is visible here - which is what makes the
# relay below work.
step "the sandbox sees the sockets, and nothing else of chrome's root"
out="$("$PROBE" -c '
  test -S "$CHROME_SOCKET" && echo ctl-ok
  test -S "$CHROME_ROOT/sock/default.sock" && echo sock-ok
  test -e "$CHROME_ROOT/profiles" && echo LEAK-profiles
  test -e "$CHROME_ROOT/instances" && echo LEAK-instances
' 2>&1 | grep -o "ctl-ok\|sock-ok\|LEAK-[a-z]*" | tr '\n' ' ')"
case "$out" in
  *ctl-ok*) : ;;
  *) bad "no control socket inside: $out" ;;
esac
case "$out" in
  *sock-ok*) : ;;
  *) bad "no instance socket inside: $out" ;;
esac
case "$out" in
  *LEAK*) bad "chrome root leaked into the sandbox: $out" ;;
esac
[ "$fail" -eq 0 ] && ok "sockets yes, profiles no"

step "inside: agent-browser evaluates over the instance socket"
out="$("$PROBE" -c 'agent-browser eval "1+1"' 2>&1 | tail -1)"
[ "$out" = "2" ] && ok "1+1 -> 2" || bad "got '$out'"

step "inside: the page can be read back (a second CDP round trip)"
out="$("$PROBE" -c 'agent-browser eval "location.protocol"' 2>&1 | tail -1)"
case "$out" in
  *http*|*about*) ok "$out" ;;
  *) bad "got '$out'" ;;
esac

# Stopping is also the agent's job (`chrome-ctl stop`), and it goes through the
# same bound control socket.
step "inside: chrome-ctl stops the instance again"
"$PROBE" -c 'chrome-ctl stop all' >/dev/null 2>&1 && ok || bad "stop inside"
# Belt: leave the host as we found it even if the line above failed.
"$CHROME_CTL" stop all >/dev/null 2>&1 || true
[ "$fail" -eq 0 ] && echo "chrome-in-sandbox-e2e: PASS" || echo "chrome-in-sandbox-e2e: FAIL"
exit "$fail"
