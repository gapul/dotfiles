# Evaluate independent machines without importing any laptop host, Home Manager,
# sops or Lanzaboote modules. This catches hidden dependencies in shared modules.
{
  pkgs,
  nixpkgs,
  nixpkgsUnstable,
}:
let
  modules = import ../modules/nixos;
  mkMachine =
    system: hostName: selected:
    nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = { inherit nixpkgsUnstable; };
      modules = selected ++ [
        {
          networking.hostName = hostName;
          system.stateVersion = "26.05";
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "/dev/vda1";
            fsType = "ext4";
          };
          nixpkgs.config.allowUnfree = true;
          users.users.reuse = {
            isNormalUser = true;
            home = "/home/reuse";
          };
          time.timeZone = "UTC";
          services.xserver.xkb.layout = "jp";
        }
      ];
    };
  desktop =
    (mkMachine "x86_64-linux" "reuse-desktop" [
      modules.workstation
      modules.ssh
      modules.containers
    ]).config;
  laptop =
    (mkMachine "aarch64-linux" "reuse-arm" [
      modules.nix-maintenance
      modules.networking
      modules.laptop
    ]).config;
  independent =
    cfg:
    assert cfg.networking.hostName != "nixos-laptop";
    assert cfg.boot.initrd.luks.devices == { };
    assert cfg.nix.buildMachines == [ ];
    assert cfg.nix.settings.max-jobs != 0;
    assert !(cfg.networking.firewall.interfaces ? wlp0s20f3);
    assert !(cfg.networking.hosts ? "100.105.135.49");
    assert !(cfg.environment.etc ? "claude-code/managed-settings.json");
    assert !cfg.services.greetd.enable || !(cfg.services.greetd.settings ? initial_session);
    assert cfg.security.sudo.wheelNeedsPassword;
    assert !cfg.services.fprintd.enable;
    assert !cfg.services.thermald.enable;
    assert !cfg.programs.steam.enable;
    assert !cfg.virtualisation.waydroid.enable;
    assert cfg.services.tailscale.extraSetFlags == [ "--accept-dns=false" ];
    assert cfg.users.users.reuse.home == "/home/reuse";
    assert cfg.time.timeZone == "UTC";
    builtins.deepSeq cfg.system.build.toplevel.drvPath true;
in
assert independent desktop;
assert independent laptop;
assert desktop.services.xserver.xkb.layout == "jp";
assert desktop.i18n.inputMethod.fcitx5.settings.addons.skk.globalSection.Rule == "default";
assert desktop.services.displayManager.regreet.settings.widget.clock.timezone == "UTC";
assert
  nixpkgs.lib.toList desktop.xdg.portal.config.niri."org.freedesktop.impl.portal.FileChooser"
  == [ "gtk" ];
assert !desktop.services.tlp.enable;
assert desktop.virtualisation.podman.enable;
assert desktop.services.openssh.enable;
assert !desktop.services.openssh.settings.PasswordAuthentication;
assert laptop.services.tlp.enable;
assert !laptop.programs.niri.enable;
assert laptop.hardware.graphics.extraPackages == [ ];
pkgs.runCommand "nixos-module-reuse" { } ''
  touch "$out"
''
