#!/usr/bin/env python3
"""Refuse a desktop app that carries provider code.

The release signer (sign-desktop-app.py) signs every Mach-O file in the desktop
app with Electron's runtime exceptions (desktop-app/resources/entitlements.mac.plist:
JIT, unsigned executable memory, no library validation). A provider executable
signed that way would run with those exceptions and without the provider's own
entitlements. The provider ships only as its own signed app; the desktop app
attaches to the installed one. Only a local preview build
(desktop-app/scripts/package-preview.mjs) bundles a provider runtime, and it
signs that runtime itself.

A release app passes when:
  - it has no Contents/Resources/preview-runtime;
  - its Mach-O files are the bundle executable named by Info.plist, or lie
    under Contents/Frameworks, where Electron puts its helpers and frameworks;
  - no Mach-O file holds a provider marker: the provider's Swift module name or
    its application identifier, which every provider executable embeds.

The markers recognise provider builds from this repository, not code built to
evade them; the location rule is what keeps any other executable out.

usage: desktop_app_code.py APP
"""
import mmap
import os
from pathlib import Path
import plistlib
import sys
from xml.parsers.expat import ExpatError

# Thin and universal Mach-O files, in either byte order.
MACHO_MAGICS = {bytes.fromhex(magic) for magic in (
    "feedface", "cefaedfe", "feedfacf", "cffaedfe", "cafebabe", "bebafeca", "cafebabf", "bfbafeca")}
PREVIEW_RUNTIME = Path("Contents/Resources/preview-runtime")
CODE_DIRECTORY = Path("Contents/Frameworks")
PROVIDER_MARKERS = (b"ProviderCore", b"io.darkbloom.provider")


def is_macho(path):
    with path.open("rb") as stream:
        return stream.read(4) in MACHO_MAGICS


def bundle_executable(app):
    try:
        with (app / "Contents/Info.plist").open("rb") as stream:
            info = plistlib.load(stream)
    except (OSError, ValueError, ExpatError) as error:
        raise ValueError(f"Cannot read the bundle executable of {app}: {error}") from error
    name = info.get("CFBundleExecutable") if isinstance(info, dict) else None
    if not isinstance(name, str) or not name or "/" in name:
        raise ValueError(f"Invalid bundle executable in {app}: {name!r}")
    return Path("Contents/MacOS") / name


def provider_marker(path):
    if path.stat().st_size == 0:
        return None
    with path.open("rb") as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as data:
        return next((marker for marker in PROVIDER_MARKERS if data.find(marker) != -1), None)


def provider_code(app):
    """Every reason the app is refused, as text; empty when it carries no provider code."""
    contents = app / "Contents"
    if app.suffix != ".app" or app.is_symlink() or not contents.is_dir():
        raise ValueError(f"Not an app bundle: {app}")
    problems = []
    if os.path.lexists(app / PREVIEW_RUNTIME):
        problems.append(f"{PREVIEW_RUNTIME}: a release app cannot carry the local preview runtime")
    executable = bundle_executable(app)
    # Symbolic links are not followed: the files they name are checked at their real path.
    for directory, names, files in os.walk(contents):
        root = Path(directory)
        names[:] = sorted(name for name in names if not (root / name).is_symlink())
        for name in sorted(files):
            path = root / name
            if path.is_symlink() or not is_macho(path):
                continue
            relative = path.relative_to(app)
            if relative != executable and CODE_DIRECTORY not in relative.parents:
                problems.append(f"{relative}: executable code outside {executable} and {CODE_DIRECTORY}")
            marker = provider_marker(path)
            if marker:
                problems.append(f"{relative}: provider executable (contains {marker.decode()})")
    return problems


def refuse_provider_code(app):
    problems = provider_code(app)
    if problems:
        raise ValueError("The desktop app carries provider code:\n  " + "\n  ".join(problems))


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__.strip().splitlines()[-1])
    try:
        refuse_provider_code(Path(sys.argv[1]))
    except ValueError as error:
        sys.exit(str(error))


if __name__ == "__main__":
    main()
