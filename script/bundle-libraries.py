#!/usr/bin/env python3
"""Embed the Homebrew playback dependency graph or audit a copied .app."""
import argparse
import shutil
from pathlib import Path

from macho import info, minimum_report, rewrite, verify


def require_fresh_bundle(app):
    """Only the packager's unsigned, private staging tree may be rewritten."""
    contents = app / "Contents"
    for path in (app, contents, contents / "MacOS", contents / "Resources"):
        if path.is_symlink() or not path.is_dir():
            raise SystemExit(f"Missing or linked staging directory: {path}")
    binary = contents / "MacOS/SuperResVideoPlayer"
    if binary.is_symlink() or not binary.is_file() or binary.stat().st_nlink != 1:
        raise SystemExit("Expected a private copy of the main executable")
    for name in ("Helpers", "Frameworks", "Resources/Licenses", "_CodeSignature"):
        path = contents / name
        if path.exists() or path.is_symlink():
            raise SystemExit(f"Refusing to overwrite an existing bundle entry: {name}")


def copy_runtime(runtime, contents, binary):
    _, dependencies, paths, _ = info(binary)
    if str(runtime / "Frameworks") not in paths or not any(
            name.startswith("@rpath/libmpv.") for name in dependencies):
        raise SystemExit("The executable did not link to the selected private libmpv runtime")
    for folder in ("Frameworks", "Helpers", "Licenses"):
        source = runtime / folder
        if source.is_symlink() or any(path.is_symlink() for path in source.rglob("*")):
            raise SystemExit(f"Unexpected symlink in runtime {folder}")
        parent = contents / "Resources" if folder == "Licenses" else contents
        shutil.copytree(source, parent / folder)
    rewrite(binary, paths, [], library=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--runtime", type=Path, help="Stage prepared libraries into a new unsigned bundle")
    parser.add_argument("--require-macos", metavar="VERSION", help="Reject images with a higher deployment target")
    args = parser.parse_args()
    contents = args.app / "Contents"
    frameworks = contents / "Frameworks"
    roots = [contents / "MacOS" / "SuperResVideoPlayer", contents / "Helpers" / "ffmpeg",
             contents / "Helpers" / "ffprobe"]
    if args.runtime:
        require_fresh_bundle(args.app)
        copy_runtime(args.runtime, contents, roots[0])
    minimums = verify(roots, frameworks, require_macos=args.require_macos)
    if args.runtime:
        report = contents / "Resources" / "Licenses" / "MachO-Minimums.tsv"
        with report.open("x") as file:
            file.write(minimum_report(minimums))
    print(f"Verified arm64 and dependency closure of {len(minimums)} Mach-O files")
    versions = sorted(set(version for _, version in minimums))
    print("Declared macOS minimum versions in this bundle " + ", ".join(versions))


if __name__ == "__main__":
    main()
