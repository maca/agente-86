# Refreshes the generated region of the single tracked skill file
# skills/chrome-headless/SKILL.md:
#   - everything outside the BEGIN/END marker pair is hand-written prose
#   - the marked region is the "golden loop", sliced VERBATIM from
#     agent-browser's version-matched core skill (skill-data/ from the npm
#     tarball) by heading.
# If a heading moves or disappears on upgrade — or the markers are missing —
# the build fails: drift is a red error, never stale docs. The committed file
# must equal this derivation's output (enforced by
# checks.chrome-headless-skill-synced).
{ stdenvNoCC, runCommand, python3, agent-browser-skill-data }:

let
  skill = ../skills/chrome-headless/SKILL.md;
  vendorCore = "${agent-browser-skill-data}/skill-data/core/SKILL.md";
  assemble = ./chrome-headless/assemble.py;

  agent-skill-chrome-headless = stdenvNoCC.mkDerivation {
    pname = "agent-skill-chrome-headless";
    version = "0";
    src = null;
    nativeBuildInputs = [ python3 ];
    phases = [ "buildPhase" ];
    buildPhase = ''
      mkdir -p $out
      python3 ${assemble} --skill ${skill} --vendor-core ${vendorCore} --out $out/SKILL.md
    '';
  };

  # Fail `nix flake check` when the committed repo skill differs from the
  # derivation output (e.g. after an agent-browser bump or a hand edit of the
  # generated region). Regenerate with:
  #   nix build .#agent-skill-chrome-headless && cp result/SKILL.md skills/chrome-headless/SKILL.md
  syncedCheck = runCommand "check-chrome-headless-skill-synced" { } ''
    if ! diff -q ${../skills/chrome-headless/SKILL.md} ${agent-skill-chrome-headless}/SKILL.md >/dev/null; then
      echo "skills/chrome-headless/SKILL.md is stale: the committed golden-loop region" >&2
      echo "differs from agent-browser's current core skill." >&2
      echo "Regenerate: nix build .#agent-skill-chrome-headless && cp result/SKILL.md skills/chrome-headless/SKILL.md" >&2
      exit 1
    fi
    echo synced > $out
  '';
in {
  inherit agent-skill-chrome-headless syncedCheck;
}
