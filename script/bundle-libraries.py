#!/usr/bin/env python3
"""Embed the Homebrew playback dependency graph or audit a copied .app."""
import argparse
import re
import shutil
import subprocess
from pathlib import Path

SYSTEM = ("/usr/lib/", "/System/Library/")


def output(*args):
    return subprocess.check_output(args, text=True)


def links(path):
    lines = output("otool", "-arch", "arm64", "-L", path).splitlines()[1:]
    return [line.strip().split(" (compatibility version", 1)[0] for line in lines if line.strip()]


def runpaths(path):
    commands = output("otool", "-arch", "arm64", "-l", path)
    return re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.+?) \(offset", commands)


def locate(path, name):
    def expanded(value):
        return Path(value.replace("@loader_path", str(path.parent)))

    if name.startswith("@rpath/"):
        for directory in runpaths(path):
            candidate = expanded(directory) / name[len("@rpath/"):]
            if candidate.is_file():
                return candidate
    elif expanded(name).is_file():
        return expanded(name)
    raise SystemExit(f"Unresolved dependency of {path.name} → {name}")


def embed(roots, frameworks, cellar):
    # Traverse the originals before changing install names. An LC_RPATH
    # relative to the loader is meaningful only inside the original keg.
    queue = [(path, path) for path in roots]
    sources = {}
    formulae = set()
    while queue:
        original, target = queue.pop()
        changes = []
        for name in links(original):
            if name.startswith(SYSTEM):
                continue
            filename = Path(name).name
            if target.parent == frameworks and filename == target.name:
                continue  # LC_ID_DYLIB
            source = locate(original, name).resolve()
            try:
                formula, version = source.relative_to(cellar).parts[:2]
            except ValueError:
                raise SystemExit(f"Untracked non-Homebrew dependency → {source}")
            if not re.fullmatch(r"[a-z0-9][a-z0-9+@._-]*", formula):
                raise SystemExit(f"Unexpected formula name {formula}")
            formulae.add((formula, version))
            if filename in sources and sources[filename] != source:
                raise SystemExit(f"Conflicting libraries named {filename}")
            if filename not in sources:
                sources[filename] = source
                copied = frameworks / filename
                shutil.copyfile(source, copied)
                copied.chmod(0o755)
                queue.append((source, copied))
            rewritten = "@rpath/" + filename
            if name != rewritten:
                changes.extend(("-change", name, rewritten))
        if target.parent == frameworks:
            changes.extend(("-id", "@rpath/" + target.name))
        paths = runpaths(original)
        required = "@loader_path" if target.parent == frameworks else "@loader_path/../Frameworks"
        for entry in paths:
            if entry != required and not entry.startswith(SYSTEM):
                changes.extend(("-delete_rpath", entry))
        if required not in paths:
            changes.extend(("-add_rpath", required))
        if changes:
            result = subprocess.run(["install_name_tool", *changes, target], capture_output=True, text=True)
            if result.returncode:
                raise SystemExit(f"Rewriting {target.name} failed\n{result.stderr}")
    return sorted(formulae)


def verify(roots, frameworks):
    libraries = sorted(frameworks.glob("*.dylib"))
    if not any(lib.name.startswith("libmpv.") for lib in libraries):
        raise SystemExit("The app has no bundled libmpv")
    minimums = []
    for binary in roots + libraries:
        subprocess.run(["lipo", "-verify_arch", "arm64", binary], check=True)
        required = "@loader_path" if binary.parent == frameworks else "@loader_path/../Frameworks"
        paths = runpaths(binary)
        if required not in paths or any(p != required and not p.startswith(SYSTEM) for p in paths):
            raise SystemExit(f"Unexpected LC_RPATH in {binary.name} → {paths}")
        for name in links(binary):
            if name.startswith(SYSTEM):
                continue
            resolved = frameworks / Path(name).name
            if name != "@rpath/" + resolved.name or not resolved.is_file() or resolved.is_symlink():
                raise SystemExit(f"Missing or external dependency of {binary.name} → {name}")
        headers = output("otool", "-arch", "arm64", "-l", binary)
        minimum = re.search(r"\bminos ([\d.]+)", headers)
        minimums.append((binary.name, minimum[1] if minimum else "unknown"))
    return minimums


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--embed", type=Path, metavar="FORMULAE_LIST",
                        help="Embed into the unsigned staging directory before verification")
    args = parser.parse_args()
    contents = args.app / "Contents"
    frameworks = contents / "Frameworks"
    roots = [contents / "MacOS" / "SuperResVideoPlayer", contents / "Helpers" / "ffmpeg",
             contents / "Helpers" / "ffprobe"]
    if args.embed:
        cellar = Path(output("brew", "--cellar").strip()).resolve()
        formulae = embed(roots, frameworks, cellar)
        args.embed.write_text("".join(f"{name}\t{version}\n" for name, version in formulae))
    minimums = verify(roots, frameworks)
    if args.embed:
        report = contents / "Resources" / "Licenses" / "MachO-Minimums.tsv"
        report.write_text("image\tarm64-minos\n" + "".join(f"{name}\t{version}\n" for name, version in minimums))
    print(f"Verified arm64 and dependency closure of {len(minimums)} Mach-O files")
    versions = sorted(set(version for _, version in minimums))
    print("Declared macOS minimum versions in this bundle " + ", ".join(versions))


if __name__ == "__main__":
    main()
