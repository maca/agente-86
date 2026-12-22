# pi-ls — the language-server face of pi: code actions on selections, progress
# in the statusline, and the conversation as `.pi/main.md` (see README.md).
# Build with pkgs-unstable: Cargo.toml declares `rust-version = "1.89"`
# (File::try_lock) and the 25.05 branch only has rustc 1.86.
{ rustPlatform, python3 }:

rustPlatform.buildRustPackage {
  pname = "pi-ls";
  version = "0.1.0";
  src = ./.;
  cargoLock.lockFile = ./Cargo.lock;

  # The turn tests drive scripted `pi --mode rpc` stand-ins.
  postPatch = "patchShebangs tests";
  nativeCheckInputs = [ python3 ];
}
