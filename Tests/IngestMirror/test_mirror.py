"""Mirror safety checks using disposable local directories."""
import contextlib
import importlib.util
from pathlib import Path
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "scripts/stradaxr-ingest-mirror.py"
SPEC = importlib.util.spec_from_file_location("ingest_mirror", SCRIPT)
mirror = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = mirror
SPEC.loader.exec_module(mirror)


@contextlib.contextmanager
def mounted_fixture(volume):
    with mirror.opened(volume.path, mirror.DIRECTORY) as directory:
        yield directory


class MirrorTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.source = Path(self.temporary.name) / "ingest"
        self.target = Path(self.temporary.name) / "mirror"
        self.source.mkdir()
        self.target.mkdir()
        self.roots = [mirror.Volume(str(self.source), "ingest")]
        self.destination = mirror.Volume(str(self.target), "mirror")
        self.batch = "iPhones/CAM IVAN/2026-11-27/63b776a8-4c27-447a-93bb-f061ce6c6d6c"
        self.raw = {"version": 1, "batch": self.batch, "files": []}

    def add_file(self, suffix, data):
        relative = self.batch + "/" + suffix
        source_path = self.source / relative
        source_path.parent.mkdir(parents=True, exist_ok=True)
        source_path.write_bytes(data)
        self.raw["files"].append({
            "sourcePath": str(source_path),
            "relativePath": relative,
            "size": len(data),
            "sha256": mirror.digest(data),
        })
        return source_path

    def mirror_batch(self):
        mirror.mirror_batch(self.raw, self.roots, self.destination, lambda *_: None,
                            mount=mounted_fixture, verify_mount=lambda _: None)

    def test_publishes_verified_batch_and_retries_after_source_ejects(self):
        clip = self.add_file("DCIM/A001.MOV", b"picture and sound")
        self.add_file("DCIM/A001M01.xml", b"camera sidecar")
        self.mirror_batch()
        self.assertEqual((self.target / self.batch / "DCIM/A001.MOV").read_bytes(), b"picture and sound")
        self.assertEqual((self.target / self.batch / "DCIM/A001M01.xml").read_bytes(), b"camera sidecar")
        clip.unlink()
        self.mirror_batch()
        self.assertEqual(list((self.target / ".strada-mirror-stage").iterdir()), [])

    def test_bad_source_checksum_cannot_publish_any_file(self):
        self.add_file("A001.mov", b"first verified file")
        source = self.add_file("A002.mov", b"old")
        source.write_bytes(b"new")
        with self.assertRaisesRegex(mirror.MirrorError, "differs from its receipt"):
            self.mirror_batch()
        self.assertFalse((self.target / self.batch).exists())
        self.assertEqual(source.read_bytes(), b"new")

    def test_unrelated_batch_is_preserved(self):
        self.add_file("A001.mov", b"editor upload")
        destination = self.target / self.batch / "A001.mov"
        destination.parent.mkdir(parents=True)
        destination.write_bytes(b"another copy!")
        with self.assertRaises(MirrorErrorOrIO):
            self.mirror_batch()
        self.assertEqual(destination.read_bytes(), b"another copy!")

    def test_traversal_and_misrouted_paths_are_rejected(self):
        self.add_file("A001.mov", b"good")
        self.raw["files"][0]["relativePath"] = self.batch + "/../A001.mov"
        with self.assertRaisesRegex(mirror.MirrorError, "not canonical"):
            self.mirror_batch()
        self.assertEqual(list(self.target.iterdir()), [])

    def test_source_symlink_cannot_be_read(self):
        source = self.add_file("sub/A001.mov", b"good")
        outside = self.source / "elsewhere"
        source.parent.rename(outside)
        source.parent.symlink_to(outside, target_is_directory=True)
        with self.assertRaises(OSError):
            self.mirror_batch()
        self.assertFalse((self.target / self.batch).exists())
        self.assertEqual((outside / "A001.mov").read_bytes(), b"good")

    def test_resumes_a_verified_prefix(self):
        content = b"valid content reads from staged partial"
        self.add_file("BRAW/Details/A001.braw", content)
        key = mirror.digest(mirror.json_bytes(self.raw))
        partial = self.target / ".strada-mirror-stage" / key / "parts"
        partial.mkdir(parents=True)
        name = mirror.digest(b"BRAW/Details/A001.braw") + ".partial"
        (partial / name).write_bytes(content[:7])
        self.mirror_batch()
        self.assertEqual((self.target / self.batch / "BRAW/Details/A001.braw").read_bytes(), content)


MirrorErrorOrIO = (mirror.MirrorError, OSError)

if __name__ == "__main__":
    unittest.main()
