#!/usr/bin/env bash
# pi in tmux, end to end: the window label and the ctrl-g split-pane editor,
# both of which need the host-side watchers (harness/pi-panes.nix) that
# pi-sandbox starts outside the sandbox.
#
#   bash harness/tests/pi-panes-e2e.sh
#
# A private tmux server with the user's own config runs pi-sandbox in a pane,
# and the test drives it with send-keys, the way a person would:
#   - the window label (@pi_state/@pi_name/@pi_where) appears once pi is up;
#   - ctrl-g opens helix in a split of the same window, on pi's prompt file;
#     text typed and saved there comes back into pi's input;
#   - with PI_PANES_PROMPT=1 (needs a model login), the prompt is sent and the
#     label goes working -> ready;
#   - quitting pi clears the label and removes the rendezvous and the
#     session's temp dir.
#
# Needs on PATH: pi-sandbox, tmux. Runs in a scratch project directory.
set -uo pipefail

SOCK="pi-panes-$$"
T() { tmux -L "$SOCK" "$@"; }
PROJECT="$(mktemp -d /tmp/pi-panes-XXXXXX)"
git -C "$PROJECT" init -q
fail=0
step() { printf '%-56s' "$1"; }
ok()   { echo "ok ${1:-}"; }
bad()  { echo "FAIL ${1:-}"; fail=1; }
opt()  { T show -pv -t "$PI_PANE" "$1" 2>/dev/null || true; }
until_() {  # SECONDS 'SHELL TEST': until the test holds, re-evaluated each time
  local n=$(( $1 * 5 ))
  for _ in $(seq 1 "$n"); do eval "$2" && return 0; sleep 0.2; done
  return 1
}
panes() { T display -p -t t:0 '#{window_panes}'; }
screen() { T capture-pane -p -t "$1" 2>/dev/null | tr -s ' '; }
cleanup() { T kill-server 2>/dev/null; rm -rf "$PROJECT"; }
trap cleanup EXIT

T -f "$HOME/.config/tmux/tmux.conf" new-session -d -s t -x 200 -y 50 -c "$PROJECT"
PI_PANE="$(T display -p -t t:0 '#{pane_id}')"
T send-keys -t "$PI_PANE" 'pi-sandbox' Enter

step "pi starts and reports its label"
if until_ 90 '[ "$(opt @pi_state)" = ready ]'; then
  ok "$(opt @pi_state) · $(opt @pi_name) · $(opt @pi_where)"
else
  bad "no @pi_state after 90s; pane: $(screen "$PI_PANE" | grep -v '^ *$' | tail -3 | tr '\n' '|')"
fi

step "the label is the theme's, not a title"
label="$(T display -p -t t:0 "$(T show -gwv window-status-format)" | sed -E ':a; s/(^|[^#])#\[[^]]*\]/\1/; ta')"
case "$label" in *"✓ $(opt @pi_name)"*) ok "[$label]" ;; *) bad "[$label]" ;; esac

RDV="$(ls -d /tmp/pi-pane.* 2>/dev/null | while read -r d; do
  [ -p "$d/status" ] && echo "$d"; done | tail -1)"
INNER_TMP="$(ls -d /tmp/pi-sandbox-inner.* 2>/dev/null | tail -1)"

step "ctrl-g opens helix in a split of pi's window"
T send-keys -t "$PI_PANE" C-g
if until_ 15 '[ "$(panes)" = 2 ]'; then
  ED="$(T list-panes -t t:0 -F '#{pane_id} #{pane_current_command}' | grep -v "^$PI_PANE " | head -1)"
  ED_PANE="${ED%% *}"
  case "$ED" in *hx*|*helix*) ok "$ED" ;; *) ok "pane $ED (command not hx yet)" ;; esac
else
  bad "still $(T display -p -t t:0 '#{window_panes}') pane(s); pi: $(screen "$PI_PANE" | grep -v '^ *$' | tail -2 | tr '\n' '|')"
  ED_PANE=""
fi

step "text saved in helix comes back into pi"
if [ -n "$ED_PANE" ]; then
  sleep 1.5   # helix draws first
  T send-keys -t "$ED_PANE" i 'reply with the word panes-ok' Escape
  T send-keys -t "$ED_PANE" ':wq' Enter
  if until_ 15 '[ "$(panes)" = 1 ]' \
     && until_ 10 'screen "$PI_PANE" | grep -q panes-ok'; then
    ok "split closed, text in pi's editor"
  else
    bad "panes=$(T display -p -t t:0 '#{window_panes}'); pi: $(screen "$PI_PANE" | grep -v '^ *$' | tail -3 | tr '\n' '|')"
  fi
else
  bad "no editor pane"
fi

step "switching panes switches the label (pi's vs the shell's)"
SPLIT="$(T split-window -v -d -P -F '#{pane_id}' -t "$PI_PANE" -c "$PROJECT" sh)"
# pane_current_command is /proc/<tcgetpgrp>/cmdline: for a moment after
# split-window that is tmux's not-yet-exec'd fork child, and it reads "tmux".
for _ in $(seq 1 50); do
  [ "$(T display -p -t "$SPLIT" '#{pane_current_command}')" != "tmux" ] && break
  sleep 0.1
done
T select-pane -t "$SPLIT"
lbl="$(T display -p -t t:0 "$(T show -gwv window-status-format)" | sed -E ':a; s/(^|[^#])#\[[^]]*\]/\1/; ta')"
case "$lbl" in *">_ "*) ok "[$lbl]" ;; *) bad "[$lbl]" ;; esac
T select-pane -t "$PI_PANE"
lbl="$(T display -p -t t:0 "$(T show -gwv window-status-format)" | sed -E ':a; s/(^|[^#])#\[[^]]*\]/\1/; ta')"
case "$lbl" in *">_ "*) bad "[$lbl]" ;; *) ok "[$lbl]" ;; esac
T kill-pane -t "$SPLIT"

if [ "${PI_PANES_PROMPT:-0}" = 1 ]; then
  step "sending it: the label goes working, then ready"
  T send-keys -t "$PI_PANE" Enter
  if until_ 20 '[ "$(opt @pi_state)" = working ]' && until_ 180 '[ "$(opt @pi_state)" = ready ]'; then
    ok
  else
    bad "state stuck at [$(opt @pi_state)]"
  fi
fi

step "quitting pi clears the label and its temp state"
T send-keys -t "$PI_PANE" C-c
sleep 0.5
T send-keys -t "$PI_PANE" C-c
sleep 0.5
T send-keys -t "$PI_PANE" C-d
if until_ 20 '[ -z "$(opt @pi_state)" ]'; then
  gone=1
  for d in "$RDV" "$INNER_TMP"; do
    [ -n "$d" ] && until_ 70 '[ ! -e "$d" ]' || gone=0
  done
  [ "$gone" = 1 ] && ok "label cleared, $RDV and $INNER_TMP removed" \
    || bad "label cleared, but left behind: $(ls -d "$RDV" "$INNER_TMP" 2>/dev/null | tr '\n' ' ')"
else
  bad "label still [$(opt @pi_state)] 20s after quitting"
fi

[ "$fail" -eq 0 ] && echo "pi-panes-e2e: PASS" || echo "pi-panes-e2e: FAIL"
exit "$fail"
