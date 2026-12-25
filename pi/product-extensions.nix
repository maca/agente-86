# Home-file entries staging the product's pi extensions into an agent config
# dir's extensions/ directory. The directory is one store path: pi resolves an
# extension's relative imports beside its real path, so siblings must share it.
{ lib, gherkinQa ? null }:
let
  extensions = builtins.path { path = ./extensions; name = "pi-extensions"; };
in
dir:
  (lib.mapAttrs'
    (name: _: lib.nameValuePair "${dir}/${name}" {
      source = "${extensions}/${name}";
    })
    (lib.filterAttrs
      (name: type: lib.hasSuffix ".ts" name && type == "regular")
      (builtins.readDir ./extensions)))
  // lib.optionalAttrs (gherkinQa != null) {
    "${dir}/gherkin-qa.ts".source = gherkinQa;
  }
