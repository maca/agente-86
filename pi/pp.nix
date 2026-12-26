{ rex }:
{ pkgs, ... }:
let
  pp = pkgs.buildGoModule {
    pname = "pp";
    version = "0.1.0";
    src = ./pp;
    vendorHash = null;

    env.CGO_ENABLED = "0";
    nativeBuildInputs = [
      pkgs.makeWrapper
      pkgs.git
      pkgs.rsync
    ];

    doCheck = true;
    checkPhase = ''
      runHook preCheck
      go test ./... -count=1
      runHook postCheck
    '';

    postInstall = ''
      wrapProgram $out/bin/pp \
        --prefix PATH : ${
          pkgs.lib.makeBinPath [
            pkgs.git
            pkgs.rsync
            pkgs.openssh
            rex
          ]
        }
    '';
  };

  completion = pkgs.writeTextDir "share/zsh/site-functions/_pp" (builtins.readFile ./_pp);
in
{
  home.packages = [
    pp
    pkgs.rsync
  ];

  programs.zsh.initContent = ''
    fpath=(${completion}/share/zsh/site-functions $fpath)
    autoload -Uz _pp
    compdef _pp pp
  '';
}
