{
  hardwareConfig ? ./nixos-laptop-hardware.nix,
  ...
}:
{
  # HP laptop dual-booting with Windows; hardwareConfig is supplied by the flake.
  imports = [
    ./nixos-laptop-orion.nix
    # Keep these before the existing imports to preserve list merge order.
    ./nixos-laptop-boot.nix # Secure Boot, boot menus, splash and disk unlock
    ./nixos-laptop-nix.nix # Nix builds, caches, garbage collection and compatibility
    ./nixos-laptop-network.nix # NetworkManager, DNS, Tailscale and captive portals
    ./nixos-laptop-power.nix # Intel graphics, power, thermals and input
    ./nixos-laptop-desktop.nix # Wayland sessions, input methods, audio and peripherals
    ./nixos-laptop-users.nix # User account, SSH, sudo and authentication
    ./nixos-laptop-packages.nix # Applications, gaming, containers and helper commands
    ./nixos-laptop-security.nix # Local malware checks and memory-dump privacy

    hardwareConfig
    ./nixos-laptop-affiliate-browser.nix # isolated stock Chromium for point-site applications
    ./nixos-laptop-virtualisation.nix # virt-manager, KVM and virtual TPM
    ./nixos-laptop-darling.nix # Darling (macOS CLI binaries), package revived in pkgs/darling.nix
    ./nixos-laptop-vivado.nix # FPGA coursework (Vivado 2020.2, installed by hand into /opt/Xilinx)
    ./nixos-laptop-eda.nix # chip design (xschem, ngspice, klayout; PDKs via ciel)
    ./nixos-laptop-btrfs.nix # cryptroot as Btrfs subvolumes (@, @home, @nix, @log)
    ./nixos-laptop-maint.nix # initrd-only maintenance boot with ssh, for work on an unmounted root
    ./nixos-laptop-wifi.nix # eduroam + 0000UTokyo + iPhone hotspot, credentials from secrets/nixos-laptop.yaml
    ./nixos-laptop-zsh.nix # ZDOTDIR from the system zshenv, so no ~/.zshenv
    ./nixos-laptop-airplay.nix # mDNS publishing and AirPlay ports only while UxPlay runs
    ../modules/nts-time.nix # chrony over NTS instead of plaintext timesyncd
  ];

  # The NixOS version at initial install. Once set, do not change it.
  system.stateVersion = "26.05";

  home-manager.users.gapul.imports = [ ../home/vulnix-audit.nix ];
}
