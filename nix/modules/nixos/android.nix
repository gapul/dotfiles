{ pkgs, ... }:
{
  # --- Android apps (waydroid) ---
  # Runs Android in a LXC container against the Wayland compositor, so Android apps appear
  # as ordinary Hyprland windows. The image itself is not declarative: it is fetched once
  # with `sudo waydroid init -s GAPPS` (or -s VANILLA) after the first rebuild.
  virtualisation.waydroid.enable = true;
  # Current kernels omit legacy ip_tables; use Waydroid's nftables backend.
  virtualisation.waydroid.package = pkgs.waydroid-nftables;

}
