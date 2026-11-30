import importlib.util
import io
import plistlib
import tarfile
import tempfile
import unittest
from pathlib import Path

SPEC = importlib.util.spec_from_file_location(
    "sync_release_build", Path(__file__).resolve().parents[1] / "sync-release-build.py")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class SyncReleaseBuildTests(unittest.TestCase):
    def run_sync(self, source_version="0.1.13", source_build="8",
                 published_version="0.1.13", published_build="29"):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "Info.plist"
            source.write_bytes(plistlib.dumps({
                "CFBundleShortVersionString": source_version,
                "CFBundleVersion": source_build,
                "CFBundleIdentifier": "github.com.rectcircle.acu",
            }))
            archive = Path(directory) / "app.tar.gz"
            data = plistlib.dumps({"CFBundleShortVersionString": published_version,
                                   "CFBundleVersion": published_build})
            with tarfile.open(archive, "w:gz") as bundle:
                member = tarfile.TarInfo("ACU.app/Contents/Info.plist")
                member.size = len(data)
                bundle.addfile(member, io.BytesIO(data))
            MODULE.sync_build(archive, source, "0.1.13")
            result = plistlib.loads(source.read_bytes())
            self.assertEqual(result["CFBundleIdentifier"], "github.com.rectcircle.acu")
            return result["CFBundleVersion"]

    def test_syncs_actual_published_build(self):
        self.assertEqual(self.run_sync(), "29")

    def test_preserves_another_source_version(self):
        self.assertEqual(self.run_sync(source_version="0.1.14"), "8")

    def test_preserves_newer_build(self):
        self.assertEqual(self.run_sync(source_build="30"), "30")

    def test_rejects_wrong_archive_version(self):
        with self.assertRaises(ValueError):
            self.run_sync(published_version="0.1.12")

    def test_rejects_invalid_build(self):
        with self.assertRaises(ValueError):
            self.run_sync(published_build="invalid")
