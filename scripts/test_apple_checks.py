"""The public runner must account for exactly the selected tests."""
import json
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest

import apple_checks


def records(suite):
    module, tests = apple_checks.inventory(suite)
    return [f"Test Case '-[{module}.{key.replace('.', ' ')}]' {result} (0.001 seconds).\n"
            for key, result in tests.items()] + (records("ui") if suite == "app" else [])


class AppleSelectionTests(unittest.TestCase):
    def test_public_projects_only_stage_selected_originals(self):
        for app in (False, True):
            with self.subTest(app=app), TemporaryDirectory() as tmp:
                root = Path(tmp)
                apple_checks.stage_project(root, app)
                project = json.loads((root / "SecureCom.xcodeproj/project.xcproj").read_text())
                self.assertFalse(project["packages"])
                self.assertFalse((root / "Vendor").exists())
                self.assertFalse(any(f.get("path", "").startswith("Vendor/") for f in project["files"]))
                self.assertFalse(any(t.get("package-product-members") for t in project["targets"]))
                self.assertFalse(any(root.rglob("*.xcframework")))
                names = ({"SecureCom", "SecureComTests", "SecureComSmokeTests"} if app else
                         {"PeerTLSInteropTests", "FrameInteropTests"})
                self.assertEqual({target["name"] for target in project["targets"]}, names)
                for path in root.rglob("*.swift"):
                    source = apple_checks.ROOT / path.relative_to(root)
                    if path.name == "SecureComApp.swift":
                        source = apple_checks.ROOT / "scripts/peer-verification-host.swift"
                    if path.name == "PeerVerificationUITests.swift":
                        source = apple_checks.ROOT / "scripts/peer-verification-ui.swift"
                    self.assertEqual(path.read_bytes(), source.read_bytes())

    def test_full_selection(self):
        for suite in apple_checks.SUITES:
            with self.subTest(suite=suite):
                apple_checks.verify(suite, "".join(records(suite)))

    def test_missing_duplicate_unknown_failed_or_wrong_target(self):
        for suite in apple_checks.SUITES:
            lines = records(suite)
            first = next(line for line in lines if "passed " in line)
            for replacement in ("", first * 2, first.replace(" test", " testExtra"),
                                first.replace("passed", "failed"), first.replace("passed", "skipped"),
                                first.replace("-[", "-[Other")):
                with self.subTest(suite=suite, replacement=replacement), self.assertRaises(ValueError):
                    apple_checks.verify(suite, "".join(lines).replace(first, replacement))

    def test_default_does_not_run_fixture_cases_or_swap_their_names(self):
        lines = records("mac")
        skip = next(line for line in lines if "skipped " in line)
        other = next(line for line in lines if "passed " in line)
        altered = "".join(lines).replace(skip, skip.replace("skipped", "passed"))
        for log in (altered, altered.replace(other, other.replace("passed", "skipped"))):
            with self.assertRaises(ValueError):
                apple_checks.verify("mac", log)


class LocalAppleTests(unittest.TestCase):
    """Exercise the real launcher without downloading tools or booting devices."""

    def launch(self, *args, **settings):
        with TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            scripts = root / "scripts"
            scripts.mkdir()
            for name in ("test-local-apple.sh", "build-workers.sh"):
                shutil.copyfile(apple_checks.ROOT / "scripts" / name, scripts / name)
            # Provide only the committed snapshot and a private destination.
            (root / "git").write_text("""#!/bin/bash
case "$*" in
    'rev-parse --verify HEAD') echo abc123 ;;
    'status --porcelain --untracked-files=all') echo "$DIRTY"; exit "${STATUS:-0}" ;;
    'archive --format=tar abc123') tar -cf - scripts ;;
    *) exit 90 ;;
esac
""")
            (root / "mktemp").write_text('#!/bin/bash\nmkdir "$SNAPSHOT" && echo "$SNAPSHOT"\n')
            for tool in ("git", "mktemp"):
                (root / tool).chmod(0o700)
            (scripts / "install-node.sh").write_text('echo "step install"\n')
            (scripts / "node.sh").write_text('echo "step $1 $2"\n')
            (scripts / "test-public-apple.sh").write_text("""
[[ $PWD == "$SNAPSHOT" && -z $SC_TLS_ARCHIVES && $SC_BUILD_JOBS == "${EXPECT_JOBS:-3}" ]] || exit 91
echo "step $1"
if [[ $1 == "$FAIL" ]]; then exit 73; fi
""")
            env = dict(PATH=f"{root}:/usr/bin:/bin", SNAPSHOT=str(root / "snapshot"),
                       SC_TLS_ARCHIVES="outside", **settings)
            result = subprocess.run(["bash", "scripts/test-local-apple.sh", *args], cwd=root,
                                    env=env, capture_output=True, text=True)
            steps = [line[5:] for line in result.stdout.splitlines() if line.startswith("step ")]
            return result.returncode, steps

    def test_local_routes_and_order(self):
        native = ["install", "npm ci", "native"]
        full = ["mac", "app", "capacity"] + native
        self.assertEqual(self.launch(), (0, full))
        for suite, expected in (("all", full), ("mac-native", ["mac"] + native),
                                ("mac", ["mac"]), ("native", native), ("app", ["app", "capacity"])):
            with self.subTest(suite=suite):
                self.assertEqual(self.launch(suite, SC_BUILD_JOBS="2", EXPECT_JOBS="2"), (0, expected))

    def test_local_failure_stops_the_run(self):
        self.assertEqual(self.launch(FAIL="app"), (73, ["mac", "app"]))
        self.assertEqual(self.launch("mac-native", FAIL="mac"), (73, ["mac"]))

    def test_local_refuses_invalid_or_unverified_inputs(self):
        self.assertEqual(self.launch("other"), (2, []))
        self.assertEqual(self.launch("app", "mac"), (2, []))
        self.assertEqual(self.launch(SC_BUILD_JOBS="50"), (64, []))
        self.assertEqual(self.launch(DIRTY=" M app.swift"), (1, []))
        self.assertEqual(self.launch(STATUS="75"), (75, []))
