"""The public runner must account for exactly the selected tests."""
import json
from pathlib import Path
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
