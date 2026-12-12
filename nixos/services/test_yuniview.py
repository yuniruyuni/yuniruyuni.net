import runpy
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).parent
fleet = runpy.run_path(str(HERE / "yuniview-fleet.py"))
job = runpy.run_path(str(HERE / "yuniview-job.py"))


class Monitoring(unittest.TestCase):
    def test_inventory(self):
        targets = fleet["targets"]
        self.assertEqual(
            targets({"server": True, "scheduled": ["cleanup"]}),
            {("credentials", "blue"), ("credentials", "green"), ("jobs", "cleanup")},
        )
        self.assertEqual(
            targets({"server": True, "singleton": True, "scheduled": []}),
            {("credentials", "blue")},
        )
        self.assertEqual(
            targets({"server": False, "scheduled": ["summarize"]}),
            {("jobs", "summarize")},
        )
        with self.assertRaises(ValueError):
            targets({"server": False, "scheduled": ["../other"]})
        # Never interpret partial metadata as removal.
        with self.assertRaises(KeyError):
            targets({"server": True})

    def test_agent_binding(self):
        files = fleet["unit_files"](
            Path("/home/app"), "demo", "credentials", "blue", "account"
        )
        text = "".join(files.values())
        self.assertIn("BindsTo=demo-blue.service", text)
        self.assertIn("start-agent demo blue account", text)
        self.assertNotIn("green", text)
        files = fleet["unit_files"](Path("/home/app"), "demo", "jobs", "cleanup", "")
        self.assertIn("ExecStopPost=-", next(iter(files.values())))

    def test_snapshot(self):
        output = """InvocationID=abc
Result=success
ExecMainStatus=0
ExecMainCode=1
ExecMainExitTimestamp=Sat 2026-12-12 12:07:37.983187 UTC
ExecMainStartTimestampMonotonic=1000000
ExecMainExitTimestampMonotonic=2500000
MemoryPeak=37756928
"""
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch("subprocess.check_output", return_value=output),
        ):
            folder = Path(tmp)
            job["capture"](folder, "demo.service")
            f = folder / "abc.json"
            self.assertTrue(f.exists())
            f.unlink()
            (folder / "sent").write_text("abc")
            job["capture"](folder, "demo.service")
            self.assertFalse(f.exists())

    def test_failed_run_preserves_last_success(self):
        row = {
            "ExecMainStartTimestampMonotonic": "1000000",
            "ExecMainExitTimestampMonotonic": "2500000",
            "at": "2026-12-12T01:30:01+00:00",
            "ExecMainStatus": "2",
            "Result": "exit-code",
            "MemoryPeak": "[not set]",
        }
        payload = job["measurements"](row, 1234)
        points = {
            m["name"]: m["gauge"]["dataPoints"][0]["asDouble"]
            for m in payload["resourceMetrics"][0]["scopeMetrics"][0]["metrics"]
        }
        self.assertEqual(points["job.duration"], 1.5)
        self.assertEqual(points["job.success"], 0)
        self.assertEqual(points["job.last_success"], 1234)
        self.assertEqual(points["job.exit_status"], 2)
        self.assertNotIn("job.memory_peak", points)


if __name__ == "__main__":
    unittest.main()
