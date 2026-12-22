#!/usr/bin/env bash
# All the Linux sandbox tests, in the order they build on each other.
#
#   PASS_SANDBOX_TEST_PASS=... bash tests/run-all.sh
#
# Needs on PATH: pass-sandbox (or PASS_SANDBOX), chrome-ctl/CHROME_CTL, tmux
# and the agent sandbox probe (SANDBOX_PROBE, default pi-sandbox-probe). On a
# VPS these come from the system; in the VM they are built with
# `nix build .#packages.aarch64-linux.{chrome-ctl,pi-sandbox-probe}`.
#
# Run it from a directory you do not mind scoping: the sandbox tests create a
# scope for the working directory (and grant one entry inside it).
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
fail=0
# agent-contract asserts what is true *inside* the sandbox, so it runs as the
# sandbox's command; the others drive things from the host side.
echo "=== sandbox/tests/agent-contract.sh (inside the sandbox)"
"${SANDBOX_PROBE:-pi-sandbox-probe}" "$here/sandbox/tests/agent-contract.sh" || fail=1
echo
for t in \
  browser/tests/chrome-e2e.sh \
  browser/tests/chrome-in-sandbox-e2e.sh \
  pass-sandbox/tests/pass-sandbox-e2e.sh \
  pass-sandbox/tests/pass-sandbox-web-e2e.sh \
  pass-sandbox/tests/visible-browser-gate-e2e.sh \
  pass-sandbox/tests/pinentry-pane-e2e.sh \
  pass-sandbox/tests/sandbox-secret-e2e.sh \
  pass-sandbox/tests/scope-lease-e2e.sh
do
  echo "=== $t"
  bash "$here/$t" || fail=1
  echo
done
[ "$fail" -eq 0 ] && echo "sandbox suite: PASS" || echo "sandbox suite: FAIL"
exit "$fail"
