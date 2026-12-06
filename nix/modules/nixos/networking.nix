{ pkgs, lib, ... }:
let
  # Hosts can replace these public DNS-over-TLS servers with their own resolver list.
  publicDns = [
    "9.9.9.9#dns.quad9.net"
    "149.112.112.112#dns.quad9.net"
    "1.1.1.1#cloudflare-dns.com"
    "1.0.0.1#cloudflare-dns.com"
  ];
in
{
  networking.networkmanager.enable = true;
  # A fresh MAC on every connection, so networks cannot track the laptop across visits or places.
  # The default ("preserve") joins with the hardware MAC. Costs a re-login at captive portals, and a
  # wired LAN that admits registered MACs only needs cloned-mac-address=permanent on its profile.
  networking.networkmanager.wifi.macAddress = "random";
  networking.networkmanager.ethernet.macAddress = "random";
  # Do not announce the hostname in DHCP requests, or the random MAC is tied straight
  # back to this machine. Global defaults, so every profile (including ad-hoc ones) inherits them.
  networking.networkmanager.settings.connection = {
    "ipv4.dhcp-send-hostname" = false;
    "ipv6.dhcp-send-hostname" = false;
  };

  # Keep DHCP and Tailscale from replacing the selected DNS-over-TLS resolvers.
  # Strict DoT means captive portals need the `captive-portal` workstation helper. mkForce because
  # the resolved module sets dns = "systemd-resolved", which would push the DHCP servers in.
  networking.networkmanager.dns = lib.mkForce "none";
  # dns = "none" only stops NetworkManager writing resolv.conf; it still hands each connection's
  # DHCP servers to resolved unless this is off (found on the first switch, 2026-10-17: the
  # Wi-Fi link came up as a second default route next to tailscale0).
  networking.networkmanager.settings.main.systemd-resolved = false;
  services.resolved = {
    enable = true;
    settings.Resolve = {
      DNS = lib.mkDefault publicDns;
      Domains = [ "~." ];
      # Only used when DNS= is empty, which it never is; explicit so systemd's compiled-in
      # list (Google among it) is never the answer.
      FallbackDNS = publicDns;
      DNSOverTLS = "true";
      # LLMNR would answer for the hostname on every network; avahi already covers mDNS.
      LLMNR = "false";
      MulticastDNS = "false";
    };
  };
  # Drop a captive-portal override when the link goes away, so the next network starts on DoT.
  networking.networkmanager.dispatcherScripts = [
    {
      type = "basic";
      source = lib.getExe (
        pkgs.writeShellApplication {
          name = "captive-portal-revert";
          bashOptions = [ ];
          text = ''
            if [ "$2" = down ]; then
              ${pkgs.systemd}/bin/resolvectl revert "$1" 2>/dev/null || true
            fi
          '';
        }
      );
    }
  ];

  # Join the tailnet without accepting its DNS configuration.
  # Authenticate with `sudo tailscale up` on first run only.
  services.tailscale.enable = true;

  services.tailscale.extraSetFlags = [ "--accept-dns=false" ];
}
