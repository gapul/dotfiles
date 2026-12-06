{ ... }:
{
  imports = [
    ../modules/nixos/nix-maintenance.nix
    ../modules/nixos/networking.nix
    ../modules/nixos/desktop.nix
    ../modules/nixos/workstation-apps.nix
  ];
}
