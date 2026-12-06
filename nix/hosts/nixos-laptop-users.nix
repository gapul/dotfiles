{
  config,
  pkgs,
  user,
  ...
}:
{
  imports = [ ../modules/nixos/ssh.nix ];
  # --- User (home-manager is wired up on the flake side) ---
  users.users.${user.username} = {
    isNormalUser = true;
    description = user.username;
    extraGroups = [
      "wheel"
      "networkmanager"
      "video"
      "audio" # realtime limits for the DAW, see security.pam.loginLimits
      # Talking to /dev/tpmrm0 needs the tss group. Required by home/ssh-tpm-agent.nix, which
      # asserts on this rather than failing at runtime with a permission error.
      config.security.tpm2.tssGroup
    ];
    shell = pkgs.zsh;
    # Public keys, so they live in the repo rather than being curl'd onto the box
    # by hand on every reinstall. Private keys stay in Bitwarden.
    # Mirrors github.com/gapul.keys (plus macmini, below). A flake cannot fetch that list at build time, so
    # this is a snapshot: rotating a key means editing here too. The previous snapshot
    # went stale and locked this machine out entirely — the only way back in was typing
    # a curl line on its physical keyboard.
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBLeOb9XOJPsmuTRf708qYoNckWk+/fhuWkpTWtTSu41"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFc0vERDgqbotas7YjbabpVPWjtficFNWSW+8Hu/WL8x"
      "sk-ecdsa-sha2-nistp256@openssh.com AAAAInNrLWVjZHNhLXNoYTItbmlzdHAyNTZAb3BlbnNzaC5jb20AAAAIbmlzdHAyNTYAAABBBP5Y2DQbhcGpmOGDewcxUuVZ+/XO1I/Zm4M4nZhBMPwygadJY9//NxbVAZs98vMIp1Yy+9wgkQcEuc1CNQdCY2cAAAAEc3NoOg=="
      # macmini's outbound key (same line as in keys/authorized_keys). Not on github.com/gapul.keys:
      # it lets agents running on macmini reach this box directly instead of hopping through the
      # Mac, which drops the session whenever the Mac sleeps.
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILZva+I0ui3AGOMb2V7BTLOXXtCJYvCJg9PGmzWOD8Am macmini-outbound"
    ];
  };
  programs.zsh.enable = true;

  # Only over the tailnet: every client (macmini, the phone) reaches this box at its
  # 100.111.122.3 address, and a laptop on café Wi-Fi should not answer on 22.
  networking.firewall.interfaces.tailscale0 = {
    # 1701 is Weylus' page and 9001 its websocket; both are plain HTTP, so tailnet only.
    allowedTCPPorts = [
      22
      1701
      9001
    ];
    # Lan Mouse (DTLS; peers are authorised by certificate fingerprint).
    allowedUDPPorts = [ 4242 ];
  };
  # Dotfiles home/common.nix and the shared modules keep in ~ for other hosts, which this laptop
  # does not need (checked 2026-10-18):
  #   ~/.claude, ~/.codex: symlinks for launchers that ignore CLAUDE_CONFIG_DIR / CODEX_HOME
  #     (CodexBar and other macOS GUI apps). Here both variables are in the systemd user
  #     environment and niri's, and no ~/.claude.json was ever created, so nothing bypasses them.
  #   ~/.terminfo: Ghostty's terminfo for hosts without it. Here ghostty is a system package, so
  #     xterm-ghostty is in /run/current-system/sw/share/terminfo, which TERMINFO_DIRS lists and
  #     sudo keeps; the compiled entries in ~/.local/share/terminfo are skipped with it.
  #   ~/.hushlogin: replaced by PrintLastLog in the shared SSH module.
  home-manager.users.${user.username} =
    { lib, ... }:
    {
      home.file.".claude".enable = lib.mkForce false;
      home.file.".codex".enable = lib.mkForce false;
      home.file.".terminfo".enable = lib.mkForce false;
      home.file.".hushlogin".enable = lib.mkForce false;
      xdg.dataFile."terminfo".enable = lib.mkForce false;
    };

  # sudo without a password for wheel. This box is administered remotely over SSH
  # (key-only, PasswordAuthentication = false), and prompting for a password there
  # means someone has to be sitting at the machine for every rebuild. The trade-off
  # is explicit: whoever holds the SSH private key gets root. That is already close
  # to true, since `nixos-rebuild` is root-equivalent by construction.
  security.sudo.wheelNeedsPassword = false;

  # Fingerprint auth (the HP laptop's fingerprint reader).
  # Enabling fprintd makes NixOS insert pam_fprintd ahead of pam_unix in the PAM stacks, so
  # greetd and the ttys accept a finger and fall back to the password on their own.
  # Two things are deliberately not what they look like:
  #   * sudo does NOT use it. wheelNeedsPassword = false above means the sudo auth stack is
  #     never run, so pam_fprintd is never reached. Keeping NOPASSWD is the deliberate
  #     choice: requiring a finger would make every SSH-driven `sudo` hang until someone
  #     touches the machine.
  #   * hyprlock does not go through PAM for this. It talks to fprintd over D-Bus itself and
  #     needs its own `auth:fingerprint:enabled` switch (see home/hyprland.nix).
  # Enroll a fingerprint with `fprintd-enroll` on first run only.
  # * LUKS unlock happens at boot (initrd), so fingerprints can't be used there; it stays passphrase/TPM.
  services.fprintd.enable = true;
  # hyprlock talks to fprintd itself (auth.fingerprint in home/hyprland.nix), so its PAM stack must
  # not also run pam_fprintd: with both, the password prompt would wait behind a second fingerprint
  # request, and the two would fight over the sensor.
  security.pam.services.hyprlock.fprintAuth = false;

}
