#!/usr/bin/env bash
set -euo pipefail
flake=${1:?usage: rebuild-linux.sh FLAKE}
host=$(hostname)
# Remote builders must not wait indefinitely on half-open SSH sessions after roaming.
export NIX_SSHOPTS="${NIX_SSHOPTS:-} -oBatchMode=yes -oConnectTimeout=10 -oServerAliveInterval=15 -oServerAliveCountMax=2"

# On NixOS, Home Manager is part of the system configuration.
if [ ! -e /etc/NIXOS ] || [ "$(nix eval "$flake#nixosConfigurations" --apply "a: a ? \"$host\"" 2>/dev/null || echo false)" != true ]; then
  echo "━━━ home-manager"
  nh home switch -q -Q --diff never
  echo "✓ home-manager"
  exit 0
fi

echo "━━━ nixos ($host, home-manager included)"
machines=$(mktemp)
trap 'rm -f "$machines"' EXIT
# Use NixOS's own serializer, including the pinned SSH host key and identity file.
nix eval --raw "$flake#nixosConfigurations.$host.config.environment.etc" \
  --apply 'etc: if etc ? "nix/machines" then etc."nix/machines".text else ""' > "$machines"

if [ -s "$machines" ] && { [ -z "$(nix config show builders)" ] || ! cmp -s "$machines" /etc/nix/machines; }; then
  # A newly configured builder is not in the running daemon's settings yet. Bootstrapping
  # it as an ordinary user silently ignores --builders on hosts trusting only root.
  # Elevate this build only, rather than adding the user to trusted-users or restarting
  # the daemon while another build might be running.
  echo "━━━ bootstrap remote builders from this configuration"
  # A user PATH shim can depend on variables sudo removes. Prefer the installed
  # system executable when elevating, rather than running a user-side wrapper.
  nh_root=/run/current-system/sw/bin/nh
  if [ ! -x "$nh_root" ]; then nh_root=$(command -v nh); fi
  sudo --preserve-env=NIX_CONFIG,NIX_SSHOPTS "$nh_root" os switch "$flake" -H "$host" -R -q -Q \
    --diff never --no-nom --builders "@$machines" -- --max-jobs 0 --option builders-use-substitutes true
else
  nh os switch "$flake" -H "$host" -q -Q --diff never
fi
echo "✓ nixos"
