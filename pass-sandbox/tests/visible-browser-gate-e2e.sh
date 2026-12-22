#!/usr/bin/env bash
set -euo pipefail

# Runs entirely with synthetic state; it never installs or drives a browser.
# The Sallyport status tool is enough to exercise the real broker and MCP path.

PORT="${VISIBLE_BROWSER_TEST_PORT:-$((20000 + ($$ % 20000)))}"
TEST_ROOT="${TEST_ROOT:-${TMPDIR:-/tmp}}"
tmp=$(mktemp -d "$TEST_ROOT/vbt.XXXXXX")
gate_pid=""
key=0123456789ab

cleanup() {
  if [ -f "$tmp/gate/browser/secret" ]; then
    HOME="$tmp" sallyport-daemon \
      --secret-file "$tmp/gate/browser/secret" \
      --port "$PORT" doctor --stop-broker >/dev/null 2>&1 || true
  fi
  if [ -n "$gate_pid" ]; then
    kill "$gate_pid" >/dev/null 2>&1 || true
    wait "$gate_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

HOME="$tmp" pass-sandbox-gate -sallyport-port "$PORT" >"$tmp/gate.out" 2>&1 &
gate_pid=$!
for _ in $(seq 1 100); do
  [ -S "$tmp/.pass-sandbox/gate.sock" ] && break
  sleep 0.1
done
[ -S "$tmp/.pass-sandbox/gate.sock" ]

HOME="$tmp" pass-sandbox-ctl --host prepare "$key" /tmp >/dev/null

if HOME="$tmp" PASS_SANDBOX_SCOPE_KEY="$key" browser-ctl status >/dev/null 2>&1; then
  echo "browser-ctl worked without a lease" >&2
  exit 1
fi

HOME="$tmp" pass-sandbox-ctl --host browserunlock "$key" 60
HOME="$tmp" PASS_SANDBOX_SCOPE_KEY="$key" browser-ctl status >"$tmp/status.json"
grep -q '"mode": "broker"' "$tmp/status.json"

HOME="$tmp" PASS_SANDBOX_SCOPE_KEY="$key" browser-ctl tools >"$tmp/tools.json"
grep -q '"name": "snapshot"' "$tmp/tools.json"
if grep -q '"name": "evaluate"' "$tmp/tools.json"; then
  echo "evaluate leaked through the tool filter" >&2
  exit 1
fi
if HOME="$tmp" PASS_SANDBOX_SCOPE_KEY="$key" browser-ctl call evaluate '{}' >/dev/null 2>&1; then
  echo "evaluate was allowed" >&2
  exit 1
fi

HOME="$tmp" pass-sandbox-ctl --host browserlock "$key"
HOME="$tmp" pass-sandbox-ctl --host browserstatus "$key" >"$tmp/locked"
grep -q 'lease:    locked' "$tmp/locked"
grep -q 'client:   stopped' "$tmp/locked"
if HOME="$tmp" PASS_SANDBOX_SCOPE_KEY="$key" browser-ctl status >/dev/null 2>&1; then
  echo "browser-ctl worked after lock" >&2
  exit 1
fi

HOME="$tmp" pass-sandbox-ctl --host browserunlock "$key" 1
HOME="$tmp" PASS_SANDBOX_SCOPE_KEY="$key" browser-ctl status >/dev/null
sleep 1.5
HOME="$tmp" pass-sandbox-ctl --host browserstatus "$key" >"$tmp/expired"
grep -q 'lease:    locked' "$tmp/expired"
grep -q 'client:   stopped' "$tmp/expired"
if HOME="$tmp" PASS_SANDBOX_SCOPE_KEY="$key" browser-ctl status >/dev/null 2>&1; then
  echo "browser-ctl worked after lease expiry" >&2
  exit 1
fi

printf 'visible-browser gate: broker, tool policy, lock and TTL passed\n'
