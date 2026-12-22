#!/usr/bin/env bash
# The passphrase prompt, under tmux.
#
#   bash pass-sandbox/tests/pinentry-pane-e2e.sh
#
# Two things this guards:
#   1. the dialog gets a pane of its own with room for the prompt;
#   2. when the terminal pinentry cannot draw and the fallback answers instead,
#      the fallback's passphrase is the reply to GETPIN. A second backend's greeting that
#      nobody reads shifts every reply by one, so the proxy reads a stale OK for
#      GETPIN and reports an empty passphrase — gpg's "No passphrase given",
#      even though the passphrase was typed correctly.
#
# It drives the proxy the way gpg-agent does: one command, then read until
# OK/ERR, and the GETPIN passphrase is the D line of *GETPIN's* reply.
#
# Needs: tmux, an initialized ~/.pass-sandbox (pass-sandbox init, which
# pass-sandbox-e2e runs before this), and the installed pass-sandbox-pinentry.
set -uo pipefail

ROOT="${HOME:?}/.pass-sandbox"
PROXY="$(readlink -f "$ROOT/pinentry/host/pinentry" 2>/dev/null || true)"
if [ -z "$PROXY" ] || [ ! -r "$PROXY" ]; then
  echo "pinentry-pane-e2e: no proxy at $ROOT/pinentry/host/pinentry (run pass-sandbox init)"
  exit 1
fi
command -v tmux >/dev/null 2>&1 || { echo "pinentry-pane-e2e: no tmux"; exit 1; }

export TMUX_TMPDIR="${TMUX_TMPDIR:-/tmp}"
S="pinentry-pane-$$"
WORK="$(mktemp -d /tmp/pinentry-pane-XXXXXX)"
export FAKE_TERM_OUT="$WORK/term.out" FAKE_FALLBACK_OUT="$WORK/fallback.out" FAKE_DESC_OUT="$WORK/desc.out"
fail=0
step() { printf '%-58s' "$1"; }
ok()   { echo "ok ${1:-}"; }
bad()  { echo "FAIL ${1:-}"; fail=1; }
# shellcheck disable=SC2317  # ran from the trap string
cleanup() { tmux -L "$S" kill-server 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

# The terminal pinentry: records the pty it was aimed at, then answers GETPIN.
cat > "$WORK/term-ok" <<'SH'
#!/usr/bin/env bash
echo "OK Pleased to meet you"
while IFS= read -r line; do
  case "$line" in
    OPTION\ ttyname=*)
      t="${line#OPTION ttyname=}"
      printf '%s %s\n' "$t" "$(stty -F "$t" size 2>/dev/null)" > "$FAKE_TERM_OUT"
      echo OK ;;
    SETDESC\ *) printf '%s\n' "${line#SETDESC }" > "$FAKE_DESC_OUT"; echo OK ;;
    GETPIN*) echo "D term-passphrase"; echo OK ;;
    BYE*) echo OK; break ;;
    *) echo OK ;;
  esac
done
SH
# The terminal pinentry that cannot draw.
cat > "$WORK/term-fail" <<'SH'
#!/usr/bin/env bash
echo "OK Pleased to meet you"
while IFS= read -r line; do
  case "$line" in GETPIN*) echo "ERR 83886381 Screen or window too small" ;; BYE*) echo OK; break ;; *) echo OK ;; esac
done
SH
# The fallback (the asking tty).
cat > "$WORK/fallback" <<'SH'
#!/usr/bin/env bash
echo "FALLBACK" >> "$FAKE_FALLBACK_OUT"
echo "OK Pleased to meet you"
while IFS= read -r line; do
  case "$line" in SETDESC\ *) printf '%s\n' "${line#SETDESC }" > "$FAKE_DESC_OUT"; echo OK ;; GETPIN*) echo "D fallback-passphrase"; echo OK ;; BYE*) echo OK; break ;; *) echo OK ;; esac
done
SH
chmod +x "$WORK/term-ok" "$WORK/term-fail" "$WORK/fallback"

# The proxy runs under a private HOME: it takes its scope from the name of the
# directory it was invoked from and writes its scratch there, so that directory
# must exist (and the real ~/.pass-sandbox is left alone).
PROBE_HOME="$WORK/home"
ROLE="$PROBE_HOME/.pass-sandbox/pinentry/probe"
mkdir -p "$ROLE"
sed -e "s|^TERMINAL_PINENTRY=.*|TERMINAL_PINENTRY=$WORK/term-ok|" \
    -e "s|^FALLBACK_PINENTRY=.*|FALLBACK_PINENTRY=$WORK/fallback|" "$PROXY" > "$ROLE/pinentry"
chmod +x "$ROLE/pinentry"

# A 50-row window, asking from its only pane: the dialog takes a small split
# below it (like ctrl-g does), so the pane above keeps most of its lines.
tmux -L "$S" -f /dev/null new-session -d -x 100 -y 50 -s t
ASK="$(tmux -L "$S" list-panes -t t:0 -F '#{pane_id}' | head -1)"
ASK_TTY="$(tmux -L "$S" display-message -p -t "$ASK" '#{pane_tty}')"

GP_PASS=""; GP_ERR=""
drive() {
  : > "$FAKE_TERM_OUT"; : > "$FAKE_FALLBACK_OUT"; : > "$FAKE_DESC_OUT"
  GP_PASS=""; GP_ERR=""
  coproc PX { HOME="$PROBE_HOME" exec "$ROLE/pinentry"; }
  IFS= read -r _ <&"${PX[0]}" || true   # greeting
  gpc() {
    printf '%s\n' "$1" >&"${PX[1]}"
    local r
    while IFS= read -r r <&"${PX[0]}"; do
      case "$r" in D\ *) GP_PASS="${r#D }" ;; OK*) GP_ERR="OK"; return 0 ;; ERR*) GP_ERR="$r"; return 0 ;; esac
    done
    return 1
  }
  gpc "OPTION ttyname=$ASK_TTY" || true
  gpc "SETDESC probe" || true
  gpc "GETPIN" || true
  gpc "BYE" || true
  kill "$PX_PID" 2>/dev/null
  wait "$PX_PID" 2>/dev/null || true
}

drive
step "the terminal pinentry drew in a pane of its own"
if [ -s "$FAKE_TERM_OUT" ]; then ok "$(cat "$FAKE_TERM_OUT")"; else bad "never aimed at a pane"; fi

step "the dialog took a small split, not the window"
room="$(awk '{print $2"x"$3}' "$FAKE_TERM_OUT" 2>/dev/null)"
if [ -z "$room" ]; then
  bad "no pty size recorded"
else
  r="${room%x*}"; c="${room#*x}"
  if [ "$r" -ge 5 ] && [ "$r" -le 25 ] && [ "$c" -ge 40 ]; then ok "$room"; else bad "pane ${room} (want a small fraction of 50)"; fi
fi

step "the fallback was not reached"
if [ -s "$FAKE_FALLBACK_OUT" ]; then bad "fallback used"; else ok; fi

step "GETPIN's reply is the passphrase"
if [ "$GP_PASS" = "term-passphrase" ]; then ok; else bad "reply ${GP_ERR}, passphrase='${GP_PASS}'"; fi

step "the terminal pinentry gets the styled annotation"
if LC_ALL=C grep -q $'\033' "$FAKE_DESC_OUT"; then ok; else bad "no SGR in the description"; fi

step "the asking pane keeps its lines"
if [ "$(tmux -L "$S" list-panes -t t:0 -F '#{pane_id}' | wc -l | tr -d ' ')" = 1 ]; then
  ok
else
  bad "panes: $(tmux -L "$S" list-panes -t t:0 -F '#{pane_id}' | tr '\n' ' ')"
fi

# The terminal pinentry refuses: the fallback answers, and its passphrase must be
# the GETPIN reply.
sed -e "s|^TERMINAL_PINENTRY=.*|TERMINAL_PINENTRY=$WORK/term-fail|" \
    -e "s|^FALLBACK_PINENTRY=.*|FALLBACK_PINENTRY=$WORK/fallback|" "$PROXY" > "$ROLE/pinentry"
chmod +x "$ROLE/pinentry"
drive

step "a terminal pinentry that cannot draw hands off to the fallback"
if [ -s "$FAKE_FALLBACK_OUT" ]; then ok; else bad "fallback not reached"; fi

step "the failed terminal attempt never reaches the client"
if [ "$GP_ERR" = "OK" ]; then ok; else bad "client saw ${GP_ERR}"; fi

step "GETPIN's reply is the fallback's passphrase, not an empty OK"
if [ "$GP_PASS" = "fallback-passphrase" ]; then ok; else bad "passphrase='${GP_PASS}'"; fi

# macOS's order (GUI_FIRST=1): the GUI pinentry answers and no pane is made.
sed -e 's|^GUI_FIRST=.*|GUI_FIRST="1"|' \
    -e "s|^TERMINAL_PINENTRY=.*|TERMINAL_PINENTRY=$WORK/term-ok|" \
    -e "s|^FALLBACK_PINENTRY=.*|FALLBACK_PINENTRY=$WORK/fallback|" "$PROXY" > "$ROLE/pinentry"
chmod +x "$ROLE/pinentry"
drive

step "GUI_FIRST: the GUI pinentry answers, no pane is made"
if [ ! -s "$FAKE_TERM_OUT" ] && [ -s "$FAKE_FALLBACK_OUT" ]; then ok; else bad "pane=$(cat "$FAKE_TERM_OUT" 2>/dev/null)"; fi

step "GUI_FIRST: GETPIN's reply is the GUI's passphrase"
if [ "$GP_PASS" = "fallback-passphrase" ]; then ok; else bad "reply ${GP_ERR}, passphrase='${GP_PASS}'"; fi

step "GUI_FIRST: the GUI dialog gets plain text (no SGR)"
if LC_ALL=C grep -q $'\033' "$FAKE_DESC_OUT"; then bad "ANSI escapes in the GUI description"; else ok; fi

# A GUI pinentry that cannot start (no greeting) still reaches the pane.
printf '#!/usr/bin/env bash\nexit 1\n' > "$WORK/gui-dead"
chmod +x "$WORK/gui-dead"
sed -e 's|^GUI_FIRST=.*|GUI_FIRST="1"|' \
    -e "s|^TERMINAL_PINENTRY=.*|TERMINAL_PINENTRY=$WORK/term-ok|" \
    -e "s|^FALLBACK_PINENTRY=.*|FALLBACK_PINENTRY=$WORK/gui-dead|" "$PROXY" > "$ROLE/pinentry"
chmod +x "$ROLE/pinentry"
drive

step "GUI_FIRST: a GUI pinentry that cannot start reaches the pane"
if [ -s "$FAKE_TERM_OUT" ]; then ok; else bad "no pane prompt"; fi

step "GUI_FIRST: the pane's passphrase is the reply"
if [ "$GP_PASS" = "term-passphrase" ]; then ok; else bad "reply ${GP_ERR}, passphrase='${GP_PASS}'"; fi

# Asked from an ssh login (`ssh -t host 'pass-sandbox unlock …'`): the person is
# at the far end, so the terminal answers even with GUI_FIRST. The login is a
# pane whose process descends from a program named like sshd; `; :` keeps bash
# from exec'ing sleep, so the sshd-named parent stays in the chain.
cp "$(command -v bash)" "$WORK/sshd-probe"
tmux -L "$S" new-window -d -t t:1 "$WORK/sshd-probe -c 'sleep 600; :'"
SSH_PANE="$(tmux -L "$S" list-panes -t t:1 -F '#{pane_id}' | head -1)"
SSH_TTY_NAME="$(tmux -L "$S" display-message -p -t "$SSH_PANE" '#{pane_tty}')"
sed -e 's|^GUI_FIRST=.*|GUI_FIRST="1"|' \
    -e "s|^TERMINAL_PINENTRY=.*|TERMINAL_PINENTRY=$WORK/term-ok|" \
    -e "s|^FALLBACK_PINENTRY=.*|FALLBACK_PINENTRY=$WORK/fallback|" "$PROXY" > "$ROLE/pinentry"
chmod +x "$ROLE/pinentry"
LOCAL_TTY="$ASK_TTY"
ASK_TTY="$SSH_TTY_NAME"
drive
ASK_TTY="$LOCAL_TTY"

step "GUI_FIRST, ssh login: the terminal answers, not the GUI"
if [ -s "$FAKE_TERM_OUT" ] && [ ! -s "$FAKE_FALLBACK_OUT" ]; then ok; else bad "gui=$(cat "$FAKE_FALLBACK_OUT" 2>/dev/null)"; fi

step "GUI_FIRST, ssh login: the terminal's passphrase is the reply"
if [ "$GP_PASS" = "term-passphrase" ]; then ok; else bad "reply ${GP_ERR}, passphrase='${GP_PASS}'"; fi

if [ "$fail" -eq 0 ]; then echo "pinentry-pane-e2e: PASS"; else echo "pinentry-pane-e2e: FAIL"; fi
exit "$fail"
