# Pre-built, audited Pi extensions.
#
# Pulled from the npm registry at build time with pinned integrity hashes,
# then `npm install --production` is run inside the nix sandbox to resolve
# every transitive dependency into the store. The resulting `node_modules/`
# is immutable (nix store) and is written into `~/nix/pi/agent/npm/` via
# home-manager, so:
#
#   * Pi never runs `npm install` at runtime (no network, no postinstall
#     scripts, no arbitrary code from the registry at agent launch).
#   * Adding/removing extensions requires a flake rebuild — users can't
#     install unreviewed extensions from the registry.
#   * The source tree is the one we audited (no surprises between builds).
#
# Settings.json still lists the packages so pi knows to load them; it
# detects they are already present in node_modules and skips install.
#
# Adding or bumping an extension:
#   1. add/update the `pkgSpecs` entry (url + sha256 — fetch once with
#      `nix store prefetch-file --json <url>` and take `.hash`);
#   2. make the package visible to pi: append `npm:<name>@<ver>` to the
#      `packages` list in pi/agent/settings.json;
#   3. refresh harness/pi-extensions-package-lock.json. There is no
#      upstream lockfile, so seed one: `npm install --package-lock-only`
#      into a scratch dir whose package.json lists every entry as
#      `"file:./<tarball-name>"` (same name+version keeps npm from
#      re-resolving the existing entries), then copy the result over.
#      run `npm ci` in the nix build afterwards to confirm it is complete.
{ pkgs }:

let
  pkgSpecs = [
    { name = "pi-intercom";           ver = "0.12.0"; url = "https://registry.npmjs.org/pi-intercom/-/pi-intercom-0.12.0.tgz";        sha256 = "3afadb4495672cbe8c2bec55472fb96866a4cc888d49396e6a9b166652f2d446"; }
    { name = "pi-web-access";         ver = "0.26.0"; url = "https://registry.npmjs.org/pi-web-access/-/pi-web-access-0.26.0.tgz";      sha256 = "22bc953223dd00e5ceebf507fff1bb79451bcca39a38e3c00f2a88389b62b7e4"; }
    { name = "@latentminds/pi-quotas"; ver = "0.5.0";  url = "https://registry.npmjs.org/@latentminds/pi-quotas/-/pi-quotas-0.5.0.tgz"; sha256 = "e151413601b27ef8130ed51bcc9d5a01f520df2cf06b1b370f968a0df6e50057"; }
    { name = "@tintinweb/pi-tasks";   ver = "0.9.0";  url = "https://registry.npmjs.org/@tintinweb/pi-tasks/-/pi-tasks-0.9.0.tgz";      sha256 = "56898047322fae7d25a724cb27ccc6f1b6e6610e234e239875904427772c44f8"; }
    { name = "@hicaru/pi-rlm";        ver = "0.3.16"; url = "https://registry.npmjs.org/@hicaru/pi-rlm/-/pi-rlm-0.3.16.tgz";              sha256 = "e7b5e936e7f7712f42c8c539a47177b0e092b37a7ca4ca18887e0d1d9fa3d87f"; }
    { name = "pi-claude-bridge";      ver = "0.7.0";  url = "https://registry.npmjs.org/pi-claude-bridge/-/pi-claude-bridge-0.7.0.tgz";   sha256 = "dacea772511b81694f58402459788c9cbb800340c614bebd92dbce97138646fd"; }
    { name = "@mipsel64/pi-remote-control"; ver = "0.1.10"; url = "https://registry.npmjs.org/@mipsel64/pi-remote-control/-/pi-remote-control-0.1.10.tgz"; sha256 = "a93b6b1059d99865f2111406423ceb3b8e493619e690a182cd3220c51c5e3fb6"; }
  ];

  # Fetch each audited top-level tarball with a fixed-output derivation so
  # the build verifies the exact tarball before npm sees it.
  fetchedPkgs = map (s: s // {
    tarball = pkgs.fetchurl { inherit (s) url sha256; };
    fileName = baseNameOf s.url;
  }) pkgSpecs;

  pkgJson = builtins.toJSON {
    name = "pi-extensions";
    version = "0.0.0";
    private = true;
    dependencies = builtins.listToAttrs (map (s: {
      name = s.name;
      value = "file:./${s.fileName}";
    }) fetchedPkgs);
  };

  # Workspace: package.json + package-lock.json that reference the local
  # tarballs, plus the tarballs themselves. `npm ci` installs the exact
  # dependency tree locked in package-lock.json and verifies every tarball's
  # integrity hash.
  lockFile = ./pi-extensions-package-lock.json;
  gitIgnore = pkgs.writeText "pi-extensions-gitignore" ''
    node_modules/
    *.log
    npm-debug.log*
  '';

  # Two upstream packages declare pi-host-provided modules ("typebox",
  # "@sinclair/typebox") as runtime `dependencies`. Pi's extension loader
  # injects its own copies via jiti aliases, so such an entry trips the loader's
  # "Host-provided extension packages must be declared in peerDependencies with
  # a '*' range" warning and invites duplicate runtime modules. Rewrite the
  # installed manifests to declare them as "*" peerDependencies. Local
  # workaround for an upstream packaging bug; drop it once the published
  # tarballs carry corrected manifests.
  fixManifests = pkgs.writeText "pi-fix-extension-manifests.mjs" ''
    import { readFileSync, writeFileSync } from "node:fs";

    const hostProvided = {
      "@tintinweb/pi-tasks": ["typebox"],
      "@tintinweb/pi-subagents": ["@sinclair/typebox", "typebox"],
    };

    for (const [name, hostDeps] of Object.entries(hostProvided)) {
      const path = "node_modules/" + name + "/package.json";
      // Best effort: this fixes whatever is actually installed. An extension
      // can drop out of the audited set without this list following, and that
      // must not break the build.
      let manifest;
      try {
        manifest = JSON.parse(readFileSync(path, "utf8"));
      } catch {
        continue;
      }
      manifest.peerDependencies ??= {};
      for (const dep of hostDeps) {
        if (manifest.dependencies) delete manifest.dependencies[dep];
        manifest.peerDependencies[dep] = "*";
      }
      writeFileSync(path, JSON.stringify(manifest, null, 2) + "\n");
    }
  '';

  workspace = pkgs.runCommand "pi-extensions-workspace" { } ''
    mkdir -p $out
    cat > $out/package.json <<EOF
    ${pkgJson}
    EOF
    cp ${lockFile} $out/package-lock.json
    cp ${gitIgnore} $out/.gitignore
    ${builtins.concatStringsSep "\n" (map (s: "cp ${s.tarball} $out/${s.fileName}") fetchedPkgs)}
  '';
in

{
  # Output layout: package.json + node_modules/ + .gitignore — identical shape
  # to what pi expects in ~/nix/pi/agent/npm/.
  pi-extensions-npm = pkgs.stdenv.mkDerivation {
    name = "pi-extensions-npm";
    inherit workspace;
    src = workspace;
    nativeBuildInputs = [ pkgs.nodejs ];

    # Top-level extension tarballs are fetched with pkgs.fetchurl and verified
    # against the sha256 pins in pkgSpecs. The committed package-lock.json pins
    # every transitive dependency and its integrity hash; `npm ci` installs the
    # locked tree exactly. `--ignore-scripts` prevents postinstall code from
    # running during the build.
    # NODE_EXTRA_CA_CERTS is required: the nix build sandbox ships node
    # without a system CA bundle, so HTTPS fetches to the npm registry
    # otherwise fail with UNABLE_TO_GET_ISSUER_CERT_LOCALLY.
    # HOME is set to $TMPDIR so npm can create its cache/log dirs — the
    # default /homeless-shelter fallback is unwritable in the sandbox.
    installPhase = ''
      export HOME=$TMPDIR
      export NODE_EXTRA_CA_CERTS=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
      export SSL_CERT_FILE=$NODE_EXTRA_CA_CERTS
      ${pkgs.nodejs}/bin/npm ci \
        --omit=dev \
        --no-audit \
        --no-fund \
        --ignore-scripts

      node ${fixManifests}
      node ${./pi-remote-control-patch.mjs}

      mkdir -p $out
      cp package.json $out/
      cp .gitignore $out/
      cp -r node_modules $out/
    '';

    meta = {
      description = "Pre-bundled, audited Pi extensions";
      license = pkgs.lib.licenses.mit;
    };
  };
}
