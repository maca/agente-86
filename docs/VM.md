# Linux test VM

- **VM:** `piwebchat` — running NixOS 26.05 (aarch64), 2 CPUs / 16 GB RAM.
- **VM_DIR:** `/tmp/pi-vm` (SSH port `10032`).
- **SSH:** `VM_DIR=/tmp/pi-vm nixbin vm-ctl ssh piwebchat`
  (or `ssh -i /tmp/pi-vm/ssh/id_ed25519 -p 10032 maca@127.0.0.1` with the usual
  `IdentitiesOnly=yes`, `IdentityAgent=none`, and host-key options from `vm-ctl`).
- **Guest repo:** `/home/maca/pi-webchat`.

## Sync

The host project is not a Git repository, so `vm-ctl sync` cannot be used. Sync
source and docs while excluding generated/state directories:

```sh
tar --exclude='./elm-stuff' --exclude='./.elm-home' \
  --exclude='./graft' --exclude='./.pi' \
  -czf - -C /Users/maca/Code/pi-webchat . |
VM_DIR=/tmp/pi-vm nixbin vm-ctl ssh piwebchat \
  'rm -rf /home/maca/pi-webchat && mkdir -p /home/maca/pi-webchat && tar xzf - -C /home/maca/pi-webchat'
```

## Guest tools

Installed in `maca`'s Nix profile from the pinned `/tmp/repo` flake input:
Elm `0.19.2`, elm-test `0.19.2-1`, and Node `v24.22.3`. Chromium `159.0.8154.107`
and `chrome-ctl` are present system-wide. An isolated trivial `elm-test` passed
(1 test, 0 failures).

## Test/build commands

Run these through `vm-ctl ssh piwebchat` or after logging in:

```sh
cd /home/maca/pi-webchat
elm-test
elm make frontend/src/Main.elm
node --test backend/tests/
```

Verified results:

- `elm-test`: **81 passed, 5 failed** (86 tests in the latest synced tree).
  Failures are in `AnsiTest`, `DiffTest`, and `HighlightTest`.
- `elm make frontend/src/Main.elm`: **fails** in the current source tree:
  `PiWebchat/Composer.elm` has an Abort-button argument/type mismatch, and
  `PiWebchat/Tool.elm` imports the unavailable `Html.Attributes.open`.
- `node --test backend/tests/`: **12 passed, 0 failed**.

The project files changed during verification; these are the latest synced
results, not a claim that the source tree is stable.

## Caveats

The initial 8 GB VM installs were OOM-killed (`nix` and then `rustc`); the
working VM uses 16 GB and installation required `--max-jobs 1 --cores 1`.
An initial bootstrap also hit a flaky `sallyport-extension` test timeout.
`chrome-ctl` is installed but its daemon is not running; `chrome-ctl start`
currently cannot reach `/home/maca/.sandbox/chrome/control.sock`.
