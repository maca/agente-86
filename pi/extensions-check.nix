# Type-checks the pi extensions and runs their tests, in the Nix sandbox.
#
# Why this exists: nothing else checks these files. pi loads them with type
# stripping, which erases types without looking at them, and there is no tsconfig
# in the tree — so drift is invisible until something breaks at runtime. A
# hand-copied OAuth interface had already drifted from the package it mirrors
# before this check was added, and a `.text` read on a union had been silenced
# with a cast.
#
# Two things pi provides at runtime have to be supplied here:
#
#   * the types. The pi package lives at a store path that moves with every bump,
#     so the tsconfig is generated from the actual input rather than committed.
#   * node_modules, mirroring the monorepo's own dependencies (the extensions
#     import @earendil-works/pi-tui for values and typebox/textmate-style
#     packages for types). Type-only imports are erased at runtime, but the
#     packages are linked anyway so nothing fails for the wrong reason.
#
# Only files that really live in the checked extensions directory are checked:
# the vendored extension (gherkin-qa.ts) is a symlink into vendor/, and its
# errors are not ours to fix here (see the `-type f` below, which is what
# excludes it).
{ runCommand, nodejs, typescript, pi-coding-agent, extensionsDir ? ./extensions }:

let
  piMonorepo = "${pi-coding-agent}/lib/node_modules/pi-monorepo";
in
runCommand "pi-extensions-check" {
  nativeBuildInputs = [ nodejs typescript ];
} ''
  mkdir -p harness/node_modules/@earendil-works harness/tests
  cd harness
  # A red test must fail the build, not run on to `touch $out`.
  set -e

  for f in $(find ${extensionsDir} -maxdepth 1 -name '*.ts' -type f); do
    ln -s "$f" .
  done
  echo "checking: $(ls *.ts | tr '\n' ' ')"

  # The tests live in a subdirectory on purpose: pi auto-loads every *.ts in the
  # extensions directory AND every */index.ts below it, so a test file there would
  # be loaded as an extension. Keep them here and keep index.ts out of `tests`.
  for f in $(find ${extensionsDir}/tests -maxdepth 1 -name '*.mjs' -type f); do
    ln -s "$f" "tests/$(basename "$f")"
  done

  # node_modules: mirror the pi monorepo's own node_modules (typebox, @types, ...)
  # entry by entry — it cannot be symlinked as a whole, because the next line has
  # to add something to it. @earendil-works is handled separately: pi-ai and pi-tui
  # come from the monorepo's dependencies, while pi-coding-agent *is* the monorepo,
  # so it is linked from the package root.
  for entry in ${piMonorepo}/node_modules/*; do
    name=$(basename "$entry")
    if [ "$name" = "@earendil-works" ]; then continue; fi
    ln -s "$entry" "node_modules/$name"
  done
  ln -s ${piMonorepo}/node_modules/@earendil-works/pi-ai node_modules/@earendil-works/pi-ai
  ln -s ${piMonorepo}/node_modules/@earendil-works/pi-tui node_modules/@earendil-works/pi-tui
  ln -s ${piMonorepo} node_modules/@earendil-works/pi-coding-agent

  cat > tsconfig.json <<EOF
  {
    "compilerOptions": {
      "target": "ES2022",
      "lib": ["ES2023"],
      "module": "ESNext",
      "moduleResolution": "bundler",
      "strict": true,
      "noUnusedLocals": true,
      "noEmit": true,
      "skipLibCheck": true,
      "allowImportingTsExtensions": true,
      "baseUrl": ".",
      "typeRoots": ["${piMonorepo}/node_modules/@types"],
      "types": ["node"],
      "paths": {
        "@earendil-works/pi-coding-agent": ["${piMonorepo}/dist/index.d.ts"],
        "@earendil-works/pi-tui": ["${piMonorepo}/node_modules/@earendil-works/pi-tui/dist/index.d.ts"]
      }
    },
    "include": ["*.ts"]
  }
EOF

  tsc -p tsconfig.json

  # Then the tests, as plain node scripts: node's type stripping executes the .ts
  # imports directly. Both symlink flags are needed — the tests are symlinks (main)
  # and so are the extensions they import — and without them node resolves against
  # the store paths and node_modules stops being found.
  for test in tests/*.test.mjs; do
    echo "--- $test"
    node --experimental-strip-types --preserve-symlinks --preserve-symlinks-main "$test"
  done

  touch $out
''
