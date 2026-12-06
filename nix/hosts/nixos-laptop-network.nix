{ pkgs, lib, ... }:
let
  # resolved's DNS order (see services.resolved below). IP#name: the name the TLS cert is
  # checked against.
  homeDns = [
    "100.127.129.31#dns.gapul.net" # homeserver
    "100.105.135.49#dns.gapul.net" # macmini
  ];
  publicDns = [
    "9.9.9.9#dns.quad9.net"
    "149.112.112.112#dns.quad9.net"
    "1.1.1.1#cloudflare-dns.com"
    "1.0.0.1#cloudflare-dns.com"
  ];
in
{
  imports = [
    ../modules/nixos/networking.nix
    ../modules/nixos/nix-network-recovery.nix
  ];
  networking.hostName = "nixos-laptop";
  services.resolved.settings.Resolve.DNS = homeDns ++ publicDns;
  services.tailscale.extraSetFlags = lib.mkAfter [
    # Everything leaves through Mullvad via the exit node on homeserver
    # (homelab/mullvad-exit.nix). If that node is down there is no internet at all
    # until `tailscale set --exit-node=` — that is the kill switch, not a fault.
    # By Tailscale IP (mullvad-exit), not name: tailscaled-set runs right after a tailscaled
    # restart, and `tailscale set` refuses to resolve a hostname while tailscaled is still
    # starting, which failed the switch (2026-11-01).
    "--exit-node=100.123.87.1"
    "--exit-node-allow-lan-access"
  ];
  # MagicDNS names are still needed: SyncClipboard (home/ios-integration.nix) and the other
  # `tailscale serve` endpoints on macmini are https://macmini.tail079f44.ts.net:<port>, and the
  # certificate is for that name, so an IP will not do. A static hosts entry rather than routing
  # ~tail079f44.ts.net to 100.100.100.100 on tailscale0 (#1255): with --accept-dns=false,
  # tailscaled still pushes its empty DNS config onto tailscale0 after every major link change
  # (resume, Wi-Fi switch), which wiped that route within hours (2026-10-23). The tailnet IP is
  # the same one homeDns already relies on.
  networking.hosts."100.105.135.49" = [ "macmini.tail079f44.ts.net" ];
  # Once resolved has moved to a public server it stays there for as long as that one answers,
  # past the tailnet coming back. Restart it when a home blocky is reachable again, so the
  # blocklists apply again within a few minutes.
  systemd.services.resolved-prefer-home = {
    description = "Move resolved back to the home DNS once it is reachable";
    serviceConfig.Type = "oneshot";
    path = [
      pkgs.systemd
      pkgs.gawk
      pkgs.coreutils
      pkgs.bash
    ];
    script = ''
      current=$(resolvectl status --no-pager | awk '/^Global/ { g = 1 } g && /Current DNS Server:/ { print $4; exit }')
      case "$current" in
        "" | 100.127.129.31* | 100.105.135.49*) exit 0 ;;
      esac
      for ip in 100.127.129.31 100.105.135.49; do
        if timeout 3 bash -c "</dev/tcp/$ip/853" 2>/dev/null; then
          echo "resolved is on $current while $ip answers on 853; restarting it"
          systemctl restart systemd-resolved
          exit 0
        fi
      done
    '';
  };
  systemd.timers.resolved-prefer-home = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "3min";
    };
  };
  # Anthropic (api.anthropic.com, claude.ai, platform.claude.com all sit in these ranges) never
  # goes out through the exit node. With the Mullvad exit node on, claude.ai answered every
  # request with a Cloudflare challenge (403, cf-mitigated: challenge), which Claude Code cannot
  # pass (2026-10-31). tailscaled sends everything to table 52 at priority 5270 and only
  # manages its own 52xx rules, so a rule just ahead of it survives tailscaled restarts.
  systemd.services.anthropic-skip-exit-node = {
    description = "Route Anthropic around the Tailscale exit node";
    after = [ "tailscaled.service" ];
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.iproute2 ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ip -4 rule del priority 5200 2>/dev/null || true
      ip -6 rule del priority 5200 2>/dev/null || true
      ip -4 rule add priority 5200 to 160.79.104.0/23 lookup main
      ip -6 rule add priority 5200 to 2607:6bc0::/48 lookup main
    '';
    preStop = ''
      ip -4 rule del priority 5200 || true
      ip -6 rule del priority 5200 || true
    '';
  };
}
