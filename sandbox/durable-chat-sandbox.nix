# Launcher for one sandboxed durable-webchat process, per chat.
#
# Wraps the durable chat worker so the daemon can exec it once per chat with
# no host credentials or environment, no IP networking, a read-only instance
# directory, read-only extra paths, three writable directories (state, scratch,
# one fresh temporary directory removed on exit), and only the chat's own
# control/model/research unix sockets. macOS uses sandbox-exec with a
# deny-default SBPL profile; Linux uses bubblewrap with --unshare-net and
# explicit mounts. Signals received by the launcher are forwarded to the child.
{ pkgs, name, package, binary ? "${package}/bin/${package.meta.mainProgram or package.pname}", runtimeInputs ? [], readOnlyPaths ? [] }:

let
  lib = pkgs.lib;
  sbpl = import ./sbpl.nix { inherit lib; };
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;

  sbplProfile = with sbpl; render ([
    version1
    denyDefault

    (allow [ "process-fork" ] [])
    (allow [ "signal" ] [ [ "target" "self" ] ])

    (allow [ "sysctl-read" ] [])
    (deny  [ "sysctl-read" ] [
      (sysctlName      "kern.procargs")
      (sysctlName      "kern.procargs2")
      (sysctlNameRegex "^kern\\.proc\\.")
    ])

    (allow [ "process-exec" ] [
      (subpath "/nix/store")
      (subpath "/usr")
      (subpath "/bin")
      (subpath "/System")
    ])

    (allow [ "mach-lookup" ] [
      (globalNamePrefix "com.apple.system.")
      (globalNamePrefix "com.apple.SystemConfiguration.")
      (globalName "com.apple.securityd.xpc")
      (globalName "com.apple.SecurityServer")
      (globalName "com.apple.trustd.agent")
      (globalName "com.apple.diagnosticd")
    ])
    (allow [ "mach-register"              ] [])
    (allow [ "ipc-posix-shm-read-data"    ] [])
    (allow [ "ipc-posix-shm-write-data"   ] [])
    (allow [ "ipc-posix-shm-write-create" ] [])

    # No IP networking of any kind. Loopback TCP is denied with everything
    # else; only this chat's three unix sockets are reachable.
    (deny  [ "network-outbound" ] [])
    (deny  [ "network-inbound"  ] [])
    (allow [ "network-outbound" ] [
      (remoteUnixSocketAt "$SOCK_Q/control.sock")
      (remoteUnixSocketAt "$SOCK_Q/model.sock")
      (remoteUnixSocketAt "$SOCK_Q/research.sock")
    ])

    # Devices a detached node process needs; no tty (chats are detached).
    (allow [ "file-read*" ] [
      (literal "/dev/null")
      (literal "/dev/urandom")
      (literal "/dev/random")
      (literal "/dev/zero")
    ])
    (allow [ "file-write*" ] [ (literal "/dev/null") ])
    (allow [ "file-read*" "file-write*" ] [ (regex "^/dev/fd/") ])
    (allow [ "file-read-metadata" ] [
      (literal "/dev/stdout")
      (literal "/dev/stderr")
      (literal "/dev/stdin")
    ])

    # System runtime, libraries and frameworks — NOT /System/Volumes.
    (allow [ "file-read*" ] [
      (subpath "/nix/store")
      (subpath "/usr/lib")
      (subpath "/usr/bin")
      (subpath "/usr/share")
      (subpath "/bin")
      (subpath "/System")
    ])
    (deny [ "file-read*" ] [ (subpath "/System/Volumes") ])

    # TLS, localtime and timezone; chats reach the daemon over sockets, not DNS.
    (allow [ "file-read*" ] [
      (subpath "/private/etc/ssl")
      (literal "/private/etc/localtime")
      (literal "/private/var/run/resolv.conf")
    ])
    (allow [ "file-read*" ] [ (subpath "/private/var/db/timezone") ])

    # Read-only instance directory and read-only extra paths; writable only
    # for this chat's state, scratch and per-process temporary directory.
    (allow [ "file-read*" ] [
      (subpath "$ROOT_Q")
      (subpath "$STATE_Q")
      (subpath "$SCRATCH_Q")
      (subpath "$TMP_Q")
    ])
    (allow [ "file-write*" ] [
      (subpath "$STATE_Q")
      (subpath "$SCRATCH_Q")
      (subpath "$TMP_Q")
    ])

    # Opening cwd (launchd default "/") as a directory needs file-read*, not
    # just metadata, or Node aborts on getcwd at startup.
    (allow [ "file-read*" ] [ (literal "/") ])
    (allow [ "file-read-metadata" ] [
      (literal "/")
      (literal "/var")
      (literal "/dev")
      (literal "/etc")
      (literal "/private")
      (literal "/private/etc")
      (literal "/private/var")
      (literal "/private/var/db")
      (literal "/private/var/run")
      (literal "/nix")
      (literal "/nix/store")
    ])
  ]);

  runtimePath = lib.makeBinPath ([ package pkgs.ripgrep ] ++ runtimeInputs);
in
pkgs.writeShellApplication {
  inherit name;
  # trap-only handlers: SC2317 in ShellCheck 0.10, SC2329 in 0.11
  excludeShellChecks = [ "SC2317" "SC2329" ];
  runtimeInputs = [ pkgs.coreutils pkgs.findutils pkgs.bash ] ++ runtimeInputs;
  passthru = {
    inherit runtimePath;
    untestedPlatforms = lib.optionals (!isDarwin) [ pkgs.stdenv.hostPlatform.system ];
  };
  text = ''
    ROOT_DIR=""; STATE_DIR=""; SCRATCH_DIR=""; SOCK_DIR=""
    PRINT_PROFILE=0
    RO_PATHS=()
    ${lib.concatMapStrings (path: "RO_PATHS+=(${lib.escapeShellArg path})\n") readOnlyPaths}
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --root)          [ "$#" -ge 2 ] || { echo "${name}: --root needs a value" >&2; exit 64; }; ROOT_DIR="$2";    shift 2 ;;
        --state)         [ "$#" -ge 2 ] || { echo "${name}: --state needs a value" >&2; exit 64; }; STATE_DIR="$2";   shift 2 ;;
        --scratch)       [ "$#" -ge 2 ] || { echo "${name}: --scratch needs a value" >&2; exit 64; }; SCRATCH_DIR="$2"; shift 2 ;;
        --sock-dir)      [ "$#" -ge 2 ] || { echo "${name}: --sock-dir needs a value" >&2; exit 64; }; SOCK_DIR="$2";    shift 2 ;;
        --read-only)     [ "$#" -ge 2 ] || { echo "${name}: --read-only needs a value" >&2; exit 64; }; RO_PATHS+=("$2"); shift 2 ;;
        --print-profile) PRINT_PROFILE=1;  shift ;;
        --) shift; break ;;
        *) break ;;
      esac
    done

    for a in "$ROOT_DIR" "$STATE_DIR" "$SCRATCH_DIR" "$SOCK_DIR" "''${RO_PATHS[@]}"; do
      case "$a" in
        ""|*$'\n'*|*$'\r'*) echo "${name}: paths must be non-empty single-line values" >&2; exit 64 ;;
        /*) ;;
        *) echo "${name}: --root/--state/--scratch/--sock-dir/--read-only must be absolute" >&2; exit 64 ;;
      esac
    done
    if [ -z "$ROOT_DIR" ] || [ -z "$STATE_DIR" ] || [ -z "$SCRATCH_DIR" ] || [ -z "$SOCK_DIR" ]; then
      echo "${name}: --root/--state/--scratch/--sock-dir are required" >&2; exit 64
    fi

    ROOT_DIR="$(cd "$ROOT_DIR" 2>/dev/null && pwd -P)" \
      || { echo "${name}: --root unusable" >&2; exit 65; }
    [ "$ROOT_DIR" != "/" ] \
      || { echo "${name}: --root must not be /" >&2; exit 65; }
    case "$ROOT_DIR" in
      *"/."*) echo "${name}: --root must not contain hidden components" >&2; exit 65 ;;
    esac
    home_dir="''${HOME:-}"
    if [ -n "$home_dir" ] && [ -d "$home_dir" ]; then
      home_dir="$(cd "$home_dir" && pwd -P)"
    fi
    [ "$ROOT_DIR" != "$home_dir" ] \
      || { echo "${name}: --root must not be \$HOME" >&2; exit 65; }

    mkdir -p "$STATE_DIR" "$SCRATCH_DIR"
    STATE_DIR="$(cd "$STATE_DIR" && pwd -P)"
    SCRATCH_DIR="$(cd "$SCRATCH_DIR" && pwd -P)"
    [ -d "$SOCK_DIR" ] || { echo "${name}: --sock-dir does not exist" >&2; exit 65; }
    SOCK_DIR="$(cd "$SOCK_DIR" && pwd -P)"

    dirs=("$ROOT_DIR" "$STATE_DIR" "$SCRATCH_DIR" "$SOCK_DIR")
    for i in 0 1 2 3; do
      for j in 0 1 2 3; do
        [ "$i" -lt "$j" ] || continue
        a="''${dirs[$i]}"; b="''${dirs[$j]}"
        case "$a" in "$b"|"$b"/*) echo "${name}: sandbox paths overlap" >&2; exit 65 ;; esac
        case "$b" in "$a"|"$a"/*) echo "${name}: sandbox paths overlap" >&2; exit 65 ;; esac
      done
    done
    for p in "''${RO_PATHS[@]}"; do
      case "$p" in
        "$STATE_DIR"|"$STATE_DIR"/*|"$SCRATCH_DIR"|"$SCRATCH_DIR"/*|"$SOCK_DIR"|"$SOCK_DIR"/*)
          echo "${name}: --read-only path overlaps a writable directory" >&2; exit 65 ;;
      esac
    done

    SANDBOX_TMP="$(mktemp -d "$STATE_DIR/.tmp.XXXXXX")"
    CHILD=0
    cleanup() {
      if [ -n "$SANDBOX_TMP" ]; then rm -rf -- "$SANDBOX_TMP"; fi
    }
    forward() {
      if [ "$CHILD" -eq 0 ]; then exit 143; fi
      kill -s "$1" "$CHILD" 2>/dev/null || true
    }
    trap cleanup EXIT
    trap 'forward TERM' TERM
    trap 'forward INT' INT
    trap 'forward HUP' HUP

    PATH="${runtimePath}:/usr/bin:/bin:/usr/sbin:/sbin"
    ENV_ARGS=(
      "HOME=$STATE_DIR"
      "TMPDIR=$SANDBOX_TMP"
      "SCRATCH=$SCRATCH_DIR"
      "LANG=en_US.UTF-8"
      "PATH=$PATH"
    )
    WORKER_ARGS=( --root "$ROOT_DIR" --state "$STATE_DIR" --scratch "$SCRATCH_DIR" --sock-dir "$SOCK_DIR" )
    CMD=()
  '' + lib.optionalString isDarwin ''
    sbpl_escape() {
      local s="$1"
      s="''${s//\\/\\\\}"
      s="''${s//\"/\\\"}"
      printf '%s' "$s"
    }

    ROOT_Q="$(sbpl_escape "$ROOT_DIR")"
    STATE_Q="$(sbpl_escape "$STATE_DIR")"
    SCRATCH_Q="$(sbpl_escape "$SCRATCH_DIR")"
    SOCK_Q="$(sbpl_escape "$SOCK_DIR")"
    TMP_Q="$(sbpl_escape "$SANDBOX_TMP")"

    RO_RULES=""
    META_RULES=""
    for p in "''${RO_PATHS[@]}"; do
      q="$(sbpl_escape "$p")"
      RO_RULES="$RO_RULES
(allow file-read* (subpath \"$q\"))"
    done
    for d in "$ROOT_DIR" "$STATE_DIR" "$SCRATCH_DIR" "$SANDBOX_TMP" "$SOCK_DIR" "''${RO_PATHS[@]}"; do
      p="$(dirname "$d")"
      while [ "$p" != "/" ] && [ "$p" != "/private" ]; do
        q="$(sbpl_escape "$p")"
        META_RULES="$META_RULES
(allow file-read-metadata (literal \"$q\"))"
        p="$(dirname "$p")"
      done
    done

    SB_PROFILE="$(cat <<SBPL
    ${sbplProfile}
$RO_RULES
$META_RULES
SBPL
    )"
    if [ "$PRINT_PROFILE" = 1 ]; then printf '%s\n' "$SB_PROFILE"; exit 0; fi

    CMD=( /usr/bin/sandbox-exec -p "$SB_PROFILE" /usr/bin/env -i "''${ENV_ARGS[@]}" ${binary} "''${WORKER_ARGS[@]}" "$@" )
  '' + lib.optionalString (!isDarwin) ''
    RO_BIND=()
    for p in "''${RO_PATHS[@]}"; do
      if [ -e "$p" ]; then RO_BIND+=( --ro-bind "$p" "$p" ); fi
    done
    CMD=(
      ${pkgs.bubblewrap}/bin/bwrap
      --die-with-parent
      --unshare-user --unshare-ipc --unshare-uts --unshare-pid --unshare-net
      --cap-drop ALL
      --clearenv
      --proc /proc
      --dev /dev
      --tmpfs /tmp
      --ro-bind /nix/store /nix/store
      --ro-bind /usr /usr
      --ro-bind /bin /bin
      --ro-bind /etc/ssl /etc/ssl
      --ro-bind /etc/localtime /etc/localtime
      --ro-bind "$ROOT_DIR" "$ROOT_DIR"
      --ro-bind "$SOCK_DIR" "$SOCK_DIR"
      "''${RO_BIND[@]}"
      --bind "$STATE_DIR" "$STATE_DIR"
      --bind "$SCRATCH_DIR" "$SCRATCH_DIR"
      --bind "$SANDBOX_TMP" "$SANDBOX_TMP"
      --remount-ro /tmp
      --chdir "$STATE_DIR"
      --setenv HOME "$STATE_DIR"
      --setenv TMPDIR "$SANDBOX_TMP"
      --setenv SCRATCH "$SCRATCH_DIR"
      --setenv LANG en_US.UTF-8
      --setenv PATH "$PATH"
      -- ${binary} "''${WORKER_ARGS[@]}" "$@"
    )
  '' + ''
    # Without an explicit stdin redirection non-interactive bash connects
    # background jobs to /dev/null, starving the worker's JSON stdin payload.
    "''${CMD[@]}" <&0 &
    CHILD=$!
    status=0
    while :; do
      if wait "$CHILD"; then status=0; else status=$?; fi
      if ! kill -0 "$CHILD" 2>/dev/null; then break; fi
    done
    exit "$status"
  '';
}
