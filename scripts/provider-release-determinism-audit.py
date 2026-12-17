#!/usr/bin/env python3
"""Audit the deterministic build, signing and notarization release pipeline.

Read-only. Reads the checked-out workflow and script sources listed in
AUDITED_FILES, evaluates build, signing, notarization and receipt invariants,
and emits a deterministic JSON receipt: no timestamps, host names or absolute
paths, with checks sorted by id and inputs sorted by path. Two checkouts with
the same file bytes produce the same receipt bytes and receipt_sha256.

Exit status is 0 when every invariant passes (advisory findings do not fail the
run unless --strict is given), 1 for a failed invariant or with --strict when
there are findings, and 2 for a usage error.

usage:
  provider-release-determinism-audit.py [--root DIR] [--receipt FILE]
                                         [--format text|json] [--strict]
  provider-release-determinism-audit.py --check-receipt FILE
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import sys

SCHEMA = 1
AUDIT_VERSION = 1
SCOPE = "provider_release_deterministic_build_signing_notarization_audit"
CACHE_SWITCH = "CI_ACTIONS" + "_CACHE"

AUDITED_FILES = (
    ".github/actions/provider-release-build/action.yml",
    ".github/workflows/provider-signing-validation.yml",
    ".github/workflows/release-desktop.yml",
    ".github/workflows/release-dev-branch.yml",
    ".github/workflows/release-provider.yml",
    ".github/workflows/release-qualify.yml",
    ".github/workflows/release-swift.yml",
    "provider-swift/Sources/DarkbloomSigningIdentity/DarkbloomSigningIdentity.swift",
    "provider-swift/Package.swift",
    "provider-swift/entitlements-cluster-worker.plist",
    "provider-swift/entitlements-enclave.plist",
    "provider-swift/entitlements-fan-helper.plist",
    "provider-swift/entitlements.plist",
    "scripts/build-cluster-helpers.sh",
    "scripts/check-fixed-stack.sh",
    "scripts/check-platform-restrictions.sh",
    "scripts/fetch-metallib.sh",
    "scripts/import-signing-certificate.sh",
    "scripts/install-macos-github-cli.sh",
    "scripts/install-release-cmake.sh",
    "scripts/notarize-artifact.sh",
    "scripts/prepare-app-attest-entitlements.py",
    "scripts/prepare-metal-toolchain.py",
    "scripts/prepare-provider-release-toolchain.sh",
    "scripts/provider-build-default.py",
    "scripts/provider-release-canonical-archive.py",
    "scripts/provider-release-publication.py",
    "scripts/provider-release-resume.py",
    "scripts/provider-release-swift.sh",
    "scripts/provider-signing-validation.py",
    "scripts/provider_release_artifact.py",
    "scripts/provider_release_identity.py",
    "scripts/provider_release_resume/api.py",
    "scripts/provider_release_resume/identity.py",
    "scripts/resolve-provider-release.sh",
    "scripts/remove-signing-keychain.sh",
    "scripts/sign-cluster-helpers.sh",
    "scripts/sign-desktop-app.py",
    "scripts/test-signing-certificate-pins.py",
)

REQUIREMENT = {
    "release-provider.yml": "certificate leaf = H\"95b67556e04653f56ba5411d20d33dd263ef6e2a\"",
}


def canonical_json(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True)


def sha256_text(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def line_numbers(text, pattern):
    regex = re.compile(pattern)
    return [index + 1 for index, line in enumerate(text.splitlines()) if regex.search(line)]


def evidence(path, numbers=None):
    if not numbers:
        return [path]
    return [f"{path}:{number}" for number in sorted(set(numbers))]


def match_evidence(files, path, pattern):
    numbers = line_numbers(files.get(path, ""), pattern)
    return evidence(path, numbers)


def check_ok(identifier, category, message, evidence_list):
    return {
        "id": identifier, "category": category, "status": "pass", "severity": None,
        "message": message, "evidence": sorted(set(evidence_list)),
    }


def check_fail(identifier, category, message, evidence_list):
    return {
        "id": identifier, "category": category, "status": "fail", "severity": "P1",
        "message": message, "evidence": sorted(set(evidence_list)),
    }


def check_finding(identifier, category, severity, message, evidence_list):
    return {
        "id": identifier, "category": category, "status": "finding", "severity": severity,
        "message": message, "evidence": sorted(set(evidence_list)),
    }


def missing_substrings(text, needles):
    return [needle for needle in needles if needle not in text]


def parse_jobs(workflow):
    if "\njobs:\n" not in workflow:
        return {}
    body = workflow.split("\njobs:\n", 1)[1]
    matches = list(re.finditer(r"(?m)^  ([A-Za-z0-9_-]+):\n", body))
    jobs = {}
    for index, match in enumerate(matches):
        end = matches[index + 1].start() if index + 1 < len(matches) else len(body)
        jobs[match.group(1)] = body[match.start():end]
    return jobs


def parse_steps(text):
    matches = list(re.finditer(r"(?m)^[ \t]*- name: (.*?)\n", text))
    steps = []
    for index, match in enumerate(matches):
        end = matches[index + 1].start() if index + 1 < len(matches) else len(text)
        steps.append((match.group(1).strip(), text[match.end():end]))
    return steps


def step_names(text):
    return [name for name, _ in parse_steps(text)]


def step_body(job, name):
    for candidate, body in parse_steps(job):
        if candidate == name:
            return body
    return None


def step_order(job, names):
    positions = []
    for name in names:
        match = re.search(r"(?m)^[ \t]*- name: " + re.escape(name) + r"\n", job)
        if match is None:
            return None
        positions.append(match.start())
    if positions != sorted(positions):
        return None
    return positions


def normalize_runner_path(path):
    return path.strip().strip("'\"").replace("${{ runner.temp }}", "$RUNNER_TEMP")


def upload_artifact_paths(step):
    lines = step.splitlines()
    for index, line in enumerate(lines):
        match = re.match(r"^([ \t]*)path:[ \t]*(.*)$", line)
        if not match:
            continue
        indent, value = match.group(1), match.group(2).strip()
        if value.startswith("|"):
            paths = []
            for child in lines[index + 1:]:
                if not child.strip():
                    continue
                child_indent = child[:len(child) - len(child.lstrip())]
                if len(child_indent) <= len(indent):
                    break
                paths.append(normalize_runner_path(child))
            return paths
        return [normalize_runner_path(value)]
    return []


def notarize_output_path(job, filename):
    for _, body in parse_steps(job):
        for line in joined_shell(body).splitlines():
            if "notarize-artifact.sh" not in line or filename not in line:
                continue
            quoted = re.findall(r'"([^"]*' + re.escape(filename) + r')"', line)
            if quoted:
                return normalize_runner_path(quoted[-1])
            bare = re.findall(r"\S*" + re.escape(filename), line)
            if bare:
                return normalize_runner_path(bare[-1])
    return None


def step_uploads_artifact(body):
    return re.search(r"(?m)^[ \t]*uses:[ \t]*actions/upload-artifact@", body) is not None


def joined_shell(text):
    return re.sub(r"\\\n[ \t]*", " ", text)


def certificate_clause(identity_text):
    team = re.search(r'public static let teamID = "([A-Z0-9]{10})"', identity_text)
    listed = re.search(r"certificateSHA1s = \[\n(.*?)\n    \]", identity_text, re.S)
    if team is None or listed is None:
        raise ValueError("cannot read signing identity pins")
    pins = re.findall(r'"([0-9a-f]{40})"', listed.group(1))
    if not pins:
        raise ValueError("signing identity has no certificate pins")
    if len(pins) == 1:
        return team.group(1), f'certificate leaf = H"{pins[0]}"'
    return team.group(1), "(" + " or ".join(f'certificate leaf = H"{pin}"' for pin in pins) + ")"


def certificates_for_workflow(workflow, clause):
    definitions = re.findall(r"(?m)^[ \t]*SIGNING_CERTIFICATE_REQUIREMENT:[ \t]*'(.*)'$", workflow)
    if definitions != [clause]:
        return ["SIGNING_CERTIFICATE_REQUIREMENT does not equal the signing identity certificate clause"]
    parent = [line for line in workflow.splitlines() if "certificate leaf[subject.OU]" in line]
    bad_parent = [line for line in parent
                  if not line.rstrip(" \\").endswith('\\"$APPLE_TEAM_ID\\" and $SIGNING_CERTIFICATE_REQUIREMENT"')]
    if not parent or bad_parent:
        return ["a certificate requirement line omits the pinned certificate clause"]
    variables = re.findall(
        r"(?m)^[ \t]*([A-Z0-9_]+)=[^\n]*\$SIGNING_CERTIFICATE_REQUIREMENT", workflow)
    command_lines = [line for line in joined_shell(workflow).splitlines() if "codesign --verify" in line]
    pinned = False
    for line in command_lines:
        if "-R=" not in line:
            continue
        if "$SIGNING_CERTIFICATE_REQUIREMENT" in line or any("$" + variable in line for variable in variables):
            pinned = True
    if not pinned:
        return ["no codesign --verify command requires SIGNING_CERTIFICATE_REQUIREMENT"]
    return []


def load_files(root):
    files = {}
    missing = []
    for relative in AUDITED_FILES:
        path = Path(root) / relative
        try:
            files[relative] = path.read_text(encoding="utf-8")
        except FileNotFoundError:
            missing.append(relative)
        except OSError:
            missing.append(relative)
    return files, sorted(missing)


def input_records(root):
    records = []
    for relative in AUDITED_FILES:
        path = Path(root) / relative
        try:
            data = path.read_bytes()
        except OSError:
            records.append({"path": relative, "present": False, "bytes": 0, "sha256": None})
            continue
        records.append({"path": relative, "present": True, "bytes": len(data),
                        "sha256": hashlib.sha256(data).hexdigest()})
    return sorted(records, key=lambda record: record["path"])


def run_checks(root):
    files, missing = load_files(root)
    checks = []

    if missing:
        checks.append(check_fail("inputs.required-files", "inputs",
                                 f"{len(missing)} required pipeline file(s) are missing", missing))
    else:
        checks.append(check_ok("inputs.required-files", "inputs",
                               f"all {len(AUDITED_FILES)} audited pipeline files are present", list(AUDITED_FILES)))

    # --- Build determinism -------------------------------------------------
    cache_ok = (f"{CACHE_SWITCH}: 'off'" in files.get(".github/workflows/release-provider.yml", "")
                and f"{CACHE_SWITCH}: 'off'" in files.get(".github/workflows/release-qualify.yml", ""))
    action = files.get(".github/actions/provider-release-build/action.yml", "")
    cache_steps = []
    lines = action.splitlines()
    for index, line in enumerate(lines):
        if re.search(r"uses:\s*actions/cache/(?:restore|save)@", line):
            window = "\n".join(lines[max(0, index - 4):index + 1])
            if f"env.{CACHE_SWITCH} != 'off'" not in window:
                cache_steps.append(index + 1)
    if cache_ok and not cache_steps:
        checks.append(check_ok("build.cold-release-lanes", "build",
                               "release and qualification lanes disable Actions caches and compile cold",
                               [".github/workflows/release-provider.yml",
                                ".github/workflows/release-qualify.yml",
                                ".github/actions/provider-release-build/action.yml"]))
    else:
        evidence_list = []
        if not cache_ok:
            evidence_list += evidence(".github/workflows/release-provider.yml")
            evidence_list += evidence(".github/workflows/release-qualify.yml")
        evidence_list += evidence(".github/actions/provider-release-build/action.yml", cache_steps)
        checks.append(check_fail("build.cold-release-lanes", "build",
                                 "release lanes must turn the Actions cache switch off and gate every cache step", evidence_list))

    unpinned = []
    allowed_local = []
    for relative in AUDITED_FILES:
        if not (relative.startswith(".github/workflows/") or relative == ".github/actions/provider-release-build/action.yml"):
            continue
        for number, line in enumerate(files.get(relative, "").splitlines(), 1):
            for target in re.findall(r"\buses:\s*(\S+)", line):
                if target.startswith("./") or target.startswith("docker://"):
                    continue
                if re.fullmatch(r"[^@\s]+@[0-9a-f]{40}", target):
                    allowed_local.append(f"{relative}:{number}")
                else:
                    unpinned.append(f"{relative}:{number}")
    if unpinned:
        checks.append(check_fail("build.actions-pinned", "build",
                                 "every GitHub Action must be pinned to a full commit SHA", unpinned))
    else:
        checks.append(check_ok("build.actions-pinned", "build",
                               "every GitHub Action reference is pinned to a full commit SHA",
                               allowed_local[:1] or [".github/actions/provider-release-build/action.yml"]))

    source_patterns = [
        (".github/actions/provider-release-build/action.yml", r'git rev-parse HEAD\)" = "\$GITHUB_SHA"'),
        (".github/actions/provider-release-build/action.yml", r"git diff --exit-code HEAD --ignore-submodules=none"),
        (".github/actions/provider-release-build/action.yml", r"git submodule status --recursive \| grep -qE '\^\[-\+U\]'"),
        (".github/workflows/release-provider.yml", r'test "\$\(git rev-parse HEAD\)" = "\$GITHUB_SHA"'),
        (".github/workflows/release-provider.yml", r"verify-source"),
        (".github/workflows/release-provider.yml", r"provider-signing-validation.py unpack"),
        (".github/workflows/provider-signing-validation.yml", r"verify-validation-source --source \"\$SOURCE_SHA\""),
        (".github/workflows/provider-signing-validation.yml", r'test "\$\(git -C candidate rev-parse HEAD\)" = "\$EXPECTED_SOURCE"'),
        (".github/workflows/release-desktop.yml", r"verify-desktop-source"),
        (".github/workflows/release-desktop.yml", r"Verify reviewed source before any signing credential"),
    ]
    missing_source = [(path, pattern) for path, pattern in source_patterns
                      if not re.search(pattern, files.get(path, ""))]
    if missing_source:
        checks.append(check_fail("build.clean-source-binding", "build",
                                 "release sources must be bound to verified commits, clean diffs and clean submodules",
                                 [path for path, _ in missing_source]))
    else:
        checks.append(check_ok("build.clean-source-binding", "build",
                               "release sources are bound to verified commits, clean diffs and clean submodules",
                               [".github/actions/provider-release-build/action.yml",
                                ".github/workflows/release-provider.yml",
                                ".github/workflows/provider-signing-validation.yml",
                                ".github/workflows/release-desktop.yml"]))

    toolchain_patterns = [
        ("scripts/prepare-provider-release-toolchain.sh", r"release\)\s*\n\s*sdk_versions=\(27\.2\)\s*\n\s*swift_version=6\.4\.2"),
        ("scripts/prepare-provider-release-toolchain.sh", r"qualification\)\s*\n\s*sdk_versions=\(27\.2 27\.0\)\s*\n\s*swift_version=6\.4"),
        ("scripts/install-release-cmake.sh", r"version=3\.31\.12"),
        (".github/workflows/release-provider.yml", r"DARKBLOOM_PROVIDER_TOOLCHAIN:\s*release"),
        (".github/workflows/release-provider.yml", r"MLX_METALLIB_DEPLOYMENT_TARGET:\s*'26\.2'"),
        (".github/workflows/release-provider.yml", r"python-version:\s*'3\.12\.10'"),
        (".github/workflows/release-qualify.yml", r"DARKBLOOM_PROVIDER_TOOLCHAIN:\s*release"),
        (".github/workflows/release-qualify.yml", r"python-version:\s*'3\.12\.10'"),
        (".github/workflows/provider-signing-validation.yml", r"DARKBLOOM_PROVIDER_TOOLCHAIN:\s*release"),
        (".github/workflows/provider-signing-validation.yml", r"python-version:\s*'3\.12\.10'"),
        (".github/workflows/release-desktop.yml", r"python-version:\s*'3\.12\.10'"),
        (".github/workflows/release-desktop.yml", r"node-version:\s*'22'"),
    ]
    missing_toolchain = [(path, pattern) for path, pattern in toolchain_patterns
                         if not re.search(pattern, files.get(path, ""))]
    pin_values = [
        (".github/workflows/release-provider.yml", r"python-version:\s*'([^']*)'", {"3.12.10"}),
        (".github/workflows/release-qualify.yml", r"python-version:\s*'([^']*)'", {"3.12.10"}),
        (".github/workflows/provider-signing-validation.yml", r"python-version:\s*'([^']*)'", {"3.12.10"}),
        (".github/workflows/release-desktop.yml", r"python-version:\s*'([^']*)'", {"3.12.10"}),
        (".github/workflows/release-desktop.yml", r"node-version:\s*'([^']*)'", {"22"}),
        (".github/workflows/release-provider.yml", r"DARKBLOOM_PROVIDER_TOOLCHAIN:\s*(\S+)", {"release"}),
        (".github/workflows/release-qualify.yml", r"DARKBLOOM_PROVIDER_TOOLCHAIN:\s*(\S+)", {"release"}),
        (".github/workflows/provider-signing-validation.yml", r"DARKBLOOM_PROVIDER_TOOLCHAIN:\s*(\S+)", {"release"}),
        (".github/workflows/release-provider.yml", r"MLX_METALLIB_DEPLOYMENT_TARGET:\s*'([^']*)'", {"26.2"}),
    ]
    for path, pattern, allowed in pin_values:
        values = re.findall(pattern, files.get(path, ""))
        if not values or any(value.strip("'\"") not in allowed for value in values):
            missing_toolchain.append((path, pattern))
    if missing_toolchain:
        checks.append(check_fail("build.toolchain-pins", "build",
                                 "release toolchain pins must match the reviewed SDK 27.2 / Swift 6.4.2 / Python 3.12.10 set",
                                 [path for path, _ in missing_toolchain]))
    else:
        checks.append(check_ok("build.toolchain-pins", "build",
                               "release toolchain pins match the reviewed SDK 27.2 / Swift 6.4.2 / Python 3.12.10 set",
                               ["scripts/prepare-provider-release-toolchain.sh",
                                ".github/workflows/release-provider.yml",
                                ".github/workflows/release-desktop.yml"]))

    fixed_stack = (
        "-Xlinker -stack_size -Xlinker 0x800000" in action
        and "scripts/check-fixed-stack.sh" in action
        and "-Xlinker -stack_size -Xlinker 0x800000" in files.get(".github/workflows/provider-signing-validation.yml", "")
        and "scripts/check-fixed-stack.sh" in files.get(".github/workflows/provider-signing-validation.yml", "")
    )
    if fixed_stack:
        checks.append(check_ok("build.fixed-stack", "build",
                               "release and signing-validation builds link the fixed 8 MiB stack and check it",
                               [".github/actions/provider-release-build/action.yml",
                                ".github/workflows/provider-signing-validation.yml"]))
    else:
        checks.append(check_fail("build.fixed-stack", "build",
                                 "release and signing-validation builds must link and check the fixed 8 MiB stack",
                                 [".github/actions/provider-release-build/action.yml",
                                  ".github/workflows/provider-signing-validation.yml"]))

    download_workflows = [".github/workflows/release-provider.yml", ".github/workflows/release-desktop.yml",
                          ".github/workflows/provider-signing-validation.yml"]
    artifact_problems = []
    for relative in download_workflows:
        text = files.get(relative, "")
        if re.search(r"gh run download|actions/download-artifact@|artifacts\?name", text):
            artifact_problems.append(relative)
            continue
        for match in re.finditer(r"(?m)^[ \t]*python3\s+(?:\./)?(?:tooling/)?scripts/provider-release-publication\.py download", text):
            block = text[match.start():match.start() + 400]
            if not all(flag in block for flag in ("--artifact-id", "--artifact-digest", "--run-id")):
                artifact_problems.append(relative)
                break
    if artifact_problems:
        checks.append(check_fail("build.artifact-identity", "build",
                                 "artifact handoffs must download by artifact id, digest and run id",
                                 artifact_problems))
    else:
        checks.append(check_ok("build.artifact-identity", "build",
                               "artifact handoffs download by artifact id, digest and run id",
                               [".github/workflows/release-provider.yml",
                                ".github/workflows/release-desktop.yml",
                                ".github/workflows/provider-signing-validation.yml"]))

    validation = files.get("scripts/provider-signing-validation.py", "")
    manifest_needles = [
        'actual != manifest["files"]', 'manifest["source_sha"] != arguments.source_sha',
        'manifest["version"] != arguments.version', 'unicodedata.normalize("NFC"',
        ".casefold()", "member.isfile() or member.isdir()", "MAX_ARCHIVE_BYTES", "MAX_MEMBER_BYTES",
        "MAX_TOTAL_BYTES", "MAX_ARCHIVE_MEMBERS",
        'sha256(arguments.output / "validation-inputs" / name) != sha256(tooling / "provider-swift" / name)',
        '"packaging": names', '"submodules": submodules',
    ]
    missing_manifest = missing_substrings(validation, manifest_needles)
    if missing_manifest:
        checks.append(check_fail("build.unsigned-manifest", "build",
                                 "unsigned artifact unpack must bind source, version, inventory, modes and reviewed entitlements",
                                 ["scripts/provider-signing-validation.py"]))
    else:
        checks.append(check_ok("build.unsigned-manifest", "build",
                               "unsigned artifact unpack binds source, version, inventory, modes and reviewed entitlements",
                               ["scripts/provider-signing-validation.py"]))

    metallib_needles = [
        "scripts/fetch-metallib.sh", 'git -C "$MLX_SRC" status --porcelain=v1 --untracked-files=all',
        "${MLX_SHA}", "${HELPER_SHA}", "${METAL_SHA}", "${CMAKE_SHA}", "${SDK}", "MLX_METALLIB_DEPLOYMENT_TARGET",
    ]
    if missing_substrings(action, metallib_needles):
        checks.append(check_fail("build.metallib-source-matched", "build",
                                 "metallib validation must bind to clean MLX source, compiler and SDK hashes",
                                 [".github/actions/provider-release-build/action.yml"]))
    else:
        checks.append(check_ok("build.metallib-source-matched", "build",
                               "metallib validation binds to clean MLX source, compiler and SDK hashes",
                               [".github/actions/provider-release-build/action.yml"]))

    archive_files = [".github/workflows/release-provider.yml", ".github/workflows/release-desktop.yml",
                     ".github/workflows/provider-signing-validation.yml", ".github/actions/provider-release-build/action.yml"]
    tar_lines = []
    missing_copyfile = []
    for relative in archive_files:
        for number, line in enumerate(files.get(relative, "").splitlines(), 1):
            if re.search(r"\btar\s+(?:-[a-zA-Z]*)?c[a-zA-Z]*z[f]?f\b|\btar\s+czf\b", line):
                tar_lines.append(f"{relative}:{number}")
                if "COPYFILE_DISABLE=1" not in line:
                    missing_copyfile.append(f"{relative}:{number}")
    canonical_calls = []
    for relative in archive_files:
        if "provider-release-canonical-archive.py" in files.get(relative, ""):
            canonical_calls.append(relative)
    if missing_copyfile:
        checks.append(check_finding("archive.copyfile-disable", "build", "P2",
                                    "release tar creation omits COPYFILE_DISABLE=1, so AppleDouble/xattr entries can enter the archive",
                                    missing_copyfile))
    else:
        checks.append(check_ok("archive.copyfile-disable", "build",
                               "every release tar creation sets COPYFILE_DISABLE=1", tar_lines))
    if tar_lines:
        message = ("release tar creation uses raw tar metadata; archived bytes (mtimes, owners, gzip mtime) vary across builds"
                   if not canonical_calls else
                   "some release tar creation still uses raw tar metadata instead of the canonical archive helper")
        checks.append(check_finding("archive.canonical-metadata", "build", "P3", message, tar_lines))
    else:
        checks.append(check_ok("archive.canonical-metadata", "build",
                               "release archives use the canonical deterministic archive helper", canonical_calls))
    canonical_script = files.get("scripts/provider-release-canonical-archive.py", "")
    canonical_needles = [
        "CANONICAL_MTIME", "gzip.GzipFile(filename=\"\", mode=\"wb\", fileobj=raw, compresslevel=9, mtime=0)",
        'info.uid = 0', 'info.gid = 0', 'info.uname = ""', 'info.gname = ""', "info.mtime = CANONICAL_MTIME",
        "FORBIDDEN_PREFIXES", "symlink_problem",
    ]
    if missing_substrings(canonical_script, canonical_needles):
        checks.append(check_fail("archive.canonical-helper", "build",
                                 "canonical archive helper must pin metadata, gzip mtime and safe member rules",
                                 ["scripts/provider-release-canonical-archive.py"]))
    else:
        checks.append(check_ok("archive.canonical-helper", "build",
                               "canonical archive helper pins metadata, gzip mtime and safe member rules",
                               ["scripts/provider-release-canonical-archive.py"]))

    # --- Signing ------------------------------------------------------------
    import_script = files.get("scripts/import-signing-certificate.sh", "")
    remove_script = files.get("scripts/remove-signing-keychain.sh", "")
    keychain_needles = [
        ("scripts/import-signing-certificate.sh", "openssl rand -hex 24"),
        ("scripts/import-signing-certificate.sh", "security set-keychain-settings -lut 3600"),
        ("scripts/import-signing-certificate.sh", "security list-keychains -d user -s"),
        ("scripts/import-signing-certificate.sh", "security import \"$certificate\" -k \"$keychain\" -P \"$P12_PASSWORD\""),
        ("scripts/import-signing-certificate.sh", "-T /usr/bin/codesign -f pkcs12 -x"),
        ("scripts/import-signing-certificate.sh", "security set-key-partition-list -S apple-tool:,apple:"),
        ("scripts/import-signing-certificate.sh", "grep -Eq '^ +[1-9][0-9]* valid identities found'"),
        ("scripts/import-signing-certificate.sh", "DEVELOPER_ID"),
        ("scripts/import-signing-certificate.sh", "trap 'rm -f \"$certificate\"' EXIT"),
        ("scripts/remove-signing-keychain.sh", "security delete-keychain \"$keychain\""),
        ("scripts/remove-signing-keychain.sh", "test ! -e \"$keychain\""),
        ("scripts/remove-signing-keychain.sh", "security find-identity -p codesigning"),
        ("scripts/remove-signing-keychain.sh", "grep -F -q -- \"$identity\""),
    ]
    keychain_problems = []
    for relative, needle in keychain_needles:
        if needle not in files.get(relative, ""):
            keychain_problems.append(relative)
    order_specs = [
        (".github/workflows/release-provider.yml", "build-and-release",
         ["Import Developer ID certificate", "Sign bundle", "Remove the signing keychain",
          "Verify the signed bundle and prepare the notarization input", "Notarize bundle",
          "Staple and verify the final artifact"]),
        (".github/workflows/release-desktop.yml", "sign",
         ["Import Developer ID certificate", "Sign the app", "Remove the signing keychain",
          "Check the signature and prepare the notarization input", "Notarize the app",
          "Staple and verify the notarized app"]),
        (".github/workflows/release-desktop.yml", "sign-dmg",
         ["Import Developer ID certificate", "Sign the disk image", "Remove the signing keychain",
          "Notarize the disk image", "Staple the disk image and restamp the feed", "Verify the release"]),
        (".github/workflows/provider-signing-validation.yml", "signing",
         ["Import Developer ID certificate", "Sign and statically verify the app",
          "Remove the signing keychain", "Validate Apple notarization", "Staple and verify the notarized app"]),
    ]
    for relative, job_name, names in order_specs:
        job = parse_jobs(files.get(relative, "")).get(job_name, "")
        positions = step_order(job, names)
        if positions is None:
            keychain_problems.append(relative)
            continue
        remove_index = names.index("Remove the signing keychain")
        remove_position = positions[remove_index]
        if "--keychain" in job[remove_position:]:
            keychain_problems.append(relative)
    if keychain_problems:
        checks.append(check_fail("signing.keychain-isolation", "signing",
                                 "signing keychains must be isolated, removed after signing and verified gone before notarization",
                                 sorted(set(keychain_problems))))
    else:
        checks.append(check_ok("signing.keychain-isolation", "signing",
                               "signing keychains are isolated, removed after signing and verified gone before notarization",
                               ["scripts/import-signing-certificate.sh",
                                "scripts/remove-signing-keychain.sh",
                                ".github/workflows/release-provider.yml",
                                ".github/workflows/release-desktop.yml",
                                ".github/workflows/provider-signing-validation.yml"]))

    secret_specs = [
        (".github/workflows/release-provider.yml", "build-and-release", {
            "COORDINATOR_URL": {"Resolve release metadata URLs"},
            "DEV_COORDINATOR_URL": {"Resolve release metadata URLs"},
            "DEV_R2_PUBLIC_URL": {"Resolve release metadata URLs"},
            "PROD_COORDINATOR_URL": {"Resolve release metadata URLs"},
            "PROD_R2_PUBLIC_URL": {"Resolve release metadata URLs"},
            "R2_PUBLIC_URL": {"Resolve release metadata URLs"},
            "STAGING_COORDINATOR_URL": {"Resolve release metadata URLs"},
            "STAGING_R2_PUBLIC_URL": {"Resolve release metadata URLs"},
            "APPLE_CERTIFICATE_P12": {"Import Developer ID certificate"},
            "APPLE_CERTIFICATE_PASSWORD": {"Import Developer ID certificate"},
            "PROVISIONING_PROFILE_BASE64": {"Embed provisioning profile"},
            "APPLE_ID": {"Notarize bundle"},
            "APPLE_APP_PASSWORD": {"Notarize bundle"},
        }),
        (".github/workflows/provider-signing-validation.yml", "signing", {
            "APPLE_CERTIFICATE_P12": {"Import Developer ID certificate"},
            "APPLE_CERTIFICATE_PASSWORD": {"Import Developer ID certificate"},
            "PROVISIONING_PROFILE_BASE64": {"Embed and check the provisioning profile"},
            "APPLE_ID": {"Validate Apple notarization"},
            "APPLE_APP_PASSWORD": {"Validate Apple notarization"},
        }),
        (".github/workflows/release-desktop.yml", "sign", {
            "APPLE_CERTIFICATE_P12": {"Import Developer ID certificate"},
            "APPLE_CERTIFICATE_PASSWORD": {"Import Developer ID certificate"},
            "APPLE_ID": {"Notarize the app"},
            "APPLE_APP_PASSWORD": {"Notarize the app"},
        }),
        (".github/workflows/release-desktop.yml", "sign-dmg", {
            "APPLE_CERTIFICATE_P12": {"Import Developer ID certificate"},
            "APPLE_CERTIFICATE_PASSWORD": {"Import Developer ID certificate"},
            "APPLE_ID": {"Notarize the disk image"},
            "APPLE_APP_PASSWORD": {"Notarize the disk image"},
        }),
    ]
    secret_problems = []
    for relative, job_name, owners in secret_specs:
        job = parse_jobs(files.get(relative, "")).get(job_name)
        if not job:
            secret_problems.append(relative)
            continue
        steps = parse_steps(job)
        occurrences = re.findall(r"secrets\.([A-Z0-9_]+)", job)
        if set(occurrences) - set(owners):
            secret_problems.append(relative)
            continue
        for secret, allowed in owners.items():
            count = occurrences.count(secret)
            if count == 0:
                secret_problems.append(relative)
                continue
            in_steps = sum(body.count("secrets." + secret) for name, body in steps if name in allowed)
            hit_steps = {name for name, body in steps if "secrets." + secret in body}
            if in_steps != count or not hit_steps <= allowed:
                secret_problems.append(relative)
    no_secret_jobs = [
        (".github/workflows/release-provider.yml", "build-provider"),
        (".github/workflows/release-desktop.yml", "build"),
        (".github/workflows/release-desktop.yml", "package"),
        (".github/workflows/provider-signing-validation.yml", "build"),
    ]
    for relative, job_name in no_secret_jobs:
        job = parse_jobs(files.get(relative, "")).get(job_name)
        if not job or "secrets." in job:
            secret_problems.append(relative)
    if secret_problems:
        checks.append(check_fail("signing.secret-scoping", "signing",
                                 "release secrets must reach only their owning steps",
                                 sorted(set(secret_problems))))
    else:
        checks.append(check_ok("signing.secret-scoping", "signing",
                               "release secrets reach only their owning steps",
                               [".github/workflows/release-provider.yml",
                                ".github/workflows/provider-signing-validation.yml",
                                ".github/workflows/release-desktop.yml"]))

    identity = files.get("provider-swift/Sources/DarkbloomSigningIdentity/DarkbloomSigningIdentity.swift", "")
    try:
        team, clause = certificate_clause(identity)
    except ValueError:
        team, clause = None, None
    if clause is None:
        checks.append(check_fail("signing.certificate-pin", "signing",
                                 "cannot read DarkbloomSigningIdentity certificate pins", [AUDITED_FILES[7]]))
    else:
        pin_problems = []
        for relative in [".github/workflows/release-provider.yml", ".github/workflows/provider-signing-validation.yml"]:
            workflow = files.get(relative, "")
            if f"APPLE_TEAM_ID: '{team}'" not in workflow and f"APPLE_TEAM_ID: {team}" not in workflow:
                pin_problems.append(relative)
            pin_problems += [relative] * len(certificates_for_workflow(workflow, clause))
        if pin_problems:
            checks.append(check_fail("signing.certificate-pin", "signing",
                                     "provider signing workflows must verify the pinned Developer ID certificate clause",
                                     sorted(set(pin_problems))))
        else:
            checks.append(check_ok("signing.certificate-pin", "signing",
                                   "provider signing workflows verify the pinned Developer ID certificate clause",
                                   [".github/workflows/release-provider.yml",
                                    ".github/workflows/provider-signing-validation.yml"]))

        desktop = files.get(".github/workflows/release-desktop.yml", "")
        desktop_problems = certificates_for_workflow(desktop, clause)
        if desktop_problems:
            desktop_evidence = []
            desktop_evidence += match_evidence(files, ".github/workflows/release-desktop.yml",
                                               r"codesign --verify|TeamIdentifier=|awk -v team")
            desktop_evidence += match_evidence(files, "scripts/test-signing-certificate-pins.py",
                                           r"def test_release_workflows_verify_against_the_list")
            checks.append(check_finding("signing.desktop-certificate-pin", "signing", "P2",
                                        "desktop release signs and verifies only the team identifier, not the pinned Developer ID certificate clause",
                                        desktop_evidence))
        else:
            checks.append(check_ok("signing.desktop-certificate-pin", "signing",
                                   "desktop release verifies the pinned Developer ID certificate clause",
                                   [".github/workflows/release-desktop.yml"]))

    bundle_needles = [
        ("scripts/provider-signing-validation.py",
         ["is_arm64_macho", "HARDENED_RUNTIME_FLAG", "runtime_exceptions", "platform_restricted",
          "debug_task_allowed", "developer_id_problem", "check_launch_constraints", "coordinator_pin"]),
        (".github/workflows/release-provider.yml",
         ["bundle-entitlements --app \"$APP\"", "coordinator-pin --app \"$APP\"",
          "check-platform-restrictions.sh --signed", "sign-cluster-helpers.sh --verify"]),
        (".github/workflows/provider-signing-validation.yml",
         ["sign-cluster-helpers.sh --verify", "check-platform-restrictions.sh --signed"]),
    ]
    bundle_problems = []
    for relative, needles in bundle_needles:
        if missing_substrings(files.get(relative, ""), needles):
            bundle_problems.append(relative)
    if bundle_problems:
        checks.append(check_fail("signing.bundle-verification", "signing",
                                 "signed bundles must be checked for architecture, entitlements, launch constraints and coordinator pin",
                                 sorted(set(bundle_problems))))
    else:
        checks.append(check_ok("signing.bundle-verification", "signing",
                               "signed bundles are checked for architecture, entitlements, launch constraints and coordinator pin",
                               [".github/workflows/release-provider.yml",
                                ".github/workflows/release-provider.yml",
                                "scripts/provider-signing-validation.py"]))

    desktop_signer = files.get("scripts/sign-desktop-app.py", "")
    signer_needles = ["refuse_provider_code", "is_macho", "\"--options\", \"runtime\"", "\"--timestamp\"",
                      "\"--verify\", \"--deep\", \"--strict\"", "nested.sort"]
    if missing_substrings(desktop_signer, signer_needles):
        checks.append(check_fail("signing.desktop-signer", "signing",
                                 "desktop signer must refuse provider code and sign nested code inside-out with runtime and timestamp",
                                 ["scripts/sign-desktop-app.py"]))
    else:
        checks.append(check_ok("signing.desktop-signer", "signing",
                               "desktop signer refuses provider code and signs nested code inside-out with runtime and timestamp",
                               ["scripts/sign-desktop-app.py"]))

    source_gate_needles = [
        (".github/workflows/release-provider.yml", ["provider-release-resume.py verify-source"]),
        (".github/workflows/release-desktop.yml", ["verify-desktop-source"]),
        (".github/workflows/provider-signing-validation.yml", ["verify-validation-source --source \"$SOURCE_SHA\""]),
        ("scripts/provider_release_resume/api.py", ["verification", "verified", "verify_source", "verify_tag", "merge_base_commit"]),
    ]
    source_problems = []
    for relative, needles in source_gate_needles:
        if missing_substrings(files.get(relative, ""), needles):
            source_problems.append(relative)
    if source_problems:
        checks.append(check_fail("signing.source-gate", "signing",
                                 "signed sources must be verified commits on reviewed master ancestry or a signed tag",
                                 sorted(set(source_problems))))
    else:
        checks.append(check_ok("signing.source-gate", "signing",
                               "signed sources are verified commits on reviewed master ancestry or a signed tag",
                               [".github/workflows/release-provider.yml",
                                ".github/workflows/release-desktop.yml",
                                ".github/workflows/provider-signing-validation.yml"]))

    # --- Notarization -------------------------------------------------------
    notarize_script = files.get("scripts/notarize-artifact.sh", "")
    notary_problems = []
    script_needles = ["notarytool submit", "--wait", 'status" != Accepted', "notarytool log", "exit 1"]
    if missing_substrings(notarize_script, script_needles):
        notary_problems.append("scripts/notarize-artifact.sh")
    notary_workflow_needles = [
        (".github/workflows/release-provider.yml",
         ["xcrun notarytool submit", 'NOTARY_STATUS" != "Accepted"', "xcrun stapler staple", "xcrun stapler validate",
          "spctl --assess"]),
        (".github/workflows/release-desktop.yml",
         ["./scripts/notarize-artifact.sh", "xcrun stapler staple", "xcrun stapler validate", "spctl --assess",
          "grep -q \"source=Notarized Developer ID\""]),
        (".github/workflows/provider-signing-validation.yml",
         ["xcrun notarytool submit", 'result.get("status")=="Accepted"', "xcrun stapler staple",
          "xcrun stapler validate", "spctl --assess"]),
    ]
    for relative, needles in notary_workflow_needles:
        if missing_substrings(files.get(relative, ""), needles):
            notary_problems.append(relative)
    if notary_problems:
        checks.append(check_fail("notarization.accepted-and-stapled", "notarization",
                                 "every notarized release artifact must require Accepted, be stapled and pass Gatekeeper verification",
                                 sorted(set(notary_problems))))
    else:
        checks.append(check_ok("notarization.accepted-and-stapled", "notarization",
                               "every notarized release artifact requires Accepted, is stapled and passes Gatekeeper verification",
                               ["scripts/notarize-artifact.sh",
                                ".github/workflows/release-provider.yml",
                                ".github/workflows/release-desktop.yml",
                                ".github/workflows/provider-signing-validation.yml"]))

    retention_needles = [
        ("scripts/provider-signing-validation.py", ["notarization_id", "notarization_status", "arguments.notary"]),
        (".github/workflows/provider-signing-validation.yml",
         ["signing-validation.py receipt", "notary-result.json"]),
    ]
    validation_receipt_ok = not any(missing_substrings(files.get(relative, ""), needles)
                                    for relative, needles in retention_needles)
    if validation_receipt_ok:
        checks.append(check_ok("notarization.validation-receipt", "notarization",
                               "signing validation binds the Accepted notary submission id and status into its retained receipt",
                               [".github/workflows/provider-signing-validation.yml",
                                "scripts/provider-signing-validation.py"]))
    else:
        checks.append(check_fail("notarization.validation-receipt", "notarization",
                                 "signing validation must bind the Accepted notary submission id and status into its retained receipt",
                                 ["scripts/provider-signing-validation.py", ".github/workflows/provider-signing-validation.yml"]))

    publication = files.get("scripts/provider-release-publication.py", "")
    provenance_match = re.search(r"provenance = \{(.*?)\}", publication, re.S)
    provenance_text = provenance_match.group(1) if provenance_match else ""
    provenance_has_notary = "notary" in provenance_text.lower() or "notarization" in provenance_text.lower()
    provider_retains_notary = bool(re.search(
        r"upload-artifact[\s\S]{0,600}?path:[\s\S]{0,400}?notary-result\.json", files.get(".github/workflows/release-provider.yml", "")))
    provenance_line = line_numbers(publication, r"^    provenance = \{")
    if provenance_has_notary or provider_retains_notary:
        checks.append(check_ok("notarization.provenance-binding", "notarization",
                               "published provenance or retained publication artifact binds the notary submission result",
                               ["scripts/provider-release-publication.py"]))
    else:
        evidence_list = evidence("scripts/provider-release-publication.py",
                                 provenance_line or line_numbers(publication, r"provenance\s*=") or [1])
        evidence_list += match_evidence(files, ".github/workflows/release-provider.yml", r"notary-result\.json|--output-format json")
        checks.append(check_finding("notarization.provenance-binding", "notarization", "P2",
                                    "published provenance and retained publication artifact do not record the Accepted notary submission id/status",
                                    evidence_list))

    desktop = files.get(".github/workflows/release-desktop.yml", "")
    desktop_jobs = parse_jobs(desktop)
    sign_job = desktop_jobs.get("sign", "")
    sign_dmg_job = desktop_jobs.get("sign-dmg", "")
    retention_body = step_body(sign_dmg_job, "Retain the verified release") or ""
    retention_paths = upload_artifact_paths(retention_body)
    app_result_path = notarize_output_path(sign_job, "notary-app.json")
    dmg_result_path = notarize_output_path(sign_dmg_job, "notary-dmg.json")
    sign_uploads_app_result = bool(app_result_path) and any(
        step_uploads_artifact(body) and app_result_path in upload_artifact_paths(body)
        for _, body in parse_steps(sign_job))
    sign_dmg_downloads_signed = re.search(r'--directory\s+"?\$RUNNER_TEMP/signed"?', sign_dmg_job) is not None
    app_retained_path = ("$RUNNER_TEMP/signed/" + app_result_path.rsplit("/", 1)[-1]) if app_result_path else None
    desktop_notary_retained = (
        app_result_path is not None and dmg_result_path is not None
        and sign_uploads_app_result and sign_dmg_downloads_signed
        and app_retained_path in retention_paths and dmg_result_path in retention_paths)
    if desktop_notary_retained:
        checks.append(check_ok("notarization.desktop-result-retained", "notarization",
                               "desktop release retains both notary submission results with the verified artifacts",
                               match_evidence(files, ".github/workflows/release-desktop.yml",
                                              r"notary-app\.json|notary-dmg\.json|Retain the verified release")))
    else:
        evidence_list = match_evidence(files, ".github/workflows/release-desktop.yml",
                                       r"notary-app\.json|notary-dmg\.json|Retain the verified release")
        checks.append(check_finding("notarization.desktop-result-retained", "notarization", "P3",
                                    "desktop release does not retain its notary submission result files with the verified release artifacts",
                                    evidence_list))

    argv_hits = []
    for relative in ["scripts/notarize-artifact.sh", ".github/workflows/release-provider.yml",
                     ".github/workflows/provider-signing-validation.yml"]:
        numbers = [number for number, line in enumerate(files.get(relative, "").splitlines(), 1)
                   if '--password "$APPLE_APP_PASSWORD"' in line]
        if numbers:
            argv_hits += evidence(relative, numbers)
    if argv_hits:
        checks.append(check_finding("notarization.credential-argv", "notarization", "P3",
                                    "notarytool receives the app-specific password on its command line, visible to process listings on the runner",
                                    argv_hits))
    else:
        checks.append(check_ok("notarization.credential-argv", "notarization",
                               "notarization credentials are not passed on the notarytool command line", []))

    # --- Deterministic receipts --------------------------------------------
    receipt_needles = [
        "json.dump(value, destination, indent=2)", 'sorted(root.rglob("*"))',
        '"submodules": submodules', '"files": inventory(root)', '"notarization_id": notarization["id"]',
        '"notarization_status": notarization["status"]',
    ]
    if missing_substrings(validation, receipt_needles):
        checks.append(check_fail("receipt.validation-deterministic", "receipts",
                                 "signing-validation receipts must be sorted, inventory-bound and include source, submodule and notarization identity",
                                 ["scripts/provider-signing-validation.py"]))
    else:
        checks.append(check_ok("receipt.validation-deterministic", "receipts",
                               "signing-validation receipts are sorted, inventory-bound and include source, submodule and notarization identity",
                               ["scripts/provider-signing-validation.py"]))

    binding_needles = [
        "payload_sha256", "provenance_sha256", "Retained artifact digest mismatch", "source/signing run mismatch",
        "bundle_hash", "Staged signed bundle digest mismatch",
        "Actions artifact identity, digest, or originating run mismatch",
    ]
    artifact_script = files.get("scripts/provider_release_artifact.py", "")
    binding_needles_publication = ["sha256(bundle) != payload['bundle_hash']", "Signed bundle changed after final verification",
                                   "Publication identity mismatch", "--artifact-id", "--artifact-digest",
                                   "--run-id"]
    if missing_substrings(artifact_script, binding_needles) or missing_substrings(publication, binding_needles_publication):
        checks.append(check_fail("receipt.publication-binding", "receipts",
                                 "publication payload and provenance must bind source, signing run, unsigned artifact and final bundle digest",
                                 ["scripts/provider_release_artifact.py", "scripts/provider-release-publication.py"]))
    else:
        checks.append(check_ok("receipt.publication-binding", "receipts",
                               "publication payload and provenance bind source, signing run, unsigned artifact and final bundle digest",
                               ["scripts/provider_release_artifact.py", "scripts/provider-release-publication.py"]))

    provenance_submodules = "submodules" in provenance_text
    if provenance_submodules:
        checks.append(check_ok("receipt.submodule-pins", "receipts",
                               "published provenance records the recursive submodule pins",
                               ["scripts/provider-release-publication.py"]))
    else:
        evidence_list = evidence("scripts/provider-release-publication.py",
                                 provenance_line or line_numbers(publication, r"provenance\s*=") or [1])
        evidence_list += match_evidence(files, "scripts/provider-signing-validation.py", r"submodules")
        checks.append(check_finding("receipt.submodule-pins", "receipts", "P3",
                                    "published provenance omits recursive submodule pins recorded only on the validation receipt",
                                    evidence_list))

    checks.sort(key=lambda item: item["id"])
    return checks


def build_receipt(root):
    checks = run_checks(root)
    summary = {
        "checks": len(checks),
        "pass": sum(1 for item in checks if item["status"] == "pass"),
        "findings": sum(1 for item in checks if item["status"] == "finding"),
        "fail": sum(1 for item in checks if item["status"] == "fail"),
        "findings_by_severity": {
            severity: sum(1 for item in checks if item["status"] == "finding" and item["severity"] == severity)
            for severity in ("P1", "P2", "P3")
        },
    }
    receipt = {
        "schema": SCHEMA,
        "audit_version": AUDIT_VERSION,
        "scope": SCOPE,
        "inputs": input_records(root),
        "checks": checks,
        "summary": summary,
    }
    receipt["receipt_sha256"] = sha256_text(canonical_json(receipt))
    return receipt


def pretty_receipt(receipt):
    return json.dumps(receipt, sort_keys=True, indent=2, ensure_ascii=True) + "\n"


def verify_receipt(path):
    value = json.loads(Path(path).read_text(encoding="utf-8"))
    if not isinstance(value, dict) or "receipt_sha256" not in value:
        raise ValueError("receipt has no receipt_sha256")
    actual = value.pop("receipt_sha256")
    expected = sha256_text(canonical_json(value))
    if actual != expected:
        raise ValueError("receipt_sha256 does not match the receipt contents")
    return value


def text_summary(receipt):
    lines = [f"{receipt['scope']} (schema {receipt['schema']}, audit {receipt['audit_version']})",
             f"inputs: {len(receipt['inputs'])}  checks: {receipt['summary']['checks']}  "
             f"pass: {receipt['summary']['pass']}  findings: {receipt['summary']['findings']}  "
             f"fail: {receipt['summary']['fail']}  receipt_sha256: {receipt['receipt_sha256']}"]
    for item in receipt["checks"]:
        severity = f" [{item['severity']}]" if item.get("severity") else ""
        lines.append(f"{item['status'].upper():7} {item['id']}{severity}: {item['message']}")
        if item["status"] != "pass":
            lines.append("        " + ", ".join(item["evidence"]))
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--receipt", type=Path)
    parser.add_argument("--format", choices=("text", "json"), default="text")
    parser.add_argument("--strict", action="store_true")
    parser.add_argument("--check-receipt", type=Path)
    arguments = parser.parse_args()
    if arguments.check_receipt is not None:
        try:
            verify_receipt(arguments.check_receipt)
        except (OSError, ValueError, json.JSONDecodeError) as error:
            sys.exit(f"provider-release-determinism-audit: {error}")
        print("receipt digest verified")
        return
    receipt = build_receipt(arguments.root)
    if arguments.receipt is not None:
        arguments.receipt.parent.mkdir(parents=True, exist_ok=True)
        arguments.receipt.write_text(pretty_receipt(receipt), encoding="utf-8")
    sys.stdout.write(pretty_receipt(receipt) if arguments.format == "json" else text_summary(receipt))
    if receipt["summary"]["fail"]:
        raise SystemExit(1)
    if arguments.strict and receipt["summary"]["findings"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
