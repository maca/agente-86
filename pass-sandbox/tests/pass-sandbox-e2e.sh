#!/usr/bin/env bash
# End-to-end test: pass-sandbox on Linux, including the passphrase prompt.
#
#   PASS_SANDBOX_TEST_PASS=... bash pass-sandbox/tests/pass-sandbox-e2e.sh
#
# What it proves, on a Linux host (the VM from nix/vm, or the VPS itself):
#   1. the gate daemon answers the CLI (systemd user service in systems/vps)
#   2. `init` sets up keyring + vault (idempotent: re-running repairs)
#   3. a write is public-key only (no prompt)
#   4. a read goes through the gate: the annotation reaches the dialog and the
#      passphrase prompt is answered on the invoking tty, yielding the secret
#   5. the audit log records the prompt
#
# The prompt needs a tty, so the read runs under `script` with the passphrase on
# stdin: that is what a human typing at the prompt does, reproducibly.
set -uo pipefail

PASS_WORD="${PASS_SANDBOX_TEST_PASS:?set PASS_SANDBOX_TEST_PASS (the vault passphrase)}"
ENTRY="${PASS_SANDBOX_TEST_ENTRY:-e2e-test}"
SECRET="${PASS_SANDBOX_TEST_SECRET:-sekrit-value-123}"
NAME="${PASS_SANDBOX_TEST_NAME:-e2e}"
EMAIL="${PASS_SANDBOX_TEST_EMAIL:-e2e@example.invalid}"
PB="${PASS_SANDBOX:-pass-sandbox}"

fail=0
step() { printf '%-46s' "$1"; }
ok()   { echo "ok ${1:-}"; }
bad()  { echo "FAIL ${1:-}"; fail=1; }

step "gate is up"
if "$PB" audit >/dev/null 2>&1 || "$PB" locked >/dev/null 2>&1; then ok; else bad "gate CLI unreachable"; fi

# init is a guided flow: it asks for the passphrase (twice) only when the
# keyring is new. Feed both, plus a stray newline for any other confirmation.
step "init (idempotent: repairs an existing setup)"
# init exits non-zero on a host with no pass store of its own (it cannot park the
# passphrase there), so the assertion is on what it set up.
printf '%s\n%s\n\n' "$PASS_WORD" "$PASS_WORD" \
  | "$PB" init --name "$NAME" --email "$EMAIL" >/tmp/pass-e2e-init.log 2>&1 || true
if [ -d "$HOME/.pass-sandbox/gnupg" ] && [ -d "$HOME/.pass-sandbox/vault" ]; then
  ok
else
  bad "$(tail -2 /tmp/pass-e2e-init.log)"
fi

step "write is public-key only (no prompt)"
if printf '%s\n' "$SECRET" | "$PB" insert -m "$ENTRY" >/tmp/pass-e2e-insert.log 2>&1; then
  ok
else
  bad "$(tail -1 /tmp/pass-e2e-insert.log)"
fi

step "read prompts and returns the secret"
# Drop any cached passphrase first, or the read is served silently and there is
# no dialog to assert on (a cached read is correct, just not what this tests).
# `gpg lock` covers the scopes; the vault's own agent needs killing, and its
# cache lives for max-cache-ttl (300s), which a test run easily falls inside.
"$PB" gpg lock >/dev/null 2>&1 || true
# gpgconf may not be on PATH at all (it is the CLI's dependency, not the
# system's): fall back to the store, where the agent it must kill lives.
GPGCONF="${GPGCONF:-$(command -v gpgconf || ls -d /nix/store/*-gnupg-*/bin/gpgconf 2>/dev/null | head -1)}"
[ -n "$GPGCONF" ] && "$GPGCONF" --homedir "$HOME/.pass-sandbox/gnupg" --kill gpg-agent >/dev/null 2>&1
sleep 1
before="$(wc -c < "$HOME/.pass-sandbox/audit.log" 2>/dev/null || echo 0)"
# `script` gives the command a pty (the prompt draws there) and forwards stdin.
# The secret is redirected to a file so the dialog and the answer stay apart.
rm -f /tmp/pass-e2e-secret.txt
# The pty needs a size: pinentry refuses a 0x0 terminal, and `script`'s is.
# The passphrase is typed after the dialog appears, like a person would.
( sleep 2; printf '%s\n' "$PASS_WORD" ) \
  | script -qec "stty rows 40 cols 120; TERM=xterm $PB show $ENTRY > /tmp/pass-e2e-secret.txt" /dev/null \
      >/tmp/pass-e2e-dialog.txt 2>&1
got="$(tr -d '\r' < /tmp/pass-e2e-secret.txt 2>/dev/null | head -1)"
if [ "$got" = "$SECRET" ]; then
  ok "secret returned"
else
  bad "got '${got:0:24}'"
fi

step "the dialog carried the gate's annotation"
if grep -q "key:" /tmp/pass-e2e-dialog.txt && grep -q "gpg says:" /tmp/pass-e2e-dialog.txt; then
  ok "$(grep -m1 'key:' /tmp/pass-e2e-dialog.txt | tr -d '\r')"
else
  bad "no annotation in the dialog"
fi

step "the request is highlighted (pinentry-tty renders ANSI)"
if grep -qF "$(printf '\033')[1;32m" /tmp/pass-e2e-dialog.txt; then
  ok
else
  bad "the request is not green"
fi

step "the prompt was recorded in the audit log"
after="$(wc -c < "$HOME/.pass-sandbox/audit.log" 2>/dev/null || echo 0)"
if [ "$after" -gt "$before" ]; then ok "$(tail -1 "$HOME/.pass-sandbox/audit.log" | cut -f3,4,8)"; else bad "no new audit line"; fi

if [ "$fail" -eq 0 ]; then echo "pass-sandbox-e2e: PASS"; else echo "pass-sandbox-e2e: FAIL"; fi
exit "$fail"
