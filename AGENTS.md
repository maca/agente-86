# Working on agente-86 (agents and humans)

This flake is consumed by a machine flake that passes in its `pkgs` and
personal tools; nothing here builds a machine. A change is verified through
that consumer: on macOS by building and switching the Mac, on Linux by building
and activating the consumer's test VM with the suite green
(`tests/run-all.sh`). That is not optional for anything security-relevant: the
sandbox, the gate, the scope and pinentry wiring. Those changes have already
produced bugs that only appeared when executed.

Flakes read the git tree: `git add` a new file before building, or it is
invisible to `nix build`.

## The sandbox

`sandbox/bwrap-sandbox.nix` (Linux) and `sandbox/seatbelt-sandbox.nix` (macOS)
are two launchers because the kernels differ, but they expose the **same caller
interface** and the same guarantees; `sandbox/agent-linux.nix` is the Linux
agent caller (the macOS one is `harness/pi-code-darwin.nix`).
`pass-sandbox/pass-sandbox.nix` is one module for both platforms (the pinentry
slots are arguments). Behavioural equivalence, mechanism by mechanism, is
documented at the top of `sandbox/bwrap-sandbox.nix`.

Tests live with their aspect (`sandbox/tests`, `pass-sandbox/tests`,
`browser/tests`, `harness/tests`); `tests/run-all.sh` runs them all. Two things
they rely on, both learned the hard way: a **sized pty** (`script(1)` gives a
0×0 pty and pinentry refuses it, and `ssh -tt` never delivers EOF), and
**killing the agent cache** when a test asserts that a prompt appeared (a
cached read is correct, just not what is being asserted).
