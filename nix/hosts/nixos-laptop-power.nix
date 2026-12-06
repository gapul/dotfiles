{ pkgs, ... }:
{
  imports = [ ../modules/nixos/laptop.nix ];
  # --- Intel integrated GPU ---
  hardware.graphics = {
    enable = true;
    extraPackages = with pkgs; [
      intel-media-driver # Gen8+ (recommended)
      intel-compute-runtime # OpenCL for DaVinci Resolve on the Intel GPU
      intel-vaapi-driver # fallback for older generations (formerly vaapiIntel)
    ];
  };

  nixpkgs.config.allowUnfree = true;

  # TLP turns Wi-Fi power saving on whenever the laptop goes to battery, overriding the
  # NetworkManager per-profile setting, and the iPhone hotspot then drops the dozing client.
  # Costs a little battery on every network, not just the hotspot.
  services.tlp.settings.WIFI_PWR_ON_BAT = "off";
  services.thermald.enable = true; # Intel CPU thermal control (proper thermal throttling)
  # Per-application outbound connection log, the mac's LuLu. Allow is the default: this is for
  # seeing what connects, not for blocking it. The tray UI is home/opensnitch-ui.nix.
  services.opensnitch = {
    enable = true;
    settings.DefaultAction = "allow";
  };
}
