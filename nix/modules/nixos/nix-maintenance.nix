{ ... }:
{
  # Automatic cleanup and deduplication; hosts choose disk budgets and build machines.
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };
  nix.settings = {
    # ⚠️ Required: without this, `nixos-rebuild switch --flake` won't work.
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    auto-optimise-store = true; # store dedup
    # ~/.nix-profile and ~/.nix-defexpr move under XDG_STATE_HOME, as on the Macs
    # (hosts/darwin-common.nix).
    use-xdg-base-directories = true;
    # General safeguard against unreachable substituters breaking builds: give up early
    # (connect-timeout), and on substitute failure fall through to a source build (fallback).
    connect-timeout = 5;
    fallback = true;
    # Fetch Hyprland from the official binary cache instead of building from source (saves tens of minutes).
    # nix-community is added with the same least-privilege policy as the darwin side (hosts/darwin.nix).
    substituters = [
      "https://cache.nixos.org"
      "https://hyprland.cachix.org"
      "https://nix-community.cachix.org"
    ];
    trusted-public-keys = [
      "hyprland.cachix.org-1:a7pgxzMz7+chwVL3/pzj6jIBMioiJM7ypFP8PwtkuGc="
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
    ];
  };

  # nh (nix helper): same workflow as darwin. Rebuild with `nh os switch`.
  # GC is delegated to nix.gc above, so nh.clean stays disabled (avoids double GC).
  programs.nh = {
    enable = true;
  };

  # nix-ld: lets "ordinary Linux binaries" (langserver / VSCode extensions / prebuilt CLI)
  # run as-is on NixOS. The single most effective trick for the NixOS dev experience.
  programs.nix-ld.enable = true;
  # nix-index: run an uninstalled command temporarily with `,` (comma); also provides command-not-found.
  programs.nix-index.enable = true;

  # Kill heavy processes before the system freezes from memory exhaustion (low-RAM safeguard for the laptop).
  services.earlyoom.enable = true;

  # Do firmware updates from the Linux side at intended times. Reduces incidents where an unexpected BIOS
  # update changes Secure Boot keys / TPM measurements and demands the recovery key.
  services.fwupd.enable = true;

}
