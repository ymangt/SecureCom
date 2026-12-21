"""Offline driver checks. No backend, simulator or existing enrollment store."""
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("driver", Path(__file__).with_name("release-regression.py"))
driver = importlib.util.module_from_spec(spec)
spec.loader.exec_module(driver)


class ReleaseDriverTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.private = self.root / "Backend/private"
        self.files = []
        for profile in (self.private, self.private / "profiles/iphone17"):
            directory = profile / "approval-v2"
            directory.mkdir(parents=True)
            for name in ("state.json", "setup-codes.json"):
                path = directory / name
                path.write_text('{"fixture":1}')
                self.files.append(path)
        project = patch.object(driver, "ROOT", self.root)
        project.start()
        self.addCleanup(project.stop)

    def test_enrollment_changes_and_missing_files(self):
        original = driver.enrollment_snapshot(self.private)
        self.assertEqual(driver.enrollment_result(original, driver.enrollment_snapshot(self.private)), "pass")
        for path in self.files:
            path.write_text('{"fixture":2}')
            self.assertEqual(driver.enrollment_result(original, driver.enrollment_snapshot(self.private)), "fail")
            path.write_text('{"fixture":1}')
        self.files[-1].unlink()
        self.assertEqual(driver.enrollment_result(original, driver.enrollment_snapshot(self.private)), "inconclusive")
        with patch.object(driver, "Trial") as trial, self.assertRaisesRegex(RuntimeError, "both simulator"):
            driver.execute_trial(self.root, "A", "standard", 0, 1, 3)
        trial.assert_not_called()

    def test_failed_measurement_preserved_and_cannot_be_replaced(self):
        path = self.root / "A-standard-0"
        path.mkdir()
        (path / "call-attempted").touch()
        evidence = json.dumps({"trials": [{"security": {"status": "fail"}, "cpu7Ms": 140}]})
        result = subprocess.CompletedProcess([], 1, evidence)
        with patch.object(driver, "results", return_value=result), patch("builtins.print"):
            with self.assertRaisesRegex(RuntimeError, "Release checks"):
                driver.accepted_trial("fake", path)
        self.assertEqual((path / "results.json").read_text(), evidence)
        with patch.object(driver, "Trial") as trial, self.assertRaisesRegex(RuntimeError, "Unaccepted"):
            driver.execute_trial(self.root, "A", "standard", 0, 1, 3)
        trial.assert_not_called()

    def test_no_retry_after_call_or_enrollment_change(self):
        for cause in ("call-attempted", "changed"):
            path = self.root / cause
            path.mkdir()
            (path / "ended").touch()
            if cause == "call-attempted":
                (path / cause).touch()

            def interrupted(_):
                if cause == "changed":
                    self.files[0].write_text("changed")
                raise TimeoutError("interrupted")

            with patch.object(driver, "Trial") as trial:
                trial.return_value.path = path
                trial.return_value.run.side_effect = interrupted
                with self.assertRaises(TimeoutError):
                    driver.execute_trial(self.root, "B", "standard", 0, 1, 3)
                trial.assert_called_once()
        self.assertTrue((path / "enrollment-blocked").exists())

    def test_setup_only_retry_still_works(self):
        with patch.object(driver, "Trial") as trial, patch.object(driver, "accepted_trial") as accept, \
                patch.object(driver.time, "sleep"), patch("builtins.print"):
            trial.return_value.path = self.root
            (self.root / "ended").touch()
            trial.return_value.session.poll.return_value = 0
            trial.return_value.run.side_effect = [TimeoutError(), "fake"]
            driver.execute_trial(self.root, "B", "instrumented", 0, 1, 1)
            self.assertEqual(trial.call_count, 2)
            accept.assert_called_once_with("fake", self.root)


if __name__ == "__main__":
    unittest.main()
