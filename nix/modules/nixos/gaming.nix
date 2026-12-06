{ pkgs, ... }:
{
  # --- Gaming ---
  # Steam has to be system-side: it needs the 32-bit graphics stack (driSupport32Bit) and
  # its own firewall holes, neither of which home-manager can provide. gamescope is the
  # micro-compositor games run inside — under Hyprland it is what keeps resolution and
  # frame pacing sane instead of fighting the tiling WM. gamemode flips the CPU governor
  # for the duration of a game and puts it back afterwards.
  programs.steam = {
    enable = true;
    gamescopeSession.enable = true;
    remotePlay.openFirewall = true;
    localNetworkGameTransfers.openFirewall = true;
    # GE-Proton next to Valve's Protons in each game's compatibility menu. Heroic gets the same
    # build (home/gaming.nix).
    extraCompatPackages = [ pkgs.proton-ge-bin ];
  };
  programs.gamescope.enable = true;
  programs.gamemode.enable = true;
  # 32-bit userspace GL for older titles and for Proton's 32-bit prefixes.
  hardware.graphics.enable32Bit = true;

}
