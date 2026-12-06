# Receive-only LNURL/NIP-57 gateway. Funds remain in Alby Hub; this database is
# a receiving ledger, not the authoritative spendable balance of the Hub.
{ pkgs, ... }:
let
  image = "docker.io/lnbits/lnbits@sha256:378fbe27aa5614f6fa05e7dcb541014654d1e3933fb9638e3955c146e0a28fa0"; # v1.7.1
  nwcSource = pkgs.fetchurl {
    url = "https://raw.githubusercontent.com/lnbits/lnbits/4fa70f338d274e14fc82746a83fba5c2c658211f/lnbits/wallets/nwc.py";
    hash = "sha256-kCC4bczHmT7wGApUKQ7Jy3HXNMdcejbxn9aO3PvRg1I=";
  };
  # NIP-47 description and description_hash must not compete. Hub's LDK backend
  # prioritizes a nonempty description. Keep raw Zap JSON in LNURLp's own DB.
  nwc = pkgs.runCommand "lnbits-nwc-description-hash.py" { nativeBuildInputs = [ pkgs.patch ]; } ''
    mkdir -p lnbits/wallets
    cp ${nwcSource} lnbits/wallets/nwc.py
    chmod u+w lnbits/wallets/nwc.py
    patch -p1 < ${../../configs/homelab/lnbits/nwc-description-hash.patch}
    cp lnbits/wallets/nwc.py "$out"
  '';
in
{
  services.caddy.extraConfig = builtins.readFile ../../configs/homelab/lnbits/public.caddy;
  systemd.tmpfiles.rules = [ "d /var/lib/lnbits 0700 65532 65532 -" ];
  # Root-only env: NWC_PAIRING_URL and FIRST_INSTALL_TOKEN.
  # NWC has get_info/make_invoice/lookup_invoice/notifications, no send access.
  # LNURLp 1.5.2 is installed through the admin API. Automatic updates are off.
  systemd.services.lnbits-zap = {
    description = "LNbits Zap receiving gateway";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig = {
      ExecStartPre = "${pkgs.podman}/bin/podman rm --ignore lnbits-zap";
      ExecStart = "${pkgs.podman}/bin/podman run --rm --name lnbits-zap --pull=missing --user=65532:65532 --cap-drop=ALL --security-opt=no-new-privileges --read-only --tmpfs=/tmp:rw,nosuid,size=256m --memory=1536m --publish=127.0.0.1:8126:5000 --volume=/var/lib/lnbits:/data:rw --volume=${nwc}:/app/lnbits/wallets/nwc.py:ro --env-file=/var/lib/secrets/lnbits-zap.env --env-file=${../../configs/homelab/lnbits/runtime.env} --entrypoint=/app/.venv/bin/lnbits ${image} --host=0.0.0.0 --port=5000 --forwarded-allow-ips=*";
      ExecStop = "${pkgs.podman}/bin/podman stop --ignore --time=30 lnbits-zap";
      Restart = "on-failure";
      RestartSec = "10s";
      TimeoutStopSec = "45s";
      UMask = "0077";
    };
  };
  # Bootstrap: /etc/systemd/system.attached/lnbits-zap.service and the matching
  # system.control/multi-user.target.wants link. Remove them when a full switch
  # installs this module. /var/lib/lnbits-code/nwc.py is the bootstrap patch copy.
}
