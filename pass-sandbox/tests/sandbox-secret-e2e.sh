#!/usr/bin/env bash
# The whole loop on Linux: an agent INSIDE the bwrap sandbox reads a secret
# through the gate, and answers the passphrase prompt that the gate raises.
#
#   PASS_SANDBOX_TEST_PASS=... bash pass-sandbox/tests/sandbox-secret-e2e.sh
#
# What it exercises, in order: the vault entry is granted to the directory
# (creating that directory's scope), the agent sandbox starts with only that
# scope's gate sockets and store visible, `pass-sandbox show` inside goes
# through the shim to the gate, the gate's annotation reaches the dialog, the
# passphrase is typed on the sandbox's tty, and the plaintext comes back. What
# stays sealed: the vault catalog is listable (ls/locked) but its ungranted
# entries are never readable — not by show, not through a planted link.
#
# Needs on PATH: pass-sandbox (or PASS_SANDBOX) and the agent sandbox probe
# (SANDBOX_PROBE, default pi-sandbox-probe).
set -uo pipefail

PASS_WORD="${PASS_SANDBOX_TEST_PASS:?set PASS_SANDBOX_TEST_PASS}"
ENTRY="${PASS_SANDBOX_TEST_ENTRY:-e2e-test}"
SECRET="${PASS_SANDBOX_TEST_SECRET:-sekrit-value-123}"
ENTRY2="${PASS_SANDBOX_TEST_ENTRY2:-e2e-test-locked}"
PROBE="${SANDBOX_PROBE:-pi-sandbox-probe}"
PB="${PASS_SANDBOX:-pass-sandbox}"
PROJECT="$(mktemp -d /tmp/sandbox-secret-XXXXXX)"
fail=0
step() { printf '%-50s' "$1"; }
ok()   { echo "ok ${1:-}"; }
bad()  { echo "FAIL ${1:-}"; fail=1; }

step "the entry exists in the vault"
if "$PB" locked 2>/dev/null | grep -qx "$ENTRY" || printf '%s\n' "$SECRET" | "$PB" insert -m "$ENTRY" >/dev/null 2>&1; then
  ok
else
  bad "not in the vault and could not be written"
fi

step "grant it to this directory (host side, creates the scope)"
if (cd "$PROJECT" && "$PB" unlock "$ENTRY" >/tmp/ss-unlock.log 2>&1); then ok; else bad "$(tail -1 /tmp/ss-unlock.log)"; fi

# What the agent runs inside: the command an agent would actually type.
cat > "$PROJECT/read.sh" <<INNER
#!/bin/sh
PASS_SANDBOX_JUSTIFY='e2e: read the granted entry for the test' pass-sandbox show $ENTRY > "$PROJECT/secret.out" 2>"$PROJECT/secret.err"
echo "inner-exit=\$?" > "$PROJECT/inner.rc"
INNER
chmod +x "$PROJECT/read.sh"

step "in the sandbox: reach the gate and answer its prompt"
# `script` gives the whole sandbox a sized pty: pinentry refuses a 0x0 terminal,
# and the sandbox's own tty (which the gate prompts on) is that pty. The
# passphrase is typed after the dialog appears, as a person would.
( sleep 4; printf '%s\n' "$PASS_WORD" ) \
  | script -qec "stty rows 40 cols 120; cd '$PROJECT' && TERM=xterm '$PROBE' '$PROJECT/read.sh'" /dev/null \
      >/tmp/ss-sandbox.log 2>&1
if grep -q "inner-exit=0" "$PROJECT/inner.rc" 2>/dev/null; then
  ok "inner command succeeded"
else
  bad "$(tr -d '\r' < "$PROJECT/secret.err" 2>/dev/null | head -2 | tr '\n' ' ')"
fi

step "the plaintext came back through the gate"
got="$(tr -d '\r' < "$PROJECT/secret.out" 2>/dev/null | head -1)"
[ "$got" = "$SECRET" ] && ok "secret returned" || bad "got '${got:0:24}'"

step "the dialog carried the gate's annotation"
if grep -q "key:" /tmp/ss-sandbox.log && grep -q "gpg says:" /tmp/ss-sandbox.log; then
  ok "$(grep -m1 'key:' /tmp/ss-sandbox.log | tr -d '\r')"
else
  bad "no annotation"
fi

step "the dialog carried the agent's justification"
if grep -q "because:" /tmp/ss-sandbox.log; then
  ok "$(grep -m1 'because:' /tmp/ss-sandbox.log | tr -d '\r')"
else
  bad "no because: line in the dialog"
fi

step "the prompt was recorded in the audit log"
if tail -3 "$HOME/.pass-sandbox/audit.log" 2>/dev/null | grep -q "ok("; then ok; else bad "no recent ok entry"; fi

step 'ls inside the sandbox lists the granted entry'
# The store is sealed, so ls must list through the gate.
cat > "$PROJECT/ls.sh" <<INNER
#!/bin/sh
pass-sandbox ls > "$PROJECT/ls.out" 2>"$PROJECT/ls.err"
echo "ls-exit=\$?" > "$PROJECT/ls.rc"
INNER
chmod +x "$PROJECT/ls.sh"
script -qec "stty rows 40 cols 120; cd '$PROJECT' && TERM=xterm '$PROBE' '$PROJECT/ls.sh'" /dev/null \
  >/tmp/ss-ls.log 2>&1 </dev/null
if grep -qF "$ENTRY" "$PROJECT/ls.out" 2>/dev/null; then
  ok "$(grep -m1 -F "$ENTRY" "$PROJECT/ls.out" | tr -d '\r')"
else
  bad "$(tr -d '\r' < "$PROJECT/ls.err" 2>/dev/null | head -1)"
fi

step "a second entry sits in the vault, ungranted here"
if "$PB" locked 2>/dev/null | grep -qx "$ENTRY2" || printf '%s\n' "$SECRET-locked" | "$PB" insert -m "$ENTRY2" >/dev/null 2>&1; then
  ok
else
  bad "not in the vault and could not be written"
fi

step 'in the sandbox: the catalog lists what stays locked'
cat > "$PROJECT/catalog.sh" <<INNER
#!/bin/sh
pass-sandbox locked > "$PROJECT/locked.out" 2>"$PROJECT/locked.err"
echo "locked-exit=\$?" > "$PROJECT/locked.rc"
pass-sandbox find '' > "$PROJECT/find.out" 2>"$PROJECT/find.err"
echo "find-exit=\$?" > "$PROJECT/find.rc"
pass-sandbox ls > "$PROJECT/ls2.out" 2>"$PROJECT/ls2.err"
echo "ls2-exit=\$?" > "$PROJECT/ls2.rc"
INNER
chmod +x "$PROJECT/catalog.sh"
script -qec "stty rows 40 cols 120; cd '$PROJECT' && TERM=xterm '$PROBE' '$PROJECT/catalog.sh'" /dev/null \
  >/tmp/ss-catalog.log 2>&1 </dev/null
if grep -qx "$ENTRY2" "$PROJECT/locked.out" 2>/dev/null \
   && ! grep -qF "$ENTRY2" "$PROJECT/find.out" 2>/dev/null \
   && grep -F "$ENTRY2" "$PROJECT/ls2.out" 2>/dev/null | grep -q '🔒'; then
  ok "locked is listed, find omits it, ls marks it"
else
  bad "$(tr -d '\r' < "$PROJECT/locked.err" "$PROJECT/find.err" "$PROJECT/ls2.err" 2>/dev/null | head -1)"
fi

step 'in the sandbox: show on a locked entry is refused, no dialog'
cat > "$PROJECT/refuse.sh" <<INNER
#!/bin/sh
PASS_SANDBOX_JUSTIFY='e2e: try to read an entry this directory is not granted' pass-sandbox show $ENTRY2 > "$PROJECT/refuse.out" 2>"$PROJECT/refuse.err"
echo "refuse-exit=\$?" > "$PROJECT/refuse.rc"
INNER
chmod +x "$PROJECT/refuse.sh"
script -qec "stty rows 40 cols 120; cd '$PROJECT' && TERM=xterm '$PROBE' '$PROJECT/refuse.sh'" /dev/null \
  >/tmp/ss-refuse.log 2>&1 </dev/null
if [ "$(tr -d '\r' < "$PROJECT/refuse.rc" 2>/dev/null)" != "refuse-exit=0" ] \
   && ! grep -qF "$SECRET" "$PROJECT/refuse.out" 2>/dev/null \
   && grep -q 'unlock' "$PROJECT/refuse.err" 2>/dev/null \
   && ! grep -q 'key:' /tmp/ss-refuse.log; then
  ok "refused with the unlock remedy, nothing shown"
else
  bad "$(tr -d '\r' < "$PROJECT/refuse.err" 2>/dev/null | head -1)"
fi

step 'a link planted into the vault is refused, no dialog'
# The scope store is host-writable, so this is the tampering the read path
# must survive: a granted-looking name whose file is the vault's ciphertext.
key=""
for m in "$HOME"/.pass-sandbox/scopes/*/manifest; do
  [ -f "$m" ] && grep -qF "$PROJECT" "$m" && key="$(basename "$(dirname "$m")")"
done
if [ -n "$key" ]; then
  ln -sf "$HOME/.pass-sandbox/vault/$ENTRY2.gpg" "$HOME/.pass-sandbox/scopes/$key/pass/sneaky.gpg"
  cat > "$PROJECT/sneaky.sh" <<INNER
#!/bin/sh
pass-sandbox show sneaky > "$PROJECT/sneaky.out" 2>"$PROJECT/sneaky.err"
echo "sneaky-exit=\$?" > "$PROJECT/sneaky.rc"
INNER
  chmod +x "$PROJECT/sneaky.sh"
  script -qec "stty rows 40 cols 120; cd '$PROJECT' && TERM=xterm '$PROBE' '$PROJECT/sneaky.sh'" /dev/null \
    >/tmp/ss-sneaky.log 2>&1 </dev/null
  rm -f "$HOME/.pass-sandbox/scopes/$key/pass/sneaky.gpg"
  if [ "$(tr -d '\r' < "$PROJECT/sneaky.rc" 2>/dev/null)" != "sneaky-exit=0" ] \
     && ! grep -qF "$SECRET" "$PROJECT/sneaky.out" 2>/dev/null \
     && ! grep -q 'key:' /tmp/ss-sneaky.log; then
    ok "nothing decrypted through the link"
  else
    bad "$(tr -d '\r' < "$PROJECT/sneaky.err" 2>/dev/null | head -1)"
  fi
else
  bad "no scope manifest names $PROJECT"
fi

step 'a read is silent inside a gpg unlock window'
# Cold again, one pinentry opens the window, then a read with no passphrase on
# stdin must still succeed and show no dialog.
(cd "$PROJECT" && "$PB" gpg lock) >/dev/null 2>&1 || true
rm -f "$PROJECT/secret.out" "$PROJECT/inner.rc"
( sleep 3; printf '%s\n' "$PASS_WORD" ) \
  | script -qec "stty rows 40 cols 120; cd '$PROJECT' && TERM=xterm '$PB' gpg unlock -t 60" /dev/null \
      >/tmp/ss-unlock.log 2>&1
if grep -q "reads are silent" /tmp/ss-unlock.log; then
  TO=""; command -v timeout >/dev/null 2>&1 && TO="timeout 120"
  $TO script -qec "stty rows 40 cols 120; cd '$PROJECT' && TERM=xterm '$PROBE' '$PROJECT/read.sh'" /dev/null \
      >/tmp/ss-window.log 2>&1 </dev/null
  got="$(tr -d '\r' < "$PROJECT/secret.out" 2>/dev/null | head -1)"
  if [ "$got" = "$SECRET" ] && ! grep -q "key:" /tmp/ss-window.log; then
    ok "no dialog on the read"
  else
    bad "the window did not silence the read (got '${got:0:24}')"
  fi
else
  bad "$(tail -2 /tmp/ss-unlock.log | tr -d '\r' | tr '\n' ' ')"
fi

step 'a read is silent inside a per-entry unlock window'
# Cold again, one pinentry at unlock time, then reads of that entry — and no
# other — need neither passphrase nor approval until the window lapses.
(cd "$PROJECT" && "$PB" gpg lock) >/dev/null 2>&1 || true
rm -f "$PROJECT/secret.out" "$PROJECT/inner.rc"
( sleep 3; printf '%s\n' "$PASS_WORD" ) \
  | script -qec "stty rows 40 cols 120; cd '$PROJECT' && TERM=xterm '$PB' unlock -t 60 '$ENTRY'" /dev/null \
      >/tmp/ss-unlock.log 2>&1
if grep -q "need no approval" /tmp/ss-unlock.log; then
  TO=""; command -v timeout >/dev/null 2>&1 && TO="timeout 120"
  $TO script -qec "stty rows 40 cols 120; cd '$PROJECT' && TERM=xterm '$PROBE' '$PROJECT/read.sh'" /dev/null \
      >/tmp/ss-window.log 2>&1 </dev/null
  got="$(tr -d '\r' < "$PROJECT/secret.out" 2>/dev/null | head -1)"
  if [ "$got" = "$SECRET" ] && ! grep -q "key:" /tmp/ss-window.log; then
    ok "no dialog on the read"
  else
    bad "the entry window did not silence the read (got '${got:0:24}')"
  fi
else
  bad "$(tail -2 /tmp/ss-unlock.log | tr -d '\r' | tr '\n' ' ')"
fi

rm -rf "$PROJECT"
[ "$fail" -eq 0 ] && echo "sandbox-secret-e2e: PASS" || echo "sandbox-secret-e2e: FAIL"
exit "$fail"
