import importlib.util
import json
import tempfile
import unittest
from importlib.machinery import ModuleSpec
from pathlib import Path
from typing import Any, cast
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "health", Path(__file__).with_name("hardware-health.py")
)
health = importlib.util.module_from_spec(cast(ModuleSpec, spec))
spec.loader.exec_module(health)


class HealthTest(unittest.TestCase):
    def test_transitions(self):
        state: dict[str, Any] = {}
        calls: list[tuple[Any, ...]] = []

        def record(*a: Any) -> None:
            calls.append(a)

        for bad, recovered in [
            (True, False),
            (True, False),
            (True, False),
            (False, False),
            (False, True),
        ]:
            health.transition(state, "temp", bad, recovered, "test", 2, record)
        self.assertEqual([c[1] for c in calls], [False, True])

    def test_delivery_retry(self):
        state: dict[str, Any] = {}

        def fail(*a: object) -> None:
            raise RuntimeError()

        def deliver(*a: object) -> None:
            pass

        with self.assertRaises(RuntimeError):
            health.transition(
                state,
                "zfs",
                True,
                False,
                "test",
                1,
                fail,
            )
        self.assertFalse(state["zfs"]["alerted"])
        health.transition(state, "zfs", True, False, "test", 1, deliver)
        self.assertTrue(state["zfs"]["alerted"])

    def test_checks_continue_after_sensor_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / "state.json"
            with (
                patch.object(health, "STATE", state),
                patch.object(health, "temperature", side_effect=RuntimeError("sensor")),
                patch.object(health, "ssd", return_value=("ssd", False, True, "ok", 1)),
                patch.object(health, "zfs", return_value=("zfs", True, False, "bad", 1)),
                patch.object(
                    health, "backup_age", return_value=("backup", True, False, "stale", 1)
                ),
                patch.object(health, "syncthing"),
                patch.object(health, "notify") as notify,
            ):
                with self.assertRaises(RuntimeError):
                    health.main()
                self.assertEqual(notify.call_count, 2)
                self.assertTrue(json.loads(state.read_text())["backup"]["alerted"])

    def test_sync_progress_and_offline_grace(self):
        state: dict[str, Any] = {}

        def check(t: float, pending: list[int], active: bool = True) -> Any:
            return health.sync_observation(state, "folder", t, pending, active)

        self.assertFalse(check(0, [100, 2])[1])
        self.assertTrue(check(21600, [100, 2])[1])
        self.assertFalse(check(21601, [50, 2])[1])
        self.assertTrue(check(43201, [50, 2])[1])
        self.assertFalse(check(43202, [50, 2], False)[1])
        self.assertFalse(check(90000, [50, 2])[1])
        self.assertFalse(check(90001, [0, 0])[1])

    def test_sync_errors_and_job_grace(self):
        state: dict[str, Any] = {}
        self.assertFalse(health.sync_observation(state, "folder", 0, [100, 2], True, True)[1])
        self.assertTrue(health.sync_observation(state, "folder", 1800, [0, 0], True, True)[1])
        self.assertFalse(health.job_age("test-missing", 36, 35 * 3600, 0)[1])
        self.assertTrue(health.job_age("test-missing", 36, 36 * 3600, 0)[1])

    def test_nvme_warning(self):
        data = {
            "smart_status": {"passed": True},
            "nvme_smart_health_information_log": {
                "critical_warning": 0,
                "media_errors": 1,
                "percentage_used": 5,
                "temperature": 40,
            },
        }
        with patch.object(health, "run", return_value=(0, json.dumps(data), "")):
            self.assertTrue(health.ssd()[1])


if __name__ == "__main__":
    unittest.main()
