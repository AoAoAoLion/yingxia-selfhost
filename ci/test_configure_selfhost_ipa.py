import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
import zipfile


SCRIPT = Path(__file__).resolve().parents[1] / "Scripts/configure-selfhost-ipa.py"
CONFIG = {"SYNC_SERVER": "https://sync.example.test/yx-sync", "SYNC_TOKEN": "test-only-bearer"}


class ConfigureIPATests(unittest.TestCase):
    def invoke(self, *args, **config):
        env = {k: v for k, v in os.environ.items() if k not in CONFIG}
        result = subprocess.run([sys.executable, SCRIPT, *map(str, args)], env={**env, **config},
                                capture_output=True, text=True)
        for value in config.values():
            self.assertNotIn(value, result.stdout + result.stderr)
        return result

    def test_check_config_fails_closed(self):
        for config in ({}, {"SYNC_SERVER": CONFIG["SYNC_SERVER"]},
                       {**CONFIG, "SYNC_SERVER": "https://sync.invalid/yx-sync"},
                       {**CONFIG, "SYNC_TOKEN": "unsigned-artifact-placeholder"},
                       {**CONFIG, "SYNC_SERVER": "https://user:pass@example.test/yx-sync"}):
            with self.subTest(config=config):
                self.assertNotEqual(self.invoke("--check-config", **config).returncode, 0)
        self.assertEqual(self.invoke("--check-config", **CONFIG).returncode, 0)

    def fixture(self, root, identity, extension, fmt=plistlib.FMT_BINARY):
        app = root / "Payload" / "Yingxia.app"
        ext = app / "PlugIns" / "Yingxia.appex" / "Info.plist"
        ext.parent.mkdir(parents=True)
        ext.write_bytes(plistlib.dumps({"CFBundleIdentifier": extension}, fmt=fmt))
        (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": identity,
            "CFBundleShortVersionString": "1.8.51", "CFBundleVersion": "90"}, fmt=fmt))
        for name in ("JavaHost/host.jar", "lib/lib/modules", "Frameworks/NodeMobile.framework/NodeMobile",
                     "Frameworks/Python.framework/Python"):
            path = app / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        return app

    def test_both_platforms_survive_packaging_with_unchanged_identity(self):
        cases = [("iOS", "com.jo32.yingxia.ios", ".widgets", plistlib.FMT_BINARY),
                 ("tvOS", "com.jo32.yingxia.tv", ".shelf", plistlib.FMT_XML)]
        for platform, identity, suffix, fmt in cases:
            with self.subTest(platform=platform), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                app = self.fixture(root, identity, identity + suffix, fmt)
                self.assertEqual(self.invoke("--app", app, "--platform", platform, **CONFIG).returncode, 0)
                subprocess.run(["zip", "-qry", "test.ipa", "Payload"], cwd=root, check=True)
                with zipfile.ZipFile(root / "test.ipa") as ipa:
                    self.assertIsNone(ipa.testzip())
                    info = plistlib.loads(ipa.read("Payload/Yingxia.app/Info.plist"))
                    self.assertEqual(info, {"CFBundleIdentifier": identity, "CFBundleShortVersionString": "1.8.51",
                                           "CFBundleVersion": "90", "YingxiaSyncServer": CONFIG["SYNC_SERVER"],
                                           "YingxiaSyncToken": CONFIG["SYNC_TOKEN"]})

    def test_wrong_platform_missing_runtime_and_already_signed_fail_without_modifying_app(self):
        with tempfile.TemporaryDirectory() as folder:
            app = self.fixture(Path(folder), "com.jo32.yingxia.tv", "com.jo32.yingxia.tv.shelf")
            info_path = app / "Info.plist"
            before = info_path.read_bytes()
            self.assertNotEqual(self.invoke("--app", app, "--platform", "iOS", **CONFIG).returncode, 0)
            (app / "_CodeSignature").mkdir()
            self.assertNotEqual(self.invoke("--app", app, "--platform", "tvOS", **CONFIG).returncode, 0)
            (app / "_CodeSignature").rmdir()
            (app / "JavaHost/host.jar").unlink()
            self.assertNotEqual(self.invoke("--app", app, "--platform", "tvOS", **CONFIG).returncode, 0)
            self.assertEqual(info_path.read_bytes(), before)


if __name__ == "__main__":
    unittest.main()
