# Headless browser, CDP control plane and the browser MCP/CLI tooling.
let
  pkg = path: { pkgs, ... }@args:
    pkgs.callPackage path (builtins.removeAttrs args [ "pkgs" ]);
in {
  chrome = pkg ./chrome.nix;
  chromeLinux = pkg ./chrome-linux.nix;
  chromeAgentCommon = pkg ./chrome-agent-common.nix;
  chromeCtl = pkg ./chrome-ctl.nix;
  chromeDevtoolsMcp = pkg ./chrome-devtools-mcp.nix;
  cdpMcp = pkg ./cdp-mcp.nix;
  agentBrowser = pkg ./agent-browser.nix;
  visibleBrowser = pkg ./visible-browser.nix;
  chromeHeadlessSkill = pkg ./chrome-headless-skill.nix;
}
