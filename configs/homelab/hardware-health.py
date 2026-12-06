"""Read-only host checks; notify only on transitions, retry failed deliveries."""

import json
import os
import subprocess
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from collections.abc import Callable
from pathlib import Path
from typing import Any, TypedDict

# (key, bad, recovered, body, consecutive bad runs before alerting)
type Check = tuple[str, bool, bool, str, int]


class SyncProgress(TypedDict):
    since: float
    pending: list[int]
    error: bool


STATE = Path("/var/lib/hardware-health/state.json")


def run(*args: str) -> tuple[int, str, str]:
    result = subprocess.run(args, capture_output=True, text=True, timeout=30)
    return result.returncode, result.stdout.strip(), result.stderr.strip()


def temperature() -> Check:
    readings: list[float] = []
    for hw in Path("/sys/class/hwmon").glob("hwmon*"):
        if (hw / "name").read_text().strip() == "coretemp":
            readings.extend(int(p.read_text()) / 1000 for p in hw.glob("temp*_input"))
    if not readings:
        raise RuntimeError("CPU temperature sensor unavailable")
    temp = max(readings)
    return "temperature", temp >= 85, temp < 75, f"CPU maximum temperature: {temp:.1f} C", 2


def ssd() -> Check:
    code, out, err = run("smartctl", "-a", "-j", "/dev/nvme0")
    if code & 3:
        raise RuntimeError(f"smartctl failed: {err or out}")
    data = json.loads(out)
    smart = data["nvme_smart_health_information_log"]
    bad = (
        code != 0
        or not data["smart_status"]["passed"]
        or smart["critical_warning"] != 0
        or smart["media_errors"] > 0
        or smart["percentage_used"] >= 90
        or smart["temperature"] >= 70
    )
    return "ssd", bad, not bad, json.dumps(smart), 1


def zfs() -> Check:
    code, out, err = run("zpool", "status", "-x")
    if code:
        raise RuntimeError(f"zpool failed: {err or out}")
    bad = out != "all pools are healthy"
    return "zfs", bad, not bad, out, 1


def backup_age(now: float, first_seen: float) -> Check:
    marker = Path("/var/lib/backup-health/last-success")
    last = marker.stat().st_mtime if marker.exists() else first_seen
    age = max(0, now - last) / 3600
    return (
        "backup-age",
        age >= 36,
        age < 36,
        f"Hours since successful backup (or initial monitoring): {age:.1f}",
        1,
    )


def job_age(name: str, limit: int, now: float, first_seen: float) -> Check:
    marker = Path("/var/lib/job-health") / name
    last = marker.stat().st_mtime if marker.exists() else first_seen
    age = max(0, now - last) / 3600
    return (
        f"job-{name}",
        age >= limit,
        age < limit,
        f"{name}: no successful completion for {age:.1f}h (limit {limit}h; initial grace if no marker)",
        1,
    )


def sync_observation(
    state: dict[str, Any],
    key: str,
    now: float,
    pending: list[int],
    active: bool,
    error: bool = False,
) -> Check:
    history: dict[str, SyncProgress] = state.setdefault("sync_progress", {})
    previous: SyncProgress | None = history.get(key)
    # Sleeping/paused peers are expected; restart the grace period on reconnection.
    if not active or (not error and not any(pending)):
        history.pop(key, None)
        return key, False, True, "No active stalled transfer", 1
    progress = previous is None or (
        not error and any(a < b for a, b in zip(pending, previous["pending"], strict=False))
    )
    # `previous is None` is already part of `progress`; repeated so the type checker narrows it.
    if previous is None or progress or previous.get("error") != error:
        previous = {"since": now, "pending": pending, "error": error}
    previous["pending"] = pending
    history[key] = previous
    elapsed = now - previous["since"]
    limit = 1800 if error else 21600
    bad = elapsed >= limit
    return (
        key,
        bad,
        not bad,
        f"{key}: pending bytes/items={pending}; error={error}; no progress for {elapsed / 3600:.1f}h",
        1,
    )


def syncthing(state: dict[str, Any], now: float) -> None:
    # Status is relatively expensive: run at most every 15 minutes.
    if now - state.get("sync_checked", 0) < 900:
        return
    root = ET.parse("/var/lib/syncthing/.config/syncthing/config.xml").getroot()
    token = root.findtext("gui/apikey")
    if not token:
        raise RuntimeError("Syncthing API key unavailable")

    def get(path: str, **query: str) -> Any:
        request = urllib.request.Request(
            "http://127.0.0.1:8384/rest/" + path + "?" + urllib.parse.urlencode(query),
            headers={"X-API-Key": token},
        )
        with urllib.request.urlopen(request, timeout=10) as response:
            return json.load(response)

    folders = get("config/folders")
    connections = get("system/connections")["connections"]
    local_id = get("system/status")["myID"]
    for folder in folders:
        fid = folder["id"]
        peers = [d["deviceID"] for d in folder["devices"] if d["deviceID"] != local_id]
        connected = [d for d in peers if connections.get(d, {}).get("connected")]
        active = not folder.get("paused", False)
        status: dict[str, Any] = get("db/status", folder=fid) if active else {}
        error = bool(status.get("pullErrors") or status.get("state") == "error")
        args = sync_observation(
            state,
            f"sync-local-{fid}",
            now,
            [status.get("needBytes", 0), status.get("needTotalItems", 0)],
            active and (bool(connected) or error),
            error,
        )
        transition(state, *args, notify)
        for peer in peers:
            completion: dict[str, Any] = (
                get("db/completion", folder=fid, device=peer)
                if active and peer in connected
                else {}
            )
            enabled = active and peer in connected and completion.get("remoteState") != "paused"
            args = sync_observation(
                state,
                f"sync-peer-{fid}-{peer[:7]}",
                now,
                [
                    completion.get("needBytes", 0),
                    completion.get("needItems", 0) + completion.get("needDeletes", 0),
                ],
                enabled,
                completion.get("remoteState") == "notSharing",
            )
            transition(state, *args, notify)
    state["sync_checked"] = now


def transition(
    state: dict[str, Any],
    key: str,
    bad: bool,
    recovered: bool,
    body: str,
    count: int,
    notify: Callable[[str, bool, str], object],
) -> None:
    item = state.setdefault(key, {"count": 0, "alerted": False})
    item["count"] = item["count"] + 1 if bad else 0
    if item["count"] >= count and not item["alerted"]:
        notify(key, False, body)
        item["alerted"] = True
    elif item["alerted"] and recovered:
        notify(key, True, body)
        item["alerted"] = False


def notify(key: str, recovered: bool, body: str) -> None:
    request = urllib.request.Request(
        f"http://127.0.0.1:8082/{os.environ['NTFY_TOPIC']}",
        data=body.encode(),
        headers={
            "Authorization": f"Bearer {os.environ['NTFY_TOKEN']}",
            "Title": f"homeserver {key}: {'recovered' if recovered else 'warning'}",
            "Priority": "default" if recovered else "high",
            "Tags": "white_check_mark" if recovered else "warning",
        },
    )
    with urllib.request.urlopen(request, timeout=15) as response:
        response.read()


def main() -> None:
    now = time.time()
    state: dict[str, Any] = json.loads(STATE.read_text()) if STATE.exists() else {"first_seen": now}
    errors: list[str] = []
    checks: list[Callable[[], Check]] = [
        temperature,
        ssd,
        zfs,
        lambda: backup_age(now, state["first_seen"]),
    ]
    checks.extend(
        lambda name=name, limit=limit: job_age(name, limit, now, state["first_seen"])
        for name, limit in [
            ("restore-drill", 960),
            ("zfs-scrub", 960),
            ("container-auto-update", 36),
        ]
    )
    for check in checks:
        try:
            transition(state, *check(), notify)
        except Exception as error:
            errors.append(str(error))
    try:
        syncthing(state, now)
    except Exception as error:
        errors.append(str(error))
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state))
    tmp.replace(STATE)
    if errors:
        raise RuntimeError("; ".join(errors))


if __name__ == "__main__":
    main()
