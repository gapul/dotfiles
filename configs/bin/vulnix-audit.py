import fcntl
import json
import os
import subprocess
import tempfile
from pathlib import Path
from typing import Any, cast

# (pname, version, CVE)
type Finding = tuple[str, str, str]


def findings(report: object) -> set[Finding]:
    if not isinstance(report, list):
        raise ValueError("vulnix report must be a list")
    result: set[Finding] = set()
    for item in cast(list[dict[str, Any]], report):
        for cve in item["affected_by"]:
            result.add((item["pname"], item["version"], cve))
    return result


def main() -> None:
    os.umask(0o077)
    state = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state")) / "vulnix-audit"
    state.mkdir(parents=True, exist_ok=True)
    lock = (state / "run.lock").open("w")
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    latest = state / "latest.json"
    previous: set[Finding] = findings(json.loads(latest.read_text())) if latest.exists() else set()
    command = ["vulnix", "--closure", "--system", "--json"]
    profile = (
        Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state"))
        / "nix/profiles/profile"
    )
    if profile.exists():
        command.extend(["--profile", str(profile)])
    with tempfile.TemporaryFile(mode="w+") as output, (state / "last-run.log").open("w") as log:
        run = subprocess.run(command, stdout=output, stderr=log, check=False)
        output.seek(0)
        # Exit 2 means either advisories or a runtime error: validate JSON too.
        if run.returncode not in (0, 2):
            raise RuntimeError(
                f"vulnix failed with exit {run.returncode}; see {state / 'last-run.log'}"
            )
        report = json.load(output)
        current = findings(report)
    new = current - previous
    temporary = state / "latest.json.tmp"
    temporary.write_text(json.dumps(report, indent=2) + "\n")
    temporary.replace(latest)
    notified_file = state / "notified.json"
    notified: set[Finding] = (
        set(map(tuple, json.loads(notified_file.read_text()))) if notified_file.exists() else set()
    )
    pending: set[Finding] = current - notified
    print(
        f"vulnix: {len(new)} new package/version/CVE matches; {len(current)} total. Report: {latest}"
    )
    if pending:
        try:
            notice = subprocess.run(
                [
                    "notify-send",
                    "vulnix",
                    f"{len(pending)} unreviewed vulnerability matches. Review {latest}; matches need verification.",
                ],
                check=False,
                timeout=15,
            )
            if notice.returncode == 0:
                notified = current
                pending = set()
        except (OSError, subprocess.TimeoutExpired):
            pass
    else:
        notified = current
    notified_file.write_text(json.dumps(sorted(notified)) + "\n")
    summary = {
        "new_findings": sorted(new),
        "pending_notifications": sorted(pending),
        "total_findings": len(current),
    }
    (state / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")


if __name__ == "__main__":
    main()
