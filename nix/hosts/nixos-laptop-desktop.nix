{
  config,
  pkgs,
  lib,
  ...
}:
{
  imports = [ ../modules/nixos/desktop.nix ];
  i18n.inputMethod.fcitx5.addons = [
    pkgs.qt6Packages.fcitx5-chinese-addons
    (pkgs.callPackage ../pkgs/fcitx5-tcode-table.nix { })
  ];
  i18n.inputMethod.fcitx5.settings.addons.skk.globalSection.Rule = "gapul";
  # Also use the GTK portal for the rest of the dialogs (the hyprland portal is already bundled).
  # File pickers go to termfilechooser instead, which opens yazi in a terminal
  # (its config is in home/linux-gui.nix).
  xdg.portal.extraPortals = [
    pkgs.xdg-desktop-portal-termfilechooser
  ];
  # nixpkgs' niri module sets FileChooser to gtk when useNautilus is off, hence mkForce. Its other
  # entries (gnome;gtk default, Access, Notification, Secret) stay as they are. Hyprland has no
  # NixOS-side portal config, so its entry repeats the package's default line (Hyprland 0.56).
  xdg.portal.config = {
    niri."org.freedesktop.impl.portal.FileChooser" = lib.mkForce [ "termfilechooser" ];
    hyprland = {
      default = [
        "hyprland"
        "gtk"
      ];
      "org.freedesktop.impl.portal.FileChooser" = [ "termfilechooser" ];
    };
  };

  # This laptop already authenticates through the LUKS PIN at boot.
  services.greetd.settings = {
    # Straight into niri at boot: the LUKS PIN typed a few seconds earlier is the
    # gate, and the user/session picker had nothing to pick (one user, one session).
    # ReGreet is still the default_session, so it is what comes up after a logout.
    # The GNOME keyring is not unlocked by this (no password at login); it asks the first
    # time something needs it.
    initial_session = {
      # niri-session, not the bare binary: it runs niri as a systemd user service and brings
      # up graphical-session.target, which the bar, xremap, hypridle and the rest hang off.
      command = "${config.programs.niri.package}/bin/niri-session";
      user = "gapul";
    };
  };
  security.pam.services.greetd.enableGnomeKeyring = false;
  # Recovery profile for when changes around Hyprland/GPU/greetd prevent a normal boot.
  # Enter a TTY from the "safe" specialisation in systemd-boot, then roll back to the
  # previous generation or fix the config. Does not affect the normal configuration.
  specialisation.safe.configuration = {
    programs.niri.enable = lib.mkForce false;
    programs.hyprland.enable = lib.mkForce false;
    services.greetd.enable = lib.mkForce false;
    services.displayManager.regreet.enable = lib.mkForce false; # reads greetd's session user
    systemd.services.fbcon-unbind.enable = lib.mkForce false; # the text console is the point here
    hardware.graphics.enable = lib.mkForce false;
    # Anything that pulls in the graphics stack has to go too. With graphics off,
    # hardware.graphics.package has no value, so a module that merely reads it (steam and
    # gamescope both do) fails evaluation of the whole specialisation.
    programs.steam.enable = lib.mkForce false;
    programs.gamescope.enable = lib.mkForce false;
    hardware.graphics.enable32Bit = lib.mkForce false;
  };

  # Claude Code starts in bypassPermissions here, i.e. what --dangerously-skip-permissions does:
  # this machine is driven remotely (herdr, ssh), so a permission prompt has nobody in front of
  # it and the session simply stalls.
  #
  # It has to be a managed-settings file rather than the usual settings.json, because that one is
  # a symlink into the ai-agent-state repo and therefore shared with the Mac — editing it would
  # put the Mac into bypass too. /etc/claude-code/managed-settings.json is the only layer that is
  # machine-local, and being NixOS it can still be declared rather than dropped by hand.
  #
  # defaultMode is a starting mode, not a lock: /permissions still switches the running session.
  # skipDangerousModePermissionPrompt stops the first bypass session asking for confirmation,
  # which would be the same stall this is meant to avoid.
  environment.etc."claude-code/managed-settings.json".text = builtins.toJSON {
    permissions.defaultMode = "bypassPermissions";
    skipDangerousModePermissionPrompt = true;
  };

  # mDNS (.local name resolution / network printer auto-discovery) and AirPlay's announcement
  # while UxPlay runs: nixos-laptop-airplay.nix.
  # RQuickShare's fixed port (pinned in home/linux-gui.nix), accepted only on the Wi-Fi
  # interface. Nothing listens there unless the app is open.
  networking.firewall.interfaces.wlp0s20f3.allowedTCPPorts = [ 41200 ];
}
