#!/usr/bin/env python3
"""Copy, relocate and audit the arm64 macOS playback dependency graph."""
import re
import shutil
import subprocess
from pathlib import Path

SYSTEM = ("/usr/lib/", "/System/Library/")


def output(*args):
    return subprocess.check_output(args, text=True)


FORMULA = re.compile(r"[a-z0-9][a-z0-9+@._-]*")
VERSION = re.compile(r"[A-Za-z0-9][A-Za-z0-9+@._-]*")


def system(name):
    return name.startswith(SYSTEM) and ".." not in Path(name).parts


def version_key(version):
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", version):
        raise SystemExit(f"Invalid macOS version: {version}")
    parts = tuple(int(x) for x in version.split("."))
    return parts + (0,) * (3 - len(parts))


def info(path):
    # otool -L conflates LC_ID_DYLIB with an actual dependency. Commands
    # let us check each ID, including a wrong ID with a matching basename.
    headers = output("otool", "-arch", "arm64", "-l", path)
    identifier = minimum = None
    dependencies, paths = [], []
    for block in re.split(r"(?m)^Load command \d+\n", headers)[1:]:
        command = block.split()[1]
        if command == "LC_BUILD_VERSION":
            if not re.search(r"\bplatform (?:1|macos|MACOS)\s", block):
                raise SystemExit(f"Non-macOS image: {path.name}")
            minimum = re.search(r"\bminos ([\d.]+)", block)[1]
        elif command == "LC_DYLD_ENVIRONMENT":
            raise SystemExit(f"Unexpected dyld environment: {path.name}")
        elif command == "LC_RPATH" or command.endswith("_DYLIB"):
            match = re.search(r"\n\s*(?:name|path) (.+?) \(offset \d+\)", block)
            if not match:
                raise SystemExit(f"Malformed {command} in {path.name}")
            if command == "LC_RPATH":
                paths.append(match[1])
            elif command == "LC_ID_DYLIB":
                identifier = match[1]
            else:
                dependencies.append(match[1])
    if not minimum:
        raise SystemExit(f"Missing arm64 macOS deployment target: {path.name}")
    return identifier, dependencies, paths, minimum


def locate(path, name):
    def expanded(value):
        return Path(value.replace("@loader_path", str(path.parent)))

    if name.startswith("@rpath/"):
        for directory in info(path)[2]:
            candidate = expanded(directory) / name[len("@rpath/"):]
            if candidate.is_file():
                return candidate
    elif expanded(name).is_file():
        return expanded(name)
    raise SystemExit(f"Unresolved dependency of {path.name} → {name}")


def embed(roots, frameworks, cellar, *, explicit=(), resolver=locate, owners=None):
    # Traverse the originals before changing install names. An LC_RPATH
    # relative to the loader is meaningful only inside the original keg.
    queue = [(path, path) for path in roots]
    sources = {}
    formulae = set()

    def include(source, filename):
        if not re.fullmatch(r"[A-Za-z0-9+._-]+\.dylib", filename):
            raise SystemExit(f"Unsafe dylib name: {filename}")
        source = source.resolve(strict=True)
        try:
            formula, version = source.relative_to(cellar).parts[:2]
        except ValueError:
            raise SystemExit(f"Untracked non-Homebrew dependency → {source}")
        if not FORMULA.fullmatch(formula) or not VERSION.fullmatch(version):
            raise SystemExit(f"Unexpected Homebrew path {source}")
        if filename in sources:
            if sources[filename] != source:
                raise SystemExit(f"Conflicting libraries named {filename}")
            return
        formulae.add((formula, version))
        sources[filename] = source
        copied = frameworks / filename
        if owners is not None:
            owners[copied] = (formula, version)
        with source.open("rb") as src, copied.open("xb") as dst:
            shutil.copyfileobj(src, dst)
        copied.chmod(0o755)
        queue.append((source, copied))

    for source in explicit:
        include(source, source.name)
    while queue:
        original, target = queue.pop()
        changes = []
        _, dependencies, paths, _ = info(original)
        for name in dependencies:
            if system(name):
                continue
            filename = Path(name).name
            include(resolver(original, name), filename)
            rewritten = "@rpath/" + filename
            if name != rewritten:
                changes.extend(("-change", name, rewritten))
        rewrite(target, paths, changes, library=target.parent == frameworks)
    return sorted(formulae)


def rewrite(target, paths, changes, *, library):
    if library:
        changes.extend(("-id", "@rpath/" + target.name))
    required = "@loader_path" if library else "@loader_path/../Frameworks"
    for entry in paths:
        if entry != required and not system(entry):
            changes.extend(("-delete_rpath", entry))
    if required not in paths:
        changes.extend(("-add_rpath", required))
    if changes:
        result = subprocess.run(["install_name_tool", *changes, target], capture_output=True, text=True)
        if result.returncode:
            raise SystemExit(f"Rewriting {target.name} failed\n{result.stderr}")


def verify(roots, frameworks, *, explicit=(), require_macos=None):
    if frameworks.is_symlink() or not frameworks.is_dir():
        raise SystemExit("Expected a local Frameworks directory")
    libraries = sorted(frameworks.iterdir())
    if not any(lib.name.startswith("libmpv.") for lib in libraries):
        raise SystemExit("The app has no bundled libmpv")
    minimums = []
    pending = list(roots) + list(explicit)
    seen = set()
    while pending:
        binary = pending.pop()
        if binary in seen:
            continue
        seen.add(binary)
        if binary.is_symlink() or not binary.is_file():
            raise SystemExit(f"Missing or linked image: {binary.name}")
        if output("lipo", "-archs", binary).strip() != "arm64":
            raise SystemExit(f"Expected a single arm64 slice: {binary.name}")
        identifier, dependencies, paths, minimum = info(binary)
        library = binary.parent == frameworks
        if identifier != ("@rpath/" + binary.name if library else None):
            raise SystemExit(f"Unexpected LC_ID_DYLIB in {binary.name}: {identifier}")
        required = "@loader_path" if library else "@loader_path/../Frameworks"
        if paths.count(required) != 1 or any(p != required and not system(p) for p in paths):
            raise SystemExit(f"Unexpected LC_RPATH in {binary.name} → {paths}")
        for name in dependencies:
            if system(name):
                continue
            resolved = frameworks / Path(name).name
            if name != "@rpath/" + resolved.name or not re.fullmatch(r"[A-Za-z0-9+._-]+\.dylib", resolved.name):
                raise SystemExit(f"External dependency of {binary.name} → {name}")
            pending.append(resolved)
        if require_macos and version_key(minimum) > version_key(require_macos):
            raise SystemExit(f"{binary.name} requires macOS {minimum}, above {require_macos}")
        minimums.append((binary.name, minimum))
    orphaned = set(libraries) - seen
    if orphaned:
        raise SystemExit("Unused or unexpected files in Frameworks: " + ", ".join(p.name for p in sorted(orphaned)))
    by_name = dict(minimums)
    return [(path.name, by_name[path.name]) for path in list(roots) + libraries]


def minimum_report(minimums):
    return "image\tarm64-minos\n" + "".join(f"{name}\t{version}\n" for name, version in minimums)
