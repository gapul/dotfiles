# A wallet must keep one live copy of its state. Never roll its data back to a
# ZFS/restic snapshot: use Alby's recovery/migration flow and channel backups.
# /var/lib is already covered by restic, but that is not a channel recovery plan.
{ pkgs, ... }:
let
  image = "ghcr.io/getalby/hub@sha256:a7d08748cb5216b65616ed25c8c554be43acfd5ce34628e20f6152d94d0b6223"; # v1.24.8, linux/amd64
in
{
  systemd.tmpfiles.rules = [ "d /var/lib/albyhub 0700 65532 65532 -" ];

  # /var/lib/secrets/albyhub.env holds only a random SETUP_CODE. The user chooses
  # the wallet password and saves the recovery phrase in the UI, outside Nix.
  # No registry auto-update label: upgrades of this wallet are explicit.
  systemd.services.albyhub = {
    description = "Alby Hub Lightning wallet";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig = {
      Type = "simple";
      # After a power loss a stopped container may remain. Never force-remove
      # a running wallet; its data is the persistent bind mount below.
      ExecStartPre = "${pkgs.podman}/bin/podman rm --ignore albyhub";
      ExecStart = "${pkgs.podman}/bin/podman run --rm --name albyhub --pull=missing --user=65532:65532 --cap-drop=ALL --security-opt=no-new-privileges --publish=127.0.0.1:8125:8080 --volume=/var/lib/albyhub:/data:rw --env=WORK_DIR=/data --env=SEND_EVENTS_TO_ALBY=false --env-file=/var/lib/secrets/albyhub.env ${image}";
      ExecStop = "${pkgs.podman}/bin/podman stop --ignore --time=60 albyhub";
      Restart = "on-failure";
      RestartSec = "10s";
      TimeoutStopSec = "90s";
      UMask = "0077";
    };
  };

  # HTTPS is served by the main Caddy via lib/homeserver-sites.nix.
  # alby.gapul.net is canonical; the original :8444 URL redirects old bookmarks.
  # Initially installed as isolated units in /etc/systemd/system.attached (and
  # multi-user.target.wants) with roots in /nix/var/nix/gcroots/albyhub-bootstrap.
  # Remove these bootstrap copies/roots after a full NixOS switch installs them.
  # Isolated Caddy/Homepage integration (2026-11-29) preserves unrelated live
  # configuration. When applying this module with a full switch, remove:
  # /etc/systemd/system.control/{caddy,podman-homepage}.service.d/zz-alby-integration.conf
  # /etc/caddy/alby-integrated.caddy and /etc/caddy/alby-homepage-tile.sh
  # /nix/var/nix/gcroots/alby-caddy-integration
  # Then daemon-reload and reload Caddy/restart Homepage to use generated config.
}
