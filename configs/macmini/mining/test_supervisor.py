import pathlib
import subprocess
import tempfile
import unittest
from typing import Any
from unittest.mock import Mock, patch

# Load definitions without starting the daemon.
ns: dict[str, Any] = {}
exec(
    compile(
        pathlib.Path(__file__).with_name("supervisor.py").read_text().split("for sig in (")[0],
        "supervisor.py",
        "exec",
    ),
    ns,
)


class SupervisorTests(unittest.TestCase):
    def test_poolnode_is_opt_in_and_restart_is_throttled(self):
        with tempfile.TemporaryDirectory() as folder:
            process = Mock(pid=321)
            process.poll.return_value = None
            with (
                patch.dict(ns, STATE=pathlib.Path(folder), poolnode=None, next_poolstart=0),
                patch.object(subprocess, "Popen", return_value=process) as spawn,
            ):
                ns["ensure_poolnode"](100)
                spawn.assert_not_called()
                pool = pathlib.Path(folder) / "p2pool"
                pool.mkdir()
                (pool / "enabled").touch()
                ns["ensure_poolnode"](100)
                self.assertEqual(spawn.call_args.kwargs["env"]["UV_THREADPOOL_SIZE"], "1")
                ns["ensure_poolnode"](101)
                spawn.assert_called_once()
                process.poll.return_value = 1
                ns["ensure_poolnode"](110)
                spawn.assert_called_once()
                ns["ensure_poolnode"](131)
                self.assertEqual(spawn.call_count, 2)

    def test_poolnode_stop_waits_and_clears_handle(self):
        process = Mock()
        process.poll.return_value = None
        with patch.dict(ns, poolnode=process):
            ns["stop_poolnode"]()
            process.terminate.assert_called_once()
            process.wait.assert_called_once_with(timeout=10)
            self.assertIsNone(ns["poolnode"])

    def test_vpn_requires_positive_mullvad_confirmation(self):
        for code, body, expected in [
            (0, '{"mullvad_exit_ip":true}', True),
            (0, '{"mullvad_exit_ip":false}', False),
            (0, "{}", False),
            (1, '{"mullvad_exit_ip":true}', False),
            (0, "bad", False),
        ]:
            with patch.object(subprocess, "run", return_value=Mock(returncode=code, stdout=body)):
                self.assertEqual(ns["vpn_ok"](), expected)
        with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("curl", 12)):
            self.assertFalse(ns["vpn_ok"]())

    def test_miner_cpu_is_excluded_from_other_work(self):
        ns["miner"] = Mock(pid=123)
        with patch.object(
            subprocess, "run", return_value=Mock(stdout="123 299.9\n456 25.0\n789 75.0\n")
        ):
            self.assertEqual(ns["other_cpu"](), 100)

    def test_log_rotation_is_bounded_and_keeps_file_inode(self):
        with tempfile.TemporaryDirectory() as folder:
            ns["STATE"] = pathlib.Path(folder)
            path = ns["STATE"] / "xmrig.log"
            path.write_bytes(b"x" * (11 * 1024 * 1024))
            inode = path.stat().st_ino
            ns["maintain_logs"]()
            self.assertEqual(path.stat().st_ino, inode)
            self.assertEqual(path.stat().st_size, 0)
            self.assertEqual(path.with_suffix(".log.previous").stat().st_size, 256 * 1024)

    def test_pause_is_idempotent(self):
        ns["miner"] = Mock()
        ns["miner"].poll.return_value = None
        ns["paused"] = False
        ns["pause"]("test")
        ns["pause"]("test")
        self.assertTrue(ns["paused"])
        ns["miner"].send_signal.assert_called_once()


if __name__ == "__main__":
    unittest.main()
