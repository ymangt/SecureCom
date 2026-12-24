"""Offline driver checks. No backend, simulator or existing enrollment store."""
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, call, patch

spec = importlib.util.spec_from_file_location("driver", Path(__file__).with_name("release-regression.py"))
driver = importlib.util.module_from_spec(spec)
spec.loader.exec_module(driver)


def accepted(number=1, scenario="A", variant="standard"):
    return dict(test=number, run=f"{number:032x}", revision=1, revisionDigest="d"*64,
                readerVersion=3, scenario=scenario, variant=variant, image="a"*64,
                security={"status": "pass"}, performance={"status": "pass"})


def report(rows):
    return subprocess.CompletedProcess([], 0, json.dumps({"trials": rows}))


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

    def test_expanded_preserves_the_release_block_and_existing_forty_call_plan(self):
        def plan(*args):
            cases = []
            rows = []

            def fake_trial(folder, scenario, variant, index, repeat, retries, *, show_windows, expanded):
                cases.append((scenario, variant))
                self.assertTrue(show_windows)
                self.assertEqual(expanded, "--expanded" in args)
                rows.append(accepted(len(cases), scenario, variant))
                return rows[-1]

            with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, \
                    patch.object(sys, "argv", ["driver", *args]), \
                    patch.object(driver.tempfile, "mkdtemp", return_value=directory), \
                    patch.object(driver, "execute_trial", side_effect=fake_trial), \
                    patch.object(driver, "results") as results, patch.object(driver.os, "umask"), patch("builtins.print"):
                results.side_effect = lambda ids, **_: report(rows)
                driver.main()
                self.assertEqual(results.call_args.kwargs["expanded"], "--expanded" in args)
                return cases

        block = [("B", "instrumented"), ("A", "standard"), ("B", "standard"), ("A", "instrumented")]
        release = plan("--variant", "both", "--scenario", "both", "--repeat", "10", "--seed", "42")
        self.assertEqual(release[:4], block)
        self.assertEqual(len(release), 40)
        for idx in range(0, 40, 4):
            self.assertCountEqual(release[idx:idx+4], block)
        self.assertEqual(plan("--expanded"), [(s, "instrumented") for s in "CDEF"] + block)
        self.assertEqual(plan(), [("B", "standard"), ("A", "standard")])

    def test_resume_pins_reader_plan_and_current_evidence_before_any_new_trial(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, \
                patch.object(sys, "argv", ["driver", "--scenario", "A"]), \
                patch.object(driver.tempfile, "mkdtemp", return_value=directory), \
                patch.object(driver, "execute_trial", return_value=accepted()) as execute, \
                patch.object(driver, "results", return_value=report([accepted()])) as results, \
                patch.object(driver.os, "umask"), patch("builtins.print"):
            driver.main()
            sys.argv += ["--resume", directory]
            driver.main()
            for key, value in dict(run="f"*32, test=2, image="b"*64, revision=2, revisionDigest="c"*64,
                                   scenario="B", variant="instrumented", readerVersion=2,
                                   security={"status": "fail"}, performance={"status": "inconclusive"}).items():
                results.return_value = report([{**accepted(), key: value}])
                with self.subTest(key=key), self.assertRaises(RuntimeError):
                    driver.main()
            results.return_value = report([accepted(), accepted()])
            with self.assertRaises(RuntimeError):
                driver.main()
            results.side_effect = [report([accepted()]), report([{**accepted(), "revision": 2}])]
            with self.assertRaises(RuntimeError):
                driver.main()
            spec = Path(directory) / "plan.json"
            original = json.loads(spec.read_text())
            for key in ["readerVersion", "planVersion"]:
                self.assertIn(key, original)
                for change in [{key: 0}, {}]:
                    params = original.copy()
                    del params[key]
                    spec.write_text(json.dumps({**params, **change}))
                    with self.assertRaisesRegex(ValueError, "Batch parameters"):
                        driver.main()
            execute.assert_called_once()

    def test_ordinary_and_expanded_driver_select_v3(self):
        for expanded in [False, True]:
            with patch.object(driver.sp, "run") as run:
                driver.results(["fixture"], expanded=expanded)
                command = run.call_args.args[0]
                self.assertIn("--v3", command)
                self.assertEqual("--expanded" in command, expanded)

    def test_expanded_cannot_be_truncated_or_repeated(self):
        for option in (["--variant", "standard"], ["--scenario", "B"], ["--repeat", "10"]):
            with patch.object(sys, "argv", ["driver", "--expanded", *option]), patch("sys.stderr"), \
                    self.assertRaises(SystemExit) as error:
                driver.main()
            self.assertEqual(error.exception.code, 2)

    def test_fresh_boot_targets_only_the_selected_idle_pair(self):
        a, b, other = (str(driver.UUID(int=i)).upper() for i in (1, 2, 3))
        pairs = [dict(id="iphone17", john=a, mark=b)]
        inventory = {"devices": {"iOS": [dict(udid=a, state="Booted"), dict(udid=b, state="Shutdown"),
                                          dict(udid=other, state="Booted")]}}
        with patch.object(driver, "simctl") as simctl:
            simctl.return_value = json.dumps(inventory)
            idle = {"ready": False, "runs": []}
            driver.fresh_pair([a, b], pairs, idle)
            simctl.assert_has_calls([call("list", "devices", "available", "--json"), call("shutdown", a)])
            self.assertEqual(simctl.call_count, 2)
            simctl.reset_mock()
            for ids, state in [([a, other], idle), ([b, a], idle), ([a, b], {**idle, "ready": True}),
                               ([a, b], {**idle, "runs": [{"stop": None}]})]:
                with self.assertRaises(RuntimeError):
                    driver.fresh_pair(ids, pairs, state)
            simctl.assert_not_called()
            inventory["devices"]["iOS"][1]["state"] = "Booting"
            simctl.return_value = json.dumps(inventory)
            with self.assertRaises(RuntimeError):
                driver.fresh_pair([a, b], pairs, idle)
            simctl.assert_called_once_with("list", "devices", "available", "--json")

    def test_fresh_boot_cannot_restart_a_release_run_or_resume(self):
        for option in (["--repeat", "10", "--variant", "both"], ["--expanded", "--resume", str(self.root)]):
            with patch.object(sys, "argv", ["driver", "--fresh", *option]), patch("sys.stderr"), \
                    patch.object(driver, "prepare_fresh_pair") as prepare, self.assertRaises(SystemExit) as error:
                driver.main()
            self.assertEqual(error.exception.code, 2)
            prepare.assert_not_called()

    def test_short_transition_interval_is_opt_in_and_only_follows_approval_or_join(self):
        trial = object.__new__(driver.Trial)
        trial.request = lambda body: body
        trial.run_id, trial.after = "test", {"A": 0}
        for trial.expanded in (False, True):
            for control in ("approve", "join", "hangup", "switcher"):
                for operation in ("read", "reserve", "release"):
                    body = trial.observe("A", operation, control, 2)
                    expected = trial.expanded and operation == "release" and control in ("approve", "join")
                    self.assertEqual(body.get("transition", False), expected)

    def test_decline_and_both_recovery_directions(self):
        for scenario, caller, peer in [("B", "B", "A"), ("D", "A", "B"), ("E", "A", "B"), ("F", "B", "A")]:
            trial = object.__new__(driver.Trial)
            trial.scenario, trial.path, trial.after = scenario, self.root / scenario, {}
            trial.path.mkdir()
            events = Mock()
            for method in ("observe", "dismiss", "wait", "advance", "both", "marker", "running"):
                setattr(trial, method, getattr(events, method))
            events.running.return_value = False
            with self.subTest(scenario=scenario), patch.object(driver.time, "sleep"):
                trial.drive_call()
                if scenario == "E":
                    self.assertEqual(events.mock_calls, [call.advance("A", "Start call with Mark"),
                                                        call.advance("A", "Approve"), call.advance("B", "Decline")])
                    continue
                events.dismiss.assert_called_once_with(caller)
                self.assertIn(call.wait(peer, "Mic off · Waiting for peer audio", 7), events.mock_calls)
                hangup = events.mock_calls.index(call.advance(peer, "Hang Up"))
                reopen = events.mock_calls.index(call.marker("reopened", 35))
                self.assertEqual(hangup < reopen, scenario == "F")
                self.assertEqual(call.advance(caller, "Join Audio") in events.mock_calls, scenario != "F")
                self.assertEqual(events.both.call_count, 1 if scenario == "F" else 2)

    def test_window_choice_is_explicit_and_cannot_change_on_resume(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
            batch = Path(directory)
            for extra in ([], ["--no-windows"]):
                with self.subTest(extra=extra), patch.object(sys, "argv", ["driver", *extra]), \
                        patch.object(driver.tempfile, "mkdtemp", return_value=directory), \
                        patch.object(driver, "execute_trial", side_effect=TimeoutError) as trial, \
                        patch("builtins.print"), patch.object(driver.os, "umask"):
                    with self.assertRaises(TimeoutError):
                        driver.main()
                    self.assertEqual(trial.call_args.kwargs["show_windows"], not extra)
                    options = json.loads((batch / "plan.json").read_text())
                    self.assertEqual(options.get("windows", True), not extra)
                    sys.argv = ["driver", "--resume", directory] + ([] if extra else ["--no-windows"])
                    with self.assertRaisesRegex(ValueError, "parameters changed"):
                        driver.main()
                    trial.assert_called_once()

    def drive_hangup(self, read):
        # Replay a single launch with virtual time and the real wait/advance loop.
        trial = object.__new__(driver.Trial)
        trial.after = {"A": 0}
        self.taps = []
        self.claims = []
        self.elapsed = 0

        def tick(seconds):
            self.elapsed += seconds

        def observe(phone, operation="read", control="", version=0):
            if operation != "read":
                self.claims.append((operation, version))
                return {"version": version}
            if not self.taps:
                return self.live(1)
            return read(self.elapsed, len(self.taps))

        trial.observe = observe
        trial.event = lambda *_: None
        trial.axe = lambda *args: self.taps.append(args[args.index("--tap-style") + 1])
        with patch.object(driver.time, "monotonic", lambda: self.elapsed), patch.object(driver.time, "sleep", tick):
            trial.advance("A", "Hang Up")

    @staticmethod
    def live(version):
        return dict(states=["active", "live"], controls=["hangup"], version=version)

    def test_hangup_survives_two_observer_timeouts_without_retapping(self):
        # Two 4.2 s reads plus backoff can exceed nine seconds.
        ready = dict(states=["ended", "ready"], controls=["start"], version=2)
        self.drive_hangup(lambda elapsed, _: {} if elapsed < 10 else ready)
        self.assertEqual(self.taps, ["physical"])
        self.assertEqual(self.claims, [("reserve", 1), ("release", 1)])

    def test_retry_requires_two_distinct_unchanged_observations(self):
        def read(elapsed, taps):
            if taps == 1:
                return self.live(2 if elapsed < 1 else 3)
            return dict(states=["ready"], controls=["start"], version=4)

        self.drive_hangup(read)
        self.assertEqual(self.taps, ["physical", "physical"])
        self.assertEqual(self.claims[-2:], [("reserve", 3), ("release", 3)])

    def test_missing_or_repeated_read_never_confirms_a_tap(self):
        for hit in ({}, self.live(2)):
            with self.subTest(hit=hit), self.assertRaisesRegex(RuntimeError, "Cannot verify"):
                self.drive_hangup(lambda *_: hit)
            self.assertEqual(len(self.taps), 1)
            self.assertLess(self.elapsed, 20)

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
            accept.assert_called_once_with("fake", self.root, expanded=False)


if __name__ == "__main__":
    unittest.main()
