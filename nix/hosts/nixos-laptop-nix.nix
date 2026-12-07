{ lib, user, ... }:
{
  imports = [
    ../modules/nixos/nix-maintenance.nix
    ../modules/nixos/nix-network-recovery.nix # recover downloads after source IP changes
  ];
  # Build Linux derivations on the MacBook; scripts/rebuild-linux.sh handles local fallback.
  nix.distributedBuilds = true;
  nix.buildMachines = [
    (
      (import ../lib/macbook-linux-builder.nix)
      // {
        protocol = "ssh-ng";
        sshUser = user.username;
        sshKey = "/home/${user.username}/.ssh/id_automation";
        maxJobs = 1;
        supportedFeatures = [
          "big-parallel"
          "benchmark"
        ];
      }
    )
  ];
  nix.settings = {
    max-jobs = 0;
    builders-use-substitutes = true;
    # Retry an idle transfer after resume instead of waiting five minutes.
    stalled-download-timeout = 30;
    # The weekly GC alone let the disk fill between runs (79% used on 2026-10-08, 12 GiB of dead
    # paths waiting for Monday). When a build sees less than min-free, nix collects dead paths
    # until max-free is free. It never touches live generations, so rollback is unaffected.
    min-free = 20 * 1024 * 1024 * 1024;
    max-free = 50 * 1024 * 1024 * 1024;
    # Keep the private cache after shared caches and before NixOS's fallback cache.
    substituters = lib.mkOrder 1100 [ "https://gapul-dotfiles.cachix.org" ];
    trusted-public-keys = lib.mkAfter [
      "gapul-dotfiles.cachix.org-1:tGNGJ7SGHrLAjswSIz673st0AepuNjQombMJO0VUq98="
    ];
  };
  programs.nh.flake = "/home/${user.username}/.dotfiles/nix";
}
