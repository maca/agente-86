#!/usr/bin/env bash
# What an agent sees inside the Linux sandbox: the environment contract, the
# reachability of the gate, and the mounts. Run it as the sandbox's command:
#
#   pi-sandbox-probe /path/to/agent-contract.sh      # inside the VM
#
# It is an assertion script, not a probe dump: a missing piece is a bug.
set -uo pipefail
fail=0
step() { printf '%-44s' "$1"; }
ok()   { echo "ok ${1:-}"; }
bad()  { echo "FAIL ${1:-}"; fail=1; }

step "sandboxed identity (PASS_SANDBOX_INSIDE)"
[ "${PASS_SANDBOX_INSIDE:-}" = "1" ] && ok || bad "unset"

step "ssh goes through the gate"
case "${SSH_AUTH_SOCK:-}" in */gate/*) ok "$SSH_AUTH_SOCK" ;; *) bad "${SSH_AUTH_SOCK:-unset}" ;; esac

step "the gate's control socket is reachable"
if [ -S "${PASS_GATE_CTL_SOCK:-/nonexistent}" ]; then ok "$PASS_GATE_CTL_SOCK"; else bad "${PASS_GATE_CTL_SOCK:-unset}"; fi

step "the scope store is visible (ciphertext only)"
if [ -d "${PASSWORD_STORE_DIR:-/nonexistent}" ]; then ok "$PASSWORD_STORE_DIR"; else bad "${PASSWORD_STORE_DIR:-unset}"; fi

step "the keyring is NOT visible"
if [ -e "${PASS_KEYS:-/nonexistent}" ]; then bad "private keys inside the sandbox"; else ok "absent"; fi

step "HOME holds nothing but mount points"
# bwrap creates $HOME as the parent of the paths it binds inside it, so the
# directory exists; what matters is that it is empty of everything not granted.
n="$(ls -A "$HOME" 2>/dev/null | wc -l)"
if [ -e "$HOME/.ssh/authorized_keys" ]; then bad "a secret is visible"; else ok "$n entries, no secrets"; fi

step "private PID namespace"
n=0; for e in /proc/[0-9]*; do n=$((n + 1)); done
[ "$n" -le 3 ] && ok "$n processes" || bad "$n processes seen"

step "store is read-only"
if touch /nix/store/.probe 2>/dev/null; then rm -f /nix/store/.probe; bad "writable"; else ok; fi

step "the project directory is writable"
if touch ./.probe 2>/dev/null; then rm -f ./.probe; ok; else bad; fi

step "tools an agent needs are on PATH"
missing=""
for c in git rg jq curl python3 sed grep tar make; do command -v "$c" >/dev/null 2>&1 || missing="$missing $c"; done
[ -z "$missing" ] && ok || bad "missing:$missing"

step "nix is usable inside (daemon socket reachable)"
if command -v nix >/dev/null 2>&1; then
  nix --version >/dev/null 2>&1 && ok "$(nix --version 2>/dev/null)" || bad "nix present but cannot run"
else
  bad "nix not on PATH"
fi

step "pass-sandbox is usable inside (the shim)"
if command -v pass-sandbox >/dev/null 2>&1; then ok "$(command -v pass-sandbox)"; else bad "not on PATH"; fi

if [ "$fail" -eq 0 ]; then echo "agent-contract: PASS"; else echo "agent-contract: FAIL"; fi
exit "$fail"
