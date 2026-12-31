"""Exercise the release driver and public SecureMedia references without an SDK archive."""
from pathlib import Path
import runpy
import sys
import unittest

import test_apple_checks
import test_audio_build_cache
import test_protected_rules
import test_release_regression

app = runpy.run_path(str(Path(__file__).with_name("protected-app.py")))


class PackageReferenceTests(unittest.TestCase):
    digest = "abcd" * 16
    checksum = "a" * 64
    archive = f"{checksum}  SecureMedia-v0.5-{digest[:12]}.zip\n"
    current = f"**Current SecureMedia distribution** `{digest[:12]}`\n"

    def test_actual_package_references_and_sources(self):
        app["CHECK"]["inputs"]()
        app["application_boundary"](app["ROOT"] / "SecureCom")
        app["archive_digest"]()

    def test_historical_results_can_keep_their_original_digest(self):
        guide = self.current + "Earlier runs used `0123456789ab`."
        self.assertEqual(app["references"](self.digest, self.archive, guide), self.checksum)

    def test_missing_duplicate_or_stale_current_reference(self):
        for guide in ("", self.current * 2, self.current.replace("abcd", "dcba") + self.digest[:12]):
            with self.subTest(guide=guide), self.assertRaisesRegex(SystemExit, "guide"):
                app["references"](self.digest, self.archive, guide)

    def test_archive_filename_checksum_and_manifest_format(self):
        for archive in (self.archive * 2, self.archive[1:], self.archive.replace("abcd", "dcba"),
                        self.archive.replace("v0.5", "v0.4")):
            with self.subTest(archive=archive), self.assertRaisesRegex(SystemExit, "archive"):
                app["references"](self.digest, archive, self.current)
        with self.assertRaisesRegex(SystemExit, "manifest"):
            app["references"](self.digest[:12], self.archive, self.current)


def run(group, count):
    suite = unittest.defaultTestLoader.loadTestsFromModule(group)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    if not result.wasSuccessful() or result.skipped or result.expectedFailures or result.testsRun != count:
        raise SystemExit(f"Expected all {count} tests in {group.__file__} to run and pass")


if __name__ == "__main__":
    run(test_apple_checks, 4)
    run(test_audio_build_cache, 8)
    run(test_protected_rules, 13)
    run(test_release_regression, 16)
    run(sys.modules[__name__], 4)
