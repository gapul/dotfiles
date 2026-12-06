{
  config,
  lib,
  pkgs,
  ...
}:
let
  package = pkgs.callPackage ../pkgs/device-mcp.nix { };
  app = "/Applications/Device MCP.app";
  cli = "${app}/Contents/MacOS/device-mcp-cli";
in
{
  # Dedicated USB test phone: iPhone SE 2, UDID 00008030-001269813C23402E.
  # Verify with device-mcp-cli devices; use --device with this UDID for automation.
  # configs/bin/ios targets a different phone over the network: do not use it as fallback.
  # Developer Mode must be enabled and confirmed on the phone before first use.
  # Stable bundle path for LaunchServices and the MCP bridge. Updates come from Nix.
  home.activation.deviceMcp = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run /usr/bin/ditto "${package}/Applications/Device MCP.app" "${app}"
    run /usr/bin/defaults write com.proxyman.devicemcp SUEnableAutomaticChecks -bool false
    run /usr/bin/defaults write com.proxyman.devicemcp SUAutomaticallyUpdate -bool false
  '';
  home.file.".local/bin/device-mcp-cli".source = config.lib.file.mkOutOfStoreSymlink cli;
  launchd.agents.device-mcp = {
    enable = true;
    config = {
      ProgramArguments = [
        cli
        "headless"
        "--json"
      ];
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 10;
      ProcessType = "Background";
      StandardOutPath = "${config.home.homeDirectory}/Library/Logs/device-mcp.log";
      StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/device-mcp.error.log";
    };
  };
}
