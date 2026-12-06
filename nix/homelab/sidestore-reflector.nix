{ pkgs, ... }:
let
  hostPkgs = pkgs;
  reflector = pkgs.callPackage ../pkgs/sidestore-reflector.nix { };
  # Container-internal address of the reflector TUN's far end. Never leaves the container.
  reflectAddr = "10.7.0.1";
  tailscalePort = 41642; # the host's own tailscaled already holds 41641
in
{
  # Lets SideStore on the iPad refresh over Tailscale, so Tailscale can stay
  # connected instead of being swapped out for LocalDevVPN (iOS allows one VPN).
  #
  # SideStore (Settings → Connection Config: "Use Local VPN" off, Device IP = this
  # node's Tailscale IP, RemotePair Port empty) dials this node. Everything arriving
  # here on tailscale0 is DNATed into a TUN whose only job is to swap src/dst, so
  # the packet goes straight back to the device, which then talks to its own
  # lockdownd/RSD. Based on github.com/shiqi917/sidestore-vpn-tailscale; the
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
          ];
        };

        systemd.services.sidestore-reflector = {
          description = "Reflect tailnet packets back to the sending iOS device";
          wantedBy = [ "multi-user.target" ];
          after = [ "tailscaled.service" ];
          wants = [ "tailscaled.service" ];
          path = [
            pkgs.tailscale
            pkgs.iptables
            pkgs.coreutils
          ];
          environment.REFLECT_ADDR = reflectAddr;
          serviceConfig = {
            ExecStart = "${reflector}/bin/sidestore-vpn";
            Restart = "always";
            RestartSec = 5;
          };
        };

        # Wait for the tailnet address (it only exists after the one-time login),
        # then steer it into the TUN and give reflected packets that source back.
        # Type=simple so the wait never holds up the container's boot transaction
        # (see the deadlock note in mullvad-exit.nix).
        systemd.services.sidestore-reflector-nat = {
          description = "DNAT this node's tailnet address into the reflector";
          wantedBy = [ "multi-user.target" ];
          after = [ "sidestore-reflector.service" ];
          requires = [ "sidestore-reflector.service" ];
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
            iptables -t nat -C PREROUTING -i tailscale0 -d "$node" -j DNAT --to-destination ${reflectAddr} 2>/dev/null \
              || iptables -t nat -A PREROUTING -i tailscale0 -d "$node" -j DNAT --to-destination ${reflectAddr}
            iptables -t nat -C POSTROUTING -s ${reflectAddr} -j SNAT --to-source "$node" 2>/dev/null \
              || iptables -t nat -A POSTROUTING -s ${reflectAddr} -j SNAT --to-source "$node"
            echo "reflecting tailnet address $node"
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
