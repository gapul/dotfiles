{
  lib,
  pkgs,
  user,
  ...
}:
let
  home = "/home/${user.username}";
  scanDirectories = map (p: "${home}/${p}") [
    "Downloads"
    ".local/bin"
    ".local/share/t3"
    ".local/share/t3code"
  ];
in
{
  # Crash dumps can contain passwords, clipboard data and session tokens.
  # Keep ordinary crash logs, but neither process nor persist the memory image.
  systemd.coredump.settings.Coredump = {
    Storage = "none";
    ProcessSizeMax = 0;
  };
  boot.kernel.sysctl = {
    "fs.protected_regular" = 2;
    "fs.protected_fifos" = 2;
  };

  # Only signature updates contact the network. File inspection stays local;
  # no VirusTotal uploads, API credentials, quarantine or automatic deletion.
  services.clamav.updater = {
    enable = true;
    interval = "daily";
  };
  systemd.timers.clamav-freshclam.timerConfig.Persistent = true;

  systemd.services.local-malware-scan = {
    description = "Read-only local scan of downloads and unmanaged applications";
    wants = [ "clamav-freshclam.service" ];
    after = [ "clamav-freshclam.service" ];
    script = ''
      targets=()
      for directory in ${lib.escapeShellArgs scanDirectories}; do
        if [ -d "$directory" ]; then
          targets+=("$directory")
        fi
      done
      if [ "''${#targets[@]}" -eq 0 ]; then
        echo "No scan directories present"
        exit 0
      fi
      # Exit 1 (detection) and 2 (scan error) must remain service failures.
      # Symlinks must not turn this into a scan of private files elsewhere.
      # Limits.Exceeded is an incomplete scan, not proof of infection.
      exec ${pkgs.clamav}/bin/clamscan --recursive --infected --alert-exceeds-max=yes \
        --follow-dir-symlinks=0 --follow-file-symlinks=0 \
        --database=/var/lib/clamav "''${targets[@]}"
    '';
    serviceConfig = {
      Type = "oneshot";
      User = user.username;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = "tmpfs";
      BindReadOnlyPaths = map (p: "-${p}") scanDirectories;
      PrivateNetwork = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictSUIDSGID = true;
      CapabilityBoundingSet = "";
      RestrictAddressFamilies = [ "AF_UNIX" ];
      Nice = 19;
      IOSchedulingClass = "idle";
      CPUQuota = "50%";
      MemoryMax = "2G";
      TimeoutStartSec = "2h";
      UMask = "0077";
    };
  };
  systemd.timers.local-malware-scan = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:30:00";
      RandomizedDelaySec = "30min";
      Persistent = true;
    };
  };
}
