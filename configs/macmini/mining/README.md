# macmini Monero mining

## Runtime assets

- Private runtime assets live in `~/.local/share/monero-mining/{xmrig,xmrig.json}`.
- Never commit the wallet address or `xmrig.json`.
- The `xmrig` binary was migrated from XMRig 6.27.0.

## Network and VPN gating

- `supervisor.py` owns a separate SSH forward on port `19052` through homeserver's Mullvad SOCKS proxy.
- It verifies Mullvad exit status every 30 seconds before starting or resuming mining.
- This is periodic verification, not an independent packet firewall: homeserver must keep its VPN routing and proxy fail-closed.

## Scheduling, load gating, and logs

- **Load gating**: Other-process CPU `>= 300%` pauses mining; CPU `< 250%` continuously for 60 seconds resumes it. Sampling runs every 5 seconds using `ps` CPU, which is a smoothed measurement. Load thresholds do not measure memory pressure or temperature.
- **Process settings**: XMRig runs with 4 threads, priority `0`, yield enabled, and launchd `Nice=19`.
- **ProcessType**: Configured as `ProcessType=Standard` with `Nice` and load gates kept in place. In a short comparison on M4, `ProcessType=Background` reduced 4-thread throughput from about 2.8 kH/s to 0.68 kH/s. This is a short observation only, not a guarantee that the miner runs on P-cores or avoids affecting other work.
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
- **Tests**: `python3 configs/macmini/mining/test_supervisor.py`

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
