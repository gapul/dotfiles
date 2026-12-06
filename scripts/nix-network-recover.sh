#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  "" | --dry-run) ;;
  *) echo "usage: nix-network-recover [--dry-run]" >&2; exit 2 ;;
esac

addresses=$(ip -j address show | jq -r '.[].addr_info[].local')
# During a Wi-Fi handover, keep curl's retry budget until a new uplink exists.
routes=$( { ip -j -4 route show default; ip -j -6 route show default; } | jq -s 'add')
if ! printf '%s\n' "$routes" | jq -e 'any(.[]; (.flags // [] | index("linkdown")) == null)' > /dev/null; then exit 0; fi
# With a state filter ss omits State: local/peer endpoints are fields 3 and 4.
connections=$(ss -Htnp state established dport = :443 | awk '/"nix-daemon",pid=[0-9]+/ { print $3, $4 }')
while read -r local_ep peer_ep; do
  [ -n "$local_ep" ] || continue
  local_ip=${local_ep%:*}
  local_ip=${local_ip#[}; local_ip=${local_ip%]}
  # Dual-stack sockets may display an IPv4 source as an IPv6-mapped address.
  local_ip=${local_ip#::ffff:}
  if printf '%s\n' "$addresses" | grep -Fxq -- "$local_ip"; then continue; fi
  # An address may have appeared since the snapshot. Recheck before closing.
  # A failed query is not proof that the IP disappeared: abort without closing anything.
  fresh_addresses=$(ip -j address show | jq -r '.[].addr_info[].local')
  if printf '%s\n' "$fresh_addresses" | grep -Fxq -- "$local_ip"; then continue; fi
  printf 'Reconnect Nix HTTPS session with removed address: %s -> %s\n' "$local_ep" "$peer_ep"
  if [ "${1:-}" != --dry-run ]; then
    # Exact endpoints handle bracketed IPv6; a concurrently closed socket is harmless.
    ss -K src "$local_ep" dst "$peer_ep" || true
  fi
done <<< "$connections"
