{ config, pkgs, ... }:
{
  # Kagi's Linux browser is distributed through its own Flatpak remote.
  # nixpkgs.orion is an unrelated GTK theme. Keep network installs out of activation.
  services.flatpak.enable = config.xdg.portal.enable;
  systemd.timers.orion-install = {
    enable = config.services.flatpak.enable;
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitInactiveSec = "1h";
    };
  };
  systemd.services.orion-install = {
    enable = config.services.flatpak.enable;
    description = "Install Orion browser from Kagi's Flatpak repository";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    path = [ pkgs.flatpak ];
    serviceConfig = {
      Type = "oneshot";
    };
    script = ''
      # Only download on connections NetworkManager considers unmetered.
      # Unknown state (including a missing NetworkManager) waits for the next timer.
      metered=$(${pkgs.systemd}/bin/busctl --system get-property \
        org.freedesktop.NetworkManager /org/freedesktop/NetworkManager \
        org.freedesktop.NetworkManager Metered) || metered="u 0"
      case "$metered" in
        "u 2"|"u 4") ;; # NO / GUESS_NO
        *) echo "Skipping Orion installation on a metered or unknown connection"; exit 0 ;;
      esac
      flatpak remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
      flatpak remote-add --system --if-not-exists orion-beta https://flatpak.orionbrowser.com/orion-beta.flatpakrepo
      flatpak install --system --noninteractive --or-update orion-beta com.kagi.Orion
    '';
  };
}
