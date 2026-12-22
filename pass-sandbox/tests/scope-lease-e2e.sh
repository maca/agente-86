#!/usr/bin/env bash
# A directory's grants live exactly as long as its sandboxes (the gate's
# leases.go): the scope survives while a session runs and through a relaunch
# inside the grace, and is removed - grants and all - once the last session
# here has been gone for the grace (60s, polled every 10s).
#
#   bash pass-sandbox/tests/scope-lease-e2e.sh
#
# Sessions are killed with SIGKILL on their whole process group: the lease has
# to be noticed from the kernel, not from an exit trap. Takes about 3 minutes,
# most of it the real grace.
#
# Needs on PATH: pass-sandbox (or PASS_SANDBOX) and the agent sandbox probe
# (SANDBOX_PROBE, default pi-sandbox-probe). Needs no passphrase: nothing is
# decrypted, only granted.
set -uo pipefail

ENTRY="${PASS_SANDBOX_TEST_ENTRY:-e2e-test}"
SECRET="${PASS_SANDBOX_TEST_SECRET:-sekrit-value-123}"
PROBE="${SANDBOX_PROBE:-pi-sandbox-probe}"
PB="${PASS_SANDBOX:-pass-sandbox}"
ROOT="$HOME/.pass-sandbox"
PROJECT="$(cd "$(mktemp -d /tmp/sandbox-lease-XXXXXX)" && pwd -P)"
fail=0
step() { printf '%-58s' "$1"; }
ok()   { echo "ok ${1:-}"; }
bad()  { echo "FAIL ${1:-}"; fail=1; }

# The scope key is whichever manifest names this directory.
scope_key() {
  local m
  for m in "$ROOT"/scopes/*/manifest; do
    grep -q "$PROJECT" "$m" 2>/dev/null && { basename "$(dirname "$m")"; return; }
  done
}
# A session: the probe as its own process group, so one kill takes it all.
session() {
  (cd "$PROJECT" && setsid "$PROBE" sh -c 'sleep 600' </dev/null >/dev/null 2>&1) &
  # setsid execs (a background job is not a group leader): $! leads the group.
  echo $!
}
leases() { ls "$ROOT/gate/leases/$KEY" 2>/dev/null | wc -l | tr -d ' '; }
wait_leases() {  # N: until the gate holds N leases on the scope (20s)
  local _
  for _ in $(seq 1 100); do [ "$(leases)" = "$1" ] && return 0; sleep 0.2; done
  return 1
}
granted() { [ -f "$ROOT/scopes/$KEY/manifest" ] && grep -q "$ENTRY" "$ROOT/scopes/$KEY/manifest"; }

step "the entry exists in the vault"
if "$PB" locked 2>/dev/null | grep -qx "$ENTRY" || printf '%s\n' "$SECRET" | "$PB" insert -m "$ENTRY" >/dev/null 2>&1; then
  ok
else
  bad "not in the vault and could not be written"
fi

step "grant it to this directory (host side, creates the scope)"
(cd "$PROJECT" && "$PB" unlock "$ENTRY" >/tmp/sl-unlock.log 2>&1) || bad "$(tail -1 /tmp/sl-unlock.log)"
KEY="$(scope_key)"
[ -n "$KEY" ] && granted && ok "scope $KEY" || bad "no scope with the grant"

step "a session takes a lease on its launcher"
s1="$(session)"
wait_leases 1 && ok "$(ls "$ROOT/gate/leases/$KEY")" || bad "no lease after 20s (is the gate run with -pass-sandbox?)"

step "SIGKILL it; the scope stays inside the grace"
kill -9 -- "-$s1" 2>/dev/null
killed=$(date +%s)
sleep 20
granted && ok || bad "cleared before the grace ran out"

step "a relaunch inside the grace takes a new lease"
s2="$(session)"
wait_leases 1 && ok || bad "no lease for the relaunch"

step "the relaunch keeps the grants past the first grace"
sleep $(( 80 - ($(date +%s) - killed) ))
granted && ok "$(( $(date +%s) - killed ))s after the first kill" || bad "cleared under a live session"

step "SIGKILL the last session; the scope is cleared"
kill -9 -- "-$s2" 2>/dev/null
gone=""
for _ in $(seq 1 110); do
  [ -d "$ROOT/scopes/$KEY" ] || { gone=1; break; }
  sleep 1
done
[ -n "$gone" ] && ok "after $(( $(date +%s) - killed ))s" || bad "scope still there 110s after the last session"

step "nothing of it is left at the gate"
[ ! -e "$ROOT/gate/leases/$KEY" ] && grep -q "cleared scope $KEY" "$ROOT/gate.log" \
  && ok || bad "lease dir or gate log line missing"

step "the vault still has the entry (only the grant went)"
"$PB" locked 2>/dev/null | grep -qx "$ENTRY" && ok || bad "the vault copy is gone"

rm -rf "$PROJECT"
[ "$fail" -eq 0 ] && echo "scope-lease-e2e: PASS" || echo "scope-lease-e2e: FAIL"
exit "$fail"
