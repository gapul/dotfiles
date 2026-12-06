{ lib, pkgs, ... }:
let
  # Runs only after the monitored check succeeds. Gatus detects missing heartbeats.
  heartbeat = pkgs.writeShellApplication {
    name = "monitor-heartbeat";
    runtimeInputs = [ pkgs.curl ];
    text = ''
      curl -fsS --max-time 15 -o /dev/null -X POST \
        -H "Authorization: Bearer $GATUS_PUSH_TOKEN" \
        "http://127.0.0.1:8084/api/v1/endpoints/monitors_$1/external?success=true"
    '';
  };
  monitors = {
    hardware-health = "30m";
    memory-pressure-alert = "20m";
    journal-alert = "45m";
  };
in
{
  config = lib.mkMerge [
    {
      services.gatus.settings.external-endpoints = lib.mapAttrsToList (name: interval: {
        inherit name;
        group = "monitors";
        token = "\${GATUS_PUSH_TOKEN}";
        heartbeat.interval = interval;
        alerts = [
          {
            type = "ntfy";
            failure-threshold = 1;
            send-on-resolved = true;
            enabled = true;
          }
        ];
      }) monitors;
      systemd.services = lib.mkMerge [
        (lib.mapAttrs (name: _: {
          serviceConfig = {
            EnvironmentFile = lib.mkIf (name == "journal-alert") [ "/var/lib/secrets/gatus.env" ];
            ExecStartPost = lib.mkAfter [ "${lib.getExe heartbeat} ${name}" ];
          };
        }) monitors)
        (lib.genAttrs [ "restore-drill" "container-auto-update" ] (name: {
          serviceConfig = {
            StateDirectory = "job-health";
            ExecStartPost = lib.mkAfter [ "${pkgs.coreutils}/bin/touch /var/lib/job-health/${name}" ];
          };
        }))
        {
          # zfs-scrub is Type=simple; StartPost would only mark the start. The upstream
          # command uses scrub -w, so successful process exit means completion.
          zfs-scrub = {
            serviceConfig.StateDirectory = "job-health";
            postStop = lib.mkAfter ''
              if [ "$SERVICE_RESULT" = success ] && [ "$EXIT_CODE" = exited ] && [ "$EXIT_STATUS" = 0 ]; then
                ${pkgs.coreutils}/bin/touch /var/lib/job-health/zfs-scrub
              fi
            '';
          };
        }
      ];
    }
    {
      # Success marker survives reboot; ExecStartPost runs only after a successful backup.
      systemd.services.restic-backups-homeserver.serviceConfig = {
        StateDirectory = "backup-health";
        ExecStartPost = "${pkgs.coreutils}/bin/touch /var/lib/backup-health/last-success";
      };
      systemd.services.hardware-health = {
        description = "Notify ntfy about temperature, SSD, ZFS and stale backups";
        # journal-alert reports failed units with deduplication.
        path = [
          pkgs.smartmontools
          pkgs.zfs
        ];
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "hardware-health";
          EnvironmentFile = "/var/lib/secrets/gatus.env";
          ExecStart = "${pkgs.python3}/bin/python3 ${../../configs/homelab/hardware-health.py}";
          TimeoutStartSec = "3min";
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectHome = true;
          ProtectSystem = "strict";
        };
      };
      systemd.timers.hardware-health = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "10min";
          OnUnitActiveSec = "5min";
          RandomizedDelaySec = "30s";
        };
      };
    }
  ];
}
