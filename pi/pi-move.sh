# PI_MOVE_LUA (the tab lister) is prepended by pi-move.nix.

usage() {
  cat <<'EOF'
usage: pi-move [--to HOST] [--home DIR] [--force] HOST TAB

Copy the pi session running in Rex tab TAB on HOST to this machine, or to
--to HOST, and print the command that resumes it there. HOST is a label from
`rex hosts list`, or `local` for this machine. TAB is a tab label, a window ID
or its tail, or a pi session ID prefix.

  --to HOST   where the session goes (default: local)
  --home DIR  the home directory there (default: /Users/USER or /home/USER,
              from the host's platform and the user in its ssh:// address)
  --force     overwrite a copy there that has turns this one lacks
EOF
}

die() { echo "pi-move: $*" >&2; exit 1; }

timeout=30s
rex_() { rex --autostart=false --timeout "$timeout" "$@"; }

is_local() { [ "$1" = local ]; }

# rex against HOST's server.
rx() {
  local host=$1
  shift
  if is_local "$host"; then rex_ "$@"; else rex_ -S "$host" "$@"; fi
}

endpoint_of() {
  rex_ hosts list --json |
    jq -r --arg h "$1" '[.hosts[].host | select(.label == $h)][0].endpoints[0] // empty'
}

check_host() {
  is_local "$1" && return
  [ -n "$(endpoint_of "$1")" ] || die "no Rex host called '$1' (see: rex hosts list)"
}

home_of() {
  is_local "$1" && { printf '%s' "$HOME"; return; }
  local user=$USER endpoint platform
  endpoint=$(endpoint_of "$1")
  if [[ $endpoint =~ ^ssh://([^@/]+)@ ]]; then user=${BASH_REMATCH[1]}; fi
  platform=$(rx "$1" api call server.version | jq -r '.platform // empty') ||
    die "cannot reach $1"
  case $platform in
    darwin*) printf '/Users/%s' "$user" ;;
    *) printf '/home/%s' "$user" ;;
  esac
}

# pi's session folder name for a working directory (getDefaultSessionDirPath).
slug() {
  local p=${1#/}
  p=${p//\//-}
  p=${p//:/-}
  printf -- '--%s--' "$p"
}

# $1 for the shell on a machine whose home is $2.
tilde() {
  local t="~"
  case $1 in
    "$2") printf '%s' "$t" ;;
    "$2"/*) printf '%s/%q' "$t" "${1#"$2"/}" ;;
    *) printf '%q' "$1" ;;
  esac
}

# $1 moved from home $2 to home $3.
remap() {
  case $1 in
    "$2") printf '%s' "$3" ;;
    "$2"/*) printf '%s/%s' "$3" "${1#"$2"/}" ;;
    *) printf '%s' "$1" ;;
  esac
}

# One TSV row per pi terminal on HOST: tab, window, focused, cwd, agent dir,
# session, name. No field may be empty: read collapses adjacent tabs.
pi_tabs() {
  rx "$1" "do" "$PI_MOVE_LUA" | jq -r '
    def flag($f): (.command | index($f)) as $i | if $i then .command[$i + 1] else null end;
    .[] | select(flag("--session")) |
      [ (if .tab == "" then (.window_id | split("-") | last) else .tab end),
        .window_id, .focused, .cwd, (flag("--agent-dir") // "-"), flag("--session"),
        (.name // "-") ] | @tsv'
}

# Copy the files matching PATTERN on HOST into DIR.
fetch() {
  local host=$1 pattern=$2 dir=$3 f
  if is_local "$host"; then
    while IFS= read -r f; do cp "$f" "$dir/"; done < <(compgen -G "$pattern" || true)
  else
    rex_ -S "$host" cp ":$pattern" "$dir/" 2>/dev/null || true
  fi
}

session_name() {
  grep -h '"type":"session_info"' "$1" 2>/dev/null | tail -n 1 | jq -r '.name // empty' 2>/dev/null || true
}

# Lines for zsh's _describe, "value:description", so a colon in a value is escaped.
complete_hosts() {
  echo "local:this machine ($(uname -n))"
  rex_ hosts list --json |
    jq -r '.hosts[].host | "\(.label | gsub(":"; "\\:")):\(.endpoints[0] // "")"'
}

complete_tabs() {
  local tab cwd session name
  while IFS=$'\t' read -r tab _ _ cwd _ session name; do
    [ "$name" != - ] || name=${session:0:8}
    cwd=$(sed -E 's#^/(Users|home)/[^/]+#~#' <<<"$cwd")
    printf '%s:%s · %s\n' "${tab//:/\\:}" "$cwd" "$name"
  done < <(pi_tabs "$1")
}

to=local
home=""
force=""
args=()
while [ $# -gt 0 ]; do
  case $1 in
    --to) [ $# -ge 2 ] || die "--to needs a host"; to=$2; shift 2 ;;
    --home) [ $# -ge 2 ] || die "--home needs a directory"; home=$2; shift 2 ;;
    --force) force=1; shift ;;
    -h|--help) usage; exit 0 ;;
    complete)
      timeout=10s
      case ${2:-} in
        hosts) complete_hosts ;;
        tabs) [ -n "${3:-}" ] && complete_tabs "$3" ;;
      esac
      exit 0 ;;
    --) shift; args+=("$@"); break ;;
    -*) die "unknown option: $1 (see --help)" ;;
    *) args+=("$1"); shift ;;
  esac
done
[ "${#args[@]}" -eq 2 ] || { usage >&2; exit 2; }
from=${args[0]}
want=${args[1]}
[ "$from" != "$to" ] || die "the session is already on $to; pass --to HOST to send it elsewhere"
check_host "$from"
check_host "$to"

# ── the tab ─────────────────────────────────────────────────────────────────
rows=$(pi_tabs "$from") || die "cannot list the tabs on $from"
matches=$(awk -F'\t' -v w="$want" '$1 == w' <<<"$rows")
[ -n "$matches" ] || matches=$(awk -F'\t' -v w="$want" '
  $2 == w || (length(w) >= 4 && substr($2, length($2) - length(w) + 1) == w)' <<<"$rows")
[ -n "$matches" ] || matches=$(awk -F'\t' -v w="$want" 'length(w) >= 4 && index($6, w) == 1' <<<"$rows")
[ -n "$matches" ] || die "no pi running in a tab matching '$want' on $from"
if [ "$(wc -l <<<"$matches")" -gt 1 ]; then
  focused=$(awk -F'\t' '$3 == "true"' <<<"$matches")
  if [ -z "$focused" ] || [ "$(wc -l <<<"$focused")" -ne 1 ]; then
    die "'$want' matches several pi sessions; name one by its ID: $(cut -f6 <<<"$matches" | tr '\n' ' ')"
  fi
  matches=$focused
fi
IFS=$'\t' read -r _ _ _ cwd agent session title_name <<<"$matches"

from_home=$(home_of "$from")
to_home=${home:-$(home_of "$to")}
[ "$agent" != - ] || agent=$from_home/.pi/agent

# ── the session file ────────────────────────────────────────────────────────
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/from"
if [[ $session == */* ]]; then
  fetch "$from" "$session" "$tmp/from"
else
  fetch "$from" "$agent/sessions/*/*_$session.jsonl" "$tmp/from"
fi
file=$(find "$tmp/from" -type f -name '*.jsonl' | head -n 1)
[ -n "$file" ] || die "no session file for $session on $from under $agent/sessions"
id=$(head -n 1 "$file" | jq -r '.id')

to_cwd=$(remap "$cwd" "$from_home" "$to_home")
to_agent=$(remap "$agent" "$from_home" "$to_home")
to_slug=$(slug "$to_cwd")
base=$(basename "$file")
mkdir -p "$tmp/out/sessions/$to_slug"
staged=$tmp/out/sessions/$to_slug/$base
# The header is the only line that names the working directory.
{ head -n 1 "$file" | jq -c --arg cwd "$to_cwd" '.cwd = $cwd'; tail -n +2 "$file"; } >"$staged"

# ── the copy ────────────────────────────────────────────────────────────────
target=$to_agent/sessions/$to_slug/$base
if is_local "$to"; then
  [ -f "$target" ] && cp "$target" "$tmp/theirs"
else
  rex_ -S "$to" cp ":$target" "$tmp/theirs" 2>/dev/null || true
fi
if [ -f "$tmp/theirs" ] && [ -z "$force" ]; then
  size=$(( $(wc -c <"$tmp/theirs") ))
  cmp -s -n "$size" "$tmp/theirs" "$staged" ||
    die "the copy on $to has turns this one lacks; resume it there, or pass --force to overwrite it"
fi

if is_local "$to"; then
  mkdir -p "$(dirname "$target")"
  cp "$staged" "$target"
else
  # Into the agent dir, so rex cp merges sessions/ instead of naming a new folder.
  rex_ -S "$to" cp -r "$tmp/out/sessions" ":$to_agent/" || die "copy to $to failed"
fi

name=$(session_name "$file")
[ -n "$name" ] || { [ "$title_name" = - ] || name=$title_name; }
echo "pi-move: ${name:-$id}: $from → $to:$(dirname "$target")/" >&2
echo "pi-move: pi is still running in that tab on $from; quit it before resuming, or the copies drift apart" >&2
printf 'cd %s && pi --session %s\n' "$(tilde "$to_cwd" "$to_home")" "$id"
