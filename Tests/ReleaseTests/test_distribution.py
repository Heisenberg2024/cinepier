"""Release validation and rollback without touching the real dist."""
from pathlib import Path
import plistlib
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile, ZipInfo

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "script"))
import verify_dist as dist


class DistributionTests(unittest.TestCase):
    def test_cinepier_identity_matches_the_build_and_has_one_browser_scheme(self):
        info = plistlib.loads((Path(__file__).resolve().parents[2] / "Info.plist").read_bytes())
        self.assertEqual(dist.APP, "CinePier.app")
        self.assertEqual(dist.BUNDLE_ID, "com.heisenberg2024.cinepier")
        self.assertEqual(info["CFBundleURLTypes"][0]["CFBundleURLSchemes"], ["cinepier"])
        dist.verify_identity(info)
        for key in ("CFBundleIdentifier", "CFBundleName", "CFBundleDisplayName", "CFBundleExecutable",
                    "CFBundleIconFile", "NSSpeechRecognitionUsageDescription"):
            with self.subTest(key=key), self.assertRaises(SystemExit):
                dist.verify_identity({**info, key: ""})
        info["CFBundleURLTypes"][0]["CFBundleURLSchemes"].append("unexpected")
        with self.assertRaises(SystemExit):
            dist.verify_identity(info)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.app = self.root / dist.APP
        self.app.mkdir()
        self.binary = self.app / "player"
        self.binary.write_bytes(b"happy")
        self.binary.chmod(0o755)
        self.archive = self.root / dist.ZIP
        self.target = self.root / "extracted"
        self.target.mkdir()

    def write(self, *extra):
        with ZipFile(self.archive, "w") as output:
            output.write(self.app, dist.APP + "/")
            output.write(self.binary, dist.APP + "/player")
            for key, mode in extra:
                entry = ZipInfo(dist.APP + "/" + key)
                entry.external_attr = mode << 16
                output.writestr(entry, b"link")

    def read(self):
        return dist.extract_checked(self.app, self.archive, self.target)

    def test_release_rejects_linker_debug_paths(self):
        with patch.object(dist.macho, "output") as symbols:
            symbols.return_value = "0000000000000100 T _main\n"
            dist.verify_debug_map(self.binary)
            for kind, path in (("SO", "/Users/Example/Source Code/"), ("OSO", "/tmp/build/app.o")):
                with self.subTest(kind=kind):
                    symbols.return_value = f"0000000000000000 - 00 0000    {kind} {path}\n"
                    with self.assertRaisesRegex(SystemExit, "debug map") as error:
                        dist.verify_debug_map(self.binary)
                    self.assertNotIn(path, str(error.exception))

    def test_round_trip_permissions_and_changed_contents(self):
        self.write()
        self.assertEqual((self.read() / "player").read_bytes(), b"happy")
        self.target = self.root / "different"
        self.target.mkdir()
        self.binary.write_bytes(b"other")
        with self.assertRaises(SystemExit):
            self.read()

    def test_rejects_ambiguous_archive_entries_and_links(self):
        for key, mode in [("../outside", stat.S_IFREG), ("link", stat.S_IFLNK),
                          ("plaYer", stat.S_IFREG), ("nested\\path", stat.S_IFREG)]:
            with self.subTest(key=key), self.assertRaises(SystemExit):
                self.write((key, mode | 0o755))
                self.read()
            self.assertFalse((self.target / "outside").exists())

    def test_failed_install_keeps_previous_app_and_other_files(self):
        self.write()
        destination = self.root / "old"
        destination.mkdir()
        old = destination / dist.APP / "Contents"
        old.mkdir(parents=True)
        (old / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": dist.BUNDLE_ID}))
        (old / "marker").write_text("prior")
        for name in (dist.ZIP, "other"):
            (destination / name).write_text("prior")
        with self.assertRaises(RuntimeError):
            dist.install(self.root, destination, [dist.APP, dist.ZIP],
                         check=lambda _: (_ for _ in ()).throw(RuntimeError("verification failed")))
        self.assertEqual((old / "marker").read_text(), "prior")
        for name in (dist.ZIP, "other"):
            self.assertEqual((destination / name).read_text(), "prior")

    def test_interruption_before_or_after_each_rename_preserves_prior_products(self):
        self.write()
        rename = Path.rename
        for at in range(1, 4):
            for after in (False, True):
                with self.subTest(at=at, after=after):
                    destination = self.root / f"test-{at}-{after}"
                    destination.mkdir()
                    old = destination / dist.ZIP
                    old.write_text("prior")
                    count = 0

                    def interrupt(path, target):
                        nonlocal count
                        count += 1
                        if count == at and not after:
                            raise KeyboardInterrupt()
                        result = rename(path, target)
                        if count == at:
                            raise KeyboardInterrupt()
                        return result

                    with patch.object(Path, "rename", interrupt), self.assertRaises(KeyboardInterrupt):
                        dist.install(self.root, destination, [dist.ZIP, dist.CHECKSUMS], lambda _: None, hashes="new")
                    self.assertEqual(old.read_text(), "prior")
                    self.assertFalse((destination / dist.CHECKSUMS).exists())

    def test_managed_symlink_rejected_without_writing_outside_dist(self):
        destination = self.root / "old"
        destination.mkdir()
        outside = self.root / "outside"
        outside.write_text("do not replace")
        (destination / dist.ZIP).symlink_to(outside)
        self.write()
        with self.assertRaises(SystemExit):
            dist.install(self.root, destination, [dist.ZIP], check=lambda _: None)
        self.assertTrue((destination / dist.ZIP).is_symlink())
        self.assertEqual(outside.read_text(), "do not replace")

    def test_only_replace_known_product_types_and_write_checksums_in_destination(self):
        self.write()
        destination = self.root / "old"
        destination.mkdir()
        outside = self.root / "do not write"
        outside.write_text("untouched")
        (self.root / dist.CHECKSUMS).symlink_to(outside)
        (destination / dist.ZIP).mkdir()
        (destination / dist.ZIP / "unrelated").touch()
        names = [dist.ZIP, dist.CHECKSUMS]
        with self.assertRaises(SystemExit):
            dist.install(self.root, destination, names, lambda _: None, hashes="valid")
        (destination / dist.ZIP).rename(destination / "preserved")
        dist.install(self.root, destination, names, lambda _: None, hashes="valid")
        self.assertEqual((destination / dist.CHECKSUMS).read_text(), "valid")
        self.assertEqual(outside.read_text(), "untouched")
        self.assertTrue((destination / "preserved/unrelated").exists())

    def test_unrelated_app_and_extra_disk_image_are_preserved(self):
        self.write()
        destination = self.root / "old"
        other = destination / dist.APP / "Contents"
        other.mkdir(parents=True)
        (other / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "net.example.other"}))
        with self.assertRaises(SystemExit):
            dist.install(self.root, destination, [dist.APP], lambda _: None)
        self.assertTrue((other / "Info.plist").exists())
        (destination / dist.DMG).write_text("prior")
        dist.install(self.root, destination, [dist.ZIP, dist.CHECKSUMS], lambda _: None, hashes="new")
        self.assertEqual((destination / dist.DMG).read_text(), "prior")

    def test_verifying_zip_with_optional_dmg_checks_the_recorded_archives(self):
        self.write()
        (self.root / dist.DMG).write_bytes(b"volume")
        record = self.root / dist.CHECKSUMS
        hashes = dist.archive_hashes(self.root, [dist.ZIP, dist.DMG])
        record.write_text(hashes)
        self.assertEqual(dist.verify_hashes(self.root, require_dmg=False), hashes)
        (self.root / dist.DMG).write_bytes(b"tampered")
        with self.assertRaises(SystemExit):
            dist.verify_hashes(self.root, require_dmg=False)
        record.write_text(dist.archive_hashes(self.root, [dist.ZIP]))
        with self.assertRaises(SystemExit):
            dist.verify_hashes(self.root, require_dmg=True)
        record.write_text("noncanonical digest")
        with self.assertRaises(SystemExit):
            dist.verify_hashes(self.root, require_dmg=False)

    def test_orphans_missing_notices_and_changed_runtime_images_fail(self):
        root = self.app / "Contents"
        licenses = root / "Resources/Licenses"
        folder = licenses / "Homebrew/demo-1"
        folder.mkdir(parents=True)
        lib = root / "Frameworks/libdemo.dylib"
        lib.parent.mkdir()
        lib.write_bytes(b"library")
        license_file = folder / "COPYING"
        license_file.write_text("license")
        manifest = licenses / "Runtime-Files.tsv"
        entries = ("path\tformula\tinstalled-version\tsha256\n"
                   f"Frameworks/libdemo.dylib\tdemo\t1\t{dist.sha256(lib)}\n"
                   f"Licenses/Homebrew/demo-1/COPYING\tdemo\t1\t{dist.sha256(license_file)}\n")
        def verify():
            dist.verify_runtime_files(root, {"demo": "1"})
        manifest.write_text(entries)
        verify()
        for bad in (entries + entries.splitlines(keepends=True)[-1],
                    entries.replace("demo-1", "../demo-1"), entries.replace("demo\t1", "demo\t2"),
                    entries.split("Licenses/Homebrew")[0]):
            manifest.write_text(bad)
            with self.assertRaises(SystemExit):
                verify()
        manifest.write_text(entries)
        lib.write_bytes(b"changed")
        with self.assertRaises(SystemExit):
            verify()
        lib.write_bytes(b"library")
        license_file.unlink()
        with self.assertRaises(SystemExit):
            verify()

    def test_staging_inside_source_app_is_refused_before_writing(self):
        nested = self.app / "Contents/Output"
        with self.assertRaises(SystemExit):
            dist.validate_destination(self.root, nested, [dist.APP, dist.ZIP])
        with self.assertRaises(SystemExit):
            dist.validate_destination(self.root, self.app, [dist.APP])
        # The APFS volume can be case- and normalization-insensitive.
        # Exercise only the guard. An unsafe copy would recurse into itself.
        for path in (self.root / dist.APP.lower() / "Contents/Output",
                     self.root / "Existing.APP/Contents",
                     self.root / "Café.app/Contents"):
            with self.subTest(path=path), self.assertRaises(SystemExit):
                dist.validate_destination(self.root, path, [dist.APP])
        with self.assertRaises(SystemExit):
            dist.validate_destination(self.root / "Café.app/src", self.root, [dist.APP], "CAFÉ.app")
        self.assertFalse(nested.exists())
        dist.validate_destination(self.root, self.root / "Other", [dist.APP])

    def test_volume_must_contain_only_app_and_exact_applications_shortcut(self):
        volume = self.root / "image"
        volume.mkdir()
        (volume / dist.APP).mkdir()
        link = volume / "Applications"
        link.symlink_to("/Applications")
        dist.check_volume_root(volume)
        for name in ("surprise.pkg", ".extra", "unknown.command"):
            with self.subTest(name=name), self.assertRaises(SystemExit):
                (volume / name).touch()
                dist.check_volume_root(volume)
            (volume / name).unlink()
        link.unlink()
        link.symlink_to("/tmp")
        with self.assertRaises(SystemExit):
            dist.check_volume_root(volume)

    def test_development_install_preserves_releases_and_rolls_back_invalid_output(self):
        apps = self.root / "Apps"
        old = apps / "Local test.app"
        contents = old / "Contents"
        contents.mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": dist.BUNDLE_ID}))
        (contents / "marker").write_text("prior")
        for name in ("Frameworks", "Resources/Licenses", "Helpers"):
            with self.subTest(name=name), self.assertRaises(SystemExit):
                (contents / name).mkdir(parents=True, exist_ok=True)
                dist.check_development_target(old)
            (contents / name).rmdir()
        dist.check_development_target(old)
        with patch.object(dist, "signature", side_effect=[None, RuntimeError("invalid")]), self.assertRaises(RuntimeError):
            dist.install_development(self.app, old)
        self.assertEqual((contents / "marker").read_text(), "prior")
        with patch.object(dist, "signature") as verify:
            dist.install_development(self.app, old)
            self.assertEqual(verify.call_count, 2)
        self.assertEqual((old / "player").read_bytes(), b"happy")
        self.assertFalse((contents / "marker").exists())

    def test_failing_inside_dmg_check_still_detaches(self):
        for version, detach in [("26.0", "detach"), ("27.0.1", "eject")]:
            with self.subTest(version=version), patch.object(dist.platform, "mac_ver", return_value=(version,)), \
                    patch.object(dist.os.path, "ismount", side_effect=[True, True, False]), \
                    patch.object(dist.subprocess, "run") as run:
                with self.assertRaisesRegex(ValueError, "failed"):
                    with dist.mount(self.archive):
                        raise ValueError("failed")
                commands = [call.args[0] for call in run.call_args_list]
                self.assertEqual(len(commands), 3)
                self.assertIn("verify", commands[0])
                self.assertIn("attach", commands[1])
                self.assertIn(detach, commands[2])


if __name__ == "__main__":
    unittest.main()
