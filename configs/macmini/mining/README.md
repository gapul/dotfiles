# macmini Monero mining

## Runtime assets

- Private runtime assets live in `~/.local/share/monero-mining/{xmrig,xmrig.json}`.
- Never commit the wallet address or `xmrig.json`.
- `~/.local/share/monero-mining/xmrig` now symlinks to Nixpkgs XMRig 6.25.0 built from the repository's pinned input, with a Nix GC root at `~/.local/share/monero-mining/p2pool/xmrig-nix`.
- Nixpkgs XMRig 6.25.0 supports `donate-level: 0`. The originally migrated official XMRig 6.27.0 binary enforces a 1% minimum donation, whose donation strategy could connect directly outside the VPN when the main pool is localhost without SOCKS.
- The original XMRig 6.27.0 binary and HashVault configuration are backed up privately at `~/.local/share/monero-mining/p2pool/hashvault-xmrig.bin` and `~/.local/share/monero-mining/p2pool/hashvault-xmrig.json`.

## Network and VPN gating

- `supervisor.py` owns a separate SSH forward on port `19052` through homeserver's Mullvad SOCKS proxy.
- It verifies Mullvad exit status every 30 seconds before starting or resuming mining.
- This is periodic verification, not an independent packet firewall: homeserver must keep its VPN routing and proxy fail-closed.

## Scheduling, load gating, and logs

- **Load gating**: Other-process CPU `>= 300%` pauses mining; CPU `< 250%` continuously for 60 seconds resumes it. Sampling runs every 5 seconds using `ps` CPU, which is a smoothed measurement. Load thresholds do not measure memory pressure or temperature.
- **Process settings**: XMRig runs with 4 threads, priority `0`, yield enabled, and launchd `Nice=19`.
- **ProcessType**: Configured as `ProcessType=Standard` with `Nice` and load gates kept in place. In a short historical comparison on M4 with XMRig 6.27.0, `ProcessType=Background` reduced 4-thread throughput from about 2.8 kH/s to 0.68 kH/s. This is a short historical observation only, not a guarantee that the miner runs on P-cores or avoids affecting other work.
- **Health check**: A mining log stale for 180 seconds triggers a restart.
- **Log rotation**: Logs are checked every minute. Files above 10 MiB are truncated in place, keeping the last 256 KiB in a single `.previous` file.

## LaunchAgent and Nix

- LaunchAgent label: `org.nix-community.home.monero-mining`.
- Starts at user login after reboot (not before login) and restarts the supervisor if it crashes.
- The Nix module is imported by `macmini.nix`.
- Initially installed directly with `launchctl` to avoid switching unrelated pending Nix changes; a full Nix rebuild was not performed.

## Operations

- **Status**: `cat ~/.local/share/monero-mining/status.json`
- **Logs** (in `~/.local/share/monero-mining/`): `supervisor.log`, `supervisor-error.log`, `xmrig.log`
- **Tests**: `python3 configs/macmini/mining/test_supervisor.py` (6 tests)

## Pool comparison (2026-12-06 JST)

### Monero pools

- **HashVault** remains the baseline: 0.9% pool fee, 0.001 XMR minimum payout.
- **MoneroOcean** (per the official `/config` API): 0% PPLNS pool fee, 0.003 XMR minimum threshold (default 0.3 XMR), and a payout fee capped at 0.0004 XMR (waived from 4 XMR). At the 0.003 XMR minimum threshold, the 0.0004 XMR cap equals 13.3%.
- Compare net wallet receipts rather than advertised pool fees or raw hash rates. Short trials cannot establish PPLNS earnings because of luck and window effects.

### Verus notes

- The official Verus `nheqminer` v0.8.2 macOS archive is `x86_64`, not `ARM64`.
- An experimental UnminerMac ARM64 CPU build using experimental VerusHash 2.2 was compiled in private comparison storage for an offline benchmark only and was not installed as a service.
- Its source sets a 10% developer share fee.
- The benchmark ran offline only with no valid pool shares; a single-core quick hash benchmark is not a sustained mining rate or a profitability comparison.

## P2Pool nano

P2Pool `nano` support is an optional, opt-in mode enabled by creating the private marker file `~/.local/share/monero-mining/p2pool/enabled`. When enabled, the supervisor runs `p2pool/p2pool.bin --params-file p2pool/params.conf` only while periodic Mullvad VPN verification succeeds. If VPN verification fails, the supervisor stops P2Pool; restarts are rate-limited to at most once every 30 seconds.

- **Binary and status**: Uses the native P2Pool v4.18.1 official release, verified against the release API SHA-256 digest. The `nano` sidechain synchronized successfully; no payout has been confirmed yet.
- **Privacy**: Keep `p2pool/params.conf` strictly private—it contains the existing dedicated mining wallet address and must never be committed to version control.

### Configuration and Networking

- **Sidechain and memory**: Configured for the `nano` sidechain in light mode, which avoids allocating an extra RandomX dataset and uses roughly 512 MiB for hash caches.
- **Thread bounds**: `UV_THREADPOOL_SIZE=1` bounds libuv worker threads only; it does not limit all P2Pool process threads or total CPU usage.
- **Proxy and DNS**: P2Pool outbound traffic is configured to use plain SOCKS via `127.0.0.1:19052` with `no-dns` and `no-upnp` enabled. Bootstrap seed IPs are resolved over DoH through the same SOCKS proxy.
- **Local-only listeners**: P2Pool binds exclusively to localhost, exposing P2P on `127.0.0.1:37890` and Stratum on `127.0.0.1:3333`.

### Remote Monero Nodes and Tradeoffs

Because there is no synced local Monero node and the Mac has only about 16 GiB of free disk space, this setup connects to remote Monero nodes (RPC port `18089`, ZMQ port `18084`) taken from P2Pool's documented examples. Reliance on external nodes introduces trust, availability, and latency tradeoffs; this configuration does not provide full independent chain verification.

### Miner Integration, Resources, and Logs

- **Miner settings**: XMRig retains its existing 4-thread cap, `Nice 19`, priority `0`, yield behavior, and load gates.
- **Local Stratum and donation config**: When mining against P2Pool, XMRig points to `127.0.0.1:3333` with no SOCKS proxy and no TLS. The local P2Pool `xmrig.json` explicitly sets `donate-level: 0` with Nixpkgs XMRig 6.25.0; dry-run verification confirmed `DONATE 0%`, avoiding direct donation traffic outside the VPN. Private backups of the original XMRig 6.27.0 binary and HashVault config live at `p2pool/hashvault-xmrig.bin` and `p2pool/hashvault-xmrig.json`.
- **CPU accounting**: P2Pool's own CPU usage counts toward other-process CPU, and P2Pool continues syncing even while the miner is paused by CPU load gates.
- **Logging**: Existing log rotation already covers `p2pool/p2pool.log`.
- **No guarantees**: This setup does not provide independent fail-closed enforcement for all traffic, nor does it guarantee payouts, mining speed, or zero impact on other workloads.

### Rollback

To return to the previous HashVault setup:

1. Stop the mining service before making changes.
2. Remove the opt-in marker file `~/.local/share/monero-mining/p2pool/enabled`.
3. Restore both the original XMRig 6.27.0 binary from `p2pool/hashvault-xmrig.bin` (replacing the `xmrig` symlink) and the saved HashVault `xmrig.json` from `p2pool/hashvault-xmrig.json`.
4. Restart the mining service.
