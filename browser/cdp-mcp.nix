# The Chrome DevTools MCP server (chrome-devtools-mcp) packaged offline, plus
# the shim that lets a sandboxed agent reach it.
#
# Both halves are platform-neutral. The server is the published npm tarball with
# its dependencies already bundled, so there is no node_modules and no network
# at run time; the shim is python relaying a loopback TCP port into chrome-ctl's
# per-instance unix socket, because the sandbox may only reach unix sockets while
# the server speaks TCP.
#
# The *browser* is the platform's business and lives elsewhere: sandbox/
# chrome.nix takes it as configuration (chrome-linux.nix passes nixpkgs chromium;
# chrome-devtools-mcp.nix passes the pinned Chrome-for-Testing shell for macOS),
# and chrome-ctl exposes it over the same per-instance socket on both.
{ stdenvNoCC, fetchurl, lib, nodejs, python3, writeShellApplication, writeText }:

let
  # ── chrome-devtools-mcp packaged from its prebuilt npm tarball ───────────
  # The published tarball ships a self-contained build/ (puppeteer-core bundled,
  # empty dependencies); no node_modules and no network at build or run time.
  # Connects to an ALREADY-running browser via --browser-url; never launches Chrome.
  cdp-mcp =
    let version = "1.17.0"; in
    stdenvNoCC.mkDerivation {
      pname = "cdp-mcp";
      inherit version;

      src = fetchurl {
        url = "https://registry.npmjs.org/chrome-devtools-mcp/-/chrome-devtools-mcp-${version}.tgz";
        hash = "sha256-wdc528GzNFveQIXM5tke1N5Md8wIDQIBln7tlBvZoAM=";
      };

      # npm tarball unpacks to a single `package/` root.
      sourceRoot = "package";

      installPhase = ''
        runHook preInstall

        mkdir -p $out/lib/chrome-devtools-mcp
        cp -R . $out/lib/chrome-devtools-mcp/

        mkdir -p $out/bin
        cat > $out/bin/cdp-mcp <<EOF
        #!${stdenvNoCC.shell}
        exec ${nodejs}/bin/node \
          $out/lib/chrome-devtools-mcp/out/Default/gen/src/bin/chrome-devtools-mcp.js "\$@"
        EOF
        chmod +x $out/bin/cdp-mcp

        runHook postInstall
      '';

      meta = with lib; {
        description = "chrome-devtools-mcp (CDP browser-automation MCP server), packaged offline";
        homepage = "https://github.com/ChromeDevTools/chrome-devtools-mcp";
        platforms = platforms.darwin ++ platforms.linux;
        mainProgram = "cdp-mcp";
      };
    };

  # ── cdp-mcp-sock: MCP shim over the instance unix socket ─────────────────
  # cdp-mcp only speaks TCP; sandboxed agents may only reach unix sockets.
  # This relays 127.0.0.1:<free> (picked at runtime, so mcp.json needs no
  # fixed port) to $CHROME_INSTANCE_SOCK, then runs cdp-mcp against it.
  cdpMcpSockPy = writeText "cdp-mcp-sock.py" ''
import os, socket, subprocess, sys, threading, time

INSTANCE_SOCK = os.environ.get(
    "CHROME_INSTANCE_SOCK",
    os.path.expanduser("~/.sandbox/chrome/sock/default.sock"))
CDP_MCP = "${cdp-mcp}/bin/cdp-mcp"


def pump(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def handle(conn):
    # Wait briefly in case the agent hasn't run `chrome-ctl start` yet.
    deadline = time.time() + 15.0
    upstream = None
    while time.time() < deadline:
        try:
            upstream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            upstream.connect(INSTANCE_SOCK)
            break
        except OSError:
            upstream = None
            time.sleep(0.25)
    if upstream is None:
        conn.close()
        return
    threading.Thread(target=pump, args=(upstream, conn), daemon=True).start()
    pump(conn, upstream)


def accept_loop(listener):
    while True:
        try:
            conn, _ = listener.accept()
        except OSError:
            break
        threading.Thread(target=handle, args=(conn,), daemon=True).start()


def main():
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", 0))
    listener.listen(16)
    port = listener.getsockname()[1]
    threading.Thread(target=accept_loop, args=(listener,), daemon=True).start()
    proc = subprocess.Popen(
        [CDP_MCP, "--browserUrl=http://127.0.0.1:%d" % port] + sys.argv[1:])
    return proc.wait()


if __name__ == "__main__":
    sys.exit(main())
'';

  cdp-mcp-sock = writeShellApplication {
    name = "cdp-mcp-sock";
    runtimeInputs = [];  # python3 invoked by absolute path; cdp-mcp by store path
    text = ''
      exec ${python3}/bin/python3 ${cdpMcpSockPy} "$@"
    '';
  };
in {
  inherit cdp-mcp cdp-mcp-sock;
}
