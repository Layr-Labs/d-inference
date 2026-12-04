#!/usr/bin/env python3
import argparse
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
ENHANCED_SECURITY_VERSION = "2"
PLATFORM_RESTRICTIONS_LEVEL = "2"
# The hardened runtime's CodeDirectory flag (CS_RUNTIME).
HARDENED_RUNTIME_FLAG = 0x10000
# The Developer ID team every shipped executable is signed by (dev, staging and production).
RELEASE_TEAM_IDENTIFIER = "SLDQ2GJ6TL"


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
    required = {"CFBundleIdentifier": APP_ID, "CFBundleVersion": version,
                "CFBundleShortVersionString": version, "CFBundleExecutable": names["cliName"],
                "CFBundleName": names["appDisplayName"]}
    if not isinstance(info, dict) or any(info.get(key) != value for key, value in required.items()):
        raise ValueError("App Info.plist identity/version does not match the expected source")


def cli_entitlements(arguments):
    with arguments.plist.open("rb") as source:
        value = plistlib.load(source)
    if not isinstance(value, dict):
        raise ValueError("Signed CLI entitlements are not a dictionary")
    groups = value.get("keychain-access-groups", [])
    if not isinstance(groups, list) or TEAM + "." + APP_ID not in groups:
        raise ValueError("Signed CLI lacks the required keychain access group")
    if value.get("com.apple.developer.aps-environment") != "production":
        raise ValueError("Signed CLI lacks the required APNs entitlement")
    if debug_task_allowed(value):
        raise ValueError("Signed CLI enables or malforms get-task-allow")
    if runtime_exceptions(value):
        raise ValueError("Signed CLI carries a hardened-runtime exception: " + ", ".join(runtime_exceptions(value)))
    if not platform_restricted(value):
        raise ValueError("Signed CLI does not opt in to platform restrictions")


def debug_task_allowed(entitlements):
    """True unless every get-task-allow spelling is absent or false."""
    return any(entitlements.get(key, False) is not False for key in DEBUG_TASK_ENTITLEMENTS)


def platform_restricted(entitlements):
    """True when the entitlements are exactly the qualified opt-in to Apple's
    platform restrictions: the hardened-process key true, the Enhanced Security
    version string "2", the restrictions level string "2", and guard objects
    off. The kernel refuses to launch an executable whose version or level is
    not a base-10 number (or whose level is outside 2 to 7), and level "3" or
    later is a different kernel level (V3) that was never qualified; any other
    value needs its own qualification first."""
    return (entitlements.get(HARDENED_PROCESS_ENTITLEMENT) is True
            and entitlements.get(ENHANCED_SECURITY_VERSION_ENTITLEMENT) == ENHANCED_SECURITY_VERSION
            and entitlements.get(PLATFORM_RESTRICTIONS_ENTITLEMENT) == PLATFORM_RESTRICTIONS_LEVEL
            and entitlements.get(NO_GUARD_OBJECTS_ENTITLEMENT) is True)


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


def entitlement_problem(path):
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
    if not platform_restricted(value):
        return "does not opt in to platform restrictions"
    return None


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
        main = app / "Contents/MacOS" / plistlib.load(source)["CFBundleExecutable"]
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
    for name in executables:
        path = app / name
        problem = architecture_problem(path) or developer_id_problem(path) or entitlement_problem(path)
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


def profile(arguments):
    with arguments.profile.open("rb") as source:
        value = plistlib.load(source)
    entitlements = value.get("Entitlements", {})
    groups = entitlements.get("keychain-access-groups", [])
    if TEAM not in value.get("TeamIdentifier", []):
        raise ValueError("Provisioning profile team mismatch")
    if TEAM + "." + APP_ID not in groups and TEAM + ".*" not in groups:
        raise ValueError("Provisioning profile does not authorize the provider access group")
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
    read_back_parser = commands.add_parser("bundle-executables")
    read_back_parser.add_argument("--app", type=Path, required=True)
    read_back_parser.add_argument("--expect", type=Path,
                                  help="The record bundle-entitlements --record wrote; the app must match it")
    receipt_parser = commands.add_parser("receipt")
    for name in ["output", "notary"]:
        receipt_parser.add_argument("--" + name, type=Path, required=True)
    arguments = parser.parse_args()
    {"stage": stage, "unpack": unpack, "profile": profile,
     "cli-entitlements": cli_entitlements, "cluster-helpers": cluster_helpers,
     "executable-modes": executable_modes,
     "bundle-entitlements": bundle_entitlements, "bundle-executables": executables_to_read_back,
     "receipt": receipt}[arguments.command](arguments)


if __name__ == "__main__":
    main()
