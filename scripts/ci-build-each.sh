#!/usr/bin/env bash
# Build every flake output of one system, each in its own `nix build` process.
#
# This stands in for `om ci run` on GitHub's linux runner. omnix hands all outputs to a single
# nix process (devour-flake), and the evaluator keeps every evaluated NixOS configuration alive
# until the end. On x86_64-linux that adds up to roughly 25 GB (measured 2026-10-27: nixos-laptop
# 5.1, nixos-laptop-ci 5.1, nixos-smoke 3.8, wsl 2.2, homeserver 2.1, pr-gate 2.1, homeserver-vm
# 2.0, ...), and the runner has 16 GB. The kernel kills the runner itself, so the job ends with
# "The runner has received a shutdown signal" and no build log. Main had not gone green since
# 2026-08-28 for this reason. One process per output caps the peak at the largest single output.
#
# The set mirrors what omnix collects: packages, checks, devShells, nixosConfigurations whose
# system matches, and legacyPackages.<system>.homeConfigurations.
#
# Usage (from the repository root): scripts/ci-build-each.sh x86_64-linux [extra nix args...]
set -euo pipefail

system=$1
shift
flake=./nix

# Each listing is its own assignment so that, under `set -e`, a failed `nix eval` stops the
# script instead of silently shrinking the set (`< <(...)` would swallow it).
names() {
  nix eval --json "$flake#$1" --apply "$2" | jq -r --arg p "$1." --arg s "$3" '.[] | $p + . + $s'
}
all='builtins.attrNames'
# Only the configurations for this system. Reading hostPlatform costs ~0.6 GB for all of them.
same_system="cs: builtins.filter (n: cs.\${n}.pkgs.stdenv.hostPlatform.system == \"$system\") (builtins.attrNames cs)"

packages=$(names "packages.$system" "$all" "")
checks=$(names "checks.$system" "$all" "")
shells=$(names "devShells.$system" "$all" "")
homes=$(names "legacyPackages.$system.homeConfigurations" "$all" .activationPackage)
hosts=$(names nixosConfigurations "$same_system" .config.system.build.toplevel)
mapfile -t attrs < <(printf '%s\n' "$packages" "$checks" "$shells" "$homes" "$hosts" | grep .)

# The laptop's system closure is 80.7 GiB (measured on the machine 2026-10-31: DaVinci Resolve,
# the Swift toolchain, VOICEVOX models, ...), and the runner has 34 to 107 GB of disk after
# "Free disk space", depending on which image it lands on. It filled the disk on 2026-10-31
# and, in a run where it got that far, kept the job busy until the 90-minute timeout. These are
# only evaluated here (derivation path, which still catches evaluation errors); the laptop
# builds them itself when it switches.
eval_only=" nixosConfigurations.nixos-laptop.config.system.build.toplevel nixosConfigurations.nixos-laptop-ci.config.system.build.toplevel "

# Nothing roots the outputs built here (--no-link), so once one is built and pushed it is
# garbage. On the 72 GB runner image (34 GB free) the outputs together still overflow: the run
# for #1265 on 2026-10-31 died in homeserver-vm with "No space left on device" while the same
# outputs passed on a 145 GB runner. Collect before an output when free space runs low. attic's
# watch-store pushes each path as it is built, and anything it hasn't sent yet is pushed right
# before collecting (scripts/ci-attic.sh push-new, a no-op when the job doesn't push).
min_free_gb=20
free_gb() { df --output=avail -BG /nix | tail -1 | tr -dc 0-9; }

# Keep going past a failure so one red output doesn't hide the state of the rest, but fail the
# job at the end.
failed=()
for a in "${attrs[@]}"; do
  echo "::group::$a"
  if [ "$(free_gb)" -lt "$min_free_gb" ]; then
    echo "$(free_gb) GB free, collecting garbage"
    "$(dirname "$0")/ci-attic.sh" push-new
    nix store gc --quiet
    echo "$(free_gb) GB free after gc"
  fi
  if [[ $eval_only == *" $a "* ]]; then
    if ! nix eval --raw "$flake#$a.drvPath" "$@"; then
      failed+=("$a")
    fi
    echo
  elif ! nix build "$flake#$a" --no-link --print-build-logs "$@"; then
    failed+=("$a")
  fi
  echo "::endgroup::"
done

if [ ${#failed[@]} -gt 0 ]; then
  printf '::error::build failed: %s\n' "${failed[@]}"
  exit 1
fi
echo "built ${#attrs[@]} outputs"
