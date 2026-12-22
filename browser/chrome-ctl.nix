# On-demand Chrome lifecycle for sandboxed agents.
#
# Chrome must run OUTSIDE sandbox-exec: Chromium aborts under a deny-default
# Seatbelt profile (mach services it needs are denied; nested sandbox_init is
# forbidden). So a singleton daemon outside the sandbox owns all instances;
# agents inside talk to it over a unix control socket:
#
#   chrome-ctl daemon|ensure   — host side (ensure runs at wrapper startup,
#                                retires stale-build daemons by version)
#   chrome-ctl start|stop|status|... — agent side
#
# One daemon serves all agent types. Instances have their own profile +
# unix-socket CDP endpoint ($CHROME_ROOT/sock/<name>.sock, 0600) relayed to
# Chrome's internal loopback port; agents never see TCP ports. Ephemeral
# profile by default, `start profile=NAME` for persistent state, `start new`
# for an extra isolated instance (i-1..i-8). Idle instances are reaped after
# CHROME_IDLE_TIMEOUT seconds; wrappers `stop all` when the last agent exits.
#
# Returns { chrome-ctl }.
{ lib, python3, writeText, writeShellApplication, chrome-launcher }:

let
  # chrome-launcher (./chrome-devtools-mcp.nix) starts one headless Chrome on
  # a given CDP port + profile dir and manages the pid/port files inside it.
  chromeCtlPy = writeText "chrome-ctl.py" ''
import json, os, shlex, shutil, signal, socket, subprocess, sys, tempfile
import threading, time
import urllib.request


def env(name, default):
    value = os.environ.get(name, "")
    return value if value else default


ROOT          = env("CHROME_ROOT",
                    os.path.join(os.path.expanduser("~"), ".sandbox", "chrome"))
SOCKET_PATH   = env("CHROME_SOCKET", os.path.join(ROOT, "control.sock"))
SOCK_DIR      = os.path.join(ROOT, "sock")
LAUNCHER      = env("CHROME_LAUNCHER", "${chrome-launcher}/bin/chrome-launcher")
DEFAULT_INST  = env("CHROME_INSTANCE", "default")
IDLE_TIMEOUT  = int(env("CHROME_IDLE_TIMEOUT", "900"))
POLL_INTERVAL = float(env("CHROME_POLL_INTERVAL", "30"))

INSTANCES_DIR = os.path.join(ROOT, "instances")   # ephemeral profiles
PROFILES_DIR  = os.path.join(ROOT, "profiles")    # named persistent profiles

# Extra instance names must stay in sync with the literal socket allowlist
# in chrome-agent-common.nix.
EXTRA_NAMES = ["i-%d" % n for n in range(1, 9)]

# `ensure` compares this to the live daemon's and restarts it on mismatch —
# the daemon is a long-lived singleton and would otherwise serve stale code.
SCRIPT_PATH = os.path.abspath(__file__)

_lock = threading.RLock()
_instances = {}  # name -> instance dict
_shutdown = threading.Event()


# ── pid/port/profile helpers ────────────────────────────────────────────────

def read_pid(profile_dir):
    try:
        with open(os.path.join(profile_dir, "chrome.pid")) as fh:
            return int(fh.read().strip())
    except (OSError, ValueError):
        return None


def read_port(profile_dir):
    try:
        with open(os.path.join(profile_dir, "cdp.port")) as fh:
            return int(fh.read().strip())
    except (OSError, ValueError):
        return None


def pid_alive(pid):
    if pid is None:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except OSError:
        return True
    return True


def instance_info(inst):
    return {
        "instance": inst["name"],
        "socket": inst["socket_path"],
        "pid": inst["pid"],
        "profile": inst.get("profile_name"),
        "ephemeral": inst["ephemeral"],
        "idle_for": int(time.time() - inst["last_activity"]),
    }


def cleanup_profile(inst):
    if inst["ephemeral"]:
        shutil.rmtree(inst["profile_dir"], ignore_errors=True)
    else:
        for f in ("chrome.pid", "cdp.port", "instance.json"):
            try:
                os.unlink(os.path.join(inst["profile_dir"], f))
            except OSError:
                pass


def _touch(inst):
    # Bytes flowing through the CDP relay are proof of agent activity:
    # reset the idle timer so the reaper never reclaims an in-use instance.
    # (The old code only counted CDP target-list changes — page opens and
    # navigations — so long stretches of eval/snapshot/click on one page
    # looked "idle" and were reaped mid-task.)
    if inst is not None:
        try:
            inst["last_activity"] = time.time()
        except Exception:
            pass


def _pump(src, dst, inst=None):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
            _touch(inst)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def _relay_conn(conn, port, inst=None):
    try:
        upstream = socket.create_connection(("127.0.0.1", port), timeout=5)
    except OSError:
        conn.close()
        return
    if inst is not None:
        with _lock:
            inst["active_conns"] = inst.get("active_conns", 0) + 1
    try:
        threading.Thread(target=_pump, args=(upstream, conn, inst),
                         daemon=True).start()
        _pump(conn, upstream, inst)
    finally:
        if inst is not None:
            with _lock:
                inst["active_conns"] = max(0, inst.get("active_conns", 0) - 1)


def start_relay(inst):
    path = inst["socket_path"]
    try:
        os.unlink(path)
    except OSError:
        pass
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(path)
    os.chmod(path, 0o600)
    srv.listen(16)
    srv.settimeout(1.0)
    inst["relay"] = srv

    def loop():
        while not inst.get("relay_closed"):
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=_relay_conn,
                             args=(conn, inst["port"], inst),
                             daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()


def stop_relay(inst):
    inst["relay_closed"] = True
    srv = inst.get("relay")
    if srv is not None:
        try:
            srv.close()
        except OSError:
            pass
    try:
        os.unlink(inst["socket_path"])
    except OSError:
        pass


# ── instance lifecycle ──────────────────────────────────────────────────────

def free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def free_instance_name():
    for name in EXTRA_NAMES:
        if name not in _instances:
            return name
    return None


def launch(name, profile_name=None):
    with _lock:
        inst = _instances.get(name)
        if inst is not None:
            if pid_alive(inst["pid"]):
                if profile_name and profile_name != inst.get("profile_name"):
                    return {"ok": False,
                            "error": "instance '%s' is running with %s" %
                            (name, "an ephemeral profile" if inst["ephemeral"]
                             else "profile '%s'" % inst.get("profile_name"))}
                inst["last_activity"] = time.time()
                return dict({"ok": True, "reused": True}, **instance_info(inst))
            stop_instance(inst)
        if profile_name:
            profile_dir = os.path.join(PROFILES_DIR, profile_name)
            os.makedirs(profile_dir, exist_ok=True)
            ephemeral = False
        else:
            os.makedirs(INSTANCES_DIR, exist_ok=True)
            profile_dir = tempfile.mkdtemp(prefix="%s-" % name, dir=INSTANCES_DIR)
            ephemeral = True
        port = free_port()
        inst = {"name": name, "port": port, "pid": None,
                "profile_dir": profile_dir, "profile_name": profile_name,
                "ephemeral": ephemeral,
                "socket_path": os.path.join(SOCK_DIR, name + ".sock"),
                "last_activity": time.time(), "last_targets": None,
                "active_conns": 0}
        child_env = dict(os.environ)
        child_env["CHROME_PROFILE_DIR"] = profile_dir
        child_env["CDP_PORT"] = str(port)
        # KEEP_CHROME=1 makes chrome-launcher exit once CDP is ready, leaving
        # Chrome running and the pid/port files in place for later teardown.
        child_env["KEEP_CHROME"] = "1"
        # Chrome inherits the launcher's stdout and outlives it; a pipe would
        # never reach EOF (subprocess.run would block past its own timeout).
        with tempfile.TemporaryFile("w+") as out:
            try:
                proc = subprocess.run([LAUNCHER], env=child_env, stdout=out,
                                      stderr=subprocess.STDOUT, timeout=90)
            except subprocess.TimeoutExpired:
                cleanup_profile(inst)
                return {"ok": False, "error": "chrome-launcher timed out"}
            if proc.returncode != 0:
                out.seek(0)
                tail = out.read().strip()[-600:]
                cleanup_profile(inst)
                return {"ok": False,
                        "error": "chrome-launcher exited %d: %s" % (proc.returncode, tail)}
        inst["pid"] = read_pid(profile_dir)
        # Persist enough to re-adopt this instance after a daemon restart.
        try:
            with open(os.path.join(profile_dir, "instance.json"), "w") as fh:
                json.dump({"name": name, "port": port,
                           "profile_name": profile_name,
                           "ephemeral": ephemeral}, fh)
        except OSError:
            pass
        os.makedirs(SOCK_DIR, exist_ok=True)
        start_relay(inst)
        _instances[name] = inst
        return dict({"ok": True}, **instance_info(inst))


def stop_instance(inst):
    pid = inst["pid"]
    if pid is not None and pid_alive(pid):
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
        deadline = time.time() + 3.0
        while time.time() < deadline and pid_alive(pid):
            time.sleep(0.05)
        if pid_alive(pid):
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
    stop_relay(inst)
    cleanup_profile(inst)
    _instances.pop(inst["name"], None)


def stop(name):
    with _lock:
        inst = _instances.get(name)
        if inst is None:
            return {"ok": True, "stopped": False,
                    "note": "no instance '%s'" % name}
        stop_instance(inst)
        return {"ok": True, "stopped": True, "instance": name}


def stop_all():
    with _lock:
        stopped = []
        for name in list(_instances):
            inst = _instances.get(name)
            if inst is not None:
                stop_instance(inst)
                stopped.append(name)
        # Sweep pid files the registry doesn't know + stale instance sockets.
        for base in (INSTANCES_DIR, PROFILES_DIR):
            if not os.path.isdir(base):
                continue
            for entry in os.listdir(base):
                pid = read_pid(os.path.join(base, entry))
                if pid is not None and pid_alive(pid):
                    try:
                        os.kill(pid, signal.SIGTERM)
                    except OSError:
                        pass
        if os.path.isdir(SOCK_DIR):
            for entry in os.listdir(SOCK_DIR):
                try:
                    os.unlink(os.path.join(SOCK_DIR, entry))
                except OSError:
                    pass
        return {"ok": True, "stopped": stopped}


def adopt_orphans():
    """Re-adopt instances that kept running across a daemon restart."""
    for base, ephemeral in ((INSTANCES_DIR, True), (PROFILES_DIR, False)):
        if not os.path.isdir(base):
            continue
        for entry in os.listdir(base):
            profile_dir = os.path.join(base, entry)
            if not os.path.isdir(profile_dir):
                continue
            pid = read_pid(profile_dir)
            if not pid_alive(pid):
                if ephemeral:
                    shutil.rmtree(profile_dir, ignore_errors=True)
                continue
            meta = {}
            try:
                with open(os.path.join(profile_dir, "instance.json")) as fh:
                    meta = json.load(fh)
            except (OSError, ValueError):
                pass
            name = meta.get("name") or (None if ephemeral else entry)
            port = meta.get("port") or read_port(profile_dir)
            if not name or not port or name in _instances:
                continue
            inst = {"name": name, "port": port, "pid": pid,
                    "profile_dir": profile_dir,
                    "profile_name": meta.get("profile_name"),
                    "ephemeral": bool(meta.get("ephemeral", ephemeral)),
                    "socket_path": os.path.join(SOCK_DIR, name + ".sock"),
                    "last_activity": time.time(), "last_targets": None,
                    "active_conns": 0}
            os.makedirs(SOCK_DIR, exist_ok=True)
            start_relay(inst)
            _instances[name] = inst


# ── idle reaper ─────────────────────────────────────────────────────────────

def target_signature(port):
    """CDP target list changes as pages are opened/navigated/closed."""
    url = "http://127.0.0.1:%d/json/list" % port
    try:
        with urllib.request.urlopen(url, timeout=3) as resp:
            targets = json.loads(resp.read().decode("utf-8", "replace"))
    except Exception:
        return None
    return sorted((t.get("id", ""), t.get("url", ""), t.get("title", ""))
                  for t in targets if isinstance(t, dict))


def reaper():
    while not _shutdown.wait(POLL_INTERVAL):
        if IDLE_TIMEOUT <= 0:
            continue
        for name in list(_instances):
            inst = _instances.get(name)
            if inst is None:
                continue
            if not pid_alive(inst["pid"]):
                with _lock:
                    if _instances.get(name) is inst:
                        stop_instance(inst)
                continue
            # A live relay connection means the agent is mid-command
            # (e.g. a long eval or slow navigation). Never reap while active.
            if inst.get("active_conns", 0) > 0:
                continue
            sig = target_signature(inst["port"])
            if sig is not None and sig != inst["last_targets"]:
                inst["last_targets"] = sig
                inst["last_activity"] = time.time()
                continue
            if time.time() - inst["last_activity"] > IDLE_TIMEOUT:
                sys.stderr.write("chrome-ctl: stopping idle instance '%s' after %ds\n"
                                 % (name, IDLE_TIMEOUT))
                with _lock:
                    if _instances.get(name) is inst:
                        stop_instance(inst)


# ── command handling ────────────────────────────────────────────────────────

def status():
    with _lock:
        for name in list(_instances):
            inst = _instances.get(name)
            if inst is not None and not pid_alive(inst["pid"]):
                stop_instance(inst)
        return {
            "ok": True,
            "default_instance": DEFAULT_INST,
            "idle_timeout": IDLE_TIMEOUT,
            "instances": {n: instance_info(i) for n, i in _instances.items()},
        }


def handle(line):
    try:
        tokens = shlex.split(line)
    except ValueError:
        return {"ok": False, "error": "cannot parse command"}
    if not tokens:
        return {"ok": True, "pong": True}
    cmd = tokens[0].lower()
    flags = set(t for t in tokens[1:] if "=" not in t)
    kwargs = dict(t.split("=", 1) for t in tokens[1:] if "=" in t)

    if cmd == "ping":
        return {"ok": True, "pong": True, "instances": len(_instances)}
    if cmd == "version":
        return {"ok": True, "script": SCRIPT_PATH, "idle_timeout": IDLE_TIMEOUT}
    if cmd in ("status", "list"):
        return status()
    if cmd == "start":
        profile = kwargs.get("profile")
        if "new" in flags:
            name = free_instance_name()
            if name is None:
                return {"ok": False, "error": "no free instance slots "
                        "(max %d extras)" % len(EXTRA_NAMES)}
            return launch(name, profile)
        return launch(kwargs.get("instance", DEFAULT_INST), profile)
    if cmd == "stop":
        if "all" in flags:
            return stop_all()
        return stop(kwargs.get("instance", DEFAULT_INST))
    if cmd == "keepalive":
        inst = _instances.get(kwargs.get("instance", DEFAULT_INST))
        if inst is not None:
            inst["last_activity"] = time.time()
        return {"ok": True}
    if cmd == "shutdown":
        _shutdown.set()
        return {"ok": True, "shutdown": True}
    return {"ok": False, "error": "unknown command: " + cmd}


# ── socket plumbing ─────────────────────────────────────────────────────────

def read_line(sock):
    buf = b""
    while b"\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            break
        buf += chunk
    return buf.split(b"\n", 1)[0].decode("utf-8", "replace")


def send(line, timeout=15.0):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(timeout)
            sock.connect(SOCKET_PATH)
            sock.sendall((line + "\n").encode("utf-8"))
            payload = read_line(sock)
        return json.loads(payload or "{}")
    except (OSError, ValueError) as exc:
        return {"ok": False,
                "error": "cannot reach chrome daemon at %s: %s" % (SOCKET_PATH, exc)}


def ping():
    return send("ping", timeout=5.0).get("ok", False)


def serve_client(conn):
    with conn:
        conn.settimeout(8.0)
        try:
            line = read_line(conn)
        except OSError:
            return
        if not line:
            return
        try:
            resp = handle(line)
        except Exception as exc:  # never let one bad request kill the daemon
            resp = {"ok": False, "error": "internal error: %s" % exc}
        try:
            conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))
        except OSError:
            pass


def run_daemon():
    os.makedirs(ROOT, exist_ok=True)
    os.makedirs(SOCK_DIR, exist_ok=True)
    adopt_orphans()
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        server.bind(SOCKET_PATH)
    except OSError:
        if ping():
            sys.stderr.write("chrome-ctl: daemon already running\n")
            return 0
        try:
            os.unlink(SOCKET_PATH)
        except OSError:
            pass
        try:
            server.bind(SOCKET_PATH)
        except OSError as exc:
            sys.stderr.write("chrome-ctl: cannot bind %s: %s\n" % (SOCKET_PATH, exc))
            return 1
    os.chmod(SOCKET_PATH, 0o600)
    server.listen(16)
    server.settimeout(1.0)
    threading.Thread(target=reaper, daemon=True).start()
    sys.stderr.write("chrome-ctl: daemon listening on %s (idle timeout %ds)\n"
                     % (SOCKET_PATH, IDLE_TIMEOUT))
    try:
        while not _shutdown.is_set():
            try:
                conn, _ = server.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            # Threaded: a slow `start` must not block `status`/`stop`.
            threading.Thread(target=serve_client, args=(conn,), daemon=True).start()
    finally:
        try:
            server.close()
        except OSError:
            pass
        try:
            os.unlink(SOCKET_PATH)
        except OSError:
            pass
    return 0


def spawn_daemon():
    os.makedirs(ROOT, exist_ok=True)
    log = open(os.path.join(ROOT, "chrome-ctl.log"), "a")
    child_env = dict(os.environ)
    child_env.setdefault("CHROME_ROOT", ROOT)
    child_env.setdefault("CHROME_SOCKET", SOCKET_PATH)
    child_env.setdefault("CHROME_LAUNCHER", LAUNCHER)
    child_env.setdefault("CHROME_IDLE_TIMEOUT", str(IDLE_TIMEOUT))
    # Detached re-exec in daemon mode (persistent singleton, like ssh-agent).
    subprocess.Popen([sys.executable, SCRIPT_PATH, "daemon"], env=child_env,
                     stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                     start_new_session=True)
    deadline = time.time() + 10.0
    while time.time() < deadline:
        if ping():
            return 0
        time.sleep(0.1)
    sys.stderr.write("chrome-ctl: daemon failed to start\n")
    return 1


def ensure_daemon():
    running = send("version", timeout=5.0)
    if running.get("ok"):
        if running.get("script") == SCRIPT_PATH:
            return 0
        # Retire a stale-build daemon; its Chrome instances are re-adopted
        # from pid files by the new one (see adopt_orphans).
        send("shutdown", timeout=5.0)
        deadline = time.time() + 5.0
        while time.time() < deadline and ping():
            time.sleep(0.1)
    return spawn_daemon()


def main(argv):
    if not argv:
        sys.stderr.write(
            "usage: chrome-ctl start [new] [instance=NAME] [profile=NAME]\n"
            "       chrome-ctl stop [all] [instance=NAME]\n"
            "       chrome-ctl status|list|keepalive [instance=NAME]|version\n"
            "       chrome-ctl daemon|ensure\n")
        return 2
    cmd = argv[0].lower()
    if cmd == "daemon":
        return run_daemon()
    if cmd == "ensure":
        return ensure_daemon()
    if cmd in ("start", "stop", "status", "list", "keepalive", "ping", "version"):
        line = " ".join(argv)
        # `start` waits on chrome-launcher's own 90s budget.
        res = send(line, timeout=100.0 if cmd == "start" else 15.0)
        if not res.get("ok", False):
            sys.stderr.write("chrome-ctl: %s\n" % str(res.get("error", "failed")))
            return 1
        print(json.dumps(res, indent=2))
        return 0
    sys.stderr.write("chrome-ctl: unknown command: %s\n" % cmd)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
'';

in {
  chrome-ctl = writeShellApplication {
    name = "chrome-ctl";
    runtimeInputs = [];  # python3 is invoked by absolute path below
    text = ''
      exec ${python3}/bin/python3 ${chromeCtlPy} "$@"
    '';
  };
}
