{ pkgs }:

let
  version = "0.38.0";

  platforms = {
    aarch64-darwin = {
      filename = "kimi-code-darwin-arm64";
      sha256 = "92bf3b4b6643e7c4cc12c82e5680cc5b54a5a6768a301de815e5e9a02d2184bb";
    };
    x86_64-darwin = {
      filename = "kimi-code-darwin-x64";
      sha256 = "e2577485b849b7068a9f1c09fe1cc64f6a6f421392e1de18b8e8f13298d76675";
    };
    aarch64-linux = {
      filename = "kimi-code-linux-arm64";
      sha256 = "4603652d7ec8f0278b56d1594a551da254c214076645f1ebba06092cccb4e116";
    };
    x86_64-linux = {
      filename = "kimi-code-linux-x64";
      sha256 = "7f18b701ea751d14bf051776747ca0339f8d59693aec9051276933067a914b00";
    };
  };

  platformInfo = platforms.${pkgs.stdenv.system} or (throw "Unsupported platform: ${pkgs.stdenv.system}");

in
pkgs.stdenv.mkDerivation {
  pname = "kimi-code";
  inherit version;

  src = pkgs.fetchurl {
    url = "https://code.kimi.com/kimi-code/binaries/${version}/${platformInfo.filename}";
    sha256 = platformInfo.sha256;
  };

  phases = [ "installPhase" ];

  installPhase = ''
    mkdir -p $out/bin
    cp $src $out/bin/kimi-code
    chmod +x $out/bin/kimi-code
  '';

  meta = with pkgs.lib; {
    description = "Kimi Code - AI coding agent for the terminal";
    homepage = "https://www.kimi.com/code";
    platforms = builtins.attrNames platforms;
  };
}
