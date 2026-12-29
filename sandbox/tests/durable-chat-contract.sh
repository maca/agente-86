#!/usr/bin/env bash
# Durable-chat sandbox contract test.
#
# Runs on the HOST Mac only — never inside an agent sandbox. macOS refuses to
# nest sandbox-exec (sandbox_apply: EPERM), so every probe below would fail
# spuriously from within pi's own Seatbelt sandbox. Run it from a normal shell:
#   sandbox/tests/durable-chat-contract.sh
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d "$REPO/sandbox/tests/dc-contract.XXXXXX")"
WORK_REAL="$(cd "$WORK" && pwd -P)"

LISTENER_PIDS=()
TCP_PID=""
cleanup() {
  if [ "${#LISTENER_PIDS[@]}" -gt 0 ]; then
    for pid in "${LISTENER_PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
  fi
  if [ -n "$TCP_PID" ]; then kill "$TCP_PID" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

FAILED=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; FAILED=1; }
check_ok() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi
}
check_fail() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then fail "$desc"; else pass "$desc"; fi
}

LOCK=""
for candidate in \
  "$REPO/flake.lock" \
  "$HOME/nix/flake/flake.lock" \
  "$(dirname "$REPO")/flake/flake.lock"
do
  if [ -f "$candidate" ] && grep -q '"nixpkgs"[[:space:]]*:[[:space:]]*{' "$candidate"; then
    LOCK="$candidate"
    break
  fi
done
if [ -z "$LOCK" ]; then
  printf 'FAIL no flake.lock with a nixpkgs input found\n'
  exit 1
fi

export DC_REPO="$REPO" DC_LOCK="$LOCK"
OUT="$(
  nix --extra-experimental-features 'nix-command flakes' build --impure --no-link --print-out-paths \
    --expr '
      let
        repo = builtins.getEnv "DC_REPO";
        lock = builtins.fromJSON (builtins.readFile (builtins.getEnv "DC_LOCK"));
        node = lock.nodes.nixpkgs.locked;
        nixpkgs = builtins.fetchTree { type = node.type; inherit (node) owner repo rev narHash; };
        pkgs = import nixpkgs { system = builtins.currentSystem; };
        probe = pkgs.writeShellScriptBin "dcprobe" (builtins.readFile (repo + "/sandbox/tests/dcprobe.sh"));
        launcher = import (repo + "/sandbox/durable-chat-sandbox.nix");
      in launcher {
        inherit pkgs;
        name = "dc-contract-probe";
        package = probe;
        runtimeInputs = [ pkgs.bash (pkgs.nodejs_24 or pkgs.nodejs_22) ];
      }
    '
)" || { printf 'FAIL could not build launcher\n'; exit 1; }
WRAP="$OUT/bin/dc-contract-probe"

ROOT="$WORK_REAL/root \"quote\" \$dollar space"
STATE="$WORK_REAL/state"
SCRATCH="$WORK_REAL/scratch"
SOCK="$WORK_REAL/sock"
OTHER="$WORK_REAL/other-state"
OTHER_SOCK="$WORK_REAL/other-sock"
RO_WEIRD="$WORK_REAL/ro \"quote\" \$dollar space"
RO_SECOND="$WORK_REAL/ro2"
mkdir -p "$ROOT" "$STATE" "$SCRATCH" "$SOCK" "$OTHER" "$OTHER_SOCK" "$RO_WEIRD" "$RO_SECOND"
printf 'hello-root\n' > "$ROOT/probe.txt"
printf '#!/bin/sh\necho evil\n' > "$ROOT/evil.sh"
chmod +x "$ROOT/evil.sh"
printf 'readonly-one\n' > "$RO_WEIRD/probe.txt"
printf 'readonly-two\n' > "$RO_SECOND/probe.txt"
printf 'secret\n' > "$OTHER/db"

run() {
  "$WRAP" --root "$ROOT" --state "$STATE" --scratch "$SCRATCH" --sock-dir "$SOCK" \
    --read-only "$RO_WEIRD" --read-only "$RO_SECOND" "$@"
}

start_unix_listener() {
  rm -f "$1"
  /usr/bin/nc -lU "$1" >/dev/null 2>&1 &
  LISTENER_PIDS+=("$!")
}
wait_sock() {
  local i=0
  while [ ! -S "$1" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  [ -S "$1" ]
}
start_unix_listener "$SOCK/control.sock"
start_unix_listener "$SOCK/model.sock"
start_unix_listener "$SOCK/research.sock"
start_unix_listener "$OTHER_SOCK/control.sock"
wait_sock "$SOCK/control.sock" || fail "own socket listeners started"
wait_sock "$SOCK/model.sock" || fail "own socket listeners started"
wait_sock "$SOCK/research.sock" || fail "own socket listeners started"
wait_sock "$OTHER_SOCK/control.sock" || fail "other socket listener started"

PORT=$((40000 + (RANDOM % 20000)))
/usr/bin/nc -l -s 127.0.0.1 "$PORT" >/dev/null 2>&1 &
TCP_PID=$!
sleep 0.3
check_ok "host loopback TCP listener started" kill -0 "$TCP_PID"

check_ok   "read \$ROOT succeeds"                run read-file "$ROOT/probe.txt"
check_fail "write \$ROOT fails"                  run write-root "$ROOT/out"
check_fail "modify existing file in \$ROOT fails" run write-root "$ROOT/probe.txt"
check_fail "delete file in \$ROOT fails"         run delete-root "$ROOT/probe.txt"
check_fail "rename file in \$ROOT fails"         run rename-root "$ROOT/probe.txt"
check_fail "mkdir in \$ROOT fails"               run mkdir-root "$ROOT/newdir"
check_fail "exec file inside \$ROOT fails"       run exec-root "$ROOT/evil.sh"
check_ok   "write \$SCRATCH succeeds"            run write-scratch
check_ok   "write \$STATE succeeds"              run write-state
check_ok   "write \$SANDBOX_TMP succeeds"        run write-tmp
check_ok   'tool PATH includes ripgrep'         run which rg
check_ok   'tool PATH includes instance packages' run which node
check_fail 'read /etc/passwd fails'             run read-passwd
check_fail "read host \$HOME/.ssh fails"         run read-ssh "$HOME"
check_fail 'read another chat state fails'      run read-other "$OTHER/db"
check_fail 'write socket dir fails'             run write-sock "$SOCK/owned"

check_ok   'read --read-only path succeeds'     run read-file "$RO_WEIRD/probe.txt"
check_ok   'second --read-only path readable'   run read-file "$RO_SECOND/probe.txt"
check_fail 'write --read-only path fails'       run write-file "$RO_WEIRD/out"

check_ok   "connect own control socket succeeds"  run sock "$SOCK/control.sock"
check_ok   "connect own model socket succeeds"    run sock "$SOCK/model.sock"
check_ok   "connect own research socket succeeds" run sock "$SOCK/research.sock"
check_fail "connect another chat's socket fails"  run sock "$OTHER_SOCK/control.sock"
check_fail "TCP to 127.0.0.1 fails"               run tcp "$PORT"

export DC_HOST_SENTINEL=leaked
ENV_OUT="$(run env 2>/dev/null)"
unset DC_HOST_SENTINEL
if printf '%s\n' "$ENV_OUT" | grep -q '^DC_HOST_SENTINEL='; then
  fail 'host environment is absent'
else
  pass 'host environment is absent'
fi
if printf '%s\n' "$ENV_OUT" | grep -qx "HOME=$STATE" \
   && printf '%s\n' "$ENV_OUT" | grep -qx "SCRATCH=$SCRATCH" \
   && printf '%s\n' "$ENV_OUT" | grep -qx 'LANG=en_US.UTF-8' \
   && printf '%s\n' "$ENV_OUT" | grep -q "^TMPDIR=$STATE/\\.tmp\\." \
   && printf '%s\n' "$ENV_OUT" | grep -q '^PATH=/nix/store/'; then
  pass 'environment is scrubbed to the launcher values'
else
  fail 'environment is scrubbed to the launcher values'
fi

CRED='{"chatId":"chat-1","credential":"secret \" \\ $ value"}'
STDIN_OUT="$(printf '%s\n' "$CRED" | run stdin 2>/dev/null)"
if [ "$STDIN_OUT" = "$CRED" ]; then
  pass 'credential on stdin reaches the worker untouched'
else
  fail 'credential on stdin reaches the worker untouched'
fi

TMP_PATH="$(run print-tmp 2>/dev/null | tail -n 1)"
case "$TMP_PATH" in
  "$STATE"/.tmp.*)
    if [ ! -e "$TMP_PATH" ]; then
      pass 'per-process temporary directory is removed on exit'
    else
      fail 'per-process temporary directory is removed on exit'
    fi
    ;;
  *) fail 'per-process temporary directory is removed on exit' ;;
esac

rm -f "$SCRATCH/term" "$SCRATCH/pid"
"$WRAP" --root "$ROOT" --state "$STATE" --scratch "$SCRATCH" --sock-dir "$SOCK" \
  --read-only "$RO_WEIRD" --read-only "$RO_SECOND" wait-term >/dev/null 2>&1 &
RUN_PID=$!
i=0
while [ ! -f "$SCRATCH/pid" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
if [ -f "$SCRATCH/pid" ]; then
  kill -TERM "$RUN_PID" 2>/dev/null || true
  i=0
  while [ ! -f "$SCRATCH/term" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  if [ -f "$SCRATCH/term" ]; then
    pass 'SIGTERM reaches the worker'
  else
    fail 'SIGTERM reaches the worker'
  fi
else
  fail 'SIGTERM reaches the worker'
fi
i=0
while kill -0 "$RUN_PID" 2>/dev/null && [ "$i" -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
kill -KILL "$RUN_PID" 2>/dev/null || true
wait "$RUN_PID" 2>/dev/null || true

if [ "$FAILED" -ne 0 ]; then printf 'contract FAILED\n'; exit 1; fi
printf 'contract ok\n'
