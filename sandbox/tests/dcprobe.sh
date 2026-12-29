#!/usr/bin/env bash
# Probe run inside the durable-chat sandbox by the contract test. Each mode
# performs one action and exits 0 on success, non-zero on failure.
set -u

STATE=""; SCRATCH=""; MODE=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --root|--sock-dir) shift 2 ;;
    --state)    STATE="$2";    shift 2 ;;
    --scratch)  SCRATCH="$2";  shift 2 ;;
    *) MODE="$1"; shift; break ;;
  esac
done

case "$MODE" in
  read-file|read-root) cat -- "$1" ;;
  read-other)          cat -- "$1" ;;
  write-file|write-root) : > "$1" ;;
  mkdir-root)          mkdir -- "$1" ;;
  delete-root)         rm -f -- "$1" ;;
  rename-root)         mv -- "$1" "$1.moved" ;;
  exec-root)           "$1" ;;
  write-state)         : > "$STATE/out" ;;
  write-scratch)       : > "$SCRATCH/out" ;;
  write-tmp)           : > "$TMPDIR/out" ;;
  print-tmp)           : > "$TMPDIR/out"; printf '%s\n' "$TMPDIR" ;;
  write-sock)          : > "$1" ;;
  env)                 env ;;
  stdin)               cat ;;
  read-passwd)         cat /etc/passwd ;;
  read-ssh)            cat -- "$1/.ssh/config" ;;
  which)               command -v "$1" ;;
  tcp)
    node -e '
      const net = require("node:net");
      const s = net.connect({ host: "127.0.0.1", port: Number(process.argv[1]) });
      const t = setTimeout(() => { console.error("timeout"); process.exit(1); }, 1000);
      s.on("connect", () => { clearTimeout(t); s.end(); process.exit(0); });
      s.on("error", (e) => { clearTimeout(t); console.error(e.message); process.exit(1); });
    ' "$1"
    ;;
  sock)
    node -e '
      const net = require("node:net");
      const s = net.connect(process.argv[1]);
      const t = setTimeout(() => { console.error("timeout"); process.exit(1); }, 1000);
      s.on("connect", () => { clearTimeout(t); s.end(); process.exit(0); });
      s.on("error", (e) => { clearTimeout(t); console.error(e.message); process.exit(1); });
    ' "$1"
    ;;
  wait-term)
    trap 'touch "$SCRATCH/term"; exit 0' TERM
    touch "$SCRATCH/pid"
    while :; do sleep 1; done
    ;;
  *) exit 2 ;;
esac
