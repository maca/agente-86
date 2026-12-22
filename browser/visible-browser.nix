# Sallyport's visible-browser daemon and extension, pinned together because the
# extension protocol and per-client tab lifecycle are versioned as one release.
# This is independent of chrome-ctl and the headless browser profiles.
{ lib, pkgs }:

let
  version = "0.27.0";
  src = pkgs.fetchFromGitHub {
    owner = "ginkida";
    repo = "sallyport";
    rev = "8989043cc785352c25fb81856c5e986c1431b5c4";
    hash = "sha256-6KdBbnAhj9fkM/RBOFssjK8gsUzeYSV+HSopCr9c4oo=";
  };

  python = pkgs.python3Packages.override {
    overrides = final: prev: {
      typing-inspection = prev.typing-inspection.overridePythonAttrs (_: rec {
        version = "0.4.2";
        src = pkgs.fetchPypi {
          pname = "typing_inspection";
          inherit version;
          hash = "sha256-ulYcSKZ8WVgAcIPThsMpVGSSiwH6pzWrhUfFaS6H9GQ=";
        };
      });
    };
  };

  mcp = python.buildPythonPackage rec {
    pname = "mcp";
    version = "1.26.0";
    src = pkgs.fetchPypi {
      inherit pname version;
      hash = "sha256-224u9JHuzBoNk3EadvKN7C4FmZ+Tr9SHldocETcULGY=";
    };
    pyproject = true;
    build-system = [ python.hatchling ];
    postPatch = ''
      substituteInPlace pyproject.toml \
        --replace-fail ', "uv-dynamic-versioning"' "" \
        --replace-fail 'dynamic = ["version"]' 'version = "1.26.0"'
    '';
    dependencies = [
      python.anyio
      python.httpx
      python.httpx-sse
      python.jsonschema
      python.pydantic
      python.pydantic-settings
      python.pyjwt
      python.python-multipart
      python.sse-starlette
      python.starlette
      python.typing-extensions
      python.typing-inspection
      python.uvicorn
    ] ++ python.pyjwt.optional-dependencies.crypto;
    pythonImportsCheck = [ "mcp" ];
    doCheck = false;
  };

  daemon = python.buildPythonApplication {
    pname = "sallyport";
    inherit version src;
    sourceRoot = "${src.name}/daemon";
    pyproject = true;

    build-system = [ python.hatchling ];
    dependencies = [ mcp python.websockets ];

    # Sallyport starts its broker with raw `python -m`; the child needs the
    # module path that Nix's console wrapper otherwise injects only in-process.
    postFixup = ''
      wrapProgram $out/bin/sallyport-daemon \
        --set PYTHONPATH "$out/${python.python.sitePackages}:${python.makePythonPath [ mcp python.websockets ]}"
    '';

    # The repository-level fixtures are one directory above this source root.
    nativeCheckInputs = [ python.pytestCheckHook python.pytest-asyncio python.pytest-cov ];
    __darwinAllowLocalNetworking = true;
    doCheck = true;

    meta = {
      description = "Authenticated bridge for controlling a visible Chromium through Sallyport";
      homepage = "https://github.com/ginkida/sallyport";
      license = lib.licenses.mit;
      mainProgram = "sallyport-daemon";
      platforms = lib.platforms.darwin ++ lib.platforms.linux;
    };
  };

  extension = pkgs.buildNpmPackage {
    pname = "sallyport-extension";
    inherit version src;
    sourceRoot = "${src.name}/extension";
    npmDepsHash = "sha256-NTUpZo7uEJXHFztfd7HL0eYMcZm3un2f6OoKlEx3KSs=";

    buildPhase = ''
      runHook preBuild
      npm run build
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp -r dist/. $out/
      runHook postInstall
    '';

    doCheck = true;
    checkPhase = ''
      runHook preCheck
      npm run typecheck
      npm test
      runHook postCheck
    '';

    meta = {
      description = "Sallyport's MV3 extension for visible Chromium";
      homepage = "https://github.com/ginkida/sallyport";
      license = lib.licenses.mit;
      platforms = lib.platforms.all;
    };
  };
in {
  inherit daemon extension src version;
}
