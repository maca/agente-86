# pass-sandbox-gate — the host-side gate every sandboxed key use goes through.
#
# Two programs out of one module (see gate/):
#   pass-sandbox-gate        the daemon, run by launchd for the logged-in user
#   pass-sandbox-gate-client the sandbox side, installed under four names:
#       pass-sandbox-exec    register a command, then become it
#       pass-sandbox-gpg     git's gpg.program
#       pass-sandbox-ctl     the pass-sandbox CLI's store operations
#       browser-ctl          the visible-browser CLI's tool operations
#
# The four client names are REAL FILES, not symlinks: the gate identifies a
# session by the exec path of the binary that registers it, and that has to be
# exactly `pass-sandbox-exec`.
#
# The module is Go with one third-party dependency, Chroma
# (github.com/alecthomas/chroma/v2), for the shell syntax highlighting on the
# prompt pane, and one cgo file for the darwin process/credential lookups — so
# it is a buildGoModule with a vendor hash, not a bare mkDerivation.
{ lib, buildGoModule, gnupg, pass, pinentryTerminal, pinentryFallback, guiFirst ? false, sallyport ? null }:

let
  # A pinentry package's program is its own pname (see pass-sandbox.nix).
  pinentryBin = p: "${p}/bin/${p.pname or "pinentry"}";
in
buildGoModule rec {
  pname = "pass-sandbox-gate";
  version = "1.0.0";
  src = ./gate;
  vendorHash = "sha256-SPNo2po6MJ+Q8vIeDpV9nDcVHGk3sb8Mv7UZva8CjYo=";

  # Programs the gate runs on the host side are pinned to their store paths.
  # (The sandbox client it trusts is found next to its own binary instead, so
  # that path does not have to be known at build time.) Only the daemon takes
  # these, so buildPhase is spelled out rather than using subPackages.
  ldflags = [
    "-s"
    "-w"
    "-X"
    "main.gpgBin=${gnupg}/bin/gpg"
    "-X"
    "main.passBin=${pass}/bin/pass"
    "-X"
    "main.pinentry=${pinentryBin pinentryFallback}"
    "-X"
    "main.pinentryTty=${pinentryBin pinentryTerminal}"
  ] ++ lib.optionals guiFirst [
    "-X"
    "main.guiFirst=1"
  ] ++ lib.optionals (sallyport != null) [
    "-X"
    "main.sallyportBin=${sallyport}/bin/sallyport-daemon"
  ];

  buildPhase = ''
    runHook preBuild
    go build -trimpath -ldflags "${lib.concatStringsSep " " ldflags}" -o pass-sandbox-gate ./cmd/pass-sandbox-gate
    go build -trimpath -o pass-sandbox-gate-client ./cmd/pass-sandbox-gate-client
    runHook postBuild
  '';

  checkPhase = ''
    runHook preCheck
    go test ./... -count=1
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin
    install -m755 pass-sandbox-gate pass-sandbox-gate-client $out/bin/
    # Real files, not links: see the header.
    for n in pass-sandbox-exec pass-sandbox-gpg pass-sandbox-ctl browser-ctl; do
      cp $out/bin/pass-sandbox-gate-client $out/bin/$n
    done
    runHook postInstall
  '';

  # Go runtime tuning for the daemon, applied by its supervisor (launchd agent,
  # systemd user service). The gate's live heap is a few hundred KB, so the
  # default GOGC=100 lets it double before collecting; 50 keeps it nearer the
  # live set. GOMEMLIMIT is soft: it makes the collector and the scavenger
  # (which hands freed pages back to the OS) aggressive near the limit, and is
  # never a hard cap - a frame up to wire.MaxFrame still fits, only with more GC.
  passthru.runtimeEnv = {
    GOGC = "50";
    GOMEMLIMIT = "32MiB";
  };

  meta = with lib; {
    description = "Gate for sandboxed agents' access to gpg and ssh keys";
    license = licenses.mit;
    # The gate is portable now (sysinfo has a /proc implementation).
    platforms = platforms.darwin ++ platforms.linux;
  };
}
