"""Product reuse tests using disposable text fixtures only."""
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import audio_build_cache as cache


class AudioBuildCacheTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.work = self.root / "build/AudioSetup.12345678"
        self.work.mkdir(mode=0o700, parents=True)
        self.tools = dict(xcode="tool", sdkBuild="sdk", arch="arm64", configuration="Debug")
        self.ident = "a"*64
        for change in (
            patch.object(cache, "ROOT", self.root), patch.object(cache, "CACHE", self.root/"build/products"),
            patch.object(cache, "tools", return_value=self.tools), patch.dict(os.environ, {}, clear=True)
        ):
            change.start()
            self.addCleanup(change.stop)

    def fresh(self):
        new = self.root / "build/AudioSetup.ABCDEFGH"
        new.mkdir(mode=0o700)
        return new

    def seed(self):
        with patch.object(cache, "key", return_value=self.ident):
            cache.main("prepare", self.work)
            ui = self.work / cache.PRODUCTS
            binary = ui / "Debug-iphonesimulator/SecureCom.app/SecureCom"
            binary.parent.mkdir(parents=True)
            binary.write_text("signed launcher")
            (ui / "SecureComPaired_arm64.xctestrun").write_text("ui tests")
            (self.work / "isolated").mkdir()
            (self.work / "isolated/marker").write_text("local setup")
            cache.main("save-ui", self.work)
            (ui / "SecureComChecks_arm64.xctestrun").write_text("unit tests")
            cache.main("publish", self.work)
        return cache.CACHE / self.ident

    def test_only_matching_pair_is_reused(self):
        entry = self.seed()
        self.assertEqual({f.name for f in entry.iterdir()}, {*cache.SCHEMES, "products.json"})
        new = self.fresh()
        with patch.object(cache, "key", return_value=self.ident):
            cache.main("prepare", new)
            self.assertFalse((new / "isolated").exists())
            self.assertEqual(len(list((new / cache.PRODUCTS).glob("*.xctestrun"))), 1)
            cache.main("activate", new)
            self.assertEqual(len(list((new / cache.PRODUCTS).glob("*.xctestrun"))), 2)

    def test_corrupt_product_is_rejected(self):
        entry = self.seed()
        (entry / cache.SCHEMES[0] / "SecureComPaired_arm64.xctestrun").write_text("different")
        with patch.object(cache, "key", return_value=self.ident), self.assertRaisesRegex(SystemExit, "changed stored"):
            cache.main("prepare", self.fresh())

    def test_reject_unexpected_or_missing_test_plan(self):
        entry = self.seed()
        for index, name in enumerate(cache.SCHEMES):
            product = entry / name
            extra = product / "Unrelated_arm64.xctestrun"
            extra.write_text("other")
            with self.assertRaisesRegex(SystemExit, "test plan"):
                cache.product_hash(product, index)
            extra.unlink()
            (product / "SecureComPaired_arm64.xctestrun").unlink()
            with self.assertRaisesRegex(SystemExit, "test plan"):
                cache.product_hash(product, index)

    def test_no_symlink_or_shared_cache(self):
        entry = self.seed()
        (entry / cache.SCHEMES[0] / "external").symlink_to(self.root)
        with patch.object(cache, "key", return_value=self.ident):
            with self.assertRaisesRegex(SystemExit, "file type"):
                cache.main("prepare", self.work)
            entry.chmod(0o755)
            with self.assertRaisesRegex(SystemExit, "private"):
                cache.main("prepare", self.work)

    def test_changed_product_or_mid_run_input(self):
        self.seed()
        new = self.fresh()
        with patch.object(cache, "key", return_value=self.ident):
            cache.main("prepare", new)
            host = new / "hosted-products/SecureComChecks_arm64.xctestrun"
            host.write_text("altered")
            with self.assertRaisesRegex(SystemExit, "changed test host"):
                cache.main("activate", new)
        with patch.object(cache, "key", return_value="b"*64), self.assertRaisesRegex(SystemExit, "inputs changed"):
            cache.main("activate", new)

    def test_affected_sources_and_toolchain_invalidate(self):
        root = cache.ROOT
        (root / "Vendor").mkdir()
        pins = root / "Vendor/ProtectedMedia.json"
        pins.write_text(json.dumps(dict(recipes=["scripts/native.sh"])))
        def make_inputs(root, paths):
            for filename in paths:
                target = root / filename
                if not target.exists():
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_text("initial")
            return original(root, paths)
        original = cache.inventory
        with patch.object(cache, "inventory", side_effect=make_inputs):
            old = cache.key(root, self.tools)
        for field in self.tools:
            self.assertNotEqual(old, cache.key(root, dict(self.tools, **{field:"changed"})))
        for filename in ("SecureCom", "SecureMedia", "SecureComTests", "scripts/native.sh",
                         "Vendor/ProtectedApp/archive.sha256", "SecureCom.xcodeproj/project.xcproj"):
            p = root / filename
            p.write_text("changed")
            self.assertNotEqual(old, cache.key(root, self.tools))
            p.write_text("initial")
        pins.write_text(json.dumps(dict(recipes=["scripts/native.sh"], revision="changed")))
        self.assertNotEqual(old, cache.key(root, self.tools))

    def test_fresh_on_different_key_and_no_ci(self):
        self.seed()
        new = self.fresh()
        with patch.object(cache, "key", return_value="b"*64):
            cache.main("prepare", new)
            self.assertFalse((new / "reused.json").exists())
        with patch.dict(os.environ, CI="true"), self.assertRaisesRegex(SystemExit, "local"):
            cache.main("prepare", new)

    def test_worker_selection_is_bounded(self):
        for requested in ("", "2", "3", "4", "0", "1", "5", "-1", "2 -n", "auto"):
            result = subprocess.run(["/bin/bash", "-c", "set -eu; source scripts/build-workers.sh"],
                                    env={"SC_BUILD_JOBS":requested}, capture_output=True)
            self.assertEqual(result.returncode, 0 if requested in ("", "2", "3", "4") else 64)
