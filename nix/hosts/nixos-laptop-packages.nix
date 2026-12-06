{ pkgs, user, ... }:
{
  imports = [
    ../modules/nixos/workstation-apps.nix
    ../modules/nixos/gaming.nix
    ../modules/nixos/android.nix
    ../modules/nixos/containers.nix
  ];

  # --- iPad / phone as pen tablet (Weylus) ---
  # The browser on the tablet streams this screen and sends pen and touch back through uinput.
  # Ports are opened on tailscale0 only, next to sshd's; openFirewall would open them everywhere.
  programs.weylus = {
    enable = true;
    users = [ user.username ];
  };

  # Secure Boot tooling and the Intel GPU monitor belong to this hardware.
  environment.systemPackages = [
    pkgs.sbctl
    pkgs.nvtopPackages.intel
  ];
}
