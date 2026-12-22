# pi-move: copy the pi session running in a Rex tab on one host to this machine
# (or another host), and print the `pi --session` command that resumes it.
#
# The tab's session comes from the resume record pi reports to Rex (OSC 7577),
# so nothing has to reach into pi. The copy goes through `rex cp`, with the
# working directory moved from one home to the other in the session header, the
# only line that names it. It runs outside the sandbox: a sandboxed shell cannot
# reach the Rex socket.
{ rex }:
{ pkgs, ... }:
let
  lister = pkgs.writeText "pi-move.lua" (builtins.readFile ./pi-move.lua);

  piMove = pkgs.writeShellApplication {
    name = "pi-move";
    runtimeInputs = [ rex pkgs.jq pkgs.coreutils pkgs.diffutils pkgs.findutils pkgs.gnugrep pkgs.gnused pkgs.gawk ];
    text = ''
      PI_MOVE_LUA=${lister}
    '' + builtins.readFile ./pi-move.sh;
  };

  completion = pkgs.writeTextDir "share/zsh/site-functions/_pi-move"
    (builtins.readFile ./_pi-move);
in
{
  home.packages = [ piMove ];

  programs.zsh.initContent = ''
    fpath=(${completion}/share/zsh/site-functions $fpath)
    autoload -Uz _pi-move
    compdef _pi-move pi-move
  '';
}
