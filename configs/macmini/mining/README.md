# macmini Monero mining

Private runtime assets: `~/.local/share/monero-mining/{xmrig,xmrig.json}`.
Never commit the wallet address/config. Binary was migrated from XMRig 6.27.0.

`supervisor.py` owns a separate SSH forward on 19052 through homeserver's
Mullvad SOCKS proxy. It verifies Mullvad exit status every 30 seconds before
starting/resuming mining. This is periodic verification, not an independent
packet firewall: homeserver must keep its VPN routing/proxy fail-closed.

Other-process CPU >=300% pauses mining; below 250% continuously for 60 seconds
resumes it. Sampling is every 5 seconds; ps CPU is a smoothed measurement.
The miner uses 4 threads, priority 0, yield enabled, and launchd Nice=19.
Use ProcessType=Standard: Background QoS reduced 4-thread M4 throughput from
about 2.8 kH/s to 0.68 kH/s in a short comparison. Nice and load gates remain.
A 180-second stale mining log causes a restart. Load thresholds do not measure
memory pressure or temperature. Logs are checked every minute: above 10 MiB they are truncated in place,
keeping the last 256 KiB as a single .previous file.

LaunchAgent: `org.nix-community.home.monero-mining`. Starts at user login after
reboot (not before login), and restarts supervisor crashes. The Nix module is
imported by macmini.nix. Initially installed directly with launchctl to avoid
switching unrelated pending Nix changes. A full Nix rebuild was not performed.

Status: `cat ~/.local/share/monero-mining/status.json`.
Logs: `supervisor.log`, `supervisor-error.log`, `xmrig.log` in the same directory.
Tests: `python3 configs/macmini/mining/test_supervisor.py`.

## Pool comparison (2026-12-06 JST)

The official MoneroOcean `/config` API reports a 0% PPLNS pool fee,
0.003 XMR minimum threshold (default 0.3), and a payout fee capped at
0.0004 XMR, waived from 4 XMR. At the minimum threshold the cap is 13.3%.
Compare net wallet receipts rather than advertised pool fees or raw hash rates.
Short trials cannot establish PPLNS earnings because of luck and window effects.
HashVault remains the baseline (0.9% pool fee, 0.001 XMR minimum).

The official Verus nheqminer v0.8.2 macOS archive is x86_64, not ARM64.
An experimental UnminerMac ARM64 CPU implementation was built in private
comparison storage for an offline benchmark only; it was not installed as a
service. Its source sets a 10% developer share fee. A single-core quick hash
benchmark is not a sustained mining rate or a profitability comparison.
