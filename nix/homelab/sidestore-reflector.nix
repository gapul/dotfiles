{ pkgs, ... }:
let
  hostPkgs = pkgs;
  reflector = pkgs.callPackage ../pkgs/sidestore-reflector.nix { };
  # Two reflectors, because the reflected packet alone cannot tell which path it
  # came in on, and only one of them must be SNATed:
  #   route: apps that hardcode LocalDevVPN's 10.7.0.1 (Feather, StikDebug's
  #          default). This node advertises 10.7.0.1/32 to the tailnet; the
  #          reflected packet keeps 10.7.0.1 as its source, as LocalDevVPN would.
  #   dnat:  apps that take a device IP (SideStore's Remote Endpoint). Traffic to
  #          this node's own tailnet address is DNATed to 10.7.0.3, and reflected
  #          packets get that address back as their source.
  routeAddr = "10.7.0.1";
  dnatAddr = "10.7.0.3"; # container-internal only
  tailscalePort = 41642; # the host's own tailscaled already holds 41641
in
{
  # Lets SideStore on the iPad refresh over Tailscale, so Tailscale can stay
  # connected instead of being swapped out for LocalDevVPN (iOS allows one VPN).
  #
  # SideStore (Settings → Connection Config: "Use Local VPN" off, Device IP = this
  # node's Tailscale IP, RemotePair Port empty) dials this node; apps hardcoding
  # 10.7.0.1 reach it through the advertised subnet route (approve 10.7.0.1/32 for
  # sidestore-reflector in the Tailscale admin console once). Either way the packet
  # lands in a TUN whose only job is to swap src/dst, so it goes straight back to
  # the device, which then talks to its own lockdownd/RSD. Works for every device
  # on the tailnet (iPad and iPhone alike): the reply goes to whoever sent it. Based on github.com/shiqi917/sidestore-vpn-tailscale; the
  # device still has to be on Wi-Fi, because iOS closes those ports on cellular.
  #
  # A separate Tailscale node is required: the DNAT takes over every port of the
  # node's address, which would swallow the homeserver's own services.
  #
  # One-time login (no auth key is kept for this node):
  #   sudo nixos-container run ss-reflector -- tailscale up \
  #     --hostname=sidestore-reflector --accept-dns=false --snat-subnet-routes=false
  # then open the printed URL. State persists in the container's /var/lib/tailscale.
  containers.ss-reflector = {
    autoStart = true;
    privateNetwork = true;
    # Inside 10.233.0.0/24 on purpose: mullvad-host.nix sends that range through
    # the main table, so this node's tailnet traffic does not ride the Mullvad
    # tunnel (Mullvad blocks inbound UDP, which would force DERP and make
    # SideStore's device probe time out).
    hostAddress = "10.233.0.3";
    localAddress = "10.233.0.4";
    enableTun = true;

    config =
      { lib, pkgs, ... }:
      let
        reflect = tun: addr: {
          description = "Reflect tailnet packets to ${addr} back to the sending iOS device";
          wantedBy = [ "multi-user.target" ];
          after = [ "tailscaled.service" ];
          wants = [ "tailscaled.service" ];
          environment.REFLECT_ADDR = addr;
          serviceConfig = {
            ExecStart = "${reflector}/bin/sidestore-vpn --tun-name ${tun}";
            Restart = "always";
            RestartSec = 5;
          };
        };
      in
      {
        nixpkgs.pkgs = hostPkgs;

        networking = {
          useHostResolvConf = lib.mkForce false;
          nameservers = [
            "1.1.1.1"
            "9.9.9.9"
          ];
          firewall.allowedUDPPorts = [ tailscalePort ];
        };

        services.tailscale = {
          enable = true;
          port = tailscalePort;
          # ip_forward and loose rp_filter: reflected packets are forwarded from
          # the TUN back out of tailscale0.
          useRoutingFeatures = "server";
          extraSetFlags = [
            "--hostname=sidestore-reflector"
            "--accept-dns=false"
            # Required. Tailscale's MASQUERADE would rewrite the source before the
            # reflector sees it and bounce the reflected packet into this container.
            "--snat-subnet-routes=false"
            "--advertise-routes=${routeAddr}/32"
          ];
        };

        systemd.services.sidestore-reflector = reflect "sidestore" routeAddr;
        systemd.services.sidestore-reflector-dnat = reflect "sidestore-dnat" dnatAddr;

        # Wait for the tailnet address (it only exists after the one-time login),
        # then steer it into the TUN and give reflected packets that source back.
        # Type=simple so the wait never holds up the container's boot transaction
        # (see the deadlock note in mullvad-exit.nix).
        systemd.services.sidestore-reflector-nat = {
          description = "DNAT this node's tailnet address into the reflector";
          wantedBy = [ "multi-user.target" ];
          after = [ "sidestore-reflector-dnat.service" ];
          requires = [ "sidestore-reflector-dnat.service" ];
          path = [
            pkgs.tailscale
            pkgs.iptables
          ];
          serviceConfig = {
            Type = "simple";
            Restart = "on-failure";
            RestartSec = 5;
          };
          script = ''
            until node=$(tailscale ip -4 2>/dev/null) && [ -n "$node" ]; do sleep 5; done
            # Own chains, rebuilt from scratch on every start.
            for c in SIDESTORE-PRE SIDESTORE-POST; do iptables -t nat -N "$c" 2>/dev/null || iptables -t nat -F "$c"; done
            iptables -t nat -C PREROUTING -j SIDESTORE-PRE 2>/dev/null || iptables -t nat -A PREROUTING -j SIDESTORE-PRE
            iptables -t nat -C POSTROUTING -j SIDESTORE-POST 2>/dev/null || iptables -t nat -A POSTROUTING -j SIDESTORE-POST
            # Rules of the first version, which DNATed straight to 10.7.0.1 (2026-12-07).
            # Left in place they would SNAT the route path too.
            while iptables -t nat -D PREROUTING -i tailscale0 -d "$node" -j DNAT --to-destination ${routeAddr} 2>/dev/null; do :; done
            while iptables -t nat -D POSTROUTING -s ${routeAddr} -j SNAT --to-source "$node" 2>/dev/null; do :; done
            iptables -t nat -A SIDESTORE-PRE -i tailscale0 -d "$node" -j DNAT --to-destination ${dnatAddr}
            iptables -t nat -A SIDESTORE-POST -s ${dnatAddr} -j SNAT --to-source "$node"
            echo "reflecting $node (dnat) and ${routeAddr} (route)"
          '';
        };

        environment.systemPackages = [ pkgs.tailscale ];

        system.stateVersion = "26.05";
      };
  };

  networking.nat = {
    enable = true;
    internalInterfaces = [ "ve-ss-reflector" ];
    # Optional direct path: also forward this UDP port on the router to homeserver.
    forwardPorts = [
      {
        proto = "udp";
        sourcePort = tailscalePort;
        destination = "10.233.0.4:${toString tailscalePort}";
      }
    ];
  };
}
