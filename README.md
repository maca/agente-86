# pi-webchat

The generic pi workbench: the pi coding agent build, its harnesses and sandbox,
the pass-sandbox gate, the browser tooling, the Gherkin QA skill, and the
pi-webchat web UI.

Each aspect lives in its own top-level directory with a `default.nix` (and a
module file where it supplies one):

- `sandbox/` — Seatbelt/bubblewrap containment, `nixbin`, agent launchers
- `pass-sandbox/` — pass-sandbox CLI, pinentry proxy, gate, ssh identity,
  home-manager and NixOS modules
- `browser/` — headless browser, chrome-ctl, CDP MCP, agent-browser,
  visible-browser, chrome-headless skill generator
- `harness/` — pi/claude/kimi harnesses, split-pane tools, extension bundle
- `pi/` — pi coding agent package, extension check, pp session handoff, generic extensions
- `pi-ls/` — the language server (Rust)
- `skills/` — agent skill staging and generic skills
- `pi-webchat/` — the web UI (`backend/`, `frontend/`, Elm tests, docs, darwin module)
- `tests/` — the sandbox suite entry point `run-all.sh`

The flake has no nixpkgs input: `flake.nix` wires the aspects and exposes
builders that take the caller's `pkgs` (and the personal tools it passes), plus
the `darwinModules.pi-webchat`, `homeManagerModules.pass-sandbox`,
`homeManagerModules.claude-code-linux` and `nixosModules.pass-sandbox` modules.
