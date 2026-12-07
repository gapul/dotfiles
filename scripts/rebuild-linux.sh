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
workdir=$(mktemp -d)
machines="$workdir/machines"
trap 'rm -f "$machines" "$workdir/result"; rmdir "$workdir"' EXIT
# Use NixOS's own serializer, including the pinned SSH host key and identity file.
nix eval --raw "$flake#nixosConfigurations.$host.config.environment.etc" \
  --apply 'etc: if etc ? "nix/machines" then etc."nix/machines".text else ""' > "$machines"

# --keep-going: a derivation the remote builder cannot build must not stop the rest from
# landing; the local pass below picks up only what is left.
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
  switch() {
    sudo --preserve-env=NIX_CONFIG,NIX_SSHOPTS "$nh_root" os switch "$flake" -H "$host" -R -q -Q \
      --diff never --no-nom --fallback --builders "@$machines" -- --max-jobs 0 --option builders-use-substitutes true --keep-going
  }
else
  switch() { nh os switch "$flake" -H "$host" -q -Q --diff never --fallback -- --keep-going; }
fi

if ! switch; then
  # The Linux builder VM on the Macs cannot build everything: Zig 0.17 dies under Rosetta
  # (Ghostty), and over VirtioFS some builds hit EPERM on chmod (the firefox/thunderbird
  # wrappers), miss store paths (initrd), or cannot resolve localhost (calibre's tests).
  # Build whatever is still missing here, natively, then switch again with nothing left to
  # build. A real breakage fails this pass too and shows its error.
  # Evaluate as the user with one local job for imports from derivations. A missing source
  # during evaluation would otherwise stop the fallback with the system's max-jobs = 0.
  # Elevate the build to override the daemon's remote builder list.
  echo "━━━ build locally what the remote builder could not"
  drv=$(nix path-info --derivation --max-jobs 1 --fallback \
    "$flake#nixosConfigurations.$host.config.system.build.toplevel")
  sudo /run/current-system/sw/bin/nix build --out-link "$workdir/result" --keep-going \
    --fallback --max-jobs auto --builders '' "$drv^*"
  nh os switch "$(readlink -f "$workdir/result")" -q -Q --diff never
fi
echo "✓ nixos"
