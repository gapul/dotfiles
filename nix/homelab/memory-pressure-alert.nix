{ lib, pkgs, ... }:

let
  checkMemoryPressure = pkgs.writeShellApplication {
    name = "memory-pressure-alert";
    bashOptions = [ "nounset" ];
    text = ''
      state_dir=/var/lib/memory-pressure-alert
      state_file="$state_dir/state"
      low_count=0
      alerted=0
      recovery_count=0
      cpu_total=0
      cpu_idle=0
      cpu_count=0
      cpu_alerted=0
      disk_count=0
      disk_alerted=0
      if [ -r "$state_file" ]; then
        # The file is written by this script and contains only integer assignments.
        # shellcheck source=/dev/null
        . "$state_file"
      fi

      available_kib="$(${pkgs.gawk}/bin/awk '$1 == "MemAvailable:" { print $2 }' /proc/meminfo)"
      total_kib="$(${pkgs.gawk}/bin/awk '$1 == "MemTotal:" { print $2 }' /proc/meminfo)"
      swap_total_kib="$(${pkgs.gawk}/bin/awk '$1 == "SwapTotal:" { print $2 }' /proc/meminfo)"
      swap_free_kib="$(${pkgs.gawk}/bin/awk '$1 == "SwapFree:" { print $2 }' /proc/meminfo)"
      psi_some="$(${pkgs.gawk}/bin/awk '/^some / { for (i = 1; i <= NF; i++) if ($i ~ /^avg300=/) { sub(/^avg300=/, "", $i); print $i } }' /proc/pressure/memory)"
      psi_full="$(${pkgs.gawk}/bin/awk '/^full / { for (i = 1; i <= NF; i++) if ($i ~ /^avg300=/) { sub(/^avg300=/, "", $i); print $i } }' /proc/pressure/memory)"

      if [ "$available_kib" -lt 1572864 ]; then
        low_count=$((low_count + 1))
      else
        low_count=0
      fi

      psi_now="$(${pkgs.gawk}/bin/awk -v some="$psi_some" -v full="$psi_full" 'BEGIN { print (some >= 1.0 || full >= 0.5) ? 1 : 0 }')"
      pressure_now=0
      if [ "$low_count" -ge 2 ] || [ "$psi_now" -eq 1 ]; then
        pressure_now=1
      fi

      if [ "$alerted" -eq 1 ] && [ "$pressure_now" -eq 0 ] && [ "$available_kib" -ge 2097152 ]; then
        recovery_count=$((recovery_count + 1))
      else
        recovery_count=0
      fi

      notify() {
        title="$1"
        priority="$2"
        tags="$3"
        available_mib=$((available_kib / 1024))
        total_mib=$((total_kib / 1024))
        swap_used_mib=$(((swap_total_kib - swap_free_kib) / 1024))
        body="available=''${available_mib}MiB / total=''${total_mib}MiB; swap=''${swap_used_mib}MiB; PSI some=''${psi_some}% full=''${psi_full}% (5m average)"
        body="''${4:-$body}"
        ${pkgs.curl}/bin/curl -fsS --max-time 15 \
          -H "Authorization: Bearer $NTFY_TOKEN" \
          -H "Title: $title" \
          -H "Priority: $priority" \
          -H "Tags: $tags" \
          -d "$body" \
          "http://127.0.0.1:8082/$NTFY_TOPIC" >/dev/null
      }

      if [ "$pressure_now" -eq 1 ] && [ "$alerted" -eq 0 ]; then
        if notify "Memory pressure on homeserver" high warning,memory; then
          alerted=1
          recovery_count=0
        fi
      elif [ "$alerted" -eq 1 ] && [ "$recovery_count" -ge 2 ]; then
        if notify "Memory pressure resolved on homeserver" default white_check_mark,memory; then
          alerted=0
          recovery_count=0
        fi
      fi

      # /proc/stat deltas cover the full timer interval, not a noisy instant.
      read -r new_total new_idle < <(${pkgs.gawk}/bin/awk '/^cpu / {
        total=0; for(i=2;i<=9;i++) total+=$i;
        print total, $5+$6; exit
      }' /proc/stat)
      cpu_pct=0
      if [ "$cpu_total" -gt 0 ] && [ "$new_total" -gt "$cpu_total" ]; then
        cpu_pct=$((100 * ((new_total-cpu_total)-(new_idle-cpu_idle)) / (new_total-cpu_total)))
        if [ "$cpu_pct" -ge 90 ]; then cpu_count=$((cpu_count+1)); else cpu_count=0; fi
        if [ "$cpu_count" -ge 2 ] && [ "$cpu_alerted" -eq 0 ]; then
          if notify "Sustained CPU load on homeserver" high warning "CPU busy=$cpu_pct% over the last interval; >=90% for two intervals"; then cpu_alerted=1; fi
        elif [ "$cpu_pct" -lt 70 ] && [ "$cpu_alerted" -eq 1 ]; then
          if notify "CPU load resolved on homeserver" default white_check_mark "CPU busy=$cpu_pct% over the last interval"; then cpu_alerted=0; fi
        fi
      else
        cpu_count=0
      fi
      cpu_total=$new_total
      cpu_idle=$new_idle

      # These paths cover the system, application state and shared bulk data.
      # df checks the available capacity of each dataset, including ZFS quotas.
      disk_report="$(${pkgs.coreutils}/bin/df -P / /nix /var/lib /srv)" || exit 1
      disk_pct="$(printf '%s\n' "$disk_report" | ${pkgs.gawk}/bin/awk 'NR>1 {gsub(/%/, "", $5); if($5>max) max=$5} END {print max+0}')"
      if [ "$disk_pct" -ge 90 ]; then disk_count=$((disk_count+1)); else disk_count=0; fi
      if [ "$disk_count" -ge 2 ] && [ "$disk_alerted" -eq 0 ]; then
        if notify "Disk space low on homeserver" high warning "$disk_report"; then disk_alerted=1; fi
      elif [ "$disk_pct" -lt 85 ] && [ "$disk_alerted" -eq 1 ]; then
        if notify "Disk space recovered on homeserver" default white_check_mark "$disk_report"; then disk_alerted=0; fi
      fi

      tmp="$state_file.new"
      ${pkgs.coreutils}/bin/printf 'low_count=%s\nalerted=%s\nrecovery_count=%s\n' \
        "$low_count" "$alerted" "$recovery_count" > "$tmp"
      printf 'cpu_total=%s\ncpu_idle=%s\ncpu_count=%s\ncpu_alerted=%s\ndisk_count=%s\ndisk_alerted=%s\n' \
        "$cpu_total" "$cpu_idle" "$cpu_count" "$cpu_alerted" "$disk_count" "$disk_alerted" >> "$tmp"
      ${pkgs.coreutils}/bin/mv "$tmp" "$state_file"
    '';
  };
in
{
  imports = [ ./hardware-health.nix ];
  systemd.services.memory-pressure-alert = {
    description = "Notify ntfy about sustained CPU, memory and disk pressure";
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "memory-pressure-alert";
      EnvironmentFile = "/var/lib/secrets/gatus.env";
      ExecStart = lib.getExe checkMemoryPressure;
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
    };
  };

  systemd.timers.memory-pressure-alert = {
    description = "Check homeserver resource pressure every five minutes";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "5min";
      RandomizedDelaySec = "30s";
      AccuracySec = "15s";
    };
  };
}
