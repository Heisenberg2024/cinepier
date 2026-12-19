"""Adversarial archive entries and version provenance for playback runtimes."""
import io
import json
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "script"))
import prepare_runtime as runtime


class RuntimeTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.temp = Path(folder.name)
        self.cellar = self.temp / "Cellar"
        self.cellar.mkdir()

    def unpack(self, entries):
        path = self.temp / "bottle.tar.gz"
        with tarfile.open(path, "w:gz") as archive:
            for name, target in entries:
                member = tarfile.TarInfo(name)
                if target:
                    member.type = tarfile.SYMTYPE
                    member.linkname = target
                else:
                    member.size = 3
                archive.addfile(member, io.BytesIO(b"abc"))
        return runtime.unpack(path, "demo", Path(tempfile.mkdtemp(dir=self.cellar)))

    def test_only_loadable_and_license_files_are_extracted(self):
        root = self.unpack([("demo/1.2_1/lib/liba.1.dylib", "liba.1.3.dylib"),
                            ("demo/1.2_1/lib/liba.1.3.dylib", None),
                            ("demo/1.2_1/LGPL-2.1-or-later.txt", None), ("demo/1.2_1/AUTHORS", None),
                            ("demo/1.2_1/LICENSE", None), ("demo/1.2_1/bin/something", None)])
        self.assertEqual((root / "lib/liba.1.dylib").read_bytes(), b"abc")
        for name in ("LICENSE", "LGPL-2.1-or-later.txt", "AUTHORS"):
            self.assertTrue((root / name).is_file())
        self.assertFalse((root / "bin/something").exists())

    def test_path_escape_duplicate_version_or_alias_are_rejected(self):
        image = "demo/1/lib/name.dylib"
        for bad, target in [("../outside", None), ("demo/1/../../oops", None),
                            ("other/2/LICENSE", None), ("demo/2/LICENSE", None),
                            (image, None), ("demo/1/lib/new.dylib", "../foreign.dylib"),
                            ("demo/1/lib/new.dylib", "/tmp/lib.dylib"), ("demo/1/LICENSE", "copy")]:
            with self.subTest(bad=bad, target=target), self.assertRaises(SystemExit):
                self.unpack([(image, None), (bad, target)])
            self.assertFalse((self.temp / "oops").exists())

    def test_manifest_uses_the_bottle_not_the_current_formula_catalogue(self):
        keg = self.cellar / "demo/1.2_1"
        (keg / ".brew").mkdir(parents=True)
        sha = "3" * 64
        source = "https://example.org/demo.tar.gz"
        (keg / ".brew/demo.rb").write_text(f'  homepage "https://example.org"\n  url "{source}"\n  sha256 "{sha}"\n')
        data = {"name": "demo", "versionInfo": "1.2", "downloadLocation": source,
                "checksums": [{"algorithm": "SHA256", "checksumValue": sha}], "licenseConcluded": "BSD-2-Clause"}
        doc = keg / "sbom.spdx.json"
        doc.write_text(json.dumps({"packages": [data]}))
        self.assertEqual(runtime.metadata(keg)[:3], ("demo", "1.2_1", "BSD-2-Clause"))
        for field, bad in [("name", "another"), ("licenseConcluded", "NOASSERTION"),
                           ("checksums", []), ("licenseConcluded", "invalid\nrow")]:
            with self.subTest(field=field), self.assertRaises(SystemExit):
                doc.write_text(json.dumps({"packages": [dict(data, **{field: bad})]}))
                runtime.metadata(keg)


if __name__ == "__main__":
    unittest.main()
