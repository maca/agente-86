# Agent skills, staged for every harness (pi/claude/kimi, sandboxed or bare).
#
# Source of truth: <repo>/skills/<name>/ — auto-discovered; adding a skill is
# just creating the directory. Callers may pass extra skill directories (a
# personal checkout's skills) alongside the product's. Pi reads them live via
# the agent dir's skills symlink or store links; other harnesses get
# home.file symlinks to these store paths via `skillFiles "<dir>"`.
{ runCommand, lib, extraSkillDirs ? [ ], gherkinSkill ? null }:

let
  dirs = [ ./. ] ++ extraSkillDirs;

  isSkillDir = type: type == "directory" || type == "symlink";

  entries = (builtins.foldl' (acc: dir:
    acc // (lib.mapAttrs'
      (name: _: lib.nameValuePair name (dir + "/${name}"))
      (lib.filterAttrs (_: t: isSkillDir t) (builtins.readDir dir)))
  ) { } dirs) // lib.optionalAttrs (gherkinSkill != null) {
    gherkin-web-qa = gherkinSkill;
  };

  skillNames = builtins.attrNames entries;

  skills = lib.genAttrs skillNames
    (name: runCommand "agent-skill-${name}" { } ''
      cp -rL ${entries.${name}} $out
    '');

in {
  inherit skills skillNames;

  # home.file entries installing all skills under <dir>, e.g. ".claude/skills".
  skillFiles = dir:
    lib.mapAttrs' (n: p: lib.nameValuePair "${dir}/${n}" { source = p; }) skills;

  skillPackages = lib.mapAttrs' (n: p: lib.nameValuePair "skill-${n}" p) skills;
}
