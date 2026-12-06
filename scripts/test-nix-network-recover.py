#!/usr/bin/env python3
"""Exercise socket selection without opening or closing real connections."""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("nix-network-recover.sh")


class RecoveryTests(unittest.TestCase):
    def run_recovery(
        self,
        addresses: list[str],
        sockets: str,
        *,
        dry: bool = False,
        recheck: list[str] | None = None,
        invalid_json: bool = False,
        recheck_failure: str = "",
        uplink: bool = True,
    ) -> tuple[subprocess.CompletedProcess[str], list[str]]:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "bin"
            binary.mkdir()
            (root / "addresses").write_text(
                json.dumps([{"addr_info": [{"local": a} for a in addresses]}])
            )
            (root / "recheck").write_text(
                json.dumps([{"addr_info": [{"local": a} for a in (recheck or addresses)]}])
            )
            (root / "sockets").write_text(sockets)
            ip = binary / "ip"
            ip.write_text(
                f"#!{sys.executable}\n"
                "import os,sys\nfrom pathlib import Path\n"
                "if 'route' in sys.argv:\n"
                " print('[]' if os.environ['NO_UPLINK']=='1' else '[{\"dev\":\"wlp0s20f3\",\"flags\":[]}]'); raise SystemExit(0)\n"
                "r=Path(os.environ['FIXTURE'])\n"
                "seen=(r/'seen').exists(); (r/'seen').touch()\n"
                "if seen and os.environ['RECHECK_FAILURE']=='command': raise SystemExit(1)\n"
                "print('bad json' if os.environ['INVALID_JSON']=='1' or (seen and os.environ['RECHECK_FAILURE']=='json') else "
                "(r/('recheck' if seen else 'addresses')).read_text())\n"
            )
            ss = binary / "ss"
            ss.write_text(
                "#!/bin/sh\n"
                'if [ "$1" = -K ]; then printf "%s\\n" "$*" >> "$FIXTURE/closed"; '
                'else cat "$FIXTURE/sockets"; fi\n'
            )
            ip.chmod(0o755)
            ss.chmod(0o755)
            result = subprocess.run(
                ["bash", str(SCRIPT), *(["--dry-run"] if dry else [])],
                env={
                    **os.environ,
                    "PATH": f"{binary}:{os.environ['PATH']}",
                    "FIXTURE": str(root),
                    "INVALID_JSON": str(int(invalid_json)),
                    "RECHECK_FAILURE": recheck_failure,
                    "NO_UPLINK": str(int(not uplink)),
                },
                text=True,
                capture_output=True,
            )
            closed = (
                (root / "closed").read_text().splitlines() if (root / "closed").exists() else []
            )
            return result, closed

    def test_only_removed_nix_sources_are_closed(self):
        sockets = "\n".join(
            [
                '0 0 192.0.2.1:1001 203.0.113.1:443 users:(("nix-daemon",pid=12,fd=1))',
                '0 0 [2001:db8::1]:1002 [2001:db8::9]:443 users:(("nix-daemon",pid=12,fd=2))',
                '0 0 [::ffff:192.0.2.1]:1003 [::ffff:203.0.113.1]:443 users:(("nix-daemon",pid=12,fd=3))',
                '0 0 192.0.2.2:1004 203.0.113.1:443 users:(("nix-daemon",pid=13,fd=1))',
                '0 0 [2001:db8::2]:1005 [2001:db8::9]:443 users:(("nix-daemon",pid=13,fd=2))',
                '0 0 192.0.2.3:1006 203.0.113.1:443 users:(("firefox",pid=14,fd=1))',
            ]
        )
        result, closed = self.run_recovery(["192.0.2.1", "2001:db8::1"], sockets)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            closed,
            [
                "-K src 192.0.2.2:1004 dst 203.0.113.1:443",
                "-K src [2001:db8::2]:1005 dst [2001:db8::9]:443",
            ],
        )

    def test_address_added_during_scan_is_preserved(self):
        socket = '0 0 192.0.2.2:1001 203.0.113.1:443 users:(("nix-daemon",pid=12,fd=1))'
        result, closed = self.run_recovery(
            ["192.0.2.1"], socket, recheck=["192.0.2.1", "192.0.2.2"]
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(closed, [])

    def test_dry_run_does_not_close(self):
        socket = '0 0 192.0.2.2:1001 203.0.113.1:443 users:(("nix-daemon",pid=12,fd=1))'
        result, closed = self.run_recovery(["192.0.2.1"], socket, dry=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Reconnect Nix", result.stdout)
        self.assertEqual(closed, [])

    def test_invalid_address_data_fails_without_closing(self):
        result, closed = self.run_recovery([], "", invalid_json=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(closed, [])

    def test_no_connections(self):
        result, closed = self.run_recovery(["127.0.0.1"], "")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(closed, [])

    def test_recheck_failures_do_not_close(self):
        socket = '0 0 192.0.2.2:1001 203.0.113.1:443 users:(("nix-daemon",pid=12,fd=1))'
        for failure in ["json", "command"]:
            with self.subTest(failure=failure):
                result, closed = self.run_recovery(["192.0.2.1"], socket, recheck_failure=failure)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(closed, [])

    def test_handover_without_uplink_preserves_retry_budget(self):
        socket = '0 0 192.0.2.2:1001 203.0.113.1:443 users:(("nix-daemon",pid=12,fd=1))'
        result, closed = self.run_recovery(["192.0.2.1"], socket, uplink=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(closed, [])


if __name__ == "__main__":
    unittest.main()
