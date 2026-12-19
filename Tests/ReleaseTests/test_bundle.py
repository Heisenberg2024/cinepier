"""Mach-O and bottle boundary checks. No downloads or installed kegs required."""
from pathlib import Path
import shutil
import runpy
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
import sys
sys.path.insert(0, str(ROOT / "script"))
import macho as bundle


@unittest.skipUnless(shutil.which("otool"), "Requires the macOS toolchain")
class GraphTests(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.temp = Path(td.name)
        self.libs = self.temp / "Frameworks"
        self.libs.mkdir()
        self.app = self.temp / "MacOS" / "demo"
        self.app.parent.mkdir()
        self.mpv = self.libs / "libmpv.2.dylib"
        self.library(self.mpv)
        self.compile("int answer(void); int main(){return answer();}", self.app,
                     str(self.mpv), "-Wl,-rpath,@loader_path/../Frameworks")

    def compile(self, code, output, *args):
        subprocess.run(["xcrun", "clang", "-arch", "arm64", "-mmacosx-version-min=26.0",
                        "-x", "c", "-", "-x", "none", *args, "-o", output], input=code,
                       text=True, check=True, capture_output=True)

    def library(self, path):
        self.compile("int answer(void){return 0;}", path, "-dynamiclib", "-Wl,-rpath,@loader_path",
                     "-Wl,-install_name,@rpath/" + path.name)

    def test_staging_does_not_modify_linked_bundles_or_existing_binaries(self):
        script = runpy.run_path(str(ROOT / "script/bundle-libraries.py"))
        validate = script["require_fresh_bundle"]
        app = self.temp / "Example.app"
        contents = app / "Contents"
        main = contents / "MacOS/SuperResVideoPlayer"
        main.parent.mkdir(parents=True)
        (contents / "Resources").mkdir()
        original = self.temp / "original"
        original.write_text("preserve")
        main.symlink_to(original)
        with self.assertRaises(SystemExit):
            validate(app)
        main.unlink()
        main.hardlink_to(original)
        with self.assertRaises(SystemExit):
            validate(app)
        main.unlink()
        main.write_text("local")
        validate(app)
        alias = self.temp / "linked"
        alias.symlink_to(app)
        with self.assertRaises(SystemExit):
            validate(alias)
        (contents / "Frameworks").symlink_to(self.libs)
        with self.assertRaises(SystemExit):
            validate(app)
        self.assertEqual(original.read_text(), "preserve")

    def test_reference_bundle_and_missing_library(self):
        self.assertEqual(len(bundle.verify([self.app], self.libs)), 2)
        self.mpv.unlink()
        with self.assertRaises(SystemExit):
            bundle.verify([self.app], self.libs)

    def test_intel_library_is_not_an_arm64_dependency(self):
        subprocess.run(["xcrun", "clang", "-arch", "x86_64", "-mmacosx-version-min=14.0", "-dynamiclib",
                        "-x", "c", "-", "-o", self.mpv], input="int answer(void){return 0;}", text=True,
                       capture_output=True, check=True)
        with self.assertRaisesRegex(SystemExit, "arm64 slice"):
            bundle.verify([self.app], self.libs)

    def test_deployment_target_is_checked_on_every_image(self):
        bundle.verify([self.app], self.libs, require_macos="26")
        self.compile("int answer(void){return 0;}", self.mpv, "-dynamiclib", "-Wl,-rpath,@loader_path",
                     "-Wl,-install_name,@rpath/" + self.mpv.name, "-mmacosx-version-min=27.0")
        with self.assertRaisesRegex(SystemExit, r"libmpv.*requires macOS 27"):
            bundle.verify([self.app], self.libs, require_macos="26.0")

    def test_orphan_and_mismatched_id(self):
        extra = self.libs / "libextra.dylib"
        self.library(extra)
        with self.assertRaises(SystemExit):
            bundle.verify([self.app], self.libs)
        extra.unlink()
        subprocess.run(["install_name_tool", "-id", "/usr/lib/not-the-copy.dylib", self.mpv], check=True)
        with self.assertRaises(SystemExit):
            bundle.verify([self.app], self.libs)

    def test_symlinked_root(self):
        original = self.temp / "original"
        self.app.rename(original)
        self.app.symlink_to(original)
        with self.assertRaises(SystemExit):
            bundle.verify([self.app], self.libs)

    def test_escape_system_prefix(self):
        subprocess.run(["install_name_tool", "-add_rpath", "/usr/lib/../../tmp", self.app], check=True)
        with self.assertRaises(SystemExit):
            bundle.verify([self.app], self.libs)


if __name__ == "__main__":
    unittest.main()
