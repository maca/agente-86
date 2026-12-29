# Immutable worker runtime for one durable chat process. The sources live
# outside node_modules so Node's native type stripping applies to them; the
# dependency tree is installed from the committed lockfile with no network at
# install time (every locked tarball is a fixed-output fetch).
{ pkgs, lib ? pkgs.lib }:

let
  nodejs = pkgs.nodejs_24 or pkgs.nodejs_22;
  lock = builtins.fromJSON (builtins.readFile ./package-lock.json);
  locked = lib.filterAttrs (path: _: path != "") lock.packages;

  entries = lib.mapAttrsToList (path: meta:
    let
      fileName = "${builtins.hashString "sha256" path}.tgz";
    in {
      inherit path fileName;
      tarball = pkgs.fetchurl { url = meta.resolved; hash = meta.integrity; };
    }) locked;

  byPath = builtins.listToAttrs (map (e: { name = e.path; value = e; }) entries);

  rewrittenLock = lock // {
    packages = lib.mapAttrs (path: meta:
      if path == "" then meta
      else meta // { resolved = "file:./tarballs/${byPath.${path}.fileName}"; }
    ) lock.packages;
  };

  lockFile = pkgs.writeText "pi-durable-webchat-package-lock.json"
    (builtins.toJSON rewrittenLock);

  workspace = pkgs.runCommand "pi-durable-webchat-npm-workspace" { } ''
    mkdir -p $out/tarballs
    cp ${./package.json} $out/package.json
    cp ${lockFile} $out/package-lock.json
    ${lib.concatMapStrings (e: "cp ${e.tarball} $out/tarballs/${e.fileName}\n") entries}
  '';
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "pi-durable-webchat-worker";
  version = "0.1.0";
  src = workspace;
  nativeBuildInputs = [ nodejs ];
  dontConfigure = true;

  buildPhase = ''
    runHook preBuild
    export HOME=$TMPDIR
    export npm_config_cache=$TMPDIR/npm-cache
    export NODE_EXTRA_CA_CERTS=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
    export SSL_CERT_FILE=$NODE_EXTRA_CA_CERTS
    ${nodejs}/bin/npm ci --omit=dev --no-audit --no-fund --ignore-scripts --offline
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/pi-durable-webchat/backend $out/pi-webchat/backend $out/bin
    cp -r ${./backend/src} $out/pi-durable-webchat/backend/src
    cp -r ${./prompts} $out/pi-durable-webchat/prompts
    cp -r ${../pi-webchat/backend/src} $out/pi-webchat/backend/src
    cp package.json $out/package.json
    cp -a node_modules $out/node_modules
    cat > $out/bin/pi-durable-webchat-worker <<EOF
#!${pkgs.bash}/bin/bash
exec ${nodejs}/bin/node $out/pi-durable-webchat/backend/src/worker.ts "\$@"
EOF
    chmod +x $out/bin/pi-durable-webchat-worker
    runHook postInstall
  '';

  meta = {
    description = "Sandboxed pi-durable chat worker and its locked dependencies";
    mainProgram = "pi-durable-webchat-worker";
  };
}
