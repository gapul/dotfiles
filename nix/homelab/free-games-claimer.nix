{ config, pkgs, ... }:
let
  # Overlay only reviewed files onto the existing pinned image. Keep the
  # source revision in sync with the image; patch application fails on drift.
  repairedSource = pkgs.applyPatches {
    name = "free-games-claimer-repaired";
    src = pkgs.fetchzip {
      url = "https://github.com/feldorn/free-games-claimer/archive/4fc0849cf8de0c7162da0b3e4f48c1680cbfb68c.tar.gz";
      hash = "sha256-94VgKL8Ks+shpkikAP5nXLzrQee1GwJNCfq2Q9RgKXI=";
    };
    patches = [ ./free-games-claimer/fixes.patch ];
  };
in
{
  system.build.free-games-claimer-source = repairedSource;
  # Build/activate these units independently when other host edits are pending.
  # /etc/systemd/system may point into the immutable /etc/static tree. For a
  # scoped runtime activation, use a /run/systemd/system/podman-fgc.service.d
  # drop-in with Exec* resets: a full unit in /run loses to the unit in /etc.
  # Runtime overrides disappear on reboot; a normal NixOS switch is durable.
  system.build.fgc-deployment = pkgs.linkFarm "fgc-deployment" (
    map
      (name: {
        inherit name;
        path = "${config.systemd.units.${name}.unit}/${name}";
      })
      [
        "podman-fgc.service"
        "fgc-direct-network.service"
        "fgc-direct-routing.service"
      ]
  );

  # Bridged container traffic never traverses the host OUTPUT cgroup bypass.
  # Give FGC a dedicated IPv4 subnet, then route only that subnet through main.
  systemd.services.fgc-direct-network = {
    description = "Dedicated direct-egress network for Free Games Claimer";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    before = [ "podman-fgc.service" ];
    path = [
      pkgs.podman
      pkgs.jq
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -euo pipefail
      if ! podman network exists fgc-direct; then
        podman network create --subnet 10.250.80.0/28 --gateway 10.250.80.1 \
          --interface-name fgc-direct0 fgc-direct
      fi
      podman network inspect fgc-direct | jq -e '
        .[0] | .driver == "bridge" and .network_interface == "fgc-direct0"
        and .ipv6_enabled == false
        and .subnets == [{"subnet":"10.250.80.0/28","gateway":"10.250.80.1"}]'
    '';
  };
  systemd.services.fgc-direct-routing = {
    description = "Route only Free Games Claimer outside Mullvad";
    requires = [ "fgc-direct-network.service" ];
    after = [ "fgc-direct-network.service" ];
    before = [ "podman-fgc.service" ];
    path = [
      pkgs.iproute2
      pkgs.jq
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStop = "${pkgs.iproute2}/bin/ip -4 rule del pref 5291 from 10.250.80.0/28 lookup main";
    };
    script = ''
      set -euo pipefail
      if ! ip -4 -j rule show | jq -e 'any(.[]; .priority == 5291)' >/dev/null; then
        ip -4 rule add pref 5291 from 10.250.80.0/28 lookup main
      fi
      ip -4 -j rule show | jq -e '
        [.[] | select(.priority == 5291)] |
        length == 1 and .[0].src == "10.250.80.0" and .[0].srclen == 28
        and .[0].table == "main"'
    '';
  };
  systemd.services.podman-fgc = {
    requires = [
      "fgc-direct-network.service"
      "fgc-direct-routing.service"
    ];
    after = [
      "fgc-direct-network.service"
      "fgc-direct-routing.service"
    ];
  };

  # Automatically claims free giveaways on Epic / Prime Gaming / Steam. Added to CT101 on 2026-08-09,
  # too late for the compose2nix bulk conversion, so it was left out of the declarations during the migration.
  #
  # The image is pinned by digest, not tag. It points at a build verified against commit 4fc0849 of the
  # public repo, with a matching sha256 for src/package.json. Since it holds store login credentials and
  # automates them, always read the diff before swapping it on update.
  # Do not go back to :latest.
  virtualisation.oci-containers.containers.fgc = {
    image = "ghcr.io/feldorn/free-games-claimer@sha256:640b1769d126c2272d664647bfeffa8b513d1025795ddb7791f91b2a7a1df5a6";
    volumes = [
      "free-games-claimer_fgc:/fgc/data:rw"
      "${repairedSource}/src/platforms/epic-games.js:/fgc/src/platforms/epic-games.js:ro"
      "${repairedSource}/src/platforms/fab.js:/fgc/src/platforms/fab.js:ro"
      "${repairedSource}/src/panel/panel.js:/fgc/src/panel/panel.js:ro"
      "${repairedSource}/src/interaction.js:/fgc/src/interaction.js:ro"
      "${repairedSource}/src/run-health.js:/fgc/src/run-health.js:ro"
      "${repairedSource}/src/manual-challenge.js:/fgc/src/manual-challenge.js:ro"
      "${repairedSource}/src/epic-checkout.js:/fgc/src/epic-checkout.js:ro"
      "${repairedSource}/src/util.js:/fgc/src/util.js:ro"
      "${repairedSource}/src/sites.js:/fgc/src/sites.js:ro"
      "${repairedSource}/src/discoveries.js:/fgc/src/discoveries.js:ro"
      "${repairedSource}/src/itch-watch.js:/fgc/src/itch-watch.js:ro"
      "${repairedSource}/src/platforms/itch-io.js:/fgc/src/platforms/itch-io.js:ro"
    ];
    environment = {
      TZ = "Asia/Tokyo";
      LANG = "ja_JP.UTF-8";
      # microsoft.js (Bing Rewards) and gog.js are deliberately left out: the former is a ban risk, the
      # latter won't run without GOG_OTP_BACKUP_CODES in place.
      # fab.js is Epic's 3D assets (Limited-Time Free on fab.com). Auth is Epic OAuth, reusing the same
      # browser profile and credentials as epic-games.js.
      # Order matters: placed right after epic-games.js, the SSO session is still warm, so no second
      # login is needed.
      CLAIM_CMD = "prime-gaming.js; epic-games.js; fab.js; steam.js";
      CLAIM_CMD_MANUAL = "prime-gaming.js; epic-games.js; fab.js; steam.js";
      # fab.js does not run just by being in CLAIM_CMD. Its site definition is opt-in
      # (defaultActive=false), so without this it stays inactive in the panel.
      FAB_ACTIVE = "1";
      LOOP = "86400";
      START_TIME = "09:00";
      RUN_ON_STARTUP = "0";
      # Microsoft Rewards explicitly disabled. Merely removing it from CLAIM_CMD still has the scheduler
      # check the session every morning, and in fact the 2026-08-16 run touched it as logged in.
      # Automated point collection is an area where Microsoft actually suspends accounts, so err on the
      # side of not touching it.
      MS_ACTIVE = "0";
      MS_MOBILE_ACTIVE = "0";

      # Watchers that only notify without claiming. They involve no login, so no account risk,
      # and adding more has almost no side effects.
      UBISOFT_ACTIVE = "1";
      HUMBLE_ACTIVE = "1";
      ITCH_ACTIVE = "1";
      FANATICAL_ACTIVE = "1";
      LENOVO_ACTIVE = "1";
      # IndieGala opens the freebies page in a real browser without login and diffs it.
      # PSN and Xbox don't even use a browser; they just query GamerPower's public API.
      # PS Plus monthly games and Xbox Free Play Days show up here.
      INDIEGALA_ACTIVE = "1";
      PSN_ACTIVE = "1";
      XBOX_ACTIVE = "1";
      NOTIFY_TITLE = "free-games";
      NOTIFY_LEVEL = "actions";
      # Stable tailnet address; the former LAN address no longer reaches this host.
      PUBLIC_URL = "http://100.127.129.31:7080";
    };
    # NOTIFY (ntfy publish URL) and PANEL_PASSWORD. The latter is also used for VNC_PASSWORD.
    environmentFiles = [ "/var/lib/secrets/free-games-claimer.env" ];
    ports = [
      "6080:6080" # noVNC. Entry point for doing the first login to each store by hand
      "7080:7080" # Control panel
    ];
    log-driver = "journald";
    extraOptions = [
      "--network=fgc-direct"
      "--network-alias=fgc"
    ];
  };
}
