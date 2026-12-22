#!/usr/bin/env bash
# Browser approval protocol against the real gate and a real sandboxed read.
# Cold cache produces a non-approvable notice; after a host-side per-entry
# unlock, closing the window leaves a warm agent and the browser must approve.
set -uo pipefail

PASS_WORD="${PASS_SANDBOX_TEST_PASS:?set PASS_SANDBOX_TEST_PASS}"
ENTRY="${PASS_SANDBOX_TEST_ENTRY:-e2e-test}"
SECRET="${PASS_SANDBOX_TEST_SECRET:-sekrit-value-123}"
PROBE="${SANDBOX_PROBE:-pi-sandbox-probe}"
PB="${PASS_SANDBOX:-pass-sandbox}"
PYTHON="${PYTHON:-$(command -v python3 || ls -d /nix/store/*-python3-*/bin/python3 2>/dev/null | head -1)}"
NAME="${PASS_SANDBOX_TEST_NAME:-e2e}"
EMAIL="${PASS_SANDBOX_TEST_EMAIL:-e2e@example.invalid}"
PROJECT="$(mktemp -d /tmp/pass-web-XXXXXX)"
LISTENER=""
fail=0
step() { printf '%-50s' "$1"; }
ok()   { echo "ok ${1:-}"; }
bad()  { echo "FAIL ${1:-}"; fail=1; }
cleanup() {
  [ -n "$LISTENER" ] && kill "$LISTENER" 2>/dev/null || true
  rm -rf "$PROJECT"
}
trap cleanup EXIT

step "initialize the vault for this standalone test"
if [ ! -s "$HOME/.pass-sandbox/vault/.gpg-id" ]; then
  printf '%s\n%s\n\n' "$PASS_WORD" "$PASS_WORD" \
    | "$PB" init --name "$NAME" --email "$EMAIL" >/tmp/pass-web-init.log 2>&1 || true
fi
[ -s "$HOME/.pass-sandbox/vault/.gpg-id" ] && ok || bad "$(tail -2 /tmp/pass-web-init.log 2>/dev/null)"

step "grant a synthetic entry and prepare its scope"
if "$PB" locked 2>/dev/null | grep -qx "$ENTRY" || printf '%s\n' "$SECRET" | "$PB" insert -m "$ENTRY" >/dev/null 2>&1; then
  (cd "$PROJECT" && "$PB" unlock "$ENTRY" >/dev/null 2>&1 && "$PB" scope prepare --for "$PROJECT" >/dev/null 2>&1 && "$PB" gpg lock >/dev/null 2>&1) && ok || bad "scope setup failed"
else
  bad "could not create the vault entry"
fi

cat > "$PROJECT/web_client.py" <<'PY'
import hashlib, json, os, socket, struct, sys, time

def request(sock, op, args):
    payload = json.dumps({"op": op, "args": args}).encode()
    sock.sendall(struct.pack("!I", len(payload)) + payload + struct.pack("!I", 0))

def response(sock):
    frames = []
    for _ in range(3):
        hdr = sock.recv(4)
        if len(hdr) != 4:
            raise EOFError
        size = struct.unpack("!I", hdr)[0]
        data = b""
        while len(data) < size:
            chunk = sock.recv(size - len(data))
            if not chunk:
                raise EOFError
            data += chunk
        frames.append(data)
    return json.loads(frames[0])

def path():
    return os.path.expanduser("~/.pass-sandbox/gate.sock")

def listen(key):
    s = socket.socket(socket.AF_UNIX)
    s.connect(path())
    request(s, "weblisten", [key])
    while True:
        print(json.dumps(response(s).get("fields", {})), flush=True)

def call(key, op, prompt, decision):
    s = socket.socket(socket.AF_UNIX)
    s.connect(path())
    request(s, op, [key, prompt, decision])
    print(json.dumps(response(s)), flush=True)

def wait(filename, kind, exclude):
    deadline = time.time() + 30
    while time.time() < deadline:
        try:
            with open(filename) as f:
                for line in f:
                    try:
                        event = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    if event.get("event") == "prompt" and event.get("kind") == kind and event.get("id") != exclude:
                        print(event["id"], flush=True)
                        return
        except FileNotFoundError:
            pass
        time.sleep(0.05)
    raise SystemExit("no %s prompt arrived" % kind)

def check(filename, kinds):
    labels_ok = {"command", "action", "because", "from", "prog", "running", "in"}
    seen = set()
    with open(filename) as f:
        for line in f:
            if "\x1b" in line:
                raise SystemExit("ESC byte in web event")
            try:
                event = json.loads(line)
            except json.JSONDecodeError:
                continue
            if event.get("event") != "prompt":
                continue
            if "text" in event or "note" in event:
                raise SystemExit("raw text/note field in prompt event")
            params = json.loads(event.get("params", "null"))
            if not isinstance(params, list) or not params:
                raise SystemExit("missing structured params")
            labels = set()
            for p in params:
                if not isinstance(p, dict) or set(p) != {"label", "value"}:
                    raise SystemExit("bad param shape")
                if not isinstance(p["label"], str) or not isinstance(p["value"], str):
                    raise SystemExit("bad param types")
                if p["label"] not in labels_ok:
                    raise SystemExit("unknown param label: %r" % p["label"])
                if "\x1b" in p["value"]:
                    raise SystemExit("ESC in param value")
                labels.add(p["label"])
            if "action" not in labels:
                raise SystemExit("prompt without action param")
            seen.add(event.get("kind"))
    for kind in kinds:
        if kind not in seen:
            raise SystemExit("no %s prompt event" % kind)
    print("ok")

mode = sys.argv[1]
if mode == "listen":
    listen(sys.argv[2])
elif mode == "decide":
    call(sys.argv[2], "webdecide", sys.argv[3], sys.argv[4])
elif mode == "wait":
    wait(sys.argv[2], sys.argv[3], sys.argv[4])
elif mode == "check":
    check(sys.argv[2], sys.argv[3:])
PY

key="$("$PYTHON" -c 'import hashlib, os, sys; print(hashlib.sha256(os.path.realpath(sys.argv[1]).encode()+b"\0"+os.environ.get("PASS_SANDBOX_SCOPE", "").encode()).hexdigest()[:12])' "$PROJECT")"
"$PYTHON" "$PROJECT/web_client.py" listen "$key" > "$PROJECT/events.jsonl" 2>"$PROJECT/listener.err" &
LISTENER=$!
sleep 1

cat > "$PROJECT/read.sh" <<INNER
#!/bin/sh
PASS_SANDBOX_JUSTIFY='e2e: approve a synthetic read through the web gate' pass-sandbox show $ENTRY > "$PROJECT/secret.out" 2>"$PROJECT/secret.err"
echo "inner-exit=\$?" > "$PROJECT/inner.rc"
INNER
chmod +x "$PROJECT/read.sh"

step "cold cache emits a notice, no pinentry and no plaintext"
script -qec "stty rows 40 cols 120; cd '$PROJECT' && TERM=xterm '$PROBE' '$PROJECT/read.sh'" /dev/null \
  >"$PROJECT/cold-dialog.log" 2>&1 </dev/null
cold="$("$PYTHON" "$PROJECT/web_client.py" wait "$PROJECT/events.jsonl" cold none 2>/dev/null)"
if [ -n "$cold" ] && ! grep -q "gpg says:" "$PROJECT/cold-dialog.log" && ! grep -qF "$SECRET" "$PROJECT/secret.out" 2>/dev/null; then
  ok "cold prompt $cold"
else
  bad "$(tr -d '\r' < "$PROJECT/secret.err" 2>/dev/null | head -1)"
fi

step "a cold notice cannot be approved"
result="$("$PYTHON" "$PROJECT/web_client.py" decide "$key" "$cold" allow 2>/dev/null)"
if printf '%s' "$result" | grep -q '"ok": false'; then ok; else bad "$result"; fi

step "host unlock warms the agent; regranting closes its window"
( sleep 3; printf '%s\n' "$PASS_WORD" ) \
  | script -qec "stty rows 40 cols 120; cd '$PROJECT' && TERM=xterm '$PB' unlock -t 60 '$ENTRY'" /dev/null \
      >"$PROJECT/unlock.log" 2>&1
# lock closes the lease and removes the scope copy; unlock regrants without a
# passphrase. The agent's cache stays warm, but reads need approval again.
if (cd "$PROJECT" && "$PB" lock "$ENTRY" >/dev/null 2>&1 && "$PB" unlock "$ENTRY" >/dev/null 2>&1); then ok; else bad "could not close the entry window"; fi

step "warm read waits for browser approval"
rm -f "$PROJECT/secret.out" "$PROJECT/secret.err" "$PROJECT/inner.rc"
script -qec "stty rows 40 cols 120; cd '$PROJECT' && TERM=xterm '$PROBE' '$PROJECT/read.sh'" /dev/null \
  >"$PROJECT/warm-dialog.log" 2>&1 </dev/null &
READER=$!
prompt="$("$PYTHON" "$PROJECT/web_client.py" wait "$PROJECT/events.jsonl" approval "$cold" 2>/dev/null)"
if [ -n "$prompt" ]; then ok "approval prompt $prompt"; else bad "no warm prompt"; fi

step "web events carry structured params and no ANSI"
if "$PYTHON" "$PROJECT/web_client.py" check "$PROJECT/events.jsonl" cold approval >/dev/null 2>"$PROJECT/check.err"; then
  ok
else
  bad "$(head -1 "$PROJECT/check.err" 2>/dev/null)"
fi

step "webdecide allow releases the synthetic secret once"
"$PYTHON" "$PROJECT/web_client.py" decide "$key" "$prompt" allow > "$PROJECT/decision.json" 2>/dev/null
wait "$READER" 2>/dev/null || true
got="$(tr -d '\r' < "$PROJECT/secret.out" 2>/dev/null | head -1)"
if [ "$got" = "$SECRET" ] && grep -q "inner-exit=0" "$PROJECT/inner.rc" 2>/dev/null; then
  ok "secret returned after approval"
else
  bad "$(tr -d '\r' < "$PROJECT/secret.err" 2>/dev/null | head -1)"
fi

step "a consumed prompt cannot be approved again"
result="$("$PYTHON" "$PROJECT/web_client.py" decide "$key" "$prompt" allow 2>/dev/null)"
if printf '%s' "$result" | grep -q '"ok": false'; then ok; else bad "$result"; fi

step "listener gone: a read falls back to the normal pinentry"
kill "$LISTENER" 2>/dev/null || true
wait "$LISTENER" 2>/dev/null || true
LISTENER=""
(cd "$PROJECT" && "$PB" gpg lock >/dev/null 2>&1) || true
rm -f "$PROJECT/secret.out" "$PROJECT/secret.err" "$PROJECT/inner.rc" "$PROJECT/fallback-dialog.log"
( sleep 2; printf '%s\n' "$PASS_WORD" ) \
  | script -qec "stty rows 40 cols 120; cd '$PROJECT' && TERM=xterm '$PROBE' '$PROJECT/read.sh'" /dev/null \
      >"$PROJECT/fallback-dialog.log" 2>&1
got="$(tr -d '\r' < "$PROJECT/secret.out" 2>/dev/null | head -1)"
if [ "$got" = "$SECRET" ] && grep -q "inner-exit=0" "$PROJECT/inner.rc" 2>/dev/null \
   && grep -q "key:" "$PROJECT/fallback-dialog.log"; then
  ok "secret returned through the dialog"
else
  bad "$(tr -d '\r' < "$PROJECT/secret.err" 2>/dev/null | head -1)"
fi

[ "$fail" -eq 0 ] && echo "pass-sandbox-web-e2e: PASS" || echo "pass-sandbox-web-e2e: FAIL"
exit "$fail"
