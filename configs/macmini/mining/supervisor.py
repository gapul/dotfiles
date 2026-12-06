#!/usr/bin/env python3
"""Low priority miner; no direct pool connection, fail closed on VPN check failure."""

import json
import os
import signal
import subprocess
import time
from pathlib import Path

STATE = Path.home() / ".local/share/monero-mining"
miner = tunnel = poolnode = None
next_poolstart = 0
paused = False
stopping = False


def log(message: str) -> None:
    print(time.strftime("%Y-%m-%d %H:%M:%S"), message, flush=True)


def stop_signal(*_: object) -> None:
    global stopping
    stopping = True


def pause(reason: str) -> None:
    global paused
    if miner and miner.poll() is None and not paused:
        try:
            miner.send_signal(signal.SIGSTOP)
        except ProcessLookupError:
            return
        paused = True
        log("paused: " + reason)


def vpn_ok():
    try:
        result = subprocess.run(
            [
                "/usr/bin/curl",
                "-fsS",
                "--max-time",
                "10",
                "--socks5-hostname",
                "127.0.0.1:19052",
                "https://am.i.mullvad.net/json",
            ],
            capture_output=True,
            text=True,
            timeout=12,
        )
        return result.returncode == 0 and json.loads(result.stdout).get("mullvad_exit_ip") is True
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return False


def maintain_logs():
    # Truncate in place: XMRig/launchd keep their open file descriptors.
    for name in ("xmrig.log", "supervisor.log", "supervisor-error.log", "p2pool/p2pool.log"):
        path = STATE / name
        if path.exists() and path.stat().st_size > 10 * 1024 * 1024:
            with path.open("r+b") as stream:
                stream.seek(-256 * 1024, 2)
                tail = stream.read()
                path.with_suffix(path.suffix + ".previous").write_bytes(tail)
                stream.seek(0)
                stream.truncate()


def stop_poolnode():
    global poolnode
    if poolnode and poolnode.poll() is None:
        try:
            poolnode.terminate()
        except ProcessLookupError:
            poolnode = None
            return
        try:
            poolnode.wait(timeout=10)
        except subprocess.TimeoutExpired:
            poolnode.kill()
            poolnode.wait()
    poolnode = None


def ensure_poolnode(now: float) -> None:
    global poolnode, next_poolstart
    folder = STATE / "p2pool"
    if not (folder / "enabled").exists():
        stop_poolnode()
        return
    if (poolnode is None or poolnode.poll() is not None) and now >= next_poolstart:
        env = os.environ.copy()
        # Bound background validation work; RandomX dataset stays in XMRig only.
        env["UV_THREADPOOL_SIZE"] = "1"
        poolnode = subprocess.Popen(
            [str(folder / "p2pool.bin"), "--params-file", str(folder / "params.conf")],
            cwd=folder,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
        )
        next_poolstart = now + 30
        log("P2Pool started")


def other_cpu():
    result = subprocess.run(
        ["/bin/ps", "-A", "-o", "pid=,pcpu="], capture_output=True, text=True, check=True, timeout=5
    )
    excluded = {os.getpid(), miner.pid if miner else -1}
    return sum(
        float(parts[1])
        for line in result.stdout.splitlines()
        if len(parts := line.split()) == 2 and int(parts[0]) not in excluded
    )


for sig in (signal.SIGTERM, signal.SIGINT):
    signal.signal(sig, stop_signal)
try:
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    active_since = time.monotonic()
    next_housekeeping = 0
    next_vpn = 0
    healthy = False
    quiet_since = None
    while not stopping:
        now = time.monotonic()
        if now >= next_housekeeping:
            maintain_logs()
            next_housekeeping = now + 60
        if tunnel is None or tunnel.poll() is not None:
            pause("tunnel unavailable")
            healthy = False
            tunnel = subprocess.Popen(
                [
                    "/usr/bin/ssh",
                    "-N",
                    "-T",
                    "-o",
                    "BatchMode=yes",
                    "-o",
                    "ExitOnForwardFailure=yes",
                    "-o",
                    "ConnectTimeout=10",
                    "-o",
                    "ServerAliveInterval=15",
                    "-o",
                    "ServerAliveCountMax=2",
                    "-L",
                    "127.0.0.1:19052:10.64.0.1:1080",
                    "homeserver",
                ]
            )
            next_vpn = now + 5
        if now >= next_vpn:
            healthy = vpn_ok()
            next_vpn = time.monotonic() + 30
        if not healthy:
            pause("VPN unverified")
            stop_poolnode()
            quiet_since = None
        else:
            ensure_poolnode(now)
            try:
                busy = other_cpu()
            except (OSError, ValueError, subprocess.SubprocessError):
                busy = 1000
            if busy >= 300:
                pause(f"other CPU {busy:.0f}%")
                quiet_since = None
            elif busy < 250:
                if quiet_since is None:
                    quiet_since = now
                if now - quiet_since >= 60:
                    if miner is None or miner.poll() is not None:
                        miner = subprocess.Popen(
                            [
                                str(STATE / "xmrig"),
                                "-c",
                                str(STATE / "xmrig.json"),
                                "--threads=4",
                                "--randomx-init=1",
                                "--no-color",
                            ],
                            cwd=STATE,
                            stdout=subprocess.DEVNULL,
                        )
                        paused = False
                        active_since = time.monotonic()
                        log("miner started")
                    elif paused:
                        try:
                            miner.send_signal(signal.SIGCONT)
                        except ProcessLookupError:
                            continue
                        paused = False
                        active_since = time.monotonic()
                        log("resumed after 60s quiet")
            else:
                quiet_since = None
        if miner and miner.poll() is None and not paused:
            logfile = STATE / "xmrig.log"
            if (
                now - active_since > 180
                and logfile.exists()
                and time.time() - logfile.stat().st_mtime > 180
            ):
                log("restarting miner: log stale for 180s")
                miner.terminate()
                try:
                    miner.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    miner.kill()
                    miner.wait()
                quiet_since = None
        status_tmp = STATE / "status.json.tmp"
        status_tmp.write_text(
            json.dumps(
                {
                    "time": time.time(),
                    "vpn_verified": healthy,
                    "paused": paused,
                    "other_cpu_percent": locals().get("busy"),
                    "p2pool_pid": poolnode.pid if poolnode and poolnode.poll() is None else None,
                    "quiet_seconds": now - quiet_since if quiet_since is not None else 0,
                    "miner_pid": miner.pid if miner and miner.poll() is None else None,
                }
            )
            + "\n"
        )
        status_tmp.replace(STATE / "status.json")
        time.sleep(5)
finally:
    for child in (miner, poolnode, tunnel):
        if child and child.poll() is None:
            try:
                child.terminate()
                child.send_signal(signal.SIGCONT)
            except ProcessLookupError:
                continue
            try:
                child.wait(timeout=10)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
    log("stopped")
