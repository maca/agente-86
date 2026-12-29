# Cached flake devShell environments for sandbox launchers.
#
# A launch reads a validated cache and never invokes Nix. A stale cache is used
# immediately while one offline refresh runs per flake directory. Only the first
# launch with no usable cache evaluates synchronously. shellHook is deliberately
# not executed; the exported variables and PATH are the supported environment.
{ writeShellApplication, coreutils, gnugrep, findutils, gnutar, git, jq, nix }:

writeShellApplication {
  name = "agent-flake-env";
  runtimeInputs = [ coreutils gnugrep findutils gnutar git jq nix ];
  text = ''
    usage() {
      echo "usage: agent-flake-env load|refresh --config-dir DIR --flake-dir DIR --log-name NAME [--key HEX --dir-hash HEX]" >&2
      exit 2
    }

    MODE="''${1:-}"
    [ "$#" -gt 0 ] && shift
    CFG_DIR=""; FLAKE_DIR=""; LOG_NAME="sandbox"
    FLAKE_KEY=""; FLAKE_DIRHASH=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --config-dir) CFG_DIR="''${2:-}"; shift 2 ;;
        --flake-dir) FLAKE_DIR="''${2:-}"; shift 2 ;;
        --log-name) LOG_NAME="''${2:-}"; shift 2 ;;
        --key) FLAKE_KEY="''${2:-}"; shift 2 ;;
        --dir-hash) FLAKE_DIRHASH="''${2:-}"; shift 2 ;;
        *) usage ;;
      esac
    done
    if [ -z "$CFG_DIR" ] || [ -z "$FLAKE_DIR" ]; then usage; fi
    case "$MODE" in load|refresh) ;; *) usage ;; esac

    log() { printf '%s: [flake] %s\n' "$LOG_NAME" "$*" >&2; }

    CACHE_DIR="$CFG_DIR/nix-cache/flake-env"
    mkdir -p "$CACHE_DIR"

    key_inputs() {
      # Hash every tracked file's bytes, not a textual diff: binary edits and
      # source-package edits must invalidate the devShell too. Untracked files
      # are invisible to git+file:// and therefore do not belong in this key.
      {
        (
          cd "$FLAKE_DIR" || exit 0
          git ls-files -z --cached | sort -z | xargs -0 sha256sum 2>/dev/null || true
        )
      } | sha256sum | cut -c1-16
    }

    paths_valid() {
      local path
      [ -f "$1" ] || return 1
      while IFS= read -r path; do
        [ -z "$path" ] || [ -e "$path" ] || return 1
      done < "$1"
    }

    cache_valid() {  # ENV
      [ -s "$1" ] && paths_valid "$1.paths"
    }

    newest_valid() {  # GLOB-SUFFIX (env|json); prints the cache file
      local suffix="$1" f best="" best_mtime=0 mtime
      for f in "$CACHE_DIR/$FLAKE_DIRHASH"-*."$suffix"; do
        [ -f "$f" ] || continue
        if [ "$suffix" = env ]; then
          cache_valid "$f" || continue
        fi
        mtime="$(stat -c %Y "$f" 2>/dev/null || printf 0)"
        if [ "$mtime" -gt "$best_mtime" ]; then best="$f"; best_mtime="$mtime"; fi
      done
      [ -n "$best" ] && printf '%s\n' "$best"
    }

    normalize_json() {  # JSON ENV PATHS
      jq -j '
        .variables | to_entries[] |
          if .value.type == "exported" and (.value.value | type) == "string" then
            "\(.key)=\(.value.value)\u0000"
          elif .value.type == "array" and (.value.value | type) == "array" then
            "\(.key)=\(.value.value | join(":"))\u0000"
          else empty end
      ' "$1" > "$2" || return 1
      tr '\0' '\n' < "$2" \
        | grep -o '/nix/store/[a-z0-9]\{32\}-[^"\\ :$=]*' \
        | grep -v '^/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-' \
        | sort -u > "$3" || true
    }

    legacy_valid() {  # JSON: validate only variables the launcher can consume
      local tmp_env tmp_paths
      tmp_env="$(mktemp "$CACHE_DIR/legacy-env.XXXXXX")"
      tmp_paths="$(mktemp "$CACHE_DIR/legacy-paths.XXXXXX")"
      if normalize_json "$1" "$tmp_env" "$tmp_paths" && [ -s "$tmp_env" ] && paths_valid "$tmp_paths"; then
        cat "$tmp_env"
        rm -f "$tmp_env" "$tmp_paths"
        return 0
      fi
      rm -f "$tmp_env" "$tmp_paths"
      return 1
    }

    clean_tree() {  # prints a regular-file copy for path: evaluation
      local clean list archive
      clean="$(mktemp -d /tmp/agent-flake-clean.XXXXXX)"
      list="$(mktemp /tmp/agent-flake-list.XXXXXX)"
      archive="$(mktemp /tmp/agent-flake-tree.XXXXXX.tar)"
      if (cd "$FLAKE_DIR" && find . \( -name .git -o -name node_modules \) -prune -o \
            \( -type f -o -type l \) -print0) > "$list" \
         && tar -C "$FLAKE_DIR" --null -T "$list" -cf "$archive" \
         && tar -C "$clean" -xf "$archive"; then
        rm -f "$list" "$archive"
        printf '%s\n' "$clean"
      else
        cp "$FLAKE_DIR/flake.nix" "$clean/" 2>/dev/null || true
        [ ! -f "$FLAKE_DIR/flake.lock" ] || cp "$FLAKE_DIR/flake.lock" "$clean/"
        rm -f "$list" "$archive"
        printf '%s\n' "$clean"
      fi
    }

    eval_dev_env() {  # OUTPUT ERROR-LOG
      local ref clean="" format rc
      if git -C "$FLAKE_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        format="$(git -C "$FLAKE_DIR" rev-parse --show-object-format 2>/dev/null || printf sha1)"
      else
        format=none
      fi
      if [ "$format" = sha1 ]; then
        ref="git+file://$FLAKE_DIR"
      else
        clean="$(clean_tree)"
        ref="path:$clean"
      fi
      timeout 90 nix --extra-experimental-features 'nix-command flakes' \
        print-dev-env --offline --no-write-lock-file \
        --option connect-timeout 2 --option download-attempts 1 \
        "$ref" --json > "$1" 2> "$2"
      rc=$?
      [ -z "$clean" ] || rm -rf "$clean"
      return "$rc"
    }

    acquire_lock() {
      LOCK_DIR="$CACHE_DIR/$FLAKE_DIRHASH.refresh"
      if mkdir "$LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" > "$LOCK_DIR/pid"
        return 0
      fi
      local pid=""
      [ ! -f "$LOCK_DIR/pid" ] || pid="$(cat "$LOCK_DIR/pid" 2>/dev/null)"
      if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
        rm -rf "$LOCK_DIR"
        mkdir "$LOCK_DIR" 2>/dev/null || return 1
        printf '%s\n' "$$" > "$LOCK_DIR/pid"
        return 0
      fi
      return 1
    }

    refresh() {
      acquire_lock || { log "offline refresh already running"; return 0; }
      trap 'rm -rf "$LOCK_DIR"' EXIT
      local json error_log env_tmp paths_tmp unavailable
      json="$(mktemp "$CACHE_DIR/eval.XXXXXX.json")"
      error_log="$(mktemp "$CACHE_DIR/eval.XXXXXX.log")"
      env_tmp="$(mktemp "$CACHE_DIR/env.XXXXXX")"
      paths_tmp="$(mktemp "$CACHE_DIR/paths.XXXXXX")"
      unavailable="$CACHE_DIR/$FLAKE_DIRHASH-$FLAKE_KEY.unavailable"
      rm -f "$unavailable"
      log "offline refresh started (key=$FLAKE_DIRHASH-$FLAKE_KEY)"
      if eval_dev_env "$json" "$error_log" && normalize_json "$json" "$env_tmp" "$paths_tmp" && [ -s "$env_tmp" ]; then
        mv "$env_tmp" "$CACHE_DIR/$FLAKE_DIRHASH-$FLAKE_KEY.env"
        mv "$paths_tmp" "$CACHE_DIR/$FLAKE_DIRHASH-$FLAKE_KEY.env.paths"
        log "offline refresh ready for the next launch"
      else
        printf '%s\n' "$(date +%s)" > "$unavailable"
        log "offline evaluation failed; keeping the previous environment (details: $error_log)"
      fi
      rm -f "$json" "$env_tmp" "$paths_tmp"
      # Keep four environments per flake directory, including their path lists.
      (ls -1t "$CACHE_DIR/$FLAKE_DIRHASH"-*.env 2>/dev/null || true) \
        | tail -n +5 | while IFS= read -r old; do rm -f "$old" "$old.paths"; done
    }

    retry_recently_failed() {
      local stamp now previous
      stamp="$CACHE_DIR/$FLAKE_DIRHASH-$FLAKE_KEY.unavailable"
      [ -f "$stamp" ] || return 1
      now="$(date +%s)"; previous="$(cat "$stamp" 2>/dev/null || printf 0)"
      [ $((now - previous)) -lt 300 ]
    }

    if [ -z "$FLAKE_DIRHASH" ]; then
      FLAKE_DIRHASH="$(printf '%s' "$FLAKE_DIR" | sha256sum | cut -c1-12)"
    fi
    if [ -z "$FLAKE_KEY" ]; then
      if git -C "$FLAKE_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        FLAKE_KEY="$(key_inputs)"
      else
        # A non-git flake is evaluated through path:, so untracked Nix files count.
        FLAKE_KEY="$(find "$FLAKE_DIR" \( -name .git -o -name node_modules \) -prune -o \
          \( -name '*.nix' -o -name flake.lock \) -type f -print0 \
          | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16)"
      fi
    fi

    if [ "$MODE" = refresh ]; then
      refresh
      exit 0
    fi

    EXACT="$CACHE_DIR/$FLAKE_DIRHASH-$FLAKE_KEY.env"
    log "cache key: dir=$FLAKE_DIRHASH git=$FLAKE_KEY"
    if cache_valid "$EXACT"; then
      cat "$EXACT"
      log "cache hit; no Nix commands or network calls"
      exit 0
    fi

    STALE="$(newest_valid env || true)"
    if [ -n "$STALE" ]; then
      cat "$STALE"
      if retry_recently_failed; then
        log "using cached environment; offline refresh recently failed"
      else
        log "using cached environment; refreshing offline in background"
        ("$0" refresh --config-dir "$CFG_DIR" --flake-dir "$FLAKE_DIR" --log-name "$LOG_NAME" \
          --key "$FLAKE_KEY" --dir-hash "$FLAKE_DIRHASH") \
          </dev/null >>"$CACHE_DIR/refresh.log" 2>&1 &
      fi
      exit 0
    fi

    LEGACY="$(newest_valid json || true)"
    if [ -n "$LEGACY" ] && legacy_valid "$LEGACY" > "$CACHE_DIR/legacy.out"; then
      cat "$CACHE_DIR/legacy.out"
      rm -f "$CACHE_DIR/legacy.out"
      log "using the previous cache format; refreshing offline in background"
      ("$0" refresh --config-dir "$CFG_DIR" --flake-dir "$FLAKE_DIR" --log-name "$LOG_NAME" \
        --key "$FLAKE_KEY" --dir-hash "$FLAKE_DIRHASH") \
        </dev/null >>"$CACHE_DIR/refresh.log" 2>&1 &
      exit 0
    fi
    rm -f "$CACHE_DIR/legacy.out"

    if retry_recently_failed; then
      log "no usable environment; offline evaluation recently failed"
      exit 0
    fi
    log "no usable cache; one synchronous offline evaluation is required"
    refresh
    if cache_valid "$EXACT"; then
      cat "$EXACT"
    fi
  '';
}
