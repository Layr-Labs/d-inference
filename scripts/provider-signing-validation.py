#!/usr/bin/env python3
import argparse
import base64
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import stat
import subprocess
import tarfile
import unicodedata

from provider_release_identity import DOCUMENT, for_source, identity

TEAM = "SLDQ2GJ6TL"
APP_ID = "io.darkbloom.provider"
MAX_ARCHIVE_BYTES = 2 << 30
MAX_MEMBER_BYTES = 512 << 20
MAX_TOTAL_BYTES = 2 << 30
MAX_ARCHIVE_MEMBERS = 16_384
# The cluster helpers the installed provider launches from
# Darkbloom.app/Contents/Helpers (the default worker path of a cluster setup),
# with the two files they load beside themselves.
CLUSTER_HELPER_EXECUTABLES = ("darkbloom-cluster-worker", "darkbloom-cluster-plan")
CLUSTER_HELPER_RESOURCES = ("mlx.metallib", "pagedattention.metal")
FAN_HELPER = "darkbloom-fan-helper"
# The mode of every executable the app ships. The final release check and the
# installer refuse a fan helper with any other mode.
EXECUTABLE_MODE = 0o755
SIGNING_ENTITLEMENTS = ("entitlements.plist", "entitlements-enclave.plist", "entitlements-cluster-worker.plist",
                        "entitlements-fan-helper.plist")
# The first four bytes of a thin (either byte order) or universal (32- or
# 64-bit, either byte order) Mach-O file.
MACHO_MAGICS = {bytes.fromhex(magic) for magic in ("cffaedfe", "cefaedfe", "feedfacf", "feedface",
                                                  "cafebabe", "bebafeca", "cafebabf", "bfbafeca")}
# The only files in Contents/MacOS or Contents/Helpers that are not thin arm64
# executables: the Metal library and paged-attention source the CLI and the
# cluster helpers load. Each must be a regular file with no execute bit and its
# own form, never a Mach-O file; both Metal libraries must be present.
METALLIB_MAGIC = b"MTLB"
REVIEWED_DATA_FILES = {"Contents/MacOS/mlx.metallib": "metallib", "Contents/Helpers/mlx.metallib": "metallib",
                       "Contents/Helpers/pagedattention.metal": "source"}
REQUIRED_DATA_FILES = ("Contents/MacOS/mlx.metallib", "Contents/Helpers/mlx.metallib")
DEBUG_TASK_ENTITLEMENTS = ("get-task-allow", "com.apple.security.get-task-allow")
# The hardened runtime's exception entitlements (allow-jit,
# allow-unsigned-executable-memory, allow-dyld-environment-variables,
# disable-library-validation, disable-executable-page-protection, debugger and
# any later one) all share this prefix. No shipped executable may carry one.
RUNTIME_EXCEPTION_PREFIX = "com.apple.security.cs."
# Apple's platform restrictions (Enhanced Security), in the form Xcode writes
# for macOS 26.4 and later, at Apple's only documented level "2": with these keys
# the kernel sets the executable's platform-restrictions version to 2 and reports
# its Mach IPC policy at level V2 (0x303 on macOS 27 for an ad hoc test copy).
# From V1, while SIP is on, no one may give it an exception handler that is sent
# its task port. Kernels before macOS 26.4 do not read these keys. Every shipped
# executable must carry exactly this configuration, guard objects off
# (scripts/check-platform-restrictions.sh checks the running result).
HARDENED_PROCESS_ENTITLEMENT = "com.apple.security.hardened-process"
ENHANCED_SECURITY_VERSION_ENTITLEMENT = "com.apple.security.hardened-process.enhanced-security-version-string"
PLATFORM_RESTRICTIONS_ENTITLEMENT = "com.apple.security.hardened-process.platform-restrictions-string"
NO_GUARD_OBJECTS_ENTITLEMENT = "com.apple.security.hardened-process.no-guard-objects"
CHECKED_ALLOCATIONS_SOFT_MODE_ENTITLEMENT = "com.apple.security.hardened-process.checked-allocations.soft-mode"
FORBIDDEN_LINKED_DYLIBS = ("AppKit.framework", "HIToolbox.framework", "Carbon.framework",
                           "GPUToolsCapture.framework", "MetalTools.framework")
# The serving CLI registers for APNs in its own process under NSApplication, as
# 0.10.28 does (provider-swift/Sources/darkbloom/ProviderAppKitHost.swift), so
# the main CLI alone may link AppKit directly. The other frameworks above stay
# refused for it, and AppKit stays refused for every other executable.
CLI_PERMITTED_FRAMEWORKS = ("AppKit.framework",)
# The main CLI's names: the SwiftPM product and each environment's packaged name.
CLI_NAMES = frozenset([DOCUMENT["swiftProducts"]["cli"]]
                      + [names["cliName"] for names in DOCUMENT["environments"].values()])
DYLIB_LINE = re.compile(r"[ \t]+(\S.*?) \(compatibility version [0-9]+\.[0-9]+\.[0-9]+, "
                        r"current version [0-9]+\.[0-9]+\.[0-9]+(?:, (?:weak|reexport|upward|lazy))?\)")
ENHANCED_SECURITY_VERSION = "2"
PLATFORM_RESTRICTIONS_LEVEL = "2"
# The hardened runtime's CodeDirectory flag (CS_RUNTIME).
HARDENED_RUNTIME_FLAG = 0x10000
# The Developer ID team every shipped executable is signed by (dev, staging and production).
RELEASE_TEAM_IDENTIFIER = "SLDQ2GJ6TL"
# The certificate authority keys a release accepts for its coordinator connections
# (docs/architecture/security/encryption.md, Coordinator connection).
PINNED_AUTHORITIES_SOURCE = (Path(__file__).resolve().parent.parent
                             / "provider-swift/Sources/ProviderCore/Coordinator/CoordinatorPinnedAuthorities.swift")
PIN_ENTRY = re.compile(r'\(\s*"([^"]+)",\s*"([A-Za-z0-9+/]{43}=)",\s*((?:"[A-Za-z0-9+/=]+"\s*\+?\s*)+),\s*(true|false)\s*\)')
# Launch constraints (xnu osfmk/kern/cs_blobs.h CSSLOT_LAUNCH_CONSTRAINT_SELF,
# _PARENT, _RESPONSIBLE and CSSLOT_LIBRARY_CONSTRAINT): AMFI evaluates them
# when the kernel executes the image (xnu security/mac_process.c
# mac_proc_check_launch_constraints), the parent one against the process that
# started it. The cluster worker carries only a parent constraint: the kernel
# starts it only from the provider's own Developer ID executable, which every
# environment signs as io.darkbloom.provider. No other shipped executable
# carries any (the CLI runs from terminals, the planner over SSH, the enclave
# helper from the installer, the fan helper under sudo).
LAUNCH_CONSTRAINT_SLOTS = {8: "self", 9: "parent", 10: "responsible", 11: "library"}
LAUNCH_CONSTRAINT_MAGIC = 0xFADE8181
DEVELOPER_ID_VALIDATION_CATEGORY = 6
CONSTRAINED_EXECUTABLES = {"Contents/Helpers/darkbloom-cluster-worker": "parent"}


def worker_parent_constraint(team):
    """The facts the cluster worker's parent must satisfy (Apple, "Defining
    launch environment and library constraints")."""
    return {"team-identifier": team, "signing-identifier": APP_ID,
            "validation-category": DEVELOPER_ID_VALIDATION_CATEGORY}


PACKAGED_KEYS = ["cliName", "enclaveName", "appBundleName", "appDisplayName"]


def packaging(document, version):
    """Names the stage step packages, from the candidate's own identity. The
    unsigned manifest records them, so unpack and receipt use the same set."""
    names = identity(version, document)
    return {**{key: names[key] for key in PACKAGED_KEYS},
            "products": {"cli": document["swiftProducts"]["cli"],
                         "enclave": document["swiftProducts"]["enclave"]}}


def recorded_packaging(manifest):
    # An unsigned build staged before the manifest recorded names (a retained
    # build for recovery) packaged this tooling's names for its version.
    value = manifest.get("packaging", packaging(DOCUMENT, manifest.get("version", "")))
    names = [value.get(key) for key in PACKAGED_KEYS] if isinstance(value, dict) else [None]
    products = value.get("products") if isinstance(value, dict) else None
    if isinstance(products, dict):
        names += [products.get("cli"), products.get("enclave")]
    if not isinstance(products, dict) or not all(
            isinstance(name, str) and name and "/" not in name and name not in {".", ".."}
            and not name.startswith(".") for name in names):
        raise ValueError("Unsigned manifest has no valid packaged names")
    return value


def executables(packaged):
    """(SwiftPM product, packaged executable) pairs."""
    return [(packaged["products"]["cli"], packaged["cliName"]),
            (packaged["products"]["enclave"], packaged["enclaveName"])]


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def inventory(root):
    files = {}
    for path in sorted(root.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"Unexpected package symlink: {path}")
        if path.is_file():
            files[str(path.relative_to(root))] = {
                "sha256": sha256(path), "bytes": path.stat().st_size,
            }
    return files


def write_json(path, value):
    with path.open("x") as destination:
        json.dump(value, destination, indent=2)
        destination.write("\n")


def stage(arguments):
    root = arguments.output
    root.mkdir(parents=True, exist_ok=False)
    names = packaging(for_source(arguments.source), arguments.version)
    app = root / names["appBundleName"]
    binaries = app / "Contents/MacOS"
    helpers = app / "Contents/Helpers"
    resources = app / "Contents/Resources/darkbloom-runtime-capabilities"
    for path in [binaries, helpers, resources, root / "validation-inputs"]:
        path.mkdir(parents=True)
    # The SwiftPM products keep their names; a dev release renames them here.
    for product, name in executables(names):
        copy_executable(arguments.bin / product, binaries / name)
    copy_executable(arguments.bin / FAN_HELPER, helpers / FAN_HELPER)
    shutil.copy2(arguments.metallib, binaries / "mlx.metallib")
    stage_cluster_helpers(arguments.cluster_helpers, helpers)
    (resources / "fan-helper-v1").write_text("1\n")
    info = {
        "CFBundleIdentifier": APP_ID, "CFBundleExecutable": names["cliName"],
        "CFBundleName": names["appDisplayName"], "CFBundleVersion": arguments.version,
        "CFBundleShortVersionString": arguments.version,
        "CFBundlePackageType": "APPL", "LSMinimumSystemVersion": "14.0",
        "MetalCaptureEnabled": False,
        "NSLocalNetworkUsageDescription": "Darkbloom connects to the other Macs of your cluster over the "
                                          "Thunderbolt link to serve models together.",
    }
    with (app / "Contents/Info.plist").open("wb") as output:
        plistlib.dump(info, output)
    for name in SIGNING_ENTITLEMENTS:
        shutil.copy2(arguments.source / "provider-swift" / name, root / "validation-inputs" / name)
    subprocess.run([
        "bash", str(Path(__file__).resolve().parent / "stage-swiftpm-resource-bundles.sh"),
        str(arguments.bin), str(app), str(root / "validation-inputs/resource-bundles.txt"),
    ], check=True)
    check_cluster_helpers(app)
    check_executable_modes(app, names)
    source_sha = subprocess.check_output(
        ["git", "rev-parse", "HEAD"], cwd=arguments.source, text=True).strip()
    submodules = subprocess.check_output(
        ["git", "submodule", "status", "--recursive"], cwd=arguments.source, text=True).splitlines()
    write_json(root / "unsigned-files.json", {
        "schema": 1, "source_sha": source_sha, "version": arguments.version,
        "submodules": submodules, "packaging": names, "files": inventory(root),
    })


def unpack(arguments):
    if arguments.archive.stat().st_size > MAX_ARCHIVE_BYTES:
        raise ValueError("Archive size exceeds the validation limit")
    arguments.output.mkdir(parents=True, exist_ok=False)
    with tarfile.open(arguments.archive, "r:gz") as archive:
        members, names, total_bytes = [], set(), 0
        for member in archive:
            name = PurePosixPath(member.name)
            if name.is_absolute() or ".." in name.parts or not (member.isfile() or member.isdir()):
                raise ValueError(f"Unsafe package member: {member.name}")
            canonical = unicodedata.normalize("NFC", name.as_posix()).casefold()
            if canonical in names:
                raise ValueError(f"Duplicate package member: {member.name}")
            names.add(canonical)
            if member.size < 0 or member.size > MAX_MEMBER_BYTES:
                raise ValueError(f"Package member size exceeds the validation limit: {member.name}")
            total_bytes += member.size
            if total_bytes > MAX_TOTAL_BYTES:
                raise ValueError("Package total size exceeds the validation limit")
            if len(members) >= MAX_ARCHIVE_MEMBERS:
                raise ValueError("Package member count exceeds the validation limit")
            member.mode &= 0o777
            members.append(member)
        archive.extractall(arguments.output, members=members)
    manifest = json.loads((arguments.output / "unsigned-files.json").read_text())
    if manifest["source_sha"] != arguments.source_sha or manifest["version"] != arguments.version:
        raise ValueError("Unsigned artifact source/version differs from the dispatch inputs")
    actual = inventory(arguments.output)
    actual.pop("unsigned-files.json")
    if actual != manifest["files"]:
        raise ValueError("Unsigned artifact inventory changed")
    names = recorded_packaging(manifest)
    check_info(arguments.output, arguments.version, names)
    check_cluster_helpers(arguments.output / names["appBundleName"])
    check_executable_modes(arguments.output / names["appBundleName"], names)
    tooling = Path(__file__).resolve().parent.parent
    for name in SIGNING_ENTITLEMENTS:
        if sha256(arguments.output / "validation-inputs" / name) != sha256(tooling / "provider-swift" / name):
            raise ValueError("Candidate signing entitlements differ from reviewed workflow tooling")


def stage_cluster_helpers(source, helpers):
    """Copies the built cluster helpers (scripts/build-cluster-helpers.sh) into Contents/Helpers."""
    if source is None or not source.is_dir() or source.is_symlink():
        raise ValueError("Cluster helpers directory is missing: build it with scripts/build-cluster-helpers.sh")
    for name in CLUSTER_HELPER_EXECUTABLES + CLUSTER_HELPER_RESOURCES:
        path = source / name
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"Cluster helper is missing from the build: {name}")
        destination = helpers / name
        shutil.copyfile(path, destination)
        destination.chmod(EXECUTABLE_MODE if name in CLUSTER_HELPER_EXECUTABLES else 0o644)


def copy_executable(source, destination):
    """Copies a built executable into the app with the release mode. A build
    leaves its own umask on its products (0700 under umask 077)."""
    shutil.copy2(source, destination)
    destination.chmod(EXECUTABLE_MODE)


def check_executable_modes(app, packaged):
    """Fails unless the CLI, the enclave and fan helpers, both cluster helpers
    and any other Mach-O file in the app are regular files with mode 0755
    exactly. Unpack refuses a staged app that does not carry these modes, and
    the signing job checks them again after its own copy of the app."""
    contents = app / "Contents"
    expected = [contents / "MacOS" / name for _, name in executables(packaged)]
    expected += [contents / "Helpers" / name for name in (FAN_HELPER, *CLUSTER_HELPER_EXECUTABLES)]
    for path in sorted(set(expected) | set(macho_files(app))):
        name = path.relative_to(app.parent)
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"{name} is missing or not a regular file")
        mode = stat.S_IMODE(path.lstat().st_mode)
        if mode != EXECUTABLE_MODE:
            raise ValueError(f"{name} has mode {mode:04o}; every executable in the app must have mode 0755")


def executable_modes(arguments):
    check_executable_modes(arguments.app, packaging(DOCUMENT, arguments.version))


def is_arm64_macho(path):
    with path.open("rb") as source:
        header = source.read(8)
    # MH_MAGIC_64 (little-endian) and CPU_TYPE_ARM64.
    return len(header) == 8 and header[:4] == bytes.fromhex("cffaedfe") and header[4:8] == bytes.fromhex("0c000001")


def check_cluster_helpers(app):
    """Fails unless Darkbloom.app carries both cluster helpers where the installed
    provider looks for them, with the Metal library and paged-attention source
    they load beside themselves, byte-identical to the app's own copies."""
    helpers = app / "Contents/Helpers"
    for name in CLUSTER_HELPER_EXECUTABLES + CLUSTER_HELPER_RESOURCES:
        path = helpers / name
        if path.is_symlink() or not path.is_file() or path.stat().st_size == 0:
            raise ValueError(f"Darkbloom.app/Contents/Helpers/{name} is missing: the release must ship the cluster helpers")
    for name in CLUSTER_HELPER_EXECUTABLES:
        path = helpers / name
        if not is_arm64_macho(path):
            raise ValueError(f"Darkbloom.app/Contents/Helpers/{name} is not an arm64 Mach-O executable")
        if path.stat().st_mode & 0o111 != 0o111:
            raise ValueError(f"Darkbloom.app/Contents/Helpers/{name} is not executable")
    main_metallib = app / "Contents/MacOS/mlx.metallib"
    if not main_metallib.is_file() or sha256(main_metallib) != sha256(helpers / "mlx.metallib"):
        raise ValueError("The cluster helpers' mlx.metallib differs from Contents/MacOS/mlx.metallib")
    paged = [path for path in sorted((app / "Contents/Resources").glob("*.bundle/pagedattention.metal")) if path.is_file()]
    if len(paged) != 1 or sha256(paged[0]) != sha256(helpers / "pagedattention.metal"):
        raise ValueError("The cluster helpers' pagedattention.metal differs from the app's resource bundle copy")


def cluster_helpers(arguments):
    check_cluster_helpers(arguments.app)


def check_info(root, version, names):
    path = root / names["appBundleName"] / "Contents/Info.plist"
    if not path.is_file():
        raise ValueError(f"Artifact has no {names['appBundleName']} for version {version}")
    with path.open("rb") as source:
        info = plistlib.load(source)
    check_metal_capture(info)
    required = {"CFBundleIdentifier": APP_ID, "CFBundleVersion": version,
                "CFBundleShortVersionString": version, "CFBundleExecutable": names["cliName"],
                "CFBundleName": names["appDisplayName"]}
    if any(info.get(key) != value for key, value in required.items()):
        raise ValueError("App Info.plist identity/version does not match the expected source")


def check_metal_capture(info):
    if not isinstance(info, dict) or info.get("MetalCaptureEnabled") is not False:
        raise ValueError("App Info.plist must set MetalCaptureEnabled to boolean false")


def cli_entitlements(arguments):
    with arguments.plist.open("rb") as source:
        value = plistlib.load(source)
    if not isinstance(value, dict):
        raise ValueError("Signed CLI entitlements are not a dictionary")
    problem = keychain_groups_problem(value.get("keychain-access-groups"))
    if problem:
        raise ValueError("Signed CLI keychain access groups: " + problem)
    if value.get("com.apple.developer.aps-environment") != "production":
        raise ValueError("Signed CLI lacks the required APNs entitlement")
    if debug_task_allowed(value):
        raise ValueError("Signed CLI enables or malforms get-task-allow")
    if runtime_exceptions(value):
        raise ValueError("Signed CLI carries a hardened-runtime exception: " + ", ".join(runtime_exceptions(value)))
    if not platform_restricted(value, **measurement_flags(arguments)):
        raise ValueError("Signed CLI does not opt in to platform restrictions")


def keychain_groups_problem(groups):
    """Why `groups` is not the current epoch's group, then the shared group, then
    from epoch 3 on the previous epoch's group of the same environment
    (scripts/prepare-app-attest-entitlements.py checks the exact names); None
    when it is."""
    shared = TEAM + "." + APP_ID
    if not isinstance(groups, list) or not all(isinstance(group, str) for group in groups):
        return "not a list of names"
    if len(groups) not in (2, 3) or groups[1] != shared:
        return f"expected a key epoch's group then {shared}, got {groups}"
    epoch_group = re.compile(re.escape(shared) + r"((?:\.dev|\.staging)?)\.keys\.e([2-9]|[1-9][0-9]+)")
    current = epoch_group.fullmatch(groups[0])
    if not current:
        return f"{groups[0]} is not a key epoch's group"
    scope, epoch = current.group(1), int(current.group(2))
    retired = [f"{shared}{scope}.keys.e{epoch - 1}"] if epoch > 2 else []
    if groups[2:] != retired:
        return f"expected {retired or 'no'} retired group after {shared}, got {groups[2:]}"
    return None


def debug_task_allowed(entitlements):
    """True unless every get-task-allow spelling is absent or false."""
    return any(entitlements.get(key, False) is not False for key in DEBUG_TASK_ENTITLEMENTS)


def measurement_flags(arguments):
    return {flag: getattr(arguments, flag, False)
            for flag in ("strict_guard_objects", "checked_allocations_soft_mode")}


def platform_restricted(entitlements, *, strict_guard_objects=False, checked_allocations_soft_mode=False):
    """Require the qualified version and level, plus the requested measurement settings."""
    guard_objects = (NO_GUARD_OBJECTS_ENTITLEMENT not in entitlements if strict_guard_objects
                     else entitlements.get(NO_GUARD_OBJECTS_ENTITLEMENT) is True)
    soft_mode = (entitlements.get(CHECKED_ALLOCATIONS_SOFT_MODE_ENTITLEMENT) is True
                 if checked_allocations_soft_mode else CHECKED_ALLOCATIONS_SOFT_MODE_ENTITLEMENT not in entitlements)
    return (entitlements.get(HARDENED_PROCESS_ENTITLEMENT) is True
            and entitlements.get(ENHANCED_SECURITY_VERSION_ENTITLEMENT) == ENHANCED_SECURITY_VERSION
            and entitlements.get(PLATFORM_RESTRICTIONS_ENTITLEMENT) == PLATFORM_RESTRICTIONS_LEVEL
            and guard_objects and soft_mode)


def runtime_exceptions(entitlements):
    """The hardened-runtime exception entitlements present, whatever their value."""
    return sorted(key for key in entitlements if key.startswith(RUNTIME_EXCEPTION_PREFIX))


def code_directory_flags(details):
    """The CodeDirectory flags of `codesign -dv` output lines, or None."""
    for line in details:
        match = re.match(r"CodeDirectory v=\S+ .*\bflags=(0x[0-9a-f]+)\(", line)
        if match:
            return int(match.group(1), 16)
    return None


def data_file_problem(path, form):
    """None when a reviewed data file is a regular, non-executable file of its
    form: a Metal library by its magic, or UTF-8 source text, never Mach-O."""
    if stat.S_IMODE(path.lstat().st_mode) & 0o111:
        return "is a listed data file with an execute bit"
    data = path.read_bytes()
    if data[:4] in MACHO_MAGICS:
        return "is a listed data file with a Mach-O header"
    if form == "metallib" and data[:4] != METALLIB_MAGIC:
        return "is a listed Metal library without the Metal library header"
    if form == "source":
        try:
            data.decode("utf-8")
        except UnicodeDecodeError:
            return "is a listed source file that is not UTF-8 text"
        if b"\0" in data:
            return "is a listed source file that is not UTF-8 text"
    return None


def symlink_problems(app):
    """Every refused symbolic link in the app, in path order: any link in
    Contents/MacOS or Contents/Helpers, and any link elsewhere that resolves
    outside the app. The signature seals a link's target name, not the bytes it
    reaches."""
    root = Path(os.path.realpath(app))
    problems = []
    for directory, subdirectories, files in os.walk(app, followlinks=False):
        for entry in sorted(subdirectories + files):
            path = Path(directory) / entry
            if not path.is_symlink():
                continue
            name = path.relative_to(app)
            target = Path(os.path.realpath(path))
            if name.parts[:2] in (("Contents", "MacOS"), ("Contents", "Helpers")):
                problems.append(f"{name} is a symbolic link")
            elif target != root and root not in target.parents:
                problems.append(f"{name} is a symbolic link that resolves outside the app")
    return sorted(problems)


def bundle_files(app):
    """Every regular file in the app that the bundle check must account for: any
    Mach-O file by its header, any file with an execute bit, and every file in
    Contents/MacOS or Contents/Helpers, in path order."""
    found = []
    for path in sorted(app.rglob("*")):
        if not path.is_file() or path.is_symlink():
            continue
        with path.open("rb") as source:
            macho = source.read(4) in MACHO_MAGICS
        executable = bool(stat.S_IMODE(path.lstat().st_mode) & 0o111)
        located = path.relative_to(app).parts[:2] in (("Contents", "MacOS"), ("Contents", "Helpers"))
        if macho or executable or located:
            found.append(path)
    return found


def bundle_executables(app):
    """The files bundle-entitlements holds to the executable rules, relative to
    the app and in path order: every file bundle_files finds except the reviewed
    data files. The runtime read-back (scripts/check-platform-restrictions.sh)
    runs exactly these, so an executable added later is read back too."""
    names = [str(path.relative_to(app)) for path in bundle_files(app)]
    return [name for name in names if name not in REVIEWED_DATA_FILES]


def macho_files(app):
    """Every regular Mach-O file in the app bundle, in path order."""
    found = []
    for path in sorted(app.rglob("*")):
        if path.is_file() and not path.is_symlink():
            with path.open("rb") as source:
                if source.read(4) in MACHO_MAGICS:
                    found.append(path)
    return found


def architecture_problem(path):
    """None for a thin arm64 Mach-O file. Every shipped executable is one; a
    universal file is refused too, since codesign reports one slice of it."""
    return None if is_arm64_macho(path) else "is not a thin arm64 Mach-O file"


def otool_paths(otool_output):
    lines = otool_output.splitlines()
    if len(lines) < 2 or not lines[0].endswith(":") or not lines[0][:-1].strip() or lines[0][0].isspace():
        raise ValueError("otool -L returned empty or malformed output")
    paths = []
    for line in lines[1:]:
        entry = DYLIB_LINE.fullmatch(line)
        if not entry or not entry[1].strip():
            raise ValueError("otool -L returned a malformed dylib entry")
        paths.append(entry[1])
    return paths


def linked_dylibs(path):
    """Return the validated dylib paths of a single thin Mach-O file."""
    try:
        output = subprocess.check_output(["otool", "-L", str(path.absolute())], stderr=subprocess.PIPE, text=True)
    except (OSError, subprocess.CalledProcessError, UnicodeError) as error:
        raise ValueError("otool -L could not inspect the binary") from error
    return otool_paths(output)


def forbidden_linked_dylibs(otool_output):
    return forbidden_frameworks(otool_paths(otool_output))


def forbidden_frameworks(paths):
    components = {component for path in paths for component in path.split("/")}
    return [framework for framework in FORBIDDEN_LINKED_DYLIBS if framework in components]


def binary_policy_problem(path, permitted=()):
    """None for a thin arm64 Mach-O file that links none of the forbidden
    frameworks but `permitted`."""
    if path.is_symlink() or not path.is_file():
        return "is missing or not a regular file"
    try:
        if problem := architecture_problem(path):
            return problem
        forbidden = [framework for framework in forbidden_frameworks(linked_dylibs(path)) if framework not in permitted]
        if forbidden:
            return "links forbidden frameworks: " + ", ".join(forbidden)
    except (OSError, ValueError) as error:
        return str(error)
    return None


def policy_executables(app):
    """Every executable of a staged app with the frameworks it may link: AppKit
    for the main CLI (`Contents/MacOS/<CFBundleExecutable>`), none for any other."""
    if app.is_symlink() or not app.is_dir():
        raise ValueError(f"{app} is missing or not an app directory")
    if symlinks := symlink_problems(app):
        raise ValueError("; ".join(symlinks))
    with (app / "Contents/Info.plist").open("rb") as source:
        info = plistlib.load(source)
    main = info.get("CFBundleExecutable") if isinstance(info, dict) else None
    if not isinstance(main, str) or not main or main.startswith(".") or "/" in main:
        raise ValueError("Info.plist has no valid CFBundleExecutable")
    if main not in CLI_NAMES:
        raise ValueError(f"Info.plist names {main}, which is not a provider CLI")
    for name, form in REVIEWED_DATA_FILES.items():
        path = app / name
        if path.is_file() and (problem := data_file_problem(path, form)):
            raise ValueError(f"{name} {problem}")
    executables = bundle_executables(app)
    cli = f"Contents/MacOS/{main}"
    for required in (cli, "Contents/Helpers/darkbloom-cluster-worker"):
        if required not in executables:
            raise ValueError(f"{required} is missing")
    return [(name, CLI_PERMITTED_FRAMEWORKS if name == cli else ()) for name in executables]


def check_binary_policy(app=None, binaries=None, cli=None):
    """`cli`: the built main CLI, which alone may link AppKit; `binaries`:
    any other executable."""
    if app is None and not binaries and cli is None:
        raise ValueError("binary-policy requires --app, --cli or --binary")
    checks = [(path, ()) for path in binaries or []]
    if cli is not None:
        if cli.name not in CLI_NAMES:
            raise ValueError(f"{cli} is not a provider CLI; check it with --binary")
        checks.append((cli, CLI_PERMITTED_FRAMEWORKS))
    if app is not None:
        checks.extend((app / name, permitted) for name, permitted in policy_executables(app))
    for path, permitted in checks:
        if problem := binary_policy_problem(path, permitted):
            raise ValueError(f"{path} {problem}")
        print(f"{path}: binary policy passed")


def developer_id_problem(path, team=RELEASE_TEAM_IDENTIFIER):
    """None when `path` carries the team's Developer ID signature. An ad-hoc
    signature, or only the one the linker gives every arm64 binary it links,
    is not one."""
    result = subprocess.run(["codesign", "-dv", "--verbose=2", str(path)], capture_output=True, text=True)
    if result.returncode != 0:
        return "is not signed"
    details = (result.stderr + "\n" + result.stdout).splitlines()
    adhoc = "Signature=adhoc" in details or any(
        re.search(r"\bflags=0x[0-9a-f]+\([^)]*\b(adhoc|linker-signed)\b", line) for line in details)
    if adhoc or f"TeamIdentifier={team}" not in details:
        return "is not signed by the Developer ID"
    flags = code_directory_flags(details)
    if flags is None or not flags & HARDENED_RUNTIME_FLAG:
        return "is signed without the hardened runtime"
    return None


def entitlement_problem(path, *, strict_guard_objects=False, checked_allocations_soft_mode=False):
    """None when `path`'s signature leaves get-task-allow absent or false,
    carries no hardened-runtime exception and opts in to platform restrictions."""
    result = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(path)], capture_output=True)
    if result.returncode != 0:
        return "is not signed"
    value = plistlib.loads(result.stdout) if result.stdout.strip() else {}
    if not isinstance(value, dict) or debug_task_allowed(value):
        return "enables or malforms get-task-allow"
    exceptions = runtime_exceptions(value)
    if exceptions:
        return "carries a hardened-runtime exception: " + ", ".join(exceptions)
    if not platform_restricted(value, strict_guard_objects=strict_guard_objects,
                               checked_allocations_soft_mode=checked_allocations_soft_mode):
        return "does not opt in to platform restrictions"
    return None


def signature_slots(path):
    """{slot: blob} of the embedded signature of a thin 64-bit Mach-O file
    (every shipped executable is one), or None when it has none."""
    data = path.read_bytes()
    if data[:4] != bytes.fromhex("cffaedfe") or len(data) < 32:
        return None
    count, offset = int.from_bytes(data[16:20], "little"), 32
    for _ in range(count):
        command, size = int.from_bytes(data[offset:offset + 4], "little"), int.from_bytes(data[offset + 4:offset + 8], "little")
        if size < 8:
            return None
        if command == 0x1D:  # LC_CODE_SIGNATURE
            start, length = int.from_bytes(data[offset + 8:offset + 12], "little"), int.from_bytes(data[offset + 12:offset + 16], "little")
            blob = data[start:start + length]
            if len(blob) != length or blob[:4] != bytes.fromhex("fade0cc0"):
                return None
            slots = {}
            for index in range(int.from_bytes(blob[8:12], "big")):
                slot = int.from_bytes(blob[12 + 8 * index:16 + 8 * index], "big")
                at = int.from_bytes(blob[16 + 8 * index:20 + 8 * index], "big")
                slots[slot] = blob[at:at + int.from_bytes(blob[at + 4:at + 8], "big")]
            return slots
        offset += size
    return None


def der(data):
    """Decodes the DER Apple's code signing uses for launch constraints (and DER
    entitlements): integers, booleans, strings, data, sequences and the
    application [16] wrapper as lists, and context [16] dictionaries of
    key-value sequences as dicts."""
    def read(at):
        tag, length, at = data[at], data[at + 1], at + 2
        if length & 0x80:
            width = length & 0x7F
            length, at = int.from_bytes(data[at:at + width], "big"), at + width
        body, end = data[at:at + length], at + length
        if len(body) != length:
            raise ValueError("truncated DER")
        if tag == 0x01:
            return body != b"\0", end
        if tag == 0x02:
            return int.from_bytes(body, "big", signed=True), end
        if tag == 0x04:
            return bytes(body), end
        if tag == 0x0C:
            return body.decode(), end
        if tag in (0x30, 0x70, 0xB0):
            items, inner = [], at
            while inner < end:
                item, inner = read(inner)
                items.append(item)
            if tag == 0xB0:
                if not all(isinstance(item, list) and len(item) == 2 and isinstance(item[0], str) for item in items):
                    raise ValueError("malformed DER dictionary")
                return dict(items), end
            return items, end
        raise ValueError(f"unsupported DER tag {tag:#x}")
    value, end = read(0)
    if end != len(data):
        raise ValueError("trailing DER")
    return value


def launch_constraints(path):
    """{name: requirement dict} of the launch constraints in `path`'s signature."""
    slots = signature_slots(path)
    if slots is None:
        raise ValueError("has no readable code signature")
    found = {}
    for slot, name in LAUNCH_CONSTRAINT_SLOTS.items():
        blob = slots.get(slot)
        if blob is None:
            continue
        if int.from_bytes(blob[:4], "big") != LAUNCH_CONSTRAINT_MAGIC:
            raise ValueError(f"has a malformed {name} launch constraint")
        try:
            decoded = der(blob[8:])
        except (IndexError, UnicodeDecodeError):
            raise ValueError(f"has a malformed {name} launch constraint") from None
        # [version, {ccat, comp, reqs, vers}]
        if not (isinstance(decoded, list) and len(decoded) == 2 and isinstance(decoded[1], dict)
                and isinstance(decoded[1].get("reqs"), dict)):
            raise ValueError(f"has a malformed {name} launch constraint")
        found[name] = decoded[1]["reqs"]
    return found


def launch_constraint_problem(name, path, team):
    """None when `path` carries exactly the launch constraints its role takes:
    the worker's parent constraint, and none on any other executable."""
    try:
        found = launch_constraints(path)
    except ValueError as error:
        return str(error)
    expected = {CONSTRAINED_EXECUTABLES[name]: worker_parent_constraint(team)} if name in CONSTRAINED_EXECUTABLES else {}
    if found != expected:
        return f"carries launch constraints {found}, expected {expected}"
    return None


def check_launch_constraints(app, team, only=None):
    """Every Mach-O file in the app, or only the `only` paths within it. Each
    path asked for (by default, each constrained executable) must exist."""
    executables = macho_files(app)
    if only:
        executables = [path for path in executables if str(path.relative_to(app)) in only]
    required = only or list(CONSTRAINED_EXECUTABLES)
    refused = [f"{name} is missing" for name in required if app / name not in executables]
    for path in executables:
        name = str(path.relative_to(app))
        problem = launch_constraint_problem(name, path, team)
        if problem:
            refused.append(f"{name} {problem}")
        else:
            print(f"{name}: launch constraints as reviewed")
    if refused:
        raise ValueError("; ".join(refused))


def launch_constraints_command(arguments):
    check_launch_constraints(arguments.app, arguments.team, arguments.path)


def parent_constraint_plist(arguments):
    """Writes the worker's parent constraint for `codesign --launch-constraint-parent`."""
    with arguments.output.open("xb") as output:
        plistlib.dump(worker_parent_constraint(arguments.team), output)


def bundle_entitlements(arguments):
    """Fails unless every executable in the signed app (the CLI, the enclave and
    fan helpers, the cluster worker and plan, and any other Mach-O file, file
    with an execute bit or file in Contents/MacOS or Contents/Helpers) is a thin
    arm64 Mach-O file signed by the Developer ID with the hardened runtime,
    leaves get-task-allow absent or false, carries no hardened-runtime
    exception entitlement, and opts in to platform restrictions. The reviewed
    data files are the only exception, and they must not be executable. With
    --record, once every check passes, it writes the executables it checked,
    one per line, for the runtime read-back to match against the final bytes."""
    app = arguments.app
    with (app / "Contents/Info.plist").open("rb") as source:
        info = plistlib.load(source)
    check_metal_capture(info)
    main = app / "Contents/MacOS" / info["CFBundleExecutable"]
    if main not in macho_files(app):
        raise ValueError(f"{main.relative_to(app)} is not a Mach-O executable in the app")
    refused = symlink_problems(app)
    refused += [f"{name} is missing" for name in REQUIRED_DATA_FILES
                if not (app / name).is_file() or (app / name).is_symlink()]
    for name, form in REVIEWED_DATA_FILES.items():
        path = app / name
        if path.is_symlink() or not path.is_file():
            continue
        problem = data_file_problem(path, form)
        if problem:
            refused.append(f"{name} {problem}")
        else:
            print(f"{name}: listed data file, not executable")
    executables = bundle_executables(app)
    flags = measurement_flags(arguments)
    for name in executables:
        path = app / name
        problem = architecture_problem(path) or developer_id_problem(path) or entitlement_problem(path, **flags)
        if problem:
            refused.append(f"{name} {problem}")
            continue
        print(f"{name}: signed by the Developer ID with the hardened runtime, get-task-allow absent, "
              "no runtime exception, platform restrictions")
    if refused:
        raise ValueError("; ".join(refused))
    if arguments.record is not None:
        arguments.record.write_text("".join(name + "\n" for name in executables))


def executables_to_read_back(arguments):
    """Prints the app's executables, the set bundle-entitlements checks, one per
    line, for the runtime read-back to run each. Fails when the app has none,
    or, given the record bundle-entitlements wrote (--expect), unless the app
    holds exactly the executables it checked: nothing added, nothing gone."""
    found = bundle_executables(arguments.app)
    if not found:
        raise ValueError(f"{arguments.app} has no executable to read back")
    if arguments.expect is not None:
        checked = set(arguments.expect.read_text().splitlines())
        problems = [f"{name} is in the app but bundle-entitlements did not check it"
                    for name in found if name not in checked]
        problems += [f"{name} was checked by bundle-entitlements but is not in the app"
                     for name in sorted(checked - set(found))]
        if problems:
            raise ValueError("; ".join(problems))
    print("\n".join(found))


def launch_constrained(app):
    """The app's executables (bundle_executables) that CONSTRAINED_EXECUTABLES
    names and whose own signature carries exactly that launch constraint, as
    launch-constraints requires of a release app. Where the kernel enforces
    launch constraints, the runtime read-back can't start these as it starts
    the others. A constraint anywhere else is not listed, so the read-back
    starts that executable as usual and fails where it is refused."""
    found = []
    for name in bundle_executables(app):
        if name not in CONSTRAINED_EXECUTABLES:
            continue
        try:
            constraints = launch_constraints(app / name)
        except ValueError:
            continue
        if list(constraints) == [CONSTRAINED_EXECUTABLES[name]]:
            found.append(name)
    return found


def launch_constrained_command(arguments):
    for name in launch_constrained(arguments.app):
        print(name)


def pinned_authorities(source):
    """(name, digest, key literal pieces, is backup) for each pinned coordinator authority in the
    Swift source. Fails unless every digest is the SHA-256 of its key and the set holds both an
    authority that issues the coordinators' certificates and a backup."""
    entries = []
    for name, digest, literal, backup in PIN_ENTRY.findall(source.read_text()):
        pieces = re.findall(r'"([A-Za-z0-9+/=]+)"', literal)
        key = base64.b64decode("".join(pieces), validate=True)
        if base64.b64encode(hashlib.sha256(key).digest()).decode() != digest:
            raise ValueError(f"{name}: the pinned digest is not the SHA-256 of its key")
        entries.append((name, digest, pieces, backup == "true"))
    if not any(not backup for *_, backup in entries) or not any(backup for *_, backup in entries):
        raise ValueError("the coordinator pin needs a current and a backup certificate authority")
    return entries


def coordinator_pin(arguments):
    """Fails unless the signed CLI carries every pinned coordinator authority key and digest the
    source names, so the bytes that ship enforce the reviewed pin."""
    app = arguments.app
    with (app / "Contents/Info.plist").open("rb") as source:
        main = app / "Contents/MacOS" / plistlib.load(source)["CFBundleExecutable"]
    binary = main.read_bytes()
    entries = pinned_authorities(arguments.source)
    missing = [name for name, digest, pieces, _ in entries
               if any(text.encode() not in binary for text in [digest, *pieces])]
    if missing:
        raise ValueError(f"{main.relative_to(app)} lacks the pinned coordinator authorities: {', '.join(missing)}")
    backups = sum(backup for *_, backup in entries)
    print(f"{main.relative_to(app)}: carries {len(entries)} pinned coordinator authorities "
          f"({len(entries) - backups} current, {backups} backup)")


def profile(arguments):
    with arguments.profile.open("rb") as source:
        value = plistlib.load(source)
    entitlements = value.get("Entitlements", {})
    groups = entitlements.get("keychain-access-groups", [])
    if TEAM not in value.get("TeamIdentifier", []):
        raise ValueError("Provisioning profile team mismatch")
    # Each key epoch's keychain group is new, so only the team wildcard
    # authorizes it; a profile that names only the shared group would have
    # AMFI kill the signed CLI at launch.
    if not isinstance(groups, list) or TEAM + ".*" not in groups:
        raise ValueError("Provisioning profile does not authorize key epoch keychain groups (" + TEAM + ".*)")
    if entitlements.get("aps-environment", entitlements.get("com.apple.developer.aps-environment")) != "production":
        raise ValueError("Provisioning profile lacks the required APNs entitlement")
    expected_app_id = TEAM + "." + APP_ID
    # macOS uses the long key; other profiles may use the short spelling.
    # Developer ID profiles may omit it, but every declared value must cover
    # this exact team/app. A wildcard grants only its own prefix, not any app.
    for key in ["com.apple.application-identifier", "application-identifier"]:
        if key not in entitlements:
            continue
        app_id = entitlements[key]
        if not isinstance(app_id, str) or not (app_id == expected_app_id or (
                app_id.startswith(TEAM + ".") and app_id.endswith("*")
                and app_id.count("*") == 1 and expected_app_id.startswith(app_id[:-1]))):
            raise ValueError("Provisioning profile application identifier mismatch: " + key)
    expiration = value.get("ExpirationDate")
    if expiration is None or (expiration.replace(tzinfo=timezone.utc) - datetime.now(timezone.utc)).days < 30:
        raise ValueError("Provisioning profile expires in fewer than 30 days")


def receipt(arguments):
    root = arguments.output
    notarization = json.loads(arguments.notary.read_text())
    if notarization.get("status") != "Accepted" or not notarization.get("id"):
        raise ValueError("Notarization did not produce an accepted ticket")
    unsigned = json.loads((root / "unsigned-files.json").read_text())
    names = recorded_packaging(unsigned)
    check_info(root, unsigned["version"], names)
    app = root / names["appBundleName"]
    check_cluster_helpers(app)
    (root / "bin").mkdir()
    # The flat verifier copies keep the product names for both identities.
    for product, name in executables(names):
        shutil.copy2(app / "Contents/MacOS" / name, root / "bin" / product)
    shutil.copy2(app / "Contents/MacOS/mlx.metallib", root / "bin/mlx.metallib")
    write_json(root / "signing-validation.json", {
        "schema": 1, "scope": "signing_and_notarization_validation_only",
        "source_sha": unsigned["source_sha"], "version": unsigned["version"],
        "submodules": unsigned["submodules"], "notarization_id": notarization["id"],
        "notarization_status": notarization["status"], "files": inventory(root),
        "model_execution": False, "runtime_smoke": False, "release_published": False,
    })


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    stage_parser = commands.add_parser("stage")
    for name in ["source", "bin", "metallib", "output"]:
        stage_parser.add_argument("--" + name, type=Path, required=True)
    stage_parser.add_argument("--version", required=True)
    stage_parser.add_argument("--cluster-helpers", type=Path, required=True,
                              help="Output of scripts/build-cluster-helpers.sh")
    unpack_parser = commands.add_parser("unpack")
    for name in ["archive", "output"]:
        unpack_parser.add_argument("--" + name, type=Path, required=True)
    unpack_parser.add_argument("--source-sha", required=True)
    unpack_parser.add_argument("--version", required=True)
    profile_parser = commands.add_parser("profile")
    profile_parser.add_argument("--profile", type=Path, required=True)
    entitlements_parser = commands.add_parser("cli-entitlements")
    entitlements_parser.add_argument("--plist", type=Path, required=True)
    helpers_parser = commands.add_parser("cluster-helpers")
    helpers_parser.add_argument("--app", type=Path, required=True)
    modes_parser = commands.add_parser("executable-modes")
    modes_parser.add_argument("--app", type=Path, required=True)
    modes_parser.add_argument("--version", required=True)
    bundle_parser = commands.add_parser("bundle-entitlements")
    bundle_parser.add_argument("--app", type=Path, required=True)
    bundle_parser.add_argument("--record", type=Path,
                               help="Write the executables checked, one per line, once every check passes")
    for entitlement_parser in (entitlements_parser, bundle_parser):
        entitlement_parser.add_argument("--strict-guard-objects", action="store_true")
        entitlement_parser.add_argument("--checked-allocations-soft-mode", action="store_true")
    binary_parser = commands.add_parser("binary-policy")
    binary_parser.add_argument("--app", type=Path)
    binary_parser.add_argument("--cli", type=Path, help="The built main CLI, the one executable that may link AppKit")
    binary_parser.add_argument("--binary", type=Path, action="append")
    pin_parser = commands.add_parser("coordinator-pin")
    pin_parser.add_argument("--app", type=Path, required=True)
    pin_parser.add_argument("--source", type=Path, default=PINNED_AUTHORITIES_SOURCE)
    constraints_parser = commands.add_parser("launch-constraints")
    constraints_parser.add_argument("--app", type=Path, required=True)
    constraints_parser.add_argument("--team", default=RELEASE_TEAM_IDENTIFIER)
    constraints_parser.add_argument("--path", action="append",
                                    help="Check only this app-relative executable (repeatable); default: every one")
    constraint_plist_parser = commands.add_parser("parent-constraint-plist")
    constraint_plist_parser.add_argument("--team", default=RELEASE_TEAM_IDENTIFIER)
    constraint_plist_parser.add_argument("--output", type=Path, required=True)
    read_back_parser = commands.add_parser("bundle-executables")
    read_back_parser.add_argument("--app", type=Path, required=True)
    read_back_parser.add_argument("--expect", type=Path,
                                  help="The record bundle-entitlements --record wrote; the app must match it")
    constrained_parser = commands.add_parser("launch-constrained")
    constrained_parser.add_argument("--app", type=Path, required=True)
    receipt_parser = commands.add_parser("receipt")
    for name in ["output", "notary"]:
        receipt_parser.add_argument("--" + name, type=Path, required=True)
    arguments = parser.parse_args()
    if arguments.command == "binary-policy":
        try:
            check_binary_policy(app=arguments.app, binaries=arguments.binary, cli=arguments.cli)
        except (ValueError, OSError) as error:
            binary_parser.exit(1, f"binary-policy: {error}\n")
        return
    {"stage": stage, "unpack": unpack, "profile": profile,
     "cli-entitlements": cli_entitlements, "cluster-helpers": cluster_helpers,
     "executable-modes": executable_modes,
     "bundle-entitlements": bundle_entitlements, "bundle-executables": executables_to_read_back,
     "launch-constrained": launch_constrained_command,
     "coordinator-pin": coordinator_pin, "launch-constraints": launch_constraints_command,
     "parent-constraint-plist": parent_constraint_plist, "receipt": receipt}[arguments.command](arguments)


if __name__ == "__main__":
    main()
