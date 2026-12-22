{ writeShellApplication, coreutils, findutils }:

# `nixbin <name> [args…]` — resolve a tool to its nix store binary and run it.
#
# Why this exists: sandboxed agents run with a deny-default Seatbelt profile and
# a curated PATH (see seatbelt-sandbox.nix). Home-manager / nix-darwin install
# user CLI tools into /etc/profiles/per-user/<user>/bin, which is NOT on that
# PATH and is not even readable inside the sandbox. So an agent that execs such
# a tool gets ENOENT and has to be told, every session, to "go look in the nix
# store" — while /nix/store itself is both readable and process-exec allowed.
#
# This closes that gap without widening containment: instead of granting the
# sandbox access to the host's profile directories (which would make every
# personal tool runnable), it resolves a name against the store the sandbox may
# already use.
#
#   nixbin ffmpeg -version        # exec the newest non-dev ffmpeg
#   nixbin -l jq                  # list every candidate, newest first
#
# Two heuristics worth knowing about:
#   * Package name != binary name (typescript ships `tsc`, nodejs ships `node`),
#     so a miss on the package-name glob falls back to a bounded /nix/store scan
#     (~3s on a full store) before giving up.
#   * Newest wins, ordered by the store directory name with its hash stripped
#     (the hash is a random prefix — version-sorting the full name would let it
#     decide instead of the version).
#   * dev/man/doc/debug/lib/source outputs are skipped: an agent asking for
#     `ffmpeg` means the runtime binary, not the -dev output of the same name.

writeShellApplication {
  name = "nixbin";
  runtimeInputs = [ coreutils findutils ];
  text = ''
    usage() {
      echo "usage: nixbin [-l|--list] <command> [args...]" >&2
      echo "       nixbin ffmpeg -version    # resolve from /nix/store and exec" >&2
      exit 2
    }

    list_only=0
    case "''${1:-}" in
      -l|--list) list_only=1; shift ;;
      -h|--help|"") usage ;;
    esac

    name="''${1:-}"
    [ -n "$name" ] || usage
    shift

    shopt -s nullglob
    candidates=( /nix/store/*-"$name"-*/bin/"$name" /nix/store/*-"$name"/bin/"$name" )

    if [ "''${#candidates[@]}" -eq 0 ]; then
      # The binary's name usually differs from its package's, so scan bin/ dirs
      # directly. Bounded depth keeps this to a few seconds on a full store.
      mapfile -t candidates < <(find /nix/store -maxdepth 3 -path '*/bin/*' -name "$name" 2>/dev/null)
    fi

    kept=()
    for candidate in "''${candidates[@]}"; do
      store_dir="$(basename "$(dirname "$(dirname "$candidate")")")"
      case "$store_dir" in
        *-dev|*-dev-*|*-man|*-doc|*-info|*-debug|*-source|*-lib|*-headers) continue ;;
      esac
      # Skip non-executables and dangling symlinks (removed by GC).
      [ -x "$candidate" ] || continue
      kept+=("$candidate")
    done

    if [ "''${#kept[@]}" -eq 0 ]; then
      echo "nixbin: no store binary named '$name'" >&2
      echo "nixbin: it is not in /nix/store — install it (nix shell nixpkgs#$name)" >&2
      echo "nixbin: or add it to runtimeInputs in sandbox/<harness>.nix" >&2
      exit 127
    fi

    # Order by version: key on the store dir name with the leading hash
    # stripped, because that hash is what sort -V would otherwise compare.
    mapfile -t ordered < <(
      for candidate in "''${kept[@]}"; do
        store_dir="$(basename "$(dirname "$(dirname "$candidate")")")"
        printf '%s\t%s\n' "''${store_dir#*-}" "$candidate"
      done | sort -V -k1,1 | cut -f2
    )

    if [ "$list_only" -eq 1 ]; then
      printf '%s\n' "''${ordered[@]}"
      exit 0
    fi

    exec "''${ordered[-1]}" "$@"
  '';
  meta = {
    description = "Resolve a tool from /nix/store and run it (for sandboxed agents)";
    mainProgram = "nixbin";
  };
}
