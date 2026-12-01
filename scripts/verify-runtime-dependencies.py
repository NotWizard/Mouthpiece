#!/usr/bin/env python3
"""Verify relocated Mach-O dependencies, including Python extension modules."""
from pathlib import Path
import re
import subprocess
import sys

root = Path(sys.argv[1]).resolve()
magic = {b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf"}


def macho(path):
    if not path.is_file():
        return False
    with path.open("rb") as stream:
        return stream.read(4) in magic


def run(*args):
    return subprocess.check_output(args, text=True)


def rpaths(path):
    return re.findall(r"cmd LC_RPATH\n\s+cmdsize \d+\n\s+path (.*?) \(offset", run("otool", "-l", str(path)))


count = 0
errors = []
for path in root.rglob("*"):
    if path.is_symlink() or not macho(path):
        continue
    count += 1
    loads = run("otool", "-l", str(path))
    minimums = re.findall(r"cmd LC_BUILD_VERSION\n\s+cmdsize \d+\n\s+platform \S+\n\s+minos ([\d.]+)", loads)
    minimums += re.findall(r"cmd LC_VERSION_MIN_MACOSX\n\s+cmdsize \d+\n\s+version ([\d.]+)", loads)
    if not minimums:
        errors.append(f"Missing macOS deployment target: {path.relative_to(root)}")
    for minimum in minimums:
        version = tuple((list(map(int, minimum.split('.'))) + [0, 0])[:3])
        if version > (15, 0, 0):
            errors.append(f"Runtime requires macOS {minimum}, above app minimum 15.0: {path.relative_to(root)}")
    if len(sys.argv) > 2:
        subprocess.run(["lipo", str(path), "-verify_arch", sys.argv[2]], check=True, stdout=subprocess.DEVNULL)
    executable_dirs = [path.parent]
    for parent in path.parents:
        if not parent.is_relative_to(root):
            break
        if any(item.suffix not in (".so", ".dylib") and macho(item) for item in parent.iterdir()):
            executable_dirs.append(parent)
    search = rpaths(path)
    for directory in executable_dirs:
        for executable in directory.iterdir():
            if executable.suffix not in (".so", ".dylib") and macho(executable):
                search += [entry.replace("@loader_path", str(directory)) for entry in rpaths(executable)]
    identifiers = run("otool", "-D", str(path)).splitlines()[1:]
    for dependency in re.findall(r"^\s+(.*?) \(compatibility version", run("otool", "-L", str(path)), re.M):
        if dependency in identifiers:  # LC_ID_DYLIB describes itself, not a dependency.
            continue
        if dependency.startswith(("/System/Library/", "/usr/lib/")):
            continue
        candidates = []
        for executable_dir in executable_dirs:
            def expand(value):
                return Path(value.replace("@loader_path", str(path.parent)).replace("@executable_path", str(executable_dir)))
            if dependency.startswith("@rpath/"):
                candidates += [expand(entry) / dependency[7:] for entry in search]
            else:
                candidates.append(expand(dependency))
        if not any(item.exists() and item.resolve().is_relative_to(root) for item in candidates):
            errors.append(f"Unresolved or external dependency: {path.relative_to(root)} -> {dependency}")
if errors:
    raise SystemExit("\n".join(errors))
print(f"Verified {count} relocated Mach-O files, macOS 15.0 compatibility and all non-system dependencies.")
