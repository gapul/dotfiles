{ pkgs, lib, ... }:
let
  audit = pkgs.callPackage ../pkgs/vulnix-audit.nix { };
in
{
  home.packages = [
    audit
    pkgs.vulnix
  ];
  xdg.configFile."systemd/user/vulnix-audit.service".text =
    lib.replaceStrings [ "@exec@" ] [ "${audit}/bin/vulnix-audit" ]
      (builtins.readFile ../../configs/systemd/user/vulnix-audit.service);
  xdg.configFile."systemd/user/vulnix-audit.timer".source =
    ../../configs/systemd/user/vulnix-audit.timer;
  xdg.configFile."systemd/user/timers.target.wants/vulnix-audit.timer".source =
    ../../configs/systemd/user/vulnix-audit.timer;
}
