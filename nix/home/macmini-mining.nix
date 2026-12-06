{ config, pkgs, ... }:
let
  state = "${config.home.homeDirectory}/.local/share/monero-mining";
in
{
  # Binary and wallet configuration are private runtime assets, not Nix store data.
  launchd.agents.monero-mining = {
    enable = true;
    config = {
      ProgramArguments = [
        "${pkgs.python3}/bin/python3"
        "${config.home.homeDirectory}/.dotfiles/configs/macmini/mining/supervisor.py"
      ];
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 30;
      Nice = 19;
      # Background QoS substantially reduced throughput on this Apple Silicon Mac.
      # Keep Nice=19 and supervisor load gates while allowing idle P-cores.
      ProcessType = "Standard";
      StandardOutPath = "${state}/supervisor.log";
      StandardErrorPath = "${state}/supervisor-error.log";
    };
  };
}
