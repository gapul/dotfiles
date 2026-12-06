# Session-scoped daemons: never also spawn these from compositor configuration.
{ pkgs, ... }:
let
  service = description: command: {
    Unit = {
      Description = description;
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
    };
    Service = {
      ExecStart = command;
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };
in
{
  systemd.user.services = {
    desktop-clipboard = service "Wayland clipboard history" "${pkgs.wl-clipboard}/bin/wl-paste --watch ${pkgs.cliphist}/bin/cliphist store";
    desktop-gammarelay = service "Wayland colour temperature" "${pkgs.wl-gammarelay-rs}/bin/wl-gammarelay-rs";
  };
}
