#!/usr/bin/env python3
"""Stage a private arm64 playback runtime. Never install or link a keg."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile

import macho

LICENSE = re.compile(r"(?:LICEN[CS]E|COPYING|COPYRIGHT|NOTICE|A?L?GPL-).*", re.I)


def notice(name):
    return LICENSE.fullmatch(name) or re.fullmatch(r"AUTHORS(?:\.\w+)?", name, re.I)


DYLIB = re.compile(r"[a-zA-Z0-9+._-]+\.dylib")
TARGET = ["--formula", "--os=tahoe", "--arch=arm"]
PRIMARY = {
    "mpv": {"LICENSE.GPL": "mpv-GPL.txt", "LICENSE.LGPL": "mpv-LGPL.txt"},
    "ffmpeg": {"LICENSE.md": "FFmpeg-LICENSE.md",
               **{f"COPYING.{n}": f"FFmpeg-COPYING.{n}.txt" for n in ("GPLv2", "GPLv3", "LGPLv2.1", "LGPLv3")}},
}
COLUMNS = ("formula", "installed-version", "declared-license", "homepage", "source-url",
           "source-sha256", "source-revision", "bottle-sha256", "recipe-sha256")


FILE_COLUMNS = ("path", "formula", "installed-version", "sha256")


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as file:
        for block in iter(lambda: file.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def unpack(path, formula, cellar):
    """Do not install bottles, run recipes, or trust archive paths and links."""
    root = None
    with tarfile.open(path, "r:gz") as archive:
        for item in archive:
            parts = item.name.rstrip("/").split("/")
            if parts[0] != formula or any(part in ("", ".", "..") for part in parts):
                raise SystemExit(f"Unsafe entry in {formula} bottle")
            if len(parts) == 1 and item.isdir():
                continue
            if len(parts) < 2 or not macho.VERSION.fullmatch(parts[1]):
                raise SystemExit(f"Invalid {formula} keg version")
            keg = cellar / formula / parts[1]
            if root is not None and root != keg:
                raise SystemExit(f"Multiple {formula} kegs in one bottle")
            root = keg
            name = "/".join(parts[2:])
            library = len(parts) == 4 and parts[2] == "lib" and DYLIB.fullmatch(parts[3])
            if not (library or name in ("sbom.spdx.json", f".brew/{formula}.rb") or
                    (len(parts) == 3 and notice(name)) or
                    (formula == "mpv" and re.fullmatch(r"include/mpv/[a-z0-9_]+\.h", name)) or
                    (formula == "ffmpeg" and name in ("bin/ffmpeg", "bin/ffprobe"))):
                continue
            target = keg / name
            if target.is_symlink() or target.exists():
                raise SystemExit(f"Duplicate {formula} entry {name}")
            target.parent.mkdir(parents=True, exist_ok=True)
            if item.issym() and library and DYLIB.fullmatch(item.linkname):
                target.symlink_to(item.linkname)
            elif item.isfile() and 0 <= item.size <= 512 * 1024 * 1024:
                with archive.extractfile(item) as source, target.open("xb") as out:
                    shutil.copyfileobj(source, out)
            else:
                raise SystemExit(f"Unexpected {formula} entry {name}")
    if root is None or not root.is_dir():
        raise SystemExit(f"Empty {formula} keg")
    return root


def metadata(keg):
    """Take provenance from this exact version, not mutable brew info."""
    name, version = keg.parent.name, keg.name
    recipe = (keg / ".brew" / f"{name}.rb").read_text()
    data = json.loads((keg / "sbom.spdx.json").read_text())["packages"][0]
    license_id = data.get("licenseConcluded", "")
    url = data.get("downloadLocation", "")
    checksum = next((v["checksumValue"] for v in data.get("checksums", []) if v["algorithm"] == "SHA256"), "")
    homepage = re.search(r'^\s*homepage "(https?://[^"]+)"', recipe, re.M)
    rev = re.search(r'^\s*revision: "([0-9a-f]{40})"', recipe, re.M) if url.endswith(".git") else None
    if (data.get("name") != name or data.get("versionInfo") != re.sub(r"_\d+$", "", version) or
            not license_id or license_id in ("NONE", "NOASSERTION") or not homepage or
            not url.startswith(("https://", "http://")) or url not in recipe or
            not (rev or (re.fullmatch("[0-9a-f]{64}", checksum) and checksum in recipe))):
        raise SystemExit(f"Unverified formula metadata: {name} {version}")
    row = (name, version, license_id, homepage[1], url, "" if rev else checksum, rev[1] if rev else "")
    if any(any(c in text for c in "\t\r\n") for text in row):
        raise SystemExit(f"Malformed license metadata: {name}")
    return row


def notices(cellar, formulae, licenses, bottles, owners):
    lines = ["\t".join(COLUMNS)]
    for name, version in formulae:
        keg = cellar / name / version
        recipe = keg / ".brew" / f"{name}.rb"
        row = (*metadata(keg), bottles.get(name, ""), sha256(recipe))
        lines.append("\t".join(row))
        directory = licenses / "Homebrew" / f"{name}-{version}"
        directory.mkdir(parents=True)
        shutil.copyfile(recipe, directory / "formula.rb.txt")
        for f in keg.iterdir():
            if notice(f.name) and f.is_file() and not f.is_symlink():
                shutil.copyfile(f, directory / f.name)
        if not any(LICENSE.fullmatch(p.name) and p.stat().st_size for p in directory.iterdir()):
            raise SystemExit(f"No installed license or notice for {name} {version}")
        for file in directory.iterdir():
            owners[file] = (name, version)
        for filename, copy in PRIMARY.get(name, {}).items():
            shutil.copyfile(directory / filename, licenses / copy)
    (licenses / "Homebrew-Formulae.tsv").write_text("\n".join(lines) + "\n")


class Bottles:
    """Resolve only reachable playback images, never arbitrary formula names from a shell."""
    def __init__(self, cellar):
        self.cellar = cellar
        self.kegs = {}
        self.digests = {}

    def get(self, name):
        if not macho.FORMULA.fullmatch(name):
            raise SystemExit("Invalid brew formula")
        if name not in self.kegs:
            # Let Homebrew validate the bottle using its own API metadata.
            subprocess.run(["brew", "fetch", *TARGET, name], check=True)
            path = Path(macho.output("brew", "--cache", *TARGET, name).strip())
            if not path.is_file() or not re.search(r"\.arm64_tahoe\.bottle(?:\.\d+)?\.tar\.gz$", path.name):
                raise SystemExit(f"Missing arm64_tahoe bottle for {name}")
            self.digests[name] = sha256(path)
            self.kegs[name] = unpack(path, name, self.cellar)
        return self.kegs[name]

    def locate(self, image, name):
        match = re.fullmatch(r"@@HOMEBREW_PREFIX@@/opt/([^/]+)/lib/([^/]+)", name)
        if match:
            return self.get(match[1]) / "lib" / match[2]
        match = re.fullmatch(r"@@HOMEBREW_CELLAR@@/([^/]+)/([^/]+)/lib/([^/]+)", name)
        if match:
            keg = self.get(match[1])
            if keg.name == match[2]:
                return keg / "lib" / match[3]
        if name.startswith(("@loader_path/", "@rpath/")):
            return macho.locate(image, name)
        raise SystemExit(f"Unresolved bottle dependency: {image.name} → {name}")


def prepare(output, temp, tahoe):
    frameworks = output / "Frameworks"
    helpers = output / "Helpers"
    for directory in (frameworks, helpers):
        directory.mkdir()
    if tahoe:
        cellar = temp / "Cellar"
        source = Bottles(cellar)
        mpv, ffmpeg = source.get("mpv"), source.get("ffmpeg")
    else:
        cellar = Path(macho.output("brew", "--cellar").strip()).resolve()
        mpv, ffmpeg = (Path(macho.output("brew", "--prefix", name).strip()).resolve() for name in PRIMARY)
    shutil.copytree(mpv / "include/mpv", output / "include/mpv")
    roots = [helpers / name for name in ("ffmpeg", "ffprobe")]
    for tool in roots:
        shutil.copyfile(ffmpeg / "bin" / tool.name, tool)
        tool.chmod(0o755)
    main_library = (mpv / "lib/libmpv.dylib").resolve(strict=True)
    owners = {tool: ("ffmpeg", ffmpeg.name) for tool in roots}
    formulae = macho.embed(roots, frameworks, cellar, explicit=[main_library], owners=owners,
                           resolver=source.locate if tahoe else macho.locate)
    minimums = macho.verify(roots, frameworks, explicit=[frameworks / main_library.name],
                           require_macos="26.0" if tahoe else None)
    notices(cellar, formulae, output / "Licenses", source.digests if tahoe else {}, owners)
    for image in roots + sorted(frameworks.iterdir()):
        subprocess.run(["codesign", "--force", "--sign", "-", image], check=True, stdout=subprocess.DEVNULL)
    # Bind each relocated, signed image and accompanying notice to its keg.
    rows = ["\t".join(FILE_COLUMNS)]
    for file, (name, version) in sorted(owners.items()):
        relative = str(file.relative_to(output))
        if any(c in relative for c in "\t\r\n"):
            raise SystemExit(f"Invalid file name for {name}")
        rows.append("\t".join((relative, name, version, sha256(file))))
    (output / "Licenses/Runtime-Files.tsv").write_text("\n".join(rows) + "\n")
    (output / "libmpv.dylib").symlink_to("Frameworks/" + main_library.name)
    print(f"Staged {len(minimums)} images from {len(formulae)} formulae")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="New directory outside the checkout")
    parser.add_argument("--tahoe", action="store_true",
                        help="Fetch Apple Silicon macOS 26 bottles through brew, without installing them")
    args = parser.parse_args()
    dest = args.output.absolute()
    if dest.exists() or dest.is_symlink():
        raise SystemExit("Choose a new directory, existing runtimes are never replaced")
    os.environ.update(HOMEBREW_NO_AUTO_UPDATE="1", HOMEBREW_NO_ANALYTICS="1")
    with tempfile.TemporaryDirectory(dir=dest.parent) as work:
        temp = Path(work)
        runtime = temp / "Runtime"
        runtime.mkdir()
        prepare(runtime, temp, args.tahoe)
        runtime.rename(dest)


if __name__ == "__main__":
    main()
