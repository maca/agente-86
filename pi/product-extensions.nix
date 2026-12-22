# Home-file entries staging the product's pi extensions into an agent config
# dir's extensions/ directory.
{ lib, gherkinQa ? null }:
dir:
  (lib.mapAttrs'
    (name: _: lib.nameValuePair "${dir}/${name}" {
      source = ./extensions + "/${name}";
    })
    (lib.filterAttrs
      (name: type: lib.hasSuffix ".ts" name && type == "regular")
      (builtins.readDir ./extensions)))
  // lib.optionalAttrs (gherkinQa != null) {
    "${dir}/gherkin-qa.ts".source = gherkinQa;
  }
