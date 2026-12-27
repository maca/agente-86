# The generic half of the pi workbench: the sandbox launchers, the pass-sandbox
# gate, the browser tooling, the agent harnesses, the pi build and the
# pi-webchat daemon. It deliberately has no nixpkgs input: every builder takes
# the caller's package set (and the personal tools the caller passes), so the
# personal flake stays the only place nixpkgs, calendars and machine config are
# pinned.
{
  description = "pi-webchat + the agent sandbox and pi harnesses";

  inputs = { };

  outputs = { self }:
    let
      sandbox = import ./sandbox;
      passSandbox = import ./pass-sandbox;
      browser = import ./browser;
      harness = import ./harness;
      pi = import ./pi;
      webchat = import ./pi-webchat;
      durableWebchat = import ./pi-durable-webchat;

      pkg = path: { pkgs, ... }@args:
        pkgs.callPackage path (builtins.removeAttrs args [ "pkgs" ]);
    in
    {
      lib = {
        piCodingAgent = pi.codingAgent;
        piLs = { pkgs }: pkgs.callPackage ./pi-ls { };
        extensionsCheck = pi.extensionsCheck;
        productExtensions = pi.productExtensions;

        sbpl = sandbox.sbpl;
        nixbin = sandbox.nixbin;
        seatbeltSandbox = sandbox.seatbeltSandbox;
        bwrapSandbox = sandbox.bwrapSandbox;
        agentLinux = sandbox.agentLinux;

        passSandbox = passSandbox.passSandbox;
        gate = passSandbox.gate;
        sandboxSsh = passSandbox.sandboxSsh;

        chrome = browser.chrome;
        chromeLinux = browser.chromeLinux;
        chromeAgentCommon = browser.chromeAgentCommon;
        chromeCtl = browser.chromeCtl;
        chromeDevtoolsMcp = browser.chromeDevtoolsMcp;
        cdpMcp = browser.cdpMcp;
        agentBrowser = browser.agentBrowser;
        visibleBrowser = browser.visibleBrowser;
        chromeHeadlessSkill = browser.chromeHeadlessSkill;

        agentSkills = pkg ./skills;

        piCodeDarwin = harness.piCodeDarwin;
        piAgentLinux = harness.piAgentLinux;
        piPanes = harness.piPanes;
        piExtensions = harness.piExtensions;
        claudeCodeDarwin = harness.claudeCodeDarwin;
        kimiCodeDarwin = harness.kimiCodeDarwin;
        kimiCode = harness.kimiCode;

        # Buildable checks for a caller with its own package set.
        checksFor = { pkgs, pkgsUnstable, extensionsDir ? null }:
          let
            piCodingAgent = pi.codingAgent { inherit pkgsUnstable; };
            checkArgs = { inherit pkgs; "pi-coding-agent" = piCodingAgent; }
              // (if extensionsDir == null then { } else { inherit extensionsDir; });
          in {
            pi-extensions = pi.extensionsCheck checkArgs;
            pass-sandbox-gate = passSandbox.gate { inherit pkgs; };
            pi-webchat-darwin-module = webchat.darwinModuleCheck { inherit pkgs; };
          };
      };

      darwinModules = {
        pi-webchat = webchat.darwinModule;
        pi-durable-webchat = durableWebchat.darwinModule;
        default = self.darwinModules.pi-webchat;
      };

      homeManagerModules = {
        pass-sandbox = ./pass-sandbox/home.nix;
        claude-code-linux = ./harness/home.nix;
        default = self.homeManagerModules.pass-sandbox;
      };

      nixosModules = {
        pass-sandbox = ./pass-sandbox/nixos.nix;
        default = self.nixosModules.pass-sandbox;
      };
    };
}
