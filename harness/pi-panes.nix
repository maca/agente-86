# The split-pane prompt editor (ctrl-g) and the window-label reporter: the parts
# of a sandboxed pi that have to run OUTSIDE the sandbox.
#
# A sandboxed agent cannot ask tmux or Rex for a pane itself. On macOS unix-socket
# outbound is denied; on Linux the tmux socket is deliberately not bound,
# because a tmux client is host exec (`tmux new-window sh -c …`). So the request
# travels as plain data over a FIFO pair in a directory the sandbox may write
# and the host watches: pi-pane-edit writes a *path*, and pane-watcher (tmux) or
# pane-watcher-rex (Rex), host-side and unsandboxed, checks it against the
# session's editor pattern and builds the command itself. No multiplexer client
# inside, no socket, no way to name a command.
#
# Two consumers, one implementation; the only platform difference is the session
# temp root the pattern is anchored at — macOS: the seatbelt launcher's
# /private/tmp/pi-sandbox-inner.*; Linux: the launcher's per-session SANDBOX_TMP.
#
# The same reasoning covers the window label: pi reports its state (working /
# ready / attention), the sandbox cannot touch tmux options, so pane-status —
# host side — sets them on the window that owns $TMUX_PANE, a pane tmux named,
# not pi.
#
# Returns { pi-pane-edit, pane-watcher, pane-watcher-rex, pane-status }.
{ writeShellApplication, coreutils, helix, tmux, jq, promptPattern, rex ? null }:

let
  # Split-pane prompt editor (ctrl-g). In the same pane, helix covers the
  # transcript you are editing against, and the sandbox cannot ask for a pane
  # itself (no tmux client; unix-socket outbound is denied). So it asks the
  # host, and asks only with a path: pi-pane-edit writes one to a FIFO,
  # pane-watcher (host side, unsandboxed) checks it against the session's editor
  # pattern and builds the command itself. The pattern is the caller's: macOS
  # passes the seatbelt launcher's per-session
  # /private/tmp/pi-sandbox-inner.*/pi-editor-*/prompt.md, Linux the equivalent
  # path under the launcher's SANDBOX_TMP. No tmux client, no socket, no way to name a command — not the "raw
  # tmux on PATH" design, where `tmux new-window sh -c …` is host exec.
  #
  # Every ending resumes pi: pane gone, `nope`, no watcher (3s, then the in-pane
  # editor), or a watcher that dies mid-edit (the wait is bounded).
  pi-pane-edit = writeShellApplication {
    name = "pi-pane-edit";
    runtimeInputs = [ helix ];
    text = ''
      f="''${1:?usage: pi-pane-edit <file>}"
      rdv="''${PI_PANE_RDV:-}"

      # No rendezvous dir (only the wrapper sets one, and only under tmux or Rex).
      if [ -z "$rdv" ] || [ ! -d "$rdv" ] || [ ! -p "$rdv/req" ] || [ ! -p "$rdv/ack" ]; then
        exec hx "$f"
      fi

      exec 9<>"$rdv/req"
      exec 8<>"$rdv/ack"

      # Tagged, so a leftover ack can never be read as this request's answer.
      nonce="pi-$$-''${RANDOM}"

      # $1 = timeout in seconds; echoes the word the watcher sent, if any.
      await() {
        local line
        while read -t "$1" -u 8 -r line; do
          case "$line" in
            "$nonce ready") echo "ready"; return 0 ;;
            "$nonce done") echo "done"; return 0 ;;
            "$nonce nope") echo "nope"; return 0 ;;
          esac
        done
        return 1
      }

      printf '%s %s\n' "$nonce" "$f" >&9

      # `ready` = the watcher took it; anything else = run the in-pane editor.
      first="$(await 3)" || first=""
      case "$first" in
        ready)
          # Bounded: a watcher that dies mid-edit must not lock pi's UI.
          await 1800 >/dev/null || true
          ;;
        *) exec hx "$f" ;;
      esac
      exit 0
    '';
  };

  pane-watcher = writeShellApplication {
    name = "pane-watcher";
    # hx resolves from the host PATH: the pane gets your editor, not the
    # sandbox's.
    runtimeInputs = [ tmux coreutils ];
    text = ''
      rdv="''${PI_PANE_RDV:?}"
      target="''${TMUX_PANE:?}"
      pi_pid="''${PI_PANE_PID:?}"
      dir="''${PI_PANE_CWD:-$PWD}"
      size="''${PI_PANE_SIZE:-35%}"

      pane=""
      # Kill a leftover pane, keep a non-empty log, drop the rendezvous dir.
      cleanup() {
        if [ -n "$pane" ]; then
          tmux kill-pane -t "$pane" 2>/dev/null || true
        fi
        if [ -s "$rdv/log" ]; then
          cp "$rdv/log" "$HOME/.cache/pi-pane-watcher.log" 2>/dev/null || true
        fi
        rm -rf "$rdv"
        exit 0
      }
      trap cleanup TERM INT HUP

      # Held open for the session: a write from the dodge must never block on a
      # missing reader, and this is the fd the idle timeout polls.
      exec 6<>"$rdv/req" || exit 0

      # Same, for acks. A zero timeout on either fd spins rather than
      # reporting empty, so the poll below needs a real one.
      exec 7<>"$rdv/ack" || exit 0

      while :; do
        # `<tag> <path>`, written in one shot. On timeout, pi's pid going away
        # is how this notices pi exited.
        if read -t 60 -u 6 -r tag f; then
          # Canonical form, so `..` and symlinks cannot walk out of pi's temp
          # dir. This check is the whole containment argument.
          f_real="$(realpath "$f" 2>/dev/null)" || f_real=""
          case "$f_real" in
            ${promptPattern}) ;;
            *) printf '%s nope\n' "$tag" >&7; continue ;;
          esac
          if [ ! -f "$f_real" ]; then
            printf '%s nope\n' "$tag" >&7
            continue
          fi

          # Unzoom first, or the split is not two visible panes.
          tmux if-shell -F -t "$target" '#{window_zoomed_flag}' \
            "resize-pane -Z -t $target" 2>/dev/null || true

          # pi's readFileSync throws if the file is gone when we ack.
          cp -p "$f_real" "$rdv/orig" 2>/dev/null || true

          printf '%s ready\n' "$tag" >&7

          pane="$(tmux split-window -v -l "$size" -c "$dir" -t "$target" \
                    -P -F '#{pane_id}' "hx '$f_real'" 2>/dev/null)" || true

          # Gone makes `display` fail, dead (remain-on-exit) reports 1: one
          # test covers hx exiting, ^C, and prefix-x. pi quitting while the
          # editor is open ends the wait too: the pane is killed below and the
          # next turn of the loop notices pi is gone and cleans up.
          while [ "$(tmux display -p -t "$pane" '#{pane_dead}' 2>/dev/null)" = 0 ] \
                && kill -0 "$pi_pid" 2>/dev/null; do
            sleep 0.2
          done

          tmux kill-pane -t "$pane" 2>/dev/null || true
          pane=""
          # Focus back to pi before it re-renders: it holds the terminal.
          tmux select-pane -t "$target" 2>/dev/null || true
          if [ ! -e "$f_real" ]; then
            cp -p "$rdv/orig" "$f_real" 2>/dev/null || true
          fi
          printf '%s done\n' "$tag" >&7
        elif ! kill -0 "$pi_pid" 2>/dev/null; then
          cleanup
        fi
      done
    '';
  };

  # Rex's answer to pane-watcher: same FIFO handshake, split placed below pi's
  # block (REX_BLOCK) at the same 35%. The split returns immediately, so the
  # new block id is awaited separately; pi exiting mid-edit closes the pane.
  pane-watcher-rex = writeShellApplication {
    name = "pane-watcher-rex";
    runtimeInputs = [ coreutils jq ] ++ (if rex == null then [ ] else [ rex ]);
    text = ''
      rex_cmd="${if rex == null then "rex" else "${rex}/bin/rex"}"
      rdv="''${PI_PANE_RDV:?}"
      target="''${REX_BLOCK:?}"
      pi_pid="''${PI_PANE_PID:?}"
      dir="''${PI_PANE_CWD:-$PWD}"
      size="''${PI_PANE_SIZE:-35}"
      size="''${size%\%}"
      hx="${helix}/bin/hx"

      session="$("$rex_cmd" --autostart=false --timeout 30s block inspect "$target" --json 2>/dev/null \
        | jq -r '.session_id // empty')" || session=""
      if [ -z "$session" ]; then
        rm -rf "$rdv"
        exit 0
      fi

      pane=""
      cleanup() {
        if [ -n "$pane" ]; then
          "$rex_cmd" --autostart=false --timeout 10s block close -s "$session" "$pane" >/dev/null 2>&1 || true
        fi
        if [ -s "$rdv/log" ]; then
          cp "$rdv/log" "$HOME/.cache/pi-pane-watcher.log" 2>/dev/null || true
        fi
        rm -rf "$rdv"
        exit 0
      }
      trap cleanup TERM INT HUP

      exec 6<>"$rdv/req" || exit 0
      exec 7<>"$rdv/ack" || exit 0

      while :; do
        if read -t 60 -u 6 -r tag f; then
          f_real="$(realpath "$f" 2>/dev/null)" || f_real=""
          case "$f_real" in
            ${promptPattern}) ;;
            *) printf '%s nope\n' "$tag" >&7; continue ;;
          esac
          if [ ! -f "$f_real" ]; then
            printf '%s nope\n' "$tag" >&7
            continue
          fi

          cp -p "$f_real" "$rdv/orig" 2>/dev/null || true

          block="$("$rex_cmd" --autostart=false --timeout 30s split \
                    -s "$session" -b "$target" --split=below --ratio "$size" \
                    --cwd "$dir" --json -- "$hx" "$f_real" 2>>"$rdv/log" \
                    | jq -r '.block_ids[0] // empty')" || block=""
          if [ -z "$block" ]; then
            printf '%s nope\n' "$tag" >&7
            continue
          fi
          pane="$block"
          printf '%s ready\n' "$tag" >&7

          "$rex_cmd" --autostart=false --timeout 30s wait -s "$session" "$pane" >/dev/null 2>&1 &
          waiter=$!
          while kill -0 "$waiter" 2>/dev/null; do
            if ! kill -0 "$pi_pid" 2>/dev/null; then
              "$rex_cmd" --autostart=false --timeout 10s block close -s "$session" "$pane" >/dev/null 2>&1 || true
              break
            fi
            sleep 0.2
          done
          wait "$waiter" 2>/dev/null || true
          "$rex_cmd" --autostart=false --timeout 10s block close -s "$session" "$pane" >/dev/null 2>&1 || true
          pane=""
          "$rex_cmd" --autostart=false --timeout 10s focus -s "$session" "$target" >/dev/null 2>&1 || true
          if [ ! -e "$f_real" ]; then
            cp -p "$rdv/orig" "$f_real" 2>/dev/null || true
          fi
          printf '%s done\n' "$tag" >&7
        elif ! kill -0 "$pi_pid" 2>/dev/null; then
          cleanup
        fi
      done
    '';
  };

  # Window label (home/programs/tmux.nix). pi reports its state, and tmux shows
  # it from PANE options: @pi_state (working | ready | attention), @pi_where
  # (branch or path) and @pi_name (session name). Pane options, not window ones:
  # window-status-format resolves `@` options through the window's ACTIVE pane
  # (tmux format_find: pane, then window, then session), so the label is the
  # focused pane's and switches with focus - pi's pane carries pi's label, a
  # shell pane renders `>_ path`. Options die with their pane, so prefix-x on
  # pi's pane cannot leave a stale label behind.
  #
  # The sandbox has no tmux client, so the report travels like a ctrl-g request:
  # statusline.ts writes one line per change to $PI_PANE_RDV/status, and this
  # watcher (host side, unsandboxed) sets the options on $TMUX_PANE - a pane it
  # was told by tmux, not by pi. It clears them when pi exits (the pane outlives
  # pi: its shell stays), so the window never keeps the label of a pi that is
  # gone.
  #
  # A line is three fields separated by US (0x1f): state, where, name. US is not
  # IFS whitespace, so an empty field stays a field. Values are cleaned for
  # tmux here, whatever pi already did: control characters dropped, length
  # capped, `#` doubled (format_draw halves runs of `#`, so a name cannot open a
  # `#[style]`), and a trailing `;` stripped (tmux reads an argument ending in
  # `;` as a command separator). /private/tmp is writable from any sandbox, so
  # another sandboxed process could write here too; what it gets is label text
  # in this one window, nothing more.
  pane-status = writeShellApplication {
    name = "pane-status";
    runtimeInputs = [ tmux coreutils ];
    text = ''
      rdv="''${PI_PANE_RDV:?}"
      target="''${TMUX_PANE:?}"
      pi_pid="''${PI_PANE_PID:?}"

      # A window-level value left by the pre-pane-options watcher would shadow
      # the pane's own (lookup falls back pane -> window -> session), putting the
      # label back on every pane of the window. Drop the leftovers once.
      tmux set -wu -t "$target" @pi_state \; \
           set -wu -t "$target" @pi_where \; \
           set -wu -t "$target" @pi_name \; \
           set -wu -t "$target" @pi_pane 2>/dev/null || true

      clear_status() {
        tmux set -pu -t "$target" @pi_state \; \
             set -pu -t "$target" @pi_where \; \
             set -pu -t "$target" @pi_name 2>/dev/null || true
      }
      # The launcher TERMs this when pi exits: clearing then is immediate, the
      # poll below only covers a launcher that died first.
      trap 'clear_status; exit 0' TERM INT HUP

      # Held open read-write, like pane-watcher's FIFOs: pi's writes never block
      # on a missing reader, and pi can reopen after a restart of its own.
      exec 5<>"$rdv/status" || exit 0

      # clean VAR VALUE: VALUE made safe as a tmux option value, into VAR.
      clean() {
        local v="$2"
        v="''${v//[[:cntrl:]]/}"
        v="''${v:0:120}"
        while [[ "$v" == *';' ]]; do v="''${v%;}"; done
        v="''${v//#/##}"
        printf -v "$1" '%s' "$v"
      }

      last=""
      while :; do
        if IFS=$'\x1f' read -t 5 -u 5 -r state where name; then
          case "$state" in
            working|ready|attention) ;;
            *) continue ;;
          esac
          clean where "$where"
          clean name "$name"
          now="$state"$'\x1f'"$where"$'\x1f'"$name"
          [ "$now" = "$last" ] && continue
          last="$now"
          tmux set -p -t "$target" @pi_state "$state" \; \
               set -p -t "$target" @pi_where "$where" \; \
               set -p -t "$target" @pi_name "$name" 2>/dev/null || true
        elif ! kill -0 "$pi_pid" 2>/dev/null; then
          clear_status
          exit 0
        fi
      done
    '';
  };
in {
  inherit pi-pane-edit pane-watcher pane-watcher-rex pane-status;
}
