{ pkgs, lib, ... }:
let
  recover = pkgs.writeShellApplication {
    name = "nix-network-recover";
    runtimeInputs = [
      pkgs.iproute2
      pkgs.jq
      pkgs.gawk
      pkgs.gnugrep
    ];
    text = builtins.readFile ../../../scripts/nix-network-recover.sh;
  };
in
{
  # curl can retain a TCP connection after Wi-Fi changes remove its source IP.
  # Close only those Nix HTTPS sessions so curl retries from its existing offset.
  systemd.services.nix-network-recover = {
    description = "Reconnect Nix downloads bound to removed network addresses";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe recover;
    };
  };

  # Kernel address events also cover SLAAC temporary IPv6 expiry, which is not a
  # NetworkManager DHCP event. There is no polling and no NetworkManager restart.
  systemd.services.nix-network-address-watch = {
    description = "Recover stale Nix downloads when network addresses change";
    wantedBy = [ "multi-user.target" ];
    after = [ "NetworkManager.service" ];
    path = [
      pkgs.iproute2
      pkgs.systemd
    ];
    serviceConfig = {
      Restart = "on-failure";
      RestartSec = 2;
      ExecStartPost = lib.getExe recover;
    };
    script = ''
      set -o pipefail
      ip -o monitor address | while IFS= read -r _event; do
        # Addition events retry recovery after a handover temporarily had no uplink.
        systemctl start nix-network-recover.service
      done
    '';
  };
}
