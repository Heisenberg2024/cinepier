#!/usr/bin/env python3
"""Verify matching local app, ZIP and optional DMG. Never launch the player."""
import argparse
from contextlib import contextmanager
import csv
import fcntl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
import platform
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import tempfile
import threading
import unicodedata
from zipfile import ZipFile

import macho
from prepare_runtime import COLUMNS, FILE_COLUMNS, LICENSE, PRIMARY, sha256

NAME = "CinePier"
BUNDLE_ID = "com.heisenberg2024.cinepier"
APP, ZIP, DMG = (NAME + suffix for suffix in (".app", ".zip", ".dmg"))
CHECKSUMS = NAME + ".sha256"
BUNDLE = f"{NAME}_{NAME}.bundle"


def tree(root):
    """Reject links and special files, compare data, paths and execute bits."""
    if root.is_symlink() or not root.is_dir():
        raise SystemExit(f"Expected a local bundle at {root}")
    entries = {}
    for path in [root, *root.rglob("*")]:
        mode = path.lstat().st_mode
        name = str(path.relative_to(root.parent))
        if stat.S_ISDIR(mode):
            entries[name + "/"] = (0, None, True)
        elif stat.S_ISREG(mode) and not mode & (stat.S_ISUID | stat.S_ISGID):
            entries[name] = (path.stat().st_size, sha256(path), bool(mode & 0o111))
        else:
            raise SystemExit(f"Unsafe bundle entry: {name}")
    return entries


def extract_checked(app, archive, parent):
    """Only create regular files matching the sibling app. Never extractall."""
    expected = tree(app)
    seen = set()
    if archive.is_symlink() or not archive.is_file():
        raise SystemExit("Expected a regular ZIP file")
    with ZipFile(archive) as z:
        for item in z.infolist():
            key = item.filename
            normalized = unicodedata.normalize("NFD", key).casefold().rstrip("/")
            mode = item.external_attr >> 16
            if (key not in expected or normalized in seen or item.orig_filename != key or
                    "\\" in key or ".." in Path(key).parts or
                    not (stat.S_ISDIR(mode) if item.is_dir() else stat.S_ISREG(mode)) or
                    mode & 0o7000 or item.file_size != expected[key][0]):
                raise SystemExit(f"Unexpected or ambiguous ZIP entry: {key}")
            seen.add(normalized)
        if len(seen) != len(expected):
            raise SystemExit("Incomplete ZIP")
        for item in z.infolist():
            dest = parent / item.filename
            if item.is_dir():
                dest.mkdir(parents=True, exist_ok=True)
            else:
                dest.parent.mkdir(parents=True, exist_ok=True)
                with z.open(item) as src, dest.open("xb") as out:
                    shutil.copyfileobj(src, out)
                dest.chmod(0o755 if item.external_attr >> 16 & 0o111 else 0o644)
    copy = parent / APP
    if tree(copy) != expected:
        raise SystemExit("ZIP content or executable permissions differ")
    return copy


def signature(app):
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)


def required(path):
    if path.is_symlink() or not path.is_file() or not path.stat().st_size:
        raise SystemExit(f"Missing or empty file: {path.name}")
    return path


def verify_notices(directory):
    manifest = required(directory / "Homebrew-Formulae.tsv")
    with manifest.open() as report:
        rows = list(csv.reader(report, delimiter="\t"))
    if not rows or tuple(rows[0]) != COLUMNS:
        raise SystemExit("Invalid formula manifest")
    seen = {}
    for row in rows[1:]:
        if len(row) != len(COLUMNS):
            raise SystemExit("Invalid formula row")
        name, version, license_id, homepage, url, checksum, revision, bottle, recipe = row
        if (not macho.FORMULA.fullmatch(name) or not macho.VERSION.fullmatch(version) or name in seen or
                not license_id or license_id in ("NOASSERTION", "NONE", "unspecified") or
                not all(x.startswith(("http://", "https://")) for x in (homepage, url)) or
                not (re.fullmatch("[0-9a-f]{64}", checksum) or re.fullmatch("[0-9a-f]{40}", revision)) or
                (bottle and not re.fullmatch("[0-9a-f]{64}", bottle))):
            raise SystemExit(f"Invalid provenance for {name}")
        seen[name] = version
        folder = directory / "Homebrew" / f"{name}-{version}"
        if recipe != sha256(required(folder / "formula.rb.txt")):
            raise SystemExit(f"Recipe mismatch for {name}")
        if not any(LICENSE.fullmatch(p.name) and p.is_file() and p.stat().st_size for p in folder.iterdir()):
            raise SystemExit(f"Missing license or notice for {name}")
        for filename, alias in PRIMARY.get(name, {}).items():
            if sha256(required(folder / filename)) != sha256(required(directory / alias)):
                raise SystemExit(f"License mismatch for {name}")
    if not set(PRIMARY) <= seen.keys() or len(list((directory / "Homebrew").iterdir())) != len(seen):
        raise SystemExit("Incomplete formula inventory")
    return seen


def verify_runtime_files(contents, versions):
    """Compare the signed staging inventory with every embedded playback file."""
    licenses = contents / "Resources/Licenses"
    expected = {f"{part}/{p.name}": p for part in ("Frameworks", "Helpers")
                for p in (contents / part).glob("*")}
    for p in (licenses / "Homebrew").rglob("*"):
        if p.is_file():
            expected["Licenses/" + str(p.relative_to(licenses))] = p
    with required(licenses / "Runtime-Files.tsv").open() as manifest:
        rows = csv.reader(manifest, delimiter="\t", quoting=csv.QUOTE_NONE)
        if tuple(next(rows, [])) != FILE_COLUMNS:
            raise SystemExit("Invalid runtime file inventory")
        images = set()
        for row in rows:
            if len(row) != len(FILE_COLUMNS):
                raise SystemExit("Invalid runtime file record")
            key, name, version, digest = row
            path = expected.pop(key, None)
            if (not path or versions.get(name) != version or sha256(required(path)) != digest or
                    (key.startswith("Licenses/") and path.parent != licenses / "Homebrew" / f"{name}-{version}") or
                    (key.startswith("Helpers/") and name != "ffmpeg") or
                    (key.startswith("Frameworks/libmpv.") and name != "mpv")):
                raise SystemExit(f"Runtime file or formula mismatch: {key}")
            if not key.startswith("Licenses/"):
                images.add(name)
    if expected or images != versions.keys():
        raise SystemExit("Incomplete runtime file inventory")


def verify_debug_map(main):
    # SwiftPM can still emit source and object paths with -gnone. Check
    # the N_SO and N_OSO records without echoing personal paths to logs.
    for line in macho.output("/usr/bin/nm", "-ap", main).splitlines():
        fields = line.split(None, 5)
        if len(fields) == 6 and fields[1] == "-" and fields[4] in ("SO", "OSO"):
            raise SystemExit("Main executable contains a linker debug map")


def verify_identity(info):
    expected = {"CFBundleIdentifier": BUNDLE_ID, "CFBundleName": NAME,
                "CFBundleDisplayName": NAME, "CFBundleExecutable": NAME,
                "CFBundleIconFile": "AppIcon"}
    handler = {"CFBundleURLName": BUNDLE_ID + ".open", "CFBundleTypeRole": "Viewer",
               "CFBundleURLSchemes": ["cinepier"]}
    if (any(info.get(k) != v for k, v in expected.items()) or
            info.get("CFBundleURLTypes") != [handler] or
            not info.get("NSSpeechRecognitionUsageDescription")):
        raise SystemExit("Unexpected application identity, URL handler or missing speech disclosure")


def verify_app(app, minimum):
    files = tree(app)
    contents = app / "Contents"
    main = contents / "MacOS" / NAME
    helpers = contents / "Helpers"
    resources = contents / "Resources"
    licenses = resources / "Licenses"
    with required(contents / "Info.plist").open("rb") as f:
        info = plistlib.load(f)
    verify_identity(info)
    resource_info = required(resources / BUNDLE / "Contents/Info.plist")
    if plistlib.loads(resource_info.read_bytes()).get("CFBundleIdentifier") != BUNDLE_ID + ".resources":
        raise SystemExit("Unexpected SwiftPM resource bundle identifier")
    if minimum and macho.version_key(info["LSMinimumSystemVersion"]) > macho.version_key(minimum):
        raise SystemExit("Bundle minimum exceeds requested macOS")
    for name in ("AppIcon.icns", NAME + " License.txt", "Third-Party Notices.md"):
        required(resources / name)
    required(resources / "zh-Hans.lproj/InfoPlist.strings")
    module = resources / BUNDLE / "Contents/Resources"
    for name in ("Shaders.metal", "CinePier.svg"):
        required(module / name)
    for language in ("en", "zh-Hans"):
        for name in ("Welcome.strings", "Localizable.strings"):
            required(module / f"{language}.lproj" / name)
    roots = [main, helpers / "ffmpeg", helpers / "ffprobe"]
    if set(helpers.iterdir()) != set(roots[1:]) or set(main.parent.iterdir()) != {main}:
        raise SystemExit("Unexpected helper or executable")
    frameworks = contents / "Frameworks"
    binaries = roots + list(frameworks.iterdir())
    executables = {app.parent / key for key, (_, digest, executable) in files.items() if digest and executable}
    if executables != set(binaries):
        raise SystemExit("Unexpected executable or missing execute permission")
    signature(app)
    verify_debug_map(main)
    minimums = macho.verify(roots, frameworks, require_macos=minimum)
    if required(licenses / "MachO-Minimums.tsv").read_text() != macho.minimum_report(minimums):
        raise SystemExit("Deployment report differs from the actual Mach-O load commands")
    versions = verify_notices(licenses)
    verify_runtime_files(contents, versions)
    highest = max((version for _, version in minimums), key=macho.version_key)
    print(f"Verified {len(minimums)} arm64 images and {len(versions)} formulae. Highest macOS deployment target {highest}")
    if macho.version_key(highest) > macho.version_key(info["LSMinimumSystemVersion"]):
        print("WARNING: some libraries require a newer system than the application's deployment target")
    return files


def run_bundled(app, folder, binary, *args, playback=False):
    process = subprocess.run([binary, *args], capture_output=True, text=True, timeout=35, cwd=folder,
                             env={"PATH": "/usr/bin:/bin", "HOME": str(folder),
                                  "DYLD_PRINT_LIBRARIES": "1"})
    if process.returncode:
        raise SystemExit(f"{binary.name} failed ({process.returncode}): {process.stdout[-200:]} "
                         + "\n".join(line for line in process.stderr.splitlines() if not line.startswith("dyld["))[-800:])
    loaded = re.findall(r"^dyld\[\d+\]: (?:<[^>]+> )?(/.+)$", process.stderr, re.M)
    private = [Path(path).resolve() for path in loaded if not macho.system(path) and
               Path(path).resolve() != binary.resolve()]
    expected = ["libavcodec.", "libmpv."] if playback else ["libavcodec."]
    if (not all(any(p.name.startswith(lib) for p in private) for lib in expected) or
            any(app.resolve() / "Contents/Frameworks" != p.parent for p in private)):
        raise SystemExit(f"{binary.name}: external dependency or missing dyld verification")
    return process.stdout.strip(), len(set(private))


def check_playback(app, folder, headers, movie):
    """Use the exact build headers to compile an ephemeral, silent libmpv client."""
    frameworks = app / "Contents/Frameworks"
    libraries = list(frameworks.glob("libmpv.*.dylib"))
    if len(libraries) != 1:
        raise SystemExit("Expected a single bundled libmpv")
    test = Path(__file__).resolve().parents[1] / "Tests/ReleaseTests/playback.c"
    player = folder / "playback"
    subprocess.run(["xcrun", "clang", "-arch", "arm64", "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "-I", headers, test, libraries[0], "-Xlinker", "-rpath", "-Xlinker", frameworks,
                    "-o", player], check=True, timeout=60)
    data = movie.read_bytes()
    route = "/test%20clip.mp4?quality=auto&check=%2B%25"

    class Clip(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path != route:
                return self.send_error(404)
            self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    with ThreadingHTTPServer(("127.0.0.1", 0), Clip) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            for source, url in (("file", movie), ("HTTP", f"http://127.0.0.1:{server.server_port}{route}")):
                result, count = run_bundled(app, folder, player, url, playback=True)
                if result != "red=8":
                    raise SystemExit(f"Unexpected {source} playback result")
                print(f"ZIP libmpv {source}: 8 red frames, {count} bundled libraries")
        finally:
            server.shutdown()
            worker.join()


def smoke(app, folder, headers):
    """Opt-in only for a trusted build. Check the dynamic loader as well as otool."""
    helpers = app / "Contents/Helpers"
    movie = folder / "silent #100%.mp4"
    for tool, options in (
        ("ffmpeg", ["-nostdin", "-v", "error", "-f", "lavfi", "-i", "color=red:s=160x90:d=1",
                    "-c:v", "libx264", "-movflags", "+faststart", movie]),
        ("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=codec_name",
                     "-of", "csv=p=0", movie]),
    ):
        result, count = run_bundled(app, folder, helpers / tool, *options)
        if tool == "ffprobe" and result != "h264":
            raise SystemExit("Failed to read the H.264 test clip")
        print(f"ZIP {tool}: {count} bundled libraries")
    if headers:
        check_playback(app, folder, headers, movie)
    else:
        print("libmpv playback probe omitted. Supply --mpv-headers with the matching include directory.")


@contextmanager
def mount(path):
    subprocess.run(["hdiutil", "verify", path], check=True, stdout=subprocess.DEVNULL)
    # Never recursively delete a mountpoint, even if detach fails.
    folder = Path(tempfile.mkdtemp(prefix="srv-mount-"))
    modern = macho.version_key(platform.mac_ver()[0] or "0") >= (27, 0, 0)
    attach = (["diskutil", "image", "attach", "--readOnly", "--nobrowse", "--mountPoint"] if modern else
              ["hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint"])
    detach = ["diskutil", "eject"] if modern else ["hdiutil", "detach"]
    try:
        subprocess.run([*attach, folder, path], check=True, stdout=subprocess.DEVNULL)
        try:
            if not os.path.ismount(folder):
                raise SystemExit("Disk image did not mount at the requested location")
            yield folder
        finally:
            if os.path.ismount(folder):
                subprocess.run([*detach, folder], check=True)
    finally:
        if not os.path.ismount(folder) and folder.exists():
            folder.rmdir()


def check_volume_root(volume):
    applications = volume / "Applications"
    if not applications.is_symlink() or os.readlink(applications) != "/Applications":
        raise SystemExit("Missing Applications shortcut")
    if set(volume.iterdir()) != {applications, volume / APP}:
        raise SystemExit("Unexpected files at the DMG root")


def check_development_target(target, replacing_helpers=False):
    if target.suffix != ".app" or target.is_symlink():
        raise SystemExit("Expected a local .app development destination")
    if not target.exists():
        return
    tree(target)
    contents = target / "Contents"
    if (contents / "Frameworks").exists() or (contents / "Resources/Licenses").exists():
        raise SystemExit("Refusing to update a distribution with a development build")
    if (contents / "Helpers").exists() and not replacing_helpers:
        raise SystemExit("Set SRV_HELPERS_DIR explicitly to update a test app that contains helpers")


def install_development(app, target):
    """Validate the staged app, swap it as a whole, then verify at its final path."""
    if app.name != APP:
        raise SystemExit("Expected the development scratch app")
    tree(app)
    signature(app)
    if app.resolve() == target.resolve() and not target.is_symlink():
        return
    install(app.parent, target.parent.resolve(), [APP], lambda folder: signature(folder / target.name),
            development_name=target.name)


def validate_destination(source, destination, names, development_name=None):
    # A destination inside the app would recursively copy the incoming
    # bundle into itself. Replacing an ancestor also destroys the source.
    def key(path):
        # Resolve links, then also cover case and Unicode aliases on APFS.
        return Path(unicodedata.normalize("NFD", str(path.resolve())).casefold())

    root = key(destination)
    if (destination.is_symlink() or any(p.suffix == ".app" for p in (root, *root.parents)) or
            (not development_name and key(source) == root)):
        raise SystemExit("Unsafe distribution directory")
    for name in names:
        src = key(source / name)
        target = key(destination / (development_name or name))
        if root == src or src in root.parents or target == src or target in src.parents:
            raise SystemExit("Build source and destination products overlap")


def install(source, destination, names, check, *, hashes=None, development_name=None):
    """Replace only named products, keeping rollback copies until the final check."""
    validate_destination(source, destination, names, development_name)

    def product(name):
        return destination / (development_name or name)

    destination.mkdir(parents=True, exist_ok=True)
    lock = os.open(destination, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if development_name:
            check_development_target(product(APP), replacing_helpers=(source / APP / "Contents/Helpers").is_dir())
        for name in names:
            target = product(name)
            if target.is_symlink() or (target.exists() and not (
                    target.is_dir() if name == APP else target.is_file())):
                raise SystemExit(f"Refusing to replace an unexpected build product: {name}")
            if name == APP and target.exists():
                info = required(target / "Contents/Info.plist")
                if info.is_symlink() or (target / "Contents").is_symlink() or (
                        plistlib.loads(info.read_bytes()).get("CFBundleIdentifier") != BUNDLE_ID):
                    raise SystemExit("Refusing to replace an unrelated app")
        work = Path(tempfile.mkdtemp(dir=destination, prefix=".srv-dist-"))
        incoming, previous = work / "new", work / "old"
        incoming.mkdir()
        previous.mkdir()
        moved = []
        try:
            for name in names:
                src = source / name
                if name == CHECKSUMS and hashes is not None:
                    (incoming / name).write_text(hashes)
                elif src.is_dir():
                    shutil.copytree(src, incoming / name)
                else:
                    shutil.copyfile(src, incoming / name)
            for name in names:
                target = product(name)
                # SIGINT may arrive after rename has completed but before
                # Python executes the next statement. Record intent first.
                moved.append(name)
                if target.exists():
                    target.rename(previous / name)
                (incoming / name).rename(target)
            check(destination)
        except BaseException:
            for name in reversed(moved):
                target = product(name)
                if not (incoming / name).exists() and target.exists():
                    target.rename(incoming / name)
                if (previous / name).exists():
                    (previous / name).rename(target)
            shutil.rmtree(work)
            raise
        shutil.rmtree(work)
    finally:
        os.close(lock)


def archive_hashes(directory, archives):
    return "".join(f"{sha256(required(directory / name))}  {name}\n" for name in archives)


def verify_hashes(directory, require_dmg):
    recorded = required(directory / CHECKSUMS).read_text()
    # A ZIP-only check still verifies the digest of an accompanying DMG.
    # Only --dmg opts into actually mounting that image.
    archives = [ZIP, DMG] if require_dmg or recorded.count("\n") == 2 else [ZIP]
    if archive_hashes(directory, archives) != recorded:
        raise SystemExit("Archive checksum mismatch")
    return recorded


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, nargs="?", default=Path("dist"))
    parser.add_argument("--require-macos", metavar="VERSION")
    parser.add_argument("--smoke", action="store_true", help="Execute the trusted ZIP's FFmpeg and ffprobe")
    parser.add_argument("--mpv-headers", type=Path, metavar="DIR",
                        help="Compile and run local + loopback libmpv probes with --smoke")
    parser.add_argument("--dmg", action="store_true", help="Verify and mount the local image read-only")
    parser.add_argument("--stage-development", type=Path, metavar="APP",
                        help="Install a signed development app instead of verifying a distribution")
    parser.add_argument("--install-into", type=Path, help="After verification, update local build products")
    args = parser.parse_args()
    if args.stage_development:
        if args.install_into or args.smoke or args.dmg or args.require_macos or args.mpv_headers:
            parser.error("Cannot combine development staging and distribution checks")
        install_development(args.directory, args.stage_development)
        return
    if args.mpv_headers and not (args.smoke and (args.mpv_headers / "mpv/render.h").is_file()):
        parser.error("--mpv-headers needs --smoke and the matching libmpv header directory")
    source = args.directory.resolve()
    hashes = (archive_hashes(source, [ZIP, DMG] if args.dmg else [ZIP])
              if args.install_into else verify_hashes(source, args.dmg))
    files = verify_app(source / APP, args.require_macos)
    with tempfile.TemporaryDirectory(prefix="srv-verify-") as work:
        folder = Path(work).resolve()
        copy = extract_checked(source / APP, source / ZIP, folder)
        signature(copy)
        if args.smoke:
            smoke(copy, folder, args.mpv_headers)
    if args.dmg:
        with mount(required(source / DMG)) as volume:
            check_volume_root(volume)
            if tree(volume / APP) != files:
                raise SystemExit("DMG differs from the local app")
            signature(volume / APP)

    def check(directory):
        if verify_hashes(directory, args.dmg) != hashes:
            raise SystemExit("Archive checksum mismatch")
        if tree(directory / APP) != files:
            raise SystemExit("Installed app differs from the verified bundle")
        signature(directory / APP)

    if args.install_into:
        archives = [ZIP, DMG] if args.dmg else [ZIP]
        install(source, args.install_into, [APP, *archives, CHECKSUMS], check, hashes=hashes)
        if not args.dmg and (args.install_into / DMG).exists():
            print("An older DMG was left untouched. Use --dmg to rebuild it alongside the current ZIP.")
    print(hashes, end="")


if __name__ == "__main__":
    main()
