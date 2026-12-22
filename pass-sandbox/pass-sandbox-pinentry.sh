#!/usr/bin/env bash
# pass-sandbox-pinentry — a pinentry proxy that annotates every dialog with the
# host-side facts of the request, and records every prompt in an audit log.
#
# WHY THE PATH CARRIES THE CONTEXT: gpg-agent execs `pinentry-program` as
# argv[0] only (agent/call-pinentry.c does no word splitting) and hands the child
# a filtered environment (standard session names plus DISPLAY, XAUTHORITY and
# PINENTRY_USER_DATA).  Neither can carry a per-scope annotation, so the PATH
# does: `apply_agent_conf` plants
#
#   ~/.pass-sandbox/pinentry/<scope-key>/pinentry -> this script
#   ~/.pass-sandbox/pinentry/host/pinentry        -> this script  (shared keyring)
#
# and points pinentry-program at it; we read our own directory name back.  That
# tree is outside every sandbox's grant, so a sandbox cannot retarget the prompt
# at another scope.
#
# The scope and the key are derived host-side and presented as fact;
# as fact; PINENTRY_USER_DATA comes from the sandboxed client and is labelled a
# claim.  The annotation is an aid, not a boundary — a process inside the sandbox
# can run its own pinentry and show whatever it likes; the passphrase dialog
# remains the gate.
#
# HAND SHAKE: libassuan reads the pinentry's greeting when it connects and waits
# only a few seconds for it, but the real pinentry's start-up can outlast
# that.  So we answer the greeting ourselves, immediately, and consume the real
# pinentry's own greeting at spawn (LAZY SPAWN below).
#
# ~/.pass-sandbox/pinentry.log records every spawn (argv, the child's greeting,
# per-command replies, exit status, stderr) so a prompt that misbehaves can be
# diagnosed from the file rather than by guessing.  It never records passphrase
# data: replies are logged by status, not by content.

set +e

# TERMINAL_PINENTRY draws in the pane that asked, else on the asking tty;
# FALLBACK_PINENTRY is the GUI dialog on macOS, where it is asked first.
TERMINAL_PINENTRY="@pinentry_terminal@"
FALLBACK_PINENTRY="@pinentry_fallback@"
GUI_FIRST="@gui_first@"
REAL_PINENTRY=""
ARGS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --pinentry) FALLBACK_PINENTRY="${2:-}"; shift 2 || break ;;
    --pinentry=*) FALLBACK_PINENTRY="${1#--pinentry=}"; shift ;;
    *) ARGS+=( "$1" ); shift ;;   # gpg-agent may pass --display and friends
  esac
done

ROOT="${HOME:-}/.pass-sandbox"
LOG="$ROOT/audit.log"
PINLOG="$ROOT/pinentry.log"
LOG_MAX=1048576
# libassuan refuses a SETDESC line past ~1000 bytes ("Line passed to IPC too
# long"), and the annotation is one such line. Escaping only lengthens it, so
# this is the byte budget for the escaped argument.
ANNOT_MAX=950

pmlog() {
  local ts
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
  mkdir -p "$ROOT" 2>/dev/null
  if [ -f "$PINLOG" ] && [ "$(wc -c < "$PINLOG" 2>/dev/null || printf 0)" -gt 262144 ]; then
    mv -f "$PINLOG" "$PINLOG.1" 2>/dev/null
  fi
  printf '%s\t%s\n' "$ts" "$*" >> "$PINLOG" 2>/dev/null
  chmod 600 "$PINLOG" 2>/dev/null
}

# ── context from our invocation path ──────────────────────────────────────
# The role is the directory name: `host` for the shared keyring, otherwise the
# scope key.  `scope <key>` is only a last resort — the directory is written to
# `where` next to the role symlink by apply_agent_conf (and read from the
# manifest, for role dirs created before that), because gpg-agent hands pinentry
# a FILTERED environment and the manifest is not readable from a sandbox.
SELF="$(basename "$(dirname "$0")")"
case "$SELF" in
  host) ROLE="host keyring (vault)" ;;
  [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f])
    ROLE=""
    WHERE="$ROOT/pinentry/$SELF/where"
    if [ -r "$WHERE" ]; then ROLE="$(head -n 1 "$WHERE" 2>/dev/null)"; fi
    if [ -z "$ROLE" ]; then
      MANIFEST="$ROOT/scopes/$SELF/manifest"
      if [ -r "$MANIFEST" ]; then
        while IFS=$'\t' read -r mk mv; do
          if [ "$mk" = "dir" ] && [ -n "$mv" ]; then ROLE="$mv"; break; fi
        done < "$MANIFEST"
      fi
    fi
    [ -n "$ROLE" ] || ROLE="scope $SELF"
    ;;
  *) ROLE="pass-sandbox (unknown scope)" ;;
esac

# ── Assuan string escaping: spaces are literal in a command argument, but %
#    and the line terminators are not ─────────────────────────────────────
esc() {
  local s="$1" cut
  s="${s//%/%25}"
  s="${s//$'\n'/%0A}"
  s="${s//$'\r'/%0D}"
  # Bounded to a line libassuan will take. A cut at a line boundary (%0A) never
  # splits an escape sequence; the fallbacks trim a partial %XX at the cut.
  local LC_ALL=C
  if [ "${#s}" -gt "$ANNOT_MAX" ]; then
    cut="${s:0:$ANNOT_MAX}"
    case "$cut" in
      *%0A*) cut="${cut%\%0A*}" ;;
      *%[0-9A-Fa-f]) cut="${cut%\%[0-9A-Fa-f]}" ;;
      *%) cut="${cut%\%}" ;;
    esac
    s="$cut%0A…"
  fi
  printf '%s' "$s"
}

# ── One line, always.  The annotation's other lines are host facts (which
#    directory, which key), so a value able to carry a newline could forge one.
#    The client's claim is exactly such a value, and it arrives two ways (the
#    filtered PINENTRY_USER_DATA env and OPTION pinentry-user-data=), so this is
#    applied where it is used, not where it is read.  esc() then encodes the
#    protocol, which keeps a literal "%0A" literal rather than a line break.
flat() {
  local s="$1" out="" i=0 c
  while [ "$i" -lt "${#s}" ]; do
    c="${s:i:1}"
    case "$c" in
      $'\t'|$'\n'|$'\r') c=" " ;;
      [[:cntrl:]]) c="" ;;
    esac
    out="$out$c"
    i=$((i + 1))
  done
  printf '%s' "$out"
}

unesc() {
  local s="$1" out="" i=0 c h
  while [ "$i" -lt "${#s}" ]; do
    c="${s:i:1}"
    if [ "$c" = "%" ]; then
      h="${s:i+1:2}"
      if [[ "$h" =~ ^[0-9A-Fa-f]{2}$ ]]; then
        printf -v c '%b' "\\x$h"
        out="$out$c"
        i=$((i + 3))
        continue
      fi
    fi
    out="$out$c"
    i=$((i + 1))
  done
  printf '%s' "$out"
}

CLAIM="${PINENTRY_USER_DATA:-}"
NONCE=""
REQ=""
GRIP=""
LAST_DESC=""
KIND=""

# ── what the request says ───────────────────────────────────────────────
# Only the host-side gate reaches this agent any more, so what arrives here is
# a host fact rather than a sandbox claim. Its first line may carry a marker
# ("#<nonce>") the gate uses to learn whether a dialog was really shown; the
# rest is the gate's own annotation (command, tool call, what is being done).
#
# flat() and delabel() are still applied, as defence in depth: a value that
# could carry a newline, or the words of one of our own labelled lines, could
# otherwise decorate the dialog with lines that look like ours.
split_request() {
  local v="$1"
  NONCE=""
  REQ=""
  case "$v" in
    '#'*$'\n'*)
      NONCE="${v%%$'\n'*}"; NONCE="${NONCE#\#}"
      REQ="${v#*$'\n'}"
      ;;
    '#'*) NONCE="${v#\#}" ;;
    *) REQ="$v" ;;
  esac
  case "$NONCE" in
    *[!0-9a-f]*|'') NONCE="" ;;
  esac
  [ "${#NONCE}" -le 32 ] || NONCE=""
}

# Neutralise anything that could pass for one of our own labelled lines. A
# label only counts at a word start — the request arrives flattened, so a
# forged label is always space-separated — which is what keeps `darwin:` and
# `join:` intact while ` command:` becomes ` command;`. Bash's own case
# folding, so the proxy still depends on coreutils alone.
delabel() {
  local s=" $1" lab
  for lab in pi-sandbox pass-sandbox command because via running use in key note "gpg says"; do
    s="${s// $lab:/ $lab;}"
    s="${s// ${lab^}:/ ${lab^};}"
    s="${s// ${lab^^}:/ ${lab^^};}"
  done
  printf '%s' "${s# }"
}

# One line per request line, each flattened and de-labelled.
clean_request() {
  local v="$1" line out=""
  while [ -n "$v" ]; do
    line="${v%%$'\n'*}"
    if [ "$v" = "$line" ]; then v=""; else v="${v#*$'\n'}"; fi
    # Flatten only. delabel() is NOT applied here: these lines are the gate's
    # own labels, and stripping their colons turns `command:` into `command;`.
    # A value that could impersonate one is neutralised at its source (the
    # gate's Flatten) and again on gpg's description below.
    line="$(flat "$line")"
    line="${line# }"
    [ -n "$line" ] || continue
    out="${out:+$out$'\n'}$line"
  done
  printf '%s' "$out"
}

split_request "$CLAIM"
REQ="$(clean_request "$REQ")"

# The gate writes the annotation to a file in our OWN role directory just
# before it runs gpg. It does not travel through gpg or gpg-agent at all, so
# their env plumbing cannot drop it — and the directory is host-only, so a
# sandbox cannot write it. What reaches the dialog is what the gate composed
# from the kernel, and nothing else. Anything arriving through
# PINENTRY_USER_DATA is only a fallback for host-side commands.
load_request() {
  local f="$ROOT/pinentry/$SELF/request" v
  [ -r "$f" ] || return 0
  v="$(cat "$f" 2>/dev/null)"
  [ -n "$v" ] || return 0
  split_request "$v"
  REQ="$(clean_request "$REQ")"
}
load_request

# The annotation.  It is applied to the agent's own SETDESC, in place: the
# command sequence pinentry sees must stay byte-for-byte what gpg-agent sends
# (adding commands around GETPIN makes pinentry-mac re-initialise its dialog
# with a field that no longer has focus, and keystrokes are then lost).
#
# The order is deliberate: the command first, then the host-derived header and
# key, then gpg's own description as ONE line marked `gpg says:`, then the rest
# of the gate's annotation. The command is the evidence the approval rests on,
# so it leads. Gpg describes the key with text built from the key's user ID,
# which is not ours to vouch for — so it is flattened (its %0A unescaped first,
# or the line structure survives as literal text) and its label words
# neutralised.
# The dialog: the scope header, the key and gpg's prompt, then the gate's
# annotation with the command first. pinentry-tty prints the description
# verbatim, so ANSI survives, and this is the last place the text is assembled —
# flat strips control characters, so styling cannot come from the gate. Each
# value is coloured by its parameter so the eye can pick one line out of the
# block; a label is never the thing to read, so it stays dim.
ANSI_RESET=$'\033[0m'
ANSI_DIM=$'\033[2m'
ANSI_GREEN=$'\033[1;32m'
ANSI_YELLOW=$'\033[1;33m'
ANSI_CYAN=$'\033[1;36m'
ANSI_MAGENTA=$'\033[1;35m'
ANSI_BLUE=$'\033[1;34m'
ANSI_BOLD=$'\033[1m'

param_color() {
  case "$1" in
    action)  printf '%s' "$ANSI_GREEN" ;;
    command) printf '%s' "$ANSI_YELLOW" ;;
    because) printf '%s' "$ANSI_BOLD" ;;
    prog)    printf '%s' "$ANSI_CYAN" ;;
    from)    printf '%s' "$ANSI_MAGENTA" ;;
    running) printf '%s' "$ANSI_BLUE" ;;
  esac
}

field() { printf '%s%-12s%s%s' "$ANSI_DIM" "$1" "$ANSI_RESET" "$2"; }

# clamp_mid shortens a value to a byte budget, keeping both ends: for a command
# the start names the tool and the end carries the message.
clamp_mid() {
  local s="$1" max="$2" LC_ALL=C head tail
  [ "${#s}" -le "$max" ] && { printf '%s' "$s"; return 0; }
  head=$(( (max - 1) / 2 ))
  tail=$(( max - 1 - head ))
  printf '%s…%s' "${s:0:$head}" "${s:${#s}-$tail}"
}

# One `label: value` line, styled. A bare line is the host-side claim — the
# action itself — so it wears the action's green; a label that is not a plain
# word passes through unchanged.
style_line() {
  local line="$1" label value color
  case "$line" in
    *:*) ;;
    *) printf '%s%s%s' "$ANSI_GREEN" "$line" "$ANSI_RESET"; return 0 ;;
  esac
  label="${line%%:*}"
  case "$label" in
    ''|*[!A-Za-z0-9_-]*) printf '%s' "$line"; return 0 ;;
  esac
  value="${line#*:}"
  value="${value#"${value%%[! ]*}"}"   # the gate's own column padding
  [ -n "$value" ] || { printf '%s' "$line"; return 0; }
  # The command and the justification are the lines that grow without bound,
  # and the Assuan line they travel in has a ceiling; keep both ends of each
  # inside it. The pane copy is not clamped (see prompt_start).
  case "$label" in
    command) value="$(clamp_mid "$value" 480)" ;;
    because) value="$(clamp_mid "$value" 400)" ;;
  esac
  color="$(param_color "$label")"
  if [ -n "$color" ]; then
    printf '%s%-12s%s%s%s%s' "$ANSI_DIM" "$label:" "$ANSI_RESET" "$color" "$value" "$ANSI_RESET"
  else
    printf '%s%-12s%s%s' "$ANSI_DIM" "$label:" "$ANSI_RESET" "$value"
  fi
}

style_request() {
  local req="$1" line out=""
  while [ -n "$req" ]; do
    if [ "$req" = "${req#*$'\n'}" ]; then line="$req"; req=""
    else line="${req%%$'\n'*}"; req="${req#*$'\n'}"; fi
    [ -n "$line" ] || continue
    out="${out:+$out$'\n'}$(style_line "$line")"
  done
  printf '%s' "$out"
}

# split_command pulls the command and the agent's justification out of the
# gate's annotation so both can lead the dialog whatever order the gate emits
# them in. CMD/WHY get the lines, REQ_REST the remaining facts.
split_command() {
  local req="$1" line out=""
  CMD=""
  WHY=""
  while [ -n "$req" ]; do
    if [ "$req" = "${req#*$'\n'}" ]; then line="$req"; req=""
    else line="${req%%$'\n'*}"; req="${req#*$'\n'}"; fi
    case "$line" in
      command:*) CMD="$line" ;;
      because:*) WHY="$line" ;;
      *) out="${out:+$out$'\n'}$line" ;;
    esac
  done
  REQ_REST="$out"
}

build_annot() {
  local a desc ev="$ROOT/pinentry/$SELF/evidence"
  # When the gate left rendered evidence, the dialog IS that block (multi-line,
  # coloured); otherwise fall back to the flat request fields. The evidence
  # already carries the command, the justification and the host facts.
  a=""
  if [ -s "$ev" ]; then
    a="$(cat "$ev")"
  else
    split_command "$REQ"
    [ -n "$CMD" ] && a="$(style_line "$CMD")"
    [ -n "$WHY" ] && a="${a:+$a$'\n'}$(style_line "$WHY")"
  fi
  a="${a:+$a$'\n'}$(field 'pi-sandbox:' "$(flat "$ROLE")")"
  if [ -n "$GRIP" ]; then
    a="$a"$'\n'"$(field 'key:' "${GRIP:0:8}")"
  fi
  if [ -n "$LAST_DESC" ]; then
    desc="$(delabel "$(flat "$(unesc "$LAST_DESC")")")"
    desc="$(clamp_mid "$desc" 300)"
    a="$a"$'\n'"$(field 'gpg says:' "$desc")"
  fi
  if [ ! -s "$ev" ] && [ -n "$REQ_REST" ]; then
    a="$a"$'\n\n'"$(style_request "$REQ_REST")"
  fi
  esc "$a"
}

# One row of the audit log. Same eight columns the gate writes, so both can be
# read together:
#   ts | scope | kind | object | command | running | via | result
# This side fills in scope (from our own path), kind (a prompt), object (the
# key) and the outcome. The gate adds the rows that name the command.
log_line() {  # KIND RESULT
  local kind="$1" result="$2" ts
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
  mkdir -p "$ROOT" 2>/dev/null
  chmod 700 "$ROOT" 2>/dev/null
  if [ -f "$LOG" ] && [ "$(wc -c < "$LOG" 2>/dev/null || printf 0)" -gt "$LOG_MAX" ]; then
    mv -f "$LOG" "$LOG.1" 2>/dev/null
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$ts" "$(flat "$ROLE")" "$kind" "${GRIP:0:8}" "$(flat "$REQ")" "" "" "$result" >> "$LOG" 2>/dev/null
  chmod 600 "$LOG" 2>/dev/null
}

fail() {
  pmlog "FAIL: $1"
  # Also in the audit log, so `pass-sandbox audit` shows a prompt that never
  # made it to the dialog ("failed") and not just an empty history.
  log_line "${KIND:-handshake}" "failed"
  printf 'ERR 1 pass-sandbox-pinentry: %s\n' "$1"
  exit 1
}

# ── proxy ─────────────────────────────────────────────────────────────────
pmlog "spawn: tty=$TERMINAL_PINENTRY gui=$FALLBACK_PINENTRY args=[${ARGS[*]-}] role=$ROLE"

# Answer gpg-agent now (see HAND SHAKE above); the real pinentry's greeting is
# consumed on the way to the first command.
printf 'OK Pleased to meet you\n'

# LAZY SPAWN: the backend is picked at the first GETPIN/CONFIRM/GETINFO — the
# first moment OPTION ttyname= (the asking pane's tty) is known. Commands that
# arrive earlier are OK'd by us and buffered; on spawn they are replayed
# byte-for-byte (the ttyname OPTION among them — that is how the terminal
# pinentry learns which pane to draw on).
SPAWNED=0
BUFFER=()
IN=""; OUT=""; PE_PID=""
TTYNAME=""
GREETED=0
ensure_greeted() {
  [ "$GREETED" -eq 1 ] && return 0
  local g
  if IFS= read -r -t "${1:-60}" g <&"$IN"; then
    GREETED=1
    pmlog "child-greeting: ${g:0:120}"
    return 0
  fi
  return 1
}

RESULT=""
SAW_DATA=0
D_LEN=0
# While HOLD is set, a reply line is kept in HELD instead of being sent on: a
# prompt the terminal backend may not be able to draw must not reach gpg-agent
# before the fallback has had its say (an ERR ends the request).
HOLD=0
HELD=()
pump() {  # read one reply: status lines, then OK or ERR
  local r
  RESULT=""
  SAW_DATA=0
  D_LEN=0
  while IFS= read -r r <&"$IN"; do
    if [ "$HOLD" -eq 1 ]; then HELD+=( "$r" ); else printf '%s\n' "$r"; fi
    case "$r" in
      D\ *) SAW_DATA=1; D_LEN=$(( ${#r} > 2 ? ${#r} - 2 : 0 )) ;;
      OK*) RESULT="ok"; return 0 ;;
      ERR*) RESULT="$r"; return 0 ;;
    esac
  done
  return 1
}

# retty rewrites a ttyname command to the tty we actually draw on, and drops
# the SGR styling for the GUI pinentry, which shows the escapes as text.
retty() {
  case "$1" in
    OPTION\ ttyname=*) [ -n "$DRAW_TTY" ] && printf 'OPTION ttyname=%s' "$DRAW_TTY" || printf '%s' "$1" ;;
    SETDESC\ *) if gui_backend; then printf 'SETDESC %s' "$(plain "${1#SETDESC }")"; else printf '%s' "$1"; fi ;;
    *) printf '%s' "$1" ;;
  esac
}

gui_backend() { [ "$GUI_FIRST" = 1 ] && [ "$REAL_PINENTRY" = "$FALLBACK_PINENTRY" ]; }

plain() {
  local s="$1" pre rest
  while [[ "$s" == *$'\033['* ]]; do
    pre="${s%%$'\033['*}"
    rest="${s#*$'\033['}"
    s="$pre${rest#*m}"
  done
  printf '%s' "$s"
}

fwd() {
  local l
  l="$(retty "$1")"
  # State commands, replayed if the backend is replaced (gui_backend).
  case "$l" in
    GETPIN*|CONFIRM*|BYE*|RESET*) : ;;
    *) [ "$RECORD" -eq 1 ] && REPLAY+=( "$l" ) ;;
  esac
  printf '%s\n' "$l" >&"$OUT" || return 1
  pump
}

# pump without relaying the child's replies (used to replay BUFFER on spawn).
pump_q() {
  local r
  RESULT=""
  while IFS= read -r r <&"$IN"; do
    case "$r" in
      OK*) RESULT="ok"; return 0 ;;
      ERR*) RESULT="$r"; return 0 ;;
    esac
  done
  return 1
}

# ── prompt pane: draw the terminal pinentry in a pane of its own ─────────
# The asking pane's tty belongs to whatever TUI runs there (pi redraws over the
# dialog and eats its keystrokes), so the dialog gets a pane split BELOW it, in
# tmux or Rex, whichever owns the asking tty (tmux is asked first, so tmux
# inside a Rex pane splits the tmux pane): a split is sized predictably (a
# popup is clamped to the window and can come out smaller than pinentry-curses
# accepts), keys go to the focused new pane, and the TUI above is undisturbed.
# OPTION ttyname is rewritten to that pane's pty; ⚠ and the bell still mark the
# asking pane. Fallback: the asking tty. Both clients are probed, not pinned: a
# nix-store tmux can refuse a running server over a protocol mismatch, and a
# remote host's tmux is wherever it is.
DRAW_TTY=""
MUX=""
SPLIT_PANE=""
PROMPT_LINES=""
PROMPT_COLS=""
PROMPT_TERM=""
TMUXB=""
PANE=""
TMUXS=""
REXB=""
REPLAY=()
RECORD=1

tmux_bin() {
  local t
  # The user from $HOME when $USER is unset: gpg-agent keeps the environment
  # it was started in, and one started by an activation script has no USER.
  for t in ${TMUX_BIN:+"$TMUX_BIN"} "/etc/profiles/per-user/${USER:-${LOGNAME:-${HOME##*/}}}/bin/tmux" \
           "$HOME/.nix-profile/bin/tmux" /run/current-system/sw/bin/tmux /opt/homebrew/bin/tmux /usr/local/bin/tmux /usr/bin/tmux; do
    [ -n "$t" ] && [ -x "$t" ] && { printf '%s' "$t"; return 0; }
  done
  return 1
}

rex_bin() {
  local r helper="Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
  for r in ${REX_BIN:+"$REX_BIN"} "/etc/profiles/per-user/${USER:-${LOGNAME:-${HOME##*/}}}/bin/rex" \
           "$HOME/.nix-profile/bin/rex" "$HOME/Applications/Home Manager Apps/$helper" "/Applications/$helper"; do
    [ -n "$r" ] && [ -x "$r" ] && { printf '%s' "$r"; return 0; }
  done
  return 1
}

# A prompt never starts a Rex server.
rx() { "$REXB" --autostart=false --timeout 5s "$@"; }

# MUX + PANE for TTYNAME: the tmux pane, else the Rex block, that owns it.
resolve_pane() {
  [ -n "$PANE" ] && return 0
  if resolve_tmux; then MUX=tmux; elif resolve_rex; then MUX=rex; else return 1; fi
}

# REXB + PANE, the Rex block for TTYNAME. Rex cannot be asked which block owns
# a tty, so each local terminal block is asked for the process it started, and
# that process's tty compared. Only placed blocks on this host: a remote
# block's pid names a process elsewhere (the gate's rex.go does the same).
resolve_rex() {
  local host s id pid t
  REXB="$(rex_bin)" || return 1
  host="$(rx whoami --json 2>/dev/null | jq -r '.host_id // empty')"
  [ -n "$host" ] || return 1
  for s in $(rx ls --json 2>/dev/null | jq -r '.sessions[]?.session_id'); do
    for id in $(rx block ls -s "$s" --json 2>/dev/null | jq -r --arg h "$host" \
        '.blocks[]? | select(.creator_name == "com.superlogical.terminal" and .host_id == $h and .placement == "placed") | .block_id'); do
      pid="$(rx block call -b "$id" process 2>/dev/null | jq -r '.child.pid // empty')"
      [ -n "$pid" ] || continue
      t="$(ps -o tty= -p "$pid" 2>/dev/null)"
      [ "/dev/${t// /}" = "$TTYNAME" ] && { PANE="$id"; return 0; }
    done
  done
  return 1
}

# Is a Rex app attached from another machine? Its person is not at this
# screen, so a GUI dialog would wait unseen. The server records each client's
# peer from the socket: a remote app reaches it through sshd's forwarding, a
# local one is Rex.app itself.
rex_remote_attached() {
  local p c
  [ -n "$REXB" ] || REXB="$(rex_bin)" || return 1
  for p in $(rx client ls --json 2>/dev/null | jq -r '.clients[]?
      | select(.info.kind == "app" and .connection_state == "connected" and (.session_ids // [] | length) > 0)
      | if .principal.transport == "unix" then .principal.pid else "remote" end'); do
    [ "$p" = remote ] && return 0
    while [ "${p:-0}" -gt 1 ] 2>/dev/null; do
      c="$(ps -o comm= -p "$p" 2>/dev/null)"
      case "${c##*/}" in sshd*) return 0 ;; esac
      p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"
    done
  done
  return 1
}

# Is the asking tty an ssh login? Its person is at the far end of that ssh, so
# a GUI dialog here would wait unseen, and the passphrase belongs on that tty.
# Any process on the tty descending from sshd counts; an outgoing `ssh` does not.
ssh_tty() {
  local p c
  [ -n "$TTYNAME" ] || return 1
  for p in $(ps -o pid= -t "${TTYNAME#/dev/}" 2>/dev/null); do
    while [ "${p:-0}" -gt 1 ] 2>/dev/null; do
      c="$(ps -o comm= -p "$p" 2>/dev/null)"
      case "${c##*/}" in sshd*) return 0 ;; esac
      p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"
    done
  done
  return 1
}

# TMUXB + TMUXS (the server's socket) + PANE for TTYNAME; no-op when not under
# tmux. Every server of this user is asked - the default one and any -L one -
# because gpg-agent's environment names whichever pane started it, not the one
# asking now (the gate's dialog.go does the same).
resolve_tmux() {
  local pt pid sock
  TMUXB="$(tmux_bin)" || return 1
  # Where tmux keeps sockets depends on TMUX_TMPDIR in the user's login
  # environment (secureSocket: $XDG_RUNTIME_DIR on Linux), which gpg-agent's
  # does not carry; so every place tmux can use. $EUID, a builtin: gpg-agent
  # gives this a bare PATH.
  # A dir seen twice is asked twice; the first match ends the search anyway.
  for sock in "${TMUX_TMPDIR:-/nonexistent}/tmux-$EUID"/* "${XDG_RUNTIME_DIR:-/nonexistent}/tmux-$EUID"/* \
              "/run/user/$EUID/tmux-$EUID"/* "/tmp/tmux-$EUID"/*; do
    [ -S "$sock" ] || continue
    while read -r pt pid; do
      [ "$pt" = "$TTYNAME" ] && { PANE="$pid"; TMUXS="$sock"; break; }
    done <<EOF
$("$TMUXB" -S "$sock" list-panes -a -F '#{pane_tty} #{pane_id}' 2>/dev/null)
EOF
    [ -n "$PANE" ] && break
  done
  [ -n "$PANE" ]
}

# tmux on the server the asking pane is on.
tmx() { "$TMUXB" -S "$TMUXS" "$@"; }

# Rows and columns of a tty, "" when unreadable: GNU stty takes -F, BSD -f.
tty_size() {
  stty -F "$1" size 2>/dev/null || stty -f "$1" size 2>/dev/null
}

# rex_ratio SIZE: PINENTRY_PANE_SIZE as the share of the asking block a Rex
# split takes. tmux's two forms are accepted: "35%", or a line count.
rex_ratio() {
  local n="$1" r c
  case "$n" in
    *%) n="${n%\%}" ;;
    *)
      read -r r c <<< "$(tty_size "$TTYNAME")" || true
      if [ "${r:-0}" -gt 0 ] 2>/dev/null; then n=$(( n * 100 / r )); else n=35; fi ;;
  esac
  [ "$n" -ge 1 ] 2>/dev/null || n=35
  [ "$n" -le 99 ] || n=99
  printf '%s' "$n"
}

prompt_start() {
  local f i r c sz size note report
  resolve_pane || return 1
  f="$ROOT/pinentry/$SELF/split"
  rm -f "$f"
  # The prompt pane's label while it waits: `#` doubled and no trailing `;`,
  # as for every tmux label value.
  note="pass-sandbox: $(flat "$ROLE")"
  while [[ "$note" == *";" ]]; do note="${note%;}"; done
  # A small pane below the asking one, exactly how ctrl-g opens the editor
  # (PINENTRY_PANE_SIZE, default 35%): pinentry-tty is line-based and needs a
  # handful of rows, not the window, so the pane above keeps its lines. Unzoom
  # first, or the split replaces the layout instead of dividing it.
  size="${PINENTRY_PANE_SIZE:-@pinentry_pane_size@}"
  # /bin/sh by path: gpg-agent's PATH need not have sh, and the pane does not
  # get ours (tmux gives it this client's environment, Rex its own).
  # shellcheck disable=SC2016  # $1 is the inner sh's, not ours
  report='printf "%s\n%s\n" "$(tty)" "$TERM" > "$1"; exec sleep 7200'
  if [ "$MUX" = rex ]; then
    rx zoom "$PANE" --off >/dev/null 2>&1
    SPLIT_PANE="$(rx split -b "$PANE" --split=below --ratio "$(rex_ratio "$size")" \
      --shell=none --label "$note" --json -- /bin/sh -c "$report" sh "$f" 2>/dev/null \
      | jq -r '.block_ids[0] // empty')"
  else
    tmx if-shell -F -t "$PANE" '#{window_zoomed_flag}' "resize-pane -Z -t $PANE" 2>/dev/null || true
    SPLIT_PANE="$(tmx split-window -v -l "$size" -t "$PANE" -P -F '#{pane_id}' -- \
      /bin/sh -c "$report" sh "$f" 2>/dev/null)"
  fi
  [ -n "$SPLIT_PANE" ] || return 1
  for i in $(seq 1 20); do
    [ -s "$f" ] && break
    sleep 0.1
  done
  exec 9< "$f" 2>/dev/null || { prompt_close; return 1; }
  IFS= read -r DRAW_TTY <&9 || DRAW_TTY=""
  IFS= read -r PROMPT_TERM <&9 || PROMPT_TERM=""
  exec 9<&-
  if [ -z "$DRAW_TTY" ] || [ ! -w "$DRAW_TTY" ]; then
    pmlog "prompt: no pty in $SPLIT_PANE"
    prompt_close
    return 1
  fi
  # pinentry-tty is line-based: no screen minimum, so any pane works.
  sz="$(tty_size "$DRAW_TTY")"
  read -r r c <<< "$sz" || true
  PROMPT_LINES="${r:-}"; PROMPT_COLS="${c:-}"
  # Under tmux the prompt pane labels itself while it waits (@pi_attention, see
  # home/programs/tmux-theme.nix): a pane option, so the window's other panes
  # keep their own labels and focus switching stays contextual. prompt_close
  # clears it. Rex took the label with the split.
  [ "$MUX" = tmux ] && tmx set -p -t "$SPLIT_PANE" @pi_attention "${note//#/##}" 2>/dev/null
  pmlog "prompt: $DRAW_TTY ($MUX pane $SPLIT_PANE, from $PANE) size=${r}x${c} term=${PROMPT_TERM:-unknown}"
}

# Called from the EXIT trap string, which shellcheck cannot see.
# shellcheck disable=SC2317
prompt_close() {
  if [ -n "$SPLIT_PANE" ]; then
    if [ "$MUX" = rex ]; then
      rx block close "$SPLIT_PANE" >/dev/null 2>&1
    else
      tmx set -pu -t "$SPLIT_PANE" @pi_attention 2>/dev/null
      tmx kill-pane -t "$SPLIT_PANE" 2>/dev/null
    fi
  fi
  SPLIT_PANE=""
  # The pane is gone: a fallback pinentry must not be aimed at its dead pty,
  # and the retry must not take a live terminal dialog for granted.
  DRAW_TTY=""; PROMPT_LINES=""; PROMPT_COLS=""; PROMPT_TERM=""
}

spawn() {
  [ "$SPAWNED" -eq 1 ] && return 0
  # macOS: the GUI dialog first; only one that cannot be shown reaches the pane.
  # Asked from an ssh login, or with a Rex app attached over ssh, the terminal
  # comes first, and the dialog is the last resort.
  local gui_first="$GUI_FIRST"
  if [ "$gui_first" = 1 ] && ssh_tty; then
    gui_first=0
    pmlog "spawn-real: $TTYNAME is an ssh login; terminal first"
  elif [ "$gui_first" = 1 ] && rex_remote_attached; then
    gui_first=0
    pmlog "spawn-real: a Rex app is attached over ssh; pane first"
  fi
  if [ "$gui_first" = 1 ] && [ -x "$FALLBACK_PINENTRY" ]; then
    REAL_PINENTRY="$FALLBACK_PINENTRY"
    pmlog "spawn-real: $REAL_PINENTRY tty=${TTYNAME:-none} draw=none"
    if spawn_backend 15 && replay ${BUFFER[@]+"${BUFFER[@]}"}; then
      BUFFER=(); return 0
    fi
    [ -n "$PE_PID" ] && kill "$PE_PID" 2>/dev/null
    pmlog "spawn-real: GUI pinentry unusable; trying the pane"
  fi
  if [ -n "$TTYNAME" ] && [ -w "$TTYNAME" ] && [ -x "$TERMINAL_PINENTRY" ]; then
    REAL_PINENTRY="$TERMINAL_PINENTRY"
    # No usable pane: it draws on the asking tty instead.
    prompt_start || REAL_PINENTRY="$(tty_backend)"
  else
    [ "$gui_first" = 1 ] && return 1
    REAL_PINENTRY="$FALLBACK_PINENTRY"
  fi
  pmlog "spawn-real: $REAL_PINENTRY tty=${TTYNAME:-none} draw=${DRAW_TTY:-none}"
  if spawn_backend && replay ${BUFFER[@]+"${BUFFER[@]}"}; then
    BUFFER=(); return 0
  fi
  # An unusable pane pinentry is retried on the asking tty rather than losing the prompt.
  [ -n "$DRAW_TTY" ] || return 1
  pmlog "spawn-real: pane pinentry unusable; retrying on the asking tty"
  fallback_backend || return 1
  replay ${BUFFER[@]+"${BUFFER[@]}"} || return 1
  BUFFER=()
}

# tty_backend: the pinentry a prompt with no usable pane falls to.
tty_backend() {
  if [ "$GUI_FIRST" = 1 ]; then printf '%s' "$TERMINAL_PINENTRY"
  else printf '%s' "$FALLBACK_PINENTRY"; fi
}

# The evidence is the SETDESC body itself (build_annot), so the dialog the user
# reads is the readable block; there is no separate pane print.

# spawn_backend starts the chosen pinentry and eats its greeting. A terminal
# pinentry gets the popup's geometry: ncurses prefers $LINES/$COLUMNS/$TERM
# over the tty itself, and gpg-agent's environment knows none of them.
spawn_backend() {
  local pre=()
  if [ -n "$DRAW_TTY" ] && [ -n "$PROMPT_LINES" ]; then
    pre=( env "LINES=$PROMPT_LINES" "COLUMNS=$PROMPT_COLS" )
    [ -n "$PROMPT_TERM" ] && pre+=( "TERM=$PROMPT_TERM" )
  fi
  coproc PE { exec ${pre[@]+"${pre[@]}"} "$REAL_PINENTRY" "${ARGS[@]+"${ARGS[@]}"}" 2>>"$PINLOG"; }
  IN="${PE[0]}"; OUT="${PE[1]}"; PE_PID=$!
  SPAWNED=1
  # A new backend greets again. Leave the greeting unread and every reply after
  # it shifts by one, so the GETPIN answer becomes a stale OK (an empty
  # passphrase — "No passphrase given") while the real one sits in the pipe.
  GREETED=0
  ensure_greeted "${1:-60}"
}

# replay sends buffered/recorded state commands to the live backend. State is
# kept (REPLAY) so a later backend switch can bring a new pinentry up to the
# same point — without it the fallback gets a bare GETPIN, un-annotated.
replay() {
  local b
  for b in ${1+"$@"}; do
    [ "$RECORD" -eq 1 ] && REPLAY+=( "$b" )
    printf '%s\n' "$(retty "$b")" >&"$OUT" || return 1
    pump_q || return 1
  done
}

# fallback_backend retires the terminal pinentry, brings up the fallback,
# replays state.
fallback_backend() {
  [ -n "$PE_PID" ] && kill "$PE_PID" 2>/dev/null
  prompt_close
  REAL_PINENTRY="$(tty_backend)"
  pmlog "fallback: $REAL_PINENTRY"
  spawn_backend || return 1
  RECORD=0
  replay ${REPLAY[@]+"${REPLAY[@]}"}
  local rc=$?
  RECORD=1
  return $rc
}

# ── attention: ring the terminal while a prompt waits ────────────────────
# BEL bounces Ghostty's dock icon and needs no tmux client. Rex needs more than
# a bell (attn_status). The ⚠ lives on the prompt pane (see prompt_start), so
# nothing has to be re-asserted here.
ATTN_PID=""
WD_PID=""

# The tty the emulator parses, not the pane's: tmux eats an unknown OSC written
# to a pane, while a client's tty is what Rex itself reads. Under Rex the prompt
# pane is a block of its own, so its tty is already the emulator's.
attn_ttys() {
  case "$MUX" in
    rex) printf '%s\n' "$DRAW_TTY" ;;
    tmux) tmx list-clients -F '#{client_tty}' 2>/dev/null ;;
  esac
}

# Rex's app has no bell attention, and libghostty parses OSC 1337;RequestAttention
# only to drop it, so nothing that rings a bell can bounce its dock icon. A
# blocked program status is its own signal, and client.setting.notifications.
# activity.status_blocked (home/programs/rex.nix) turns it into the tab
# indicator, the dock badge, a notification and a sound.
attn_status() {  # clear | blocked [kind]
  local state="$1" kind="${2:-}" t m
  [ -n "$SPLIT_PANE" ] || return 0
  m="pass-sandbox: $(flat "$ROLE")"
  m="$(printf '%s' "$m" | base64 | tr -d '\n')" || return 0
  for t in $(attn_ttys); do
    # shellcheck disable=SC1003  # \' is printf's OSC terminator (ESC \), not a quote
    printf '\033]7501;state=%s%s:app=pass-sandbox:msg=%s\033\\' \
      "$state" "${kind:+:kind=$kind}" "$m" >"$t" 2>/dev/null || continue
    pmlog "attention: $state to $t"
  done
}

attn_start() {
  local t="${DRAW_TTY:-$TTYNAME}" kind="auth"
  [ "$KIND" = confirmation ] && kind="question"
  attn_status blocked "$kind"
  [ -n "$t" ] && [ -w "$t" ] || return 0
  (
    while :; do
      printf '\a\a' >"$t" 2>/dev/null
      sleep 2
    done
  ) &
  ATTN_PID=$!
  # The user may be away for hours: keep the prompt (and the pane's sleeper)
  # alive for four of them before killing the dialog so gpg fails cleanly.
  ( sleep 14400; kill "$PE_PID" 2>/dev/null ) &
  WD_PID=$!
}
attn_stop() {
  attn_status clear
  [ -n "$ATTN_PID" ] && { kill "$ATTN_PID" 2>/dev/null; ATTN_PID=""; }
  [ -n "$WD_PID" ] && { kill "$WD_PID" 2>/dev/null; WD_PID=""; }
}
trap 'attn_stop; prompt_close' EXIT

while IFS= read -r line; do
  ok=1
  # KIND is decided before the handshake check so that a prompt we never manage
  # to forward is still recorded as attempted (the case that needs diagnosing).
  KIND=""
  case "$line" in
    GETPIN*) KIND="passphrase" ;;
    CONFIRM*) KIND="confirmation" ;;
  esac
  # The asking client's tty, forwarded by gpg-agent.
  case "$line" in
    OPTION\ ttyname=*) TTYNAME="$(unesc "${line#OPTION ttyname=}")" ;;
  esac
  # Not spawned yet: buffer (see LAZY SPAWN); the first prompt triggers spawn.
  if [ "$SPAWNED" -eq 0 ]; then
    case "$line" in
      GETPIN*|CONFIRM*|GETINFO*)
        spawn || { [ -n "$KIND" ] && log_line "$KIND" "failed"; fail "the real pinentry is not answering (see $PINLOG)"; }
        ;;
      BYE*) printf 'OK closing\n'; break ;;
      *)
        # Buffer, keeping the same per-command state the post-spawn path keeps:
        # SETDESC must be replayed ANNOTATED (gpg-agent sends it before GETPIN,
        # so without this the dialog would lose the gate's annotation).
        case "$line" in
          SETDESC*)
            LAST_DESC="${line#SETDESC}"
            LAST_DESC="${LAST_DESC# }"
            load_request
            BUFFER+=( "SETDESC $(build_annot)" ) ;;
          SETKEYINFO*)
            GRIP="${line#SETKEYINFO}"
            GRIP="${GRIP# }"
            case "$GRIP" in --*) GRIP="" ;; *) GRIP="${GRIP##*/}" ;; esac
            GRIP="${GRIP#+}"; GRIP="${GRIP#-}"; GRIP="${GRIP%% *}"
            BUFFER+=( "$line" ) ;;
          OPTION*pinentry-user-data=*)
            split_request "$(unesc "${line#*=}")"
            REQ="$(clean_request "$REQ")"
            BUFFER+=( "$line" ) ;;
          *) BUFFER+=( "$line" ) ;;
        esac
        printf 'OK\n'; continue ;;
    esac
  fi
  ensure_greeted || ok=0
  if [ "$ok" -eq 1 ]; then
    case "$line" in
      SETDESC*)
        LAST_DESC="${line#SETDESC}"
        LAST_DESC="${LAST_DESC# }"
        # Straight through. Nothing may sit between this and GETPIN: a command
        # here makes pinentry-mac drop its passphrase field, which surfaces as
        # gpg's "No passphrase given". The gate's annotation is already on disk
        # (it writes it before running gpg), so the dialog is complete now.
        load_request
        fwd "SETDESC $(build_annot)" || ok=0
        ;;
      SETKEYINFO*)
        # gpg-agent sends `<cache-mode>/<keygrip>`: n = normal, u = user, s = ssh
        # (agent/call-pinentry.c: SETKEYINFO %c/%s).  `--clear` means no key.
        GRIP="${line#SETKEYINFO}"
        GRIP="${GRIP# }"
        case "$GRIP" in --*) GRIP="" ;; *) GRIP="${GRIP##*/}" ;; esac
        GRIP="${GRIP#+}"; GRIP="${GRIP#-}"; GRIP="${GRIP%% *}"
        fwd "$line" || ok=0
        ;;
      OPTION*pinentry-user-data=*)
        split_request "$(unesc "${line#*=}")"
        REQ="$(clean_request "$REQ")"
        fwd "$line" || ok=0
        ;;
      GETPIN*|CONFIRM*)
        # Compose the dialog now: the gate's annotation is on disk by now, and
        # it is the whole point — which command, for what, of what.
        load_request
        # The user is about to be asked. Leave the marker the gate looks for, so
        # it knows this dialog WAS the approval and does not ask a second time.
        if [ -n "$NONCE" ]; then
          mkdir -p "$ROOT/gate/prompts" 2>/dev/null
          : > "$ROOT/gate/prompts/$NONCE" 2>/dev/null
        fi
        attn_start
        started="$(date +%s)"
        # Hold the terminal backend's reply: if it cannot draw, the asking tty
        # answers instead, and an ERR already sent would have ended the request
        # before the passphrase the user typed there arrived.
        HELD=(); HOLD=1
        fwd "$line"; rc=$?
        HOLD=0
        # Re-ask a prompt the terminal pinentry never drew, on the asking tty.
        # Dead backend (no reply) is never an answer; ERR only means failure
        # for a passphrase — for CONFIRM it is "denied".
        retry=0
        if [ -n "$DRAW_TTY" ]; then
          if [ "$rc" -ne 0 ] || [ -z "$RESULT" ] || [ "${RESULT#*83886381}" != "$RESULT" ]; then
            retry=1  # dead, or pinentry-curses refused the screen size
          elif [ "$KIND" = "passphrase" ] && [ "$RESULT" != "ok" ]; then
            case "$RESULT" in *83886179*|*ancel*) : ;; *) retry=1 ;; esac
          fi
        fi
        if [ "$retry" -eq 1 ] && fallback_backend; then
          HELD=()  # the failed terminal reply is discarded, not relayed
          if fwd "$line"; then ok=1; else ok=0; fi
        else
          # Commit what the terminal pinentry said (ok, cancel, a real error) —
          # but only a complete reply; a backend that died mid-reply leaves a D
          # without an OK, which is worse than the clean ERR below.
          if [ "$rc" -eq 0 ]; then
            [ "${#HELD[@]}" -gt 0 ] && printf '%s\n' "${HELD[@]}"
          else
            ok=0
          fi
        fi
        attn_stop
        took=$(( $(date +%s) - started ))
        case "$RESULT" in
          ok)
            # A passphrase request answered with no data (or an empty data
            # line) means the dialog came back empty — which is what makes gpg
            # report the cryptic "No passphrase given".
            if [ "$KIND" = "passphrase" ] && { [ "$SAW_DATA" -eq 0 ] || [ "$D_LEN" -eq 0 ]; }; then
              log_line "$KIND" "empty"
            else
              log_line "$KIND" "ok($D_LEN)"
            fi
            ;;
          *83886179*|*ancel*) log_line "$KIND" "cancelled" ;;  # 83886179 = GPG_ERR_CANCELED
          "") : ;;
          *) log_line "$KIND" "error" ;;
        esac
        pmlog "prompt kind=$KIND result=${RESULT:0:60} len=$D_LEN took=${took}s"
        ;;
      RESET*)
        fwd "$line" || ok=0
        ;;
      *)
        fwd "$line" || ok=0
        ;;
    esac
  fi
  if [ "$ok" -eq 0 ]; then
    [ -n "$KIND" ] && log_line "$KIND" "failed"
    fail "the real pinentry is not answering (see $PINLOG)"
  fi
  case "$line" in BYE*) break ;; esac
done

[ -n "$PE_PID" ] && wait "$PE_PID" 2>/dev/null
pmlog "exit: status=$?"
exit 0
