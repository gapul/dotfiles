{ ... }:
{
  # Power, input and scheduler policy for laptops.
  services.tlp.enable = true; # battery optimization (charge thresholds etc. tunable later)
  # Battery state over D-Bus for whatever asks for it (waybar logged "Failed to get percentage
  # from UPower"). It only reports; TLP still does the AC / battery switching.
  services.upower.enable = true;
  services.libinput.enable = true; # touchpad (tap, natural scroll, etc.)

  # A sched_ext scheduler on top of the stock kernel: scx_lavd aims at interactive latency and
  # battery on laptops. It is a userspace service, so stopping it falls back to EEVDF at once,
  # with no reboot.
  services.scx-loader = {
    enable = true;
    config.default_sched = "scx_lavd";
  };

  # Lid close: suspend on battery, stay up on AC. The machine is administered over SSH,
  # so closing it on the desk should not take it off the tailnet; on battery the default
  # suspend still applies so a closed laptop in a bag does not cook itself.
  # Power button: a press locks the session (logind sends Lock to the session, hypridle runs
  # hyprlock), a long press (5 s) powers off. logind's default is poweroff on a plain press, which
  # on a laptop is one stray touch from losing the session.
  services.logind.settings.Login = {
    HandleLidSwitch = "suspend";
    HandleLidSwitchExternalPower = "ignore";
    HandleLidSwitchDocked = "ignore";
    HandlePowerKey = "lock";
    HandlePowerKeyLongPress = "poweroff";
  };

  # Suspend on lid close (default behavior; override with logind if needed).
  # Battery level / brightness are handled by brightnessctl + waybar.

  # Redistributable firmware for the machine's wireless and other devices.
  hardware.enableRedistributableFirmware = true;
  # Periodic SSD TRIM (lifespan / performance maintenance).
  services.fstrim.enable = true;

}
