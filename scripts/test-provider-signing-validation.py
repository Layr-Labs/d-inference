#!/usr/bin/env python3
import argparse
from datetime import datetime, timedelta, timezone
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
import unittest.mock as mock

import provider_release_identity as release_identity

ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("signing_validation", ROOT / "scripts/provider-signing-validation.py")
VALIDATION = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(VALIDATION)
PRODUCTS = release_identity.PRODUCTS
MARKERS = release_identity.DOCUMENT["releaseVersionMarkers"]
PROD, DEV, STAGING = "0.9.20", "0.9.20" + MARKERS["dev"] + "3", "0.9.20" + MARKERS["staging"] + "3"
PROD_NAMES, DEV_NAMES, STAGING_NAMES = (release_identity.identity(v) for v in (PROD, DEV, STAGING))


MACHO_ARM64 = bytes.fromhex("cffaedfe0c000001") + b"\0" * 24
# Apple's platform restrictions, exactly as qualified, which every shipped executable must carry.
PLATFORM_RESTRICTIONS = {"com.apple.security.hardened-process": True,
                         "com.apple.security.hardened-process.enhanced-security-version-string": "2",
                         "com.apple.security.hardened-process.platform-restrictions-string": "2",
                         "com.apple.security.hardened-process.no-guard-objects": True}
RUNTIME_EXCEPTIONS = tuple("com.apple.security.cs." + name for name in (
    "allow-dyld-environment-variables", "disable-library-validation", "allow-unsigned-executable-memory",
    "allow-jit", "disable-executable-page-protection", "debugger", "some-later-exception"))


def write_app_with_cluster_helpers(app, omit=None, metallib=b"MTLB metal kernels", paged=b"paged source"):
    """A synthetic app with the cluster helpers the release must ship."""
    contents = app / "Contents"
    (contents / "MacOS").mkdir(parents=True, exist_ok=True)
    (contents / "Helpers").mkdir(parents=True, exist_ok=True)
    (contents / "Resources/mlx-swift-lm_MLXLMCommon.bundle").mkdir(parents=True, exist_ok=True)
    (contents / "MacOS/mlx.metallib").write_bytes(b"MTLB metal kernels")
    (contents / "Resources/mlx-swift-lm_MLXLMCommon.bundle/pagedattention.metal").write_bytes(b"paged source")
    files = {"darkbloom-cluster-worker": MACHO_ARM64, "darkbloom-cluster-plan": MACHO_ARM64,
             "mlx.metallib": metallib, "pagedattention.metal": paged}
    for name, data in files.items():
        if name == omit:
            continue
        path = contents / "Helpers" / name
        path.write_bytes(data)
        path.chmod(0o755 if name.startswith("darkbloom-") else 0o644)


def write_release_app(app, cli=PROD_NAMES["cliName"], enclave=PROD_NAMES["enclaveName"]):
    """A synthetic app with the CLI, the enclave and fan helpers and the cluster helpers, each mode 0755."""
    write_app_with_cluster_helpers(app)
    for path in [app / "Contents/MacOS" / cli, app / "Contents/MacOS" / enclave,
                 app / "Contents/Helpers" / VALIDATION.FAN_HELPER]:
        path.write_bytes(MACHO_ARM64)
        path.chmod(0o755)


def cluster_helper_source(root):
    """The directory scripts/build-cluster-helpers.sh leaves: both helpers with their Metal library and paged source."""
    source = root / "cluster-helpers"
    source.mkdir(parents=True, exist_ok=True)
    for name, data in {"darkbloom-cluster-worker": MACHO_ARM64, "darkbloom-cluster-plan": MACHO_ARM64,
                       "mlx.metallib": b"metallib", "pagedattention.metal": b"paged source"}.items():
        (source / name).write_bytes(data)
    return source


class SigningValidationTests(unittest.TestCase):
    def test_workflow_has_no_publication_route_and_signs_in_the_prod_environment(self):
        workflow = (ROOT / ".github/workflows/provider-signing-validation.yml").read_text()
        # Only the job that reads the signing secrets names an environment: prod's
        # branch policy and reviewers apply before it starts. The build job reads
        # no secret and names none.
        self.assertEqual(re.findall(r"(?m)^\s+environment:.*$", workflow), ["    environment: prod"])
        self.assertIn("    environment: prod\n", workflow.split("  signing:", 1)[1].split("    steps:", 1)[0])
        self.assertIn("  workflow_dispatch:", workflow)
        self.assertNotRegex(workflow, r"(?m)^  (push|pull_request|workflow_run):")
        self.assertIn("  contents: read", workflow)
        for forbidden in ["contents: write", "secrets.DEV_", "secrets.PROD_", "R2_", "gh release", "aws ", "resolve-provider-release.sh"]:
            self.assertNotIn(forbidden, workflow)
        build_job = workflow.split("  signing:", 1)[0]
        self.assertNotIn("secrets.", build_job)
        self.assertIn("provider-signing-validation.py cli-entitlements", workflow)
        # Build, stage and sign use one set of names: the build job resolves
        # them from the candidate, and the signing job receives them.
        self.assertIn("provider_release_identity.py --source candidate", build_job)
        signing_job = workflow.split("  signing:", 1)[1]
        self.assertNotIn("provider_release_identity.py", signing_job)
        for name in ["app_name", "cli_name", "enclave_name", "release_environment"]:
            self.assertIn("${{ needs.build.outputs.%s }}" % name, signing_job)

    def test_workflow_signs_only_reviewed_master_source_with_an_isolated_key(self):
        workflow = (ROOT / ".github/workflows/provider-signing-validation.yml").read_text()
        build_job, signing_job = workflow.split("  signing:", 1)

        def step(job, name):
            return job.split("      - name: " + name + "\n", 1)[1].split("\n      - ", 1)[0]

        # The source gate runs before the candidate is checked out: dispatched
        # on master, the commit verified and on master's ancestry
        # (provider_release_resume.api.verify_validation_source).
        gate = step(build_job, "Require a reviewed master source")
        self.assertIn('run: python3 tooling/scripts/provider-release-resume.py verify-validation-source '
                      '--source "$SOURCE_SHA"', gate)
        self.assertIn("SOURCE_SHA: ${{ inputs.source_sha }}", gate)
        self.assertLess(build_job.index("- name: Require a reviewed master source"),
                        build_job.index("- name: Checkout candidate"))
        self.assertNotIn("commit.verification.verified", workflow)
        # The build compiles Metal kernels, so it installs the Metal toolchain
        # after selecting Xcode and before building, as the release build does.
        self.assertIn("run: python3 tooling/scripts/prepare-metal-toolchain.py",
                      step(build_job, "Ensure matching Metal compiler is available"))
        self.assertLess(build_job.index("- name: Select the Xcode 27.2 release toolchain"),
                        build_job.index("- name: Ensure matching Metal compiler is available"))
        self.assertLess(build_job.index("- name: Ensure matching Metal compiler is available"),
                        build_job.index("- name: Build exact source and stage unsigned app"))
        # The signing job takes the build job's artifact by id and digest.
        self.assertIn("        id: unsigned_retention\n", step(build_job, "Retain unsigned input for the separate signing job"))
        for output in ("id", "digest"):
            self.assertIn("      unsigned_artifact_%s: ${{ steps.unsigned_retention.outputs.artifact-%s }}\n"
                          % (output, output), build_job)
        fetch = step(signing_job, "Read this run's unsigned artifact")
        self.assertIn('python3 tooling/scripts/provider-release-publication.py download \\\n'
                      '            --artifact-id "$UNSIGNED_ARTIFACT_ID" --artifact-digest "$UNSIGNED_ARTIFACT_DIGEST" \\\n'
                      '            --run-id "$GITHUB_RUN_ID" --directory "$RUNNER_TEMP/incoming"\n', fetch)
        for by_name in ("gh run download", "--name provider-signing-input"):
            self.assertNotIn(by_name, workflow)
        # The key exists for the codesign step alone, through the shared
        # scripts, and is gone before the notarization credentials appear.
        names = ("Embed and check the provisioning profile", "Import Developer ID certificate",
                 "Sign and statically verify the app", "Remove the signing keychain",
                 "Validate Apple notarization", "Staple and verify the notarized app")
        positions = [signing_job.index("      - name: " + name + "\n") for name in names]
        self.assertEqual(positions, sorted(positions))
        keychain = '"$RUNNER_TEMP/signing-validation.keychain-db"'
        self.assertIn("run: bash tooling/scripts/import-signing-certificate.sh " + keychain,
                      step(signing_job, "Import Developer ID certificate"))
        self.assertIn("run: bash tooling/scripts/remove-signing-keychain.sh " + keychain + ' "$DEVELOPER_ID"',
                      step(signing_job, "Remove the signing keychain"))
        owners = {"APPLE_CERTIFICATE_P12": "Import Developer ID certificate",
                  "APPLE_CERTIFICATE_PASSWORD": "Import Developer ID certificate",
                  "PROVISIONING_PROFILE_BASE64": "Embed and check the provisioning profile",
                  "APPLE_ID": "Validate Apple notarization", "APPLE_APP_PASSWORD": "Validate Apple notarization"}
        for secret, owner in owners.items():
            with self.subTest(secret=secret):
                self.assertEqual(workflow.count("secrets." + secret), 1)
                self.assertIn("secrets." + secret, step(signing_job, owner))
        self.assertEqual(workflow.count("secrets."), len(owners))
        notarize = step(signing_job, "Validate Apple notarization")
        self.assertIn("xcrun notarytool submit", notarize)
        for later in ("stapler", "spctl", "codesign", "tooling/scripts"):
            self.assertNotIn(later, notarize)
        self.assertNotIn("--keychain", workflow.split("- name: Remove the signing keychain", 1)[1])

    def make_archive(self, directory, mutate=False, info_updates=None, version="test-version",
                     app=PROD_NAMES["appBundleName"], executable=PROD_NAMES["cliName"],
                     name=PROD_NAMES["appDisplayName"], packaging=None,
                     enclave=PROD_NAMES["enclaveName"], modes=None):
        source = directory / "source"
        (source / "validation-inputs").mkdir(parents=True)
        app_contents = source / app / "Contents"
        app_contents.mkdir(parents=True)
        write_release_app(source / app, cli=executable, enclave=enclave)
        for relative, mode in (modes or {}).items():
            (app_contents / relative).chmod(mode)
        info = {"CFBundleIdentifier": VALIDATION.APP_ID, "CFBundleVersion": version,
                "CFBundleShortVersionString": version, "CFBundleExecutable": executable,
                "CFBundleName": name, "MetalCaptureEnabled": False}
        for key, value in (info_updates or {}).items():
            if value is None:
                info.pop(key)
            else:
                info[key] = value
        with (app_contents / "Info.plist").open("wb") as output:
            plistlib.dump(info, output)
        for name in VALIDATION.SIGNING_ENTITLEMENTS:
            shutil.copy2(ROOT / "provider-swift" / name, source / "validation-inputs" / name)
        (source / "fixture.txt").write_text("synthetic unsigned archive fixture")
        manifest = {"source_sha": "test-source", "version": version, "files": VALIDATION.inventory(source)}
        if packaging is not None:
            manifest["packaging"] = packaging
        (source / "unsigned-files.json").write_text(json.dumps(manifest))
        if mutate:
            (source / "fixture.txt").write_text("changed after manifest")
        archive = directory / "unsigned.tar.gz"
        with tarfile.open(archive, "w:gz") as output:
            output.add(source, arcname=".")
        return archive

    def test_unpack_requires_exact_inventory_and_source(self):
        for scenario in ["valid", "mutated", "wrong-source"]:
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                archive = self.make_archive(root, mutate=scenario == "mutated")
                arguments = argparse.Namespace(archive=archive, output=root / "output",
                    source_sha="other-source" if scenario == "wrong-source" else "test-source", version="test-version")
                if scenario == "valid":
                    VALIDATION.unpack(arguments)
                else:
                    with self.assertRaises(ValueError):
                        VALIDATION.unpack(arguments)

    def test_cluster_helpers_are_required_where_the_installed_provider_looks(self):
        names = list(VALIDATION.CLUSTER_HELPER_EXECUTABLES + VALIDATION.CLUSTER_HELPER_RESOURCES)
        self.assertEqual(names, ["darkbloom-cluster-worker", "darkbloom-cluster-plan", "mlx.metallib", "pagedattention.metal"])
        for omit in [None] + names:
            with self.subTest(omit=omit), tempfile.TemporaryDirectory() as temporary:
                app = Path(temporary) / "Darkbloom.app"
                write_app_with_cluster_helpers(app, omit=omit)
                if omit is None:
                    VALIDATION.check_cluster_helpers(app)
                else:
                    with self.assertRaisesRegex(ValueError, "Contents/Helpers/" + omit + " is missing"):
                        VALIDATION.check_cluster_helpers(app)

    def test_cluster_helpers_must_match_the_apps_metal_library_and_paged_source(self):
        for scenario in ["metallib", "paged", "not-macho", "not-executable", "symlink"]:
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as temporary:
                app = Path(temporary) / "Darkbloom.app"
                write_app_with_cluster_helpers(app, metallib=b"MTLB other kernels" if scenario == "metallib" else b"MTLB metal kernels",
                                               paged=b"other source" if scenario == "paged" else b"paged source")
                worker = app / "Contents/Helpers/darkbloom-cluster-worker"
                if scenario == "not-macho":
                    worker.write_bytes(b"#!/bin/sh\n")
                if scenario == "not-executable":
                    worker.chmod(0o644)
                if scenario == "symlink":
                    worker.unlink()
                    worker.symlink_to(Path(temporary) / "elsewhere")
                with self.assertRaises(ValueError):
                    VALIDATION.check_cluster_helpers(app)

    def test_unpack_refuses_an_artifact_without_cluster_helpers(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            archive_root = root / "build"
            archive_root.mkdir()
            original = write_app_with_cluster_helpers

            def without_worker(app, **_):
                original(app, omit="darkbloom-cluster-worker")
            with mock.patch(__name__ + ".write_app_with_cluster_helpers", without_worker):
                archive = self.make_archive(archive_root)
            with self.assertRaisesRegex(ValueError, "darkbloom-cluster-worker is missing"):
                VALIDATION.unpack(argparse.Namespace(archive=archive, output=root / "output",
                    source_sha="test-source", version="test-version"))

    def test_stage_copies_built_helpers_and_refuses_an_incomplete_build(self):
        for omit in [None, "darkbloom-cluster-plan", "pagedattention.metal"]:
            with self.subTest(omit=omit), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                built = root / "cluster-helpers"
                built.mkdir()
                for name, data in {"darkbloom-cluster-worker": MACHO_ARM64, "darkbloom-cluster-plan": MACHO_ARM64,
                                   "mlx.metallib": b"metal kernels", "pagedattention.metal": b"paged source"}.items():
                    if name != omit:
                        (built / name).write_bytes(data)
                helpers = root / "Darkbloom.app/Contents/Helpers"
                helpers.mkdir(parents=True)
                if omit is None:
                    VALIDATION.stage_cluster_helpers(built, helpers)
                    self.assertEqual((helpers / "darkbloom-cluster-worker").stat().st_mode & 0o777, 0o755)
                    self.assertEqual((helpers / "mlx.metallib").read_bytes(), b"metal kernels")
                else:
                    with self.assertRaisesRegex(ValueError, "missing from the build: " + omit):
                        VALIDATION.stage_cluster_helpers(built, helpers)
        with self.assertRaisesRegex(ValueError, "build-cluster-helpers.sh"):
            VALIDATION.stage_cluster_helpers(None, Path("/nonexistent"))

    def staged_from_private_build(self, root):
        """Stages SwiftPM products and cluster helpers that a build under
        umask 077 left at mode 0700, as a private release build does."""
        products = root / "bin"
        products.mkdir()
        for product in [*PRODUCTS.values(), VALIDATION.FAN_HELPER]:
            (products / product).write_bytes(MACHO_ARM64 + product.encode())
            (products / product).chmod(0o700)
        (root / "mlx.metallib").write_bytes(b"metallib")
        helpers = cluster_helper_source(root)
        for name in VALIDATION.CLUSTER_HELPER_EXECUTABLES:
            (helpers / name).chmod(0o700)
        # Resource staging needs ditto; the paged-source match is the cluster tests' to check.
        with mock.patch.object(VALIDATION.subprocess, "run"), \
                mock.patch.object(VALIDATION.subprocess, "check_output", return_value=""), \
                mock.patch.object(VALIDATION, "check_cluster_helpers"):
            VALIDATION.stage(argparse.Namespace(source=ROOT, bin=products, metallib=root / "mlx.metallib",
                output=root / "stage", version=PROD, cluster_helpers=helpers))
        return products

    def executable_paths(self, app, names=PROD_NAMES):
        return [app / "Contents/MacOS" / names["cliName"], app / "Contents/MacOS" / names["enclaveName"],
                *[app / "Contents/Helpers" / name for name in (VALIDATION.FAN_HELPER, *VALIDATION.CLUSTER_HELPER_EXECUTABLES)]]

    def test_stage_pack_and_unpack_keep_every_executable_0755_under_umask_077(self):
        previous = os.umask(0o077)
        try:
            with tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                products = self.staged_from_private_build(root)
                app = root / "stage" / PROD_NAMES["appBundleName"]
                staged = self.executable_paths(app)
                self.assertEqual([path.stat().st_mode & 0o7777 for path in staged], [0o755] * 5)
                # Only the executables change mode; the build outputs keep theirs and every byte.
                self.assertEqual((app / "Contents/MacOS/mlx.metallib").stat().st_mode & 0o777,
                                 (root / "mlx.metallib").stat().st_mode & 0o777)
                macos, helpers = app / "Contents/MacOS", app / "Contents/Helpers"
                for built, packaged in [(products / PRODUCTS["cli"], macos / PROD_NAMES["cliName"]),
                                        (products / PRODUCTS["enclave"], macos / PROD_NAMES["enclaveName"]),
                                        (products / VALIDATION.FAN_HELPER, helpers / VALIDATION.FAN_HELPER)]:
                    self.assertEqual(built.stat().st_mode & 0o777, 0o700)
                    self.assertEqual(packaged.read_bytes(), built.read_bytes())
                archive = root / "unsigned-provider.tar.gz"
                with tarfile.open(archive, "w:gz") as output:
                    output.add(root / "stage", arcname=".")
                with tarfile.open(archive) as packed:
                    members = {member.name: member.mode for member in packed}
                for path in staged:
                    self.assertEqual(members["./" + str(path.relative_to(root / "stage"))], 0o755)
                with mock.patch.object(VALIDATION, "check_cluster_helpers"):
                    VALIDATION.unpack(argparse.Namespace(archive=archive, output=root / "readback",
                        source_sha="", version=PROD))
                readback = self.executable_paths(root / "readback" / PROD_NAMES["appBundleName"])
                self.assertEqual([path.stat().st_mode & 0o7777 for path in readback], [0o755] * 5)
        finally:
            os.umask(previous)

    def test_unpack_refuses_an_executable_whose_mode_is_not_0755(self):
        executables = [f"MacOS/{PROD_NAMES['cliName']}", f"MacOS/{PROD_NAMES['enclaveName']}",
                       f"Helpers/{VALIDATION.FAN_HELPER}",
                       *[f"Helpers/{name}" for name in VALIDATION.CLUSTER_HELPER_EXECUTABLES]]
        for relative in executables:
            # Modes every supported Python's tar extraction keeps as archived.
            for mode in [0o700, 0o711, 0o744, 0o644]:
                with self.subTest(executable=relative, mode=f"{mode:04o}"), \
                        tempfile.TemporaryDirectory() as temporary:
                    root = Path(temporary)
                    archive = self.make_archive(root, modes={relative: mode})
                    # A cluster helper without every execute bit already fails its own check.
                    with self.assertRaisesRegex(ValueError, f"has mode {mode:04o}|is not executable"):
                        VALIDATION.unpack(argparse.Namespace(archive=archive, output=root / "output",
                            source_sha="test-source", version="test-version"))

    def test_executable_modes_cover_every_macho_file_and_refuse_links(self):
        for scenario in ["valid", "extra-macho", "missing-fan", "fan-symlink"]:
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as temporary:
                app = Path(temporary) / PROD_NAMES["appBundleName"]
                write_release_app(app)
                fan = app / "Contents/Helpers" / VALIDATION.FAN_HELPER
                if scenario == "extra-macho":
                    (app / "Contents/Resources/tool").write_bytes(MACHO_ARM64)
                    (app / "Contents/Resources/tool").chmod(0o644)
                if scenario == "missing-fan":
                    fan.unlink()
                if scenario == "fan-symlink":
                    fan.unlink()
                    fan.symlink_to(app / "Contents/Helpers/darkbloom-cluster-worker")
                if scenario == "valid":
                    VALIDATION.check_executable_modes(app, VALIDATION.packaging(release_identity.DOCUMENT, PROD))
                else:
                    with self.assertRaisesRegex(ValueError, "Resources/tool has mode 0644|not a regular file"):
                        VALIDATION.check_executable_modes(app, VALIDATION.packaging(release_identity.DOCUMENT, PROD))

    def test_release_signing_copy_keeps_executable_modes_under_umask_077(self):
        release = (ROOT / ".github/workflows/release-provider.yml").read_text()
        step = release.split("- name: Stage bundle and smoke it before signing", 1)[1].split("\n      - name:", 1)[0]
        copy = next(line.strip() for line in step.splitlines() if '"$UNSIGNED_ROOT/$APP_NAME" "$APP"' in line)
        check = 'provider-signing-validation.py executable-modes --app "$APP" --version "$VERSION"'
        self.assertIn(check, step)
        self.assertLess(step.index(copy), step.index(check))
        self.assertLess(step.index(check), step.index("runtime-smoke"))
        self.assertLess(release.index(check), release.index("- name: Import Developer ID certificate"))
        script = ROOT / "scripts/provider-signing-validation.py"
        for command, valid in [(copy, True), (copy.replace("cp -pR", "cp -R"), False)]:
            with self.subTest(command=command), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                unsigned = root / "qualified-unsigned"
                write_release_app(unsigned / PROD_NAMES["appBundleName"])
                app = root / "bundle" / PROD_NAMES["appBundleName"]
                app.parent.mkdir()
                environment = dict(os.environ, UNSIGNED_ROOT=str(unsigned), APP_NAME=PROD_NAMES["appBundleName"],
                                   APP=str(app), VERSION=PROD)
                subprocess.run(["bash", "-c", "set -euo pipefail; umask 077; " + command], env=environment, check=True)
                result = subprocess.run([sys.executable, str(script), "executable-modes", "--app", str(app),
                                         "--version", PROD], capture_output=True, text=True)
                if valid:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual([path.stat().st_mode & 0o7777 for path in self.executable_paths(app)], [0o755] * 5)
                else:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("has mode 0700", result.stderr)

    def test_release_workflows_build_ship_and_sign_the_cluster_helpers(self):
        # The release body lives in the reusable workflow release-swift.yml calls per environment.
        release = (ROOT / ".github/workflows/release-provider.yml").read_text()
        validation = (ROOT / ".github/workflows/provider-signing-validation.yml").read_text()
        action = (ROOT / ".github/actions/provider-release-build/action.yml").read_text()
        self.assertIn("scripts/build-cluster-helpers.sh", action)
        self.assertIn("cluster-helpers-dir", action)
        self.assertIn("--cluster-helpers", release)
        self.assertIn("build-cluster-helpers.sh", validation)
        self.assertIn("--cluster-helpers", validation)
        for workflow in [release, validation]:
            self.assertIn("sign-cluster-helpers.sh", workflow)
            self.assertIn("provider-signing-validation.py cluster-helpers", workflow)
        # Never optional again: no silent skip when the artifact lacks them.
        self.assertNotIn('[ -f "$APP/Contents/Helpers/$helper" ] || continue', release)
        self.assertNotIn("mlx-cluster-worker.metallib", release)
        # Every workflow that stages an unsigned app hands it the cluster helpers (stage requires them).
        for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
            text = path.read_text()
            for call in text.split("provider-signing-validation.py stage")[1:]:
                self.assertIn("--cluster-helpers", call.split("--version", 1)[0], path.name)
        signer = (ROOT / "scripts/sign-cluster-helpers.sh").read_text()
        self.assertIn('--identifier "io.darkbloom.$name"', signer)
        self.assertIn("entitlements", signer)

    def test_unpack_refuses_path_escape_and_links(self):
        for name, member_type in [("../escape", tarfile.REGTYPE), ("link", tarfile.SYMTYPE), ("hardlink", tarfile.LNKTYPE)]:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                archive = root / "invalid.tar.gz"
                with tarfile.open(archive, "w:gz") as output:
                    member = tarfile.TarInfo(name)
                    member.type = member_type
                    member.linkname = "../escape"
                    output.addfile(member, io.BytesIO())
                with self.assertRaises(ValueError):
                    VALIDATION.unpack(argparse.Namespace(archive=archive, output=root / "output", source_sha="unused", version="unused"))
                self.assertFalse((root / "escape").exists())

    def test_unpack_refuses_mismatched_bundle_identity_and_versions(self):
        for key in ["CFBundleIdentifier", "CFBundleVersion", "CFBundleShortVersionString", "CFBundleExecutable",
                    "CFBundleName"]:
            with self.subTest(key=key), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                archive = self.make_archive(root, info_updates={key: "wrong-value"})
                with self.assertRaisesRegex(ValueError, "Info.plist"):
                    VALIDATION.unpack(argparse.Namespace(archive=archive, output=root / "output",
                        source_sha="test-source", version="test-version"))

    def test_unpack_requires_metal_capture_to_be_boolean_false(self):
        for value in [None, True, 0, "false"]:
            with self.subTest(value=value), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                archive = self.make_archive(root, info_updates={"MetalCaptureEnabled": value})
                with self.assertRaisesRegex(ValueError, "MetalCaptureEnabled"):
                    VALIDATION.unpack(argparse.Namespace(archive=archive, output=root / "output",
                        source_sha="test-source", version="test-version"))

    def test_dev_version_requires_the_dev_app_identity(self):
        layouts = {version: {"app": names["appBundleName"], "executable": names["cliName"],
                             "name": names["appDisplayName"], "enclave": names["enclaveName"]}
                   for version, names in [(PROD, PROD_NAMES), (DEV, DEV_NAMES), (STAGING, STAGING_NAMES)]}
        for scenario, layout, version, valid in [
                ("dev", layouts[DEV], DEV, True), ("prod", layouts[PROD], PROD, True),
                ("staging", layouts[STAGING], STAGING, True),
                ("prod-layout-dev-version", layouts[PROD], DEV, False),
                ("dev-layout-prod-version", layouts[DEV], PROD, False),
                ("staging-layout-dev-version", layouts[STAGING], DEV, False),
                ("prod-layout-staging-version", layouts[PROD], STAGING, False)]:
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                archive = self.make_archive(root, version=version, **layout)
                arguments = argparse.Namespace(archive=archive, output=root / "output",
                    source_sha="test-source", version=version)
                if valid:
                    VALIDATION.unpack(arguments)
                else:
                    with self.assertRaises(ValueError):
                        VALIDATION.unpack(arguments)

    def test_stage_renames_products_for_a_dev_release(self):
        for version, names in [(PROD, PROD_NAMES), (DEV, DEV_NAMES)]:
            with self.subTest(version=version), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                products = root / "bin"
                products.mkdir()
                for product in [*PRODUCTS.values(), "darkbloom-fan-helper"]:
                    (products / product).write_text(product)
                (root / "mlx.metallib").write_text("metallib")
                # Resource staging is not run here, so the paged-source match is the cluster tests' to check.
                with mock.patch.object(VALIDATION.subprocess, "run"), \
                        mock.patch.object(VALIDATION.subprocess, "check_output", return_value=""), \
                        mock.patch.object(VALIDATION, "check_cluster_helpers"):
                    VALIDATION.stage(argparse.Namespace(source=ROOT, bin=products,
                        metallib=root / "mlx.metallib", output=root / "stage", version=version,
                        cluster_helpers=cluster_helper_source(root)))
                app = root / "stage" / names["appBundleName"] / "Contents"
                self.assertEqual({path.name: path.read_text() for path in (app / "MacOS").iterdir()}, {
                    names["cliName"]: PRODUCTS["cli"], names["enclaveName"]: PRODUCTS["enclave"],
                    "mlx.metallib": "metallib"})
                info = plistlib.loads((app / "Info.plist").read_bytes())
                self.assertEqual(info["CFBundleIdentifier"], VALIDATION.APP_ID)
                self.assertEqual(info["CFBundleExecutable"], names["cliName"])
                self.assertEqual(info["CFBundleName"], names["appDisplayName"])
                self.assertIs(info["MetalCaptureEnabled"], False)

    def test_receipt_keeps_the_flat_product_names_for_a_dev_app(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = root / DEV_NAMES["appBundleName"] / "Contents"
            (app / "MacOS").mkdir(parents=True)
            for name in [DEV_NAMES["cliName"], DEV_NAMES["enclaveName"], "mlx.metallib"]:
                (app / "MacOS" / name).write_text(name)
            (app / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": VALIDATION.APP_ID, "CFBundleVersion": DEV,
                "CFBundleShortVersionString": DEV, "CFBundleExecutable": DEV_NAMES["cliName"],
                "CFBundleName": DEV_NAMES["appDisplayName"], "MetalCaptureEnabled": False}))
            (root / "unsigned-files.json").write_text(json.dumps(
                {"source_sha": "s", "version": DEV, "submodules": []}))
            notary = root / "notary.json"
            notary.write_text(json.dumps({"status": "Accepted", "id": "n"}))
            with mock.patch.object(VALIDATION, "check_cluster_helpers"):
                VALIDATION.receipt(argparse.Namespace(output=root, notary=notary))
            self.assertEqual({path.name: path.read_text() for path in (root / "bin").iterdir()}, {
                PRODUCTS["cli"]: DEV_NAMES["cliName"], PRODUCTS["enclave"]: DEV_NAMES["enclaveName"],
                "mlx.metallib": "mlx.metallib"})

    def candidate(self, root, document=None):
        """A source checkout; without a document it predates the identity file."""
        for name in VALIDATION.SIGNING_ENTITLEMENTS:
            (root / "provider-swift").mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / "provider-swift" / name, root / "provider-swift" / name)
        if document is not None:
            path = root / release_identity.RELATIVE_IDENTITY_FILE
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps(document))
        return root

    def renamed_document(self):
        document = json.loads(json.dumps(release_identity.DOCUMENT))
        document["environments"]["dev"].update(
            cliName="candidate-cli", enclaveName="candidate-enclave",
            appBundleName="Candidate.app", appDisplayName="Candidate")
        return document

    def test_identity_falls_back_to_tooling_for_a_source_without_the_file(self):
        with tempfile.TemporaryDirectory() as temporary:
            old = self.candidate(Path(temporary) / "old")
            self.assertIs(release_identity.for_source(old), release_identity.DOCUMENT)
            new = self.candidate(Path(temporary) / "new", self.renamed_document())
            self.assertEqual(release_identity.identity(DEV, release_identity.for_source(new))["cliName"],
                             "candidate-cli")
            script = ROOT / "scripts/provider_release_identity.py"
            for source, expected in [(old, PROD_NAMES["appBundleName"]), (new, PROD_NAMES["appBundleName"])]:
                output = subprocess.run([sys.executable, str(script), "--source", str(source), PROD],
                                        capture_output=True, text=True, check=True).stdout
                self.assertIn(f"APP_NAME={expected}\n", output)
            output = subprocess.run([sys.executable, str(script), "--source", str(new), DEV],
                                    capture_output=True, text=True, check=True).stdout
            self.assertIn("APP_NAME=Candidate.app\n", output)
            self.assertEqual(subprocess.run(
                [sys.executable, str(script), "--environment", "--source", str(old), DEV],
                capture_output=True, text=True, check=True).stdout, "dev\n")

    def test_stage_records_the_candidates_names_and_unpack_uses_them(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = self.candidate(root / "candidate", self.renamed_document())
            products = root / "bin"
            products.mkdir()
            for product in [*PRODUCTS.values(), "darkbloom-fan-helper"]:
                (products / product).write_text(product)
            (root / "mlx.metallib").write_text("metallib")
            with mock.patch.object(VALIDATION.subprocess, "run"), \
                    mock.patch.object(VALIDATION.subprocess, "check_output", return_value=""), \
                    mock.patch.object(VALIDATION, "check_cluster_helpers"):
                VALIDATION.stage(argparse.Namespace(source=source, bin=products,
                    metallib=root / "mlx.metallib", output=root / "stage", version=DEV,
                    cluster_helpers=cluster_helper_source(root)))
            manifest = json.loads((root / "stage/unsigned-files.json").read_text())
            self.assertEqual(manifest["packaging"]["appBundleName"], "Candidate.app")
            self.assertEqual(manifest["packaging"]["products"], PRODUCTS)
            self.assertTrue((root / "stage/Candidate.app/Contents/MacOS/candidate-cli").is_file())

    def test_unpack_checks_the_recorded_names(self):
        packaged = {"cliName": "candidate-cli", "enclaveName": "candidate-enclave",
                    "appBundleName": "Candidate.app", "appDisplayName": "Candidate", "products": PRODUCTS}
        recorded = {"app": "Candidate.app", "executable": "candidate-cli", "name": "Candidate",
                    "enclave": "candidate-enclave"}
        for scenario, layout, packaging, valid in [
                ("recorded", recorded, packaged, True),
                ("layout-differs", dict(recorded, executable="other-cli"), packaged, False),
                ("unsafe-name", recorded, dict(packaged, appBundleName="../Candidate.app"), False)]:
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                archive = self.make_archive(root, version=DEV, packaging=packaging, **layout)
                arguments = argparse.Namespace(archive=archive, output=root / "output",
                    source_sha="test-source", version=DEV)
                if valid:
                    VALIDATION.unpack(arguments)
                else:
                    with self.assertRaises(ValueError):
                        VALIDATION.unpack(arguments)

    def test_unpack_bounds_members_total_size_and_count(self):
        cases = [
            ({"MAX_ARCHIVE_BYTES": 0}, [], "Archive size"),
            ({"MAX_MEMBER_BYTES": 4}, [("large", 5)], "member size"),
            ({"MAX_TOTAL_BYTES": 4}, [("first", 3), ("second", 3)], "total size"),
            ({"MAX_ARCHIVE_MEMBERS": 1}, [("first", 0), ("second", 0)], "member count"),
        ]
        for limits, entries, message in cases:
            with self.subTest(message=message), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                archive = root / "bounded.tar.gz"
                with tarfile.open(archive, "w:gz") as output:
                    for name, size in entries:
                        member = tarfile.TarInfo(name)
                        member.size = size
                        output.addfile(member, io.BytesIO(b"x" * size))
                with mock.patch.multiple(VALIDATION, **limits), self.assertRaisesRegex(ValueError, message):
                    VALIDATION.unpack(argparse.Namespace(archive=archive, output=root / "output",
                        source_sha="unused", version="unused"))

    def test_unpack_refuses_duplicate_and_case_aliased_members(self):
        for names in [("member", "member"), ("member", "./member"), ("Member", "member")]:
            with self.subTest(names=names), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                archive = root / "duplicate.tar.gz"
                with tarfile.open(archive, "w:gz") as output:
                    for name in names:
                        output.addfile(tarfile.TarInfo(name), io.BytesIO())
                with self.assertRaisesRegex(ValueError, "Duplicate"):
                    VALIDATION.unpack(argparse.Namespace(archive=archive, output=root / "output",
                        source_sha="unused", version="unused"))

    def test_signed_cli_entitlements_require_group_push_and_no_debug_task(self):
        shared = VALIDATION.TEAM + "." + VALIDATION.APP_ID
        epoch_group = shared + ".keys.e2"
        valid = {"valid-dev": [shared + ".dev.keys.e2", shared], "valid-staging": [shared + ".staging.keys.e2", shared],
                 "valid-epoch-3": [shared + ".keys.e3", shared, shared + ".keys.e2"],
                 "valid-dev-epoch-3": [shared + ".dev.keys.e3", shared, shared + ".dev.keys.e2"]}
        groups = {"shared-only": [shared], "epoch-group-only": [epoch_group], "reversed": [shared, epoch_group],
                  "wildcard": [shared + ".keys.*", shared], "team-wildcard": [VALIDATION.TEAM + ".*", shared],
                  "other-group": [shared + ".other", shared], "extra": [epoch_group, shared, epoch_group + ".1"],
                  "epoch-1": [shared + ".keys.e1", shared], "epoch-0-prefixed": [shared + ".keys.e02", shared],
                  "version-named": [shared + ".keys.0.10.22", shared], "other-environment": [shared + ".qa.keys.e2", shared],
                  "epoch-2-with-retired": [epoch_group, shared, shared],
                  "epoch-3-without-retired": [shared + ".keys.e3", shared],
                  "epoch-3-wrong-retired": [shared + ".keys.e3", shared, shared + ".keys.e1"],
                  "epoch-3-other-environment-retired": [shared + ".keys.e3", shared, shared + ".dev.keys.e2"],
                  "not-names": [7, shared]}
        restrictions = ["no-hardened-process", "hardened-process-string", "no-platform-restrictions",
                        "platform-restrictions-1", "platform-restrictions-integer", "platform-restrictions-text",
                        "platform-restrictions-3", "platform-restrictions-8", "platform-restrictions-10",
                        "platform-restrictions-superscript", "platform-restrictions-padded",
                        "no-version", "version-integer", "version-text", "version-1", "version-empty",
                        "integer-key-only", "guard-objects-on", "guard-objects-false"]
        for scenario in ["valid", *valid, "missing-group", *groups, "wrong-aps", "debug", "legacy-debug", "malformed-debug",
                         *RUNTIME_EXCEPTIONS, *restrictions]:
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as temporary:
                value = {"keychain-access-groups": [epoch_group, shared],
                         "com.apple.developer.aps-environment": "production", **PLATFORM_RESTRICTIONS}
                level = "com.apple.security.hardened-process.platform-restrictions-string"
                version = "com.apple.security.hardened-process.enhanced-security-version-string"
                if scenario == "no-hardened-process": value.pop("com.apple.security.hardened-process")
                if scenario == "hardened-process-string": value["com.apple.security.hardened-process"] = "true"
                if scenario == "no-platform-restrictions": value.pop(level)
                if scenario == "platform-restrictions-1": value[level] = "1"
                if scenario == "platform-restrictions-integer": value[level] = 2
                if scenario == "platform-restrictions-text": value[level] = "two"
                # The kernel refuses to launch "two", "8" and "10"; "3" is the unqualified level V3.
                if scenario == "platform-restrictions-3": value[level] = "3"
                if scenario == "platform-restrictions-8": value[level] = "8"
                if scenario == "platform-restrictions-10": value[level] = "10"
                if scenario == "platform-restrictions-superscript": value[level] = "\u00b2"
                if scenario == "platform-restrictions-padded": value[level] = "02"
                if scenario == "no-version": value.pop(version)
                if scenario == "version-integer": value[version] = 2
                # The kernel refuses to launch a version that is not a number; Apple documents "2" or later.
                if scenario == "version-text": value[version] = "two"
                if scenario == "version-1": value[version] = "1"
                if scenario == "version-empty": value[version] = ""
                # Version "2" without the opt-out turns guard objects on, which were never qualified.
                if scenario == "guard-objects-on": value.pop("com.apple.security.hardened-process.no-guard-objects")
                if scenario == "guard-objects-false": value["com.apple.security.hardened-process.no-guard-objects"] = False
                # The deprecated integer key (macOS 26.0 to 26.3) instead of the string key.
                if scenario == "integer-key-only":
                    value.pop(level)
                    value["com.apple.security.hardened-process.platform-restrictions"] = 2
                if scenario == "missing-group": value.pop("keychain-access-groups")
                if scenario in groups: value["keychain-access-groups"] = groups[scenario]
                if scenario in valid: value["keychain-access-groups"] = valid[scenario]
                if scenario == "wrong-aps": value["com.apple.developer.aps-environment"] = "development"
                if scenario == "debug": value["com.apple.security.get-task-allow"] = True
                if scenario == "legacy-debug": value["get-task-allow"] = True
                if scenario == "malformed-debug": value["get-task-allow"] = "false"
                # Refused whatever its value, false included.
                if scenario in RUNTIME_EXCEPTIONS: value[scenario] = False
                path = Path(temporary) / "entitlements.plist"
                with path.open("wb") as output:
                    plistlib.dump(value, output)
                if scenario == "valid" or scenario in valid:
                    VALIDATION.cli_entitlements(argparse.Namespace(plist=path))
                elif scenario in RUNTIME_EXCEPTIONS:
                    with self.assertRaisesRegex(ValueError, "hardened-runtime exception: " + re.escape(scenario)):
                        VALIDATION.cli_entitlements(argparse.Namespace(plist=path))
                elif scenario in restrictions:
                    with self.assertRaisesRegex(ValueError, "does not opt in to platform restrictions"):
                        VALIDATION.cli_entitlements(argparse.Namespace(plist=path))
                else:
                    with self.assertRaises(ValueError):
                        VALIDATION.cli_entitlements(argparse.Namespace(plist=path))

    def test_profile_requires_team_access_group_push_and_expiry(self):
        for scenario in ["valid", "team", "group", "shared-group-only", "push", "expiry"]:
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as temporary:
                value = {"TeamIdentifier": [VALIDATION.TEAM],
                    "ExpirationDate": datetime.now(timezone.utc).replace(tzinfo=None) + timedelta(days=60),
                    "Entitlements": {"keychain-access-groups": [VALIDATION.TEAM + ".*"], "aps-environment": "production"}}
                if scenario == "team": value["TeamIdentifier"] = ["OTHER"]
                if scenario == "group": value["Entitlements"]["keychain-access-groups"] = []
                # Only the team wildcard authorizes a key epoch's keychain group.
                if scenario == "shared-group-only":
                    value["Entitlements"]["keychain-access-groups"] = [VALIDATION.TEAM + "." + VALIDATION.APP_ID]
                if scenario == "push": value["Entitlements"].pop("aps-environment")
                if scenario == "expiry": value["ExpirationDate"] = datetime.now(timezone.utc).replace(tzinfo=None)
                path = Path(temporary) / "profile.plist"
                with path.open("wb") as output:
                    plistlib.dump(value, output)
                if scenario == "valid":
                    VALIDATION.profile(argparse.Namespace(profile=path))
                else:
                    with self.assertRaises(ValueError):
                        VALIDATION.profile(argparse.Namespace(profile=path))

    def test_profile_app_identifier_must_authorize_the_exact_team_and_app(self):
        expected = VALIDATION.TEAM + "." + VALIDATION.APP_ID
        cases = [
            ({}, True),  # Developer ID may omit this entitlement.
            ({"com.apple.application-identifier": expected}, True),
            ({"application-identifier": expected}, True),
            ({"com.apple.application-identifier": VALIDATION.TEAM + ".*"}, True),
            ({"com.apple.application-identifier": VALIDATION.TEAM + ".io.darkbloom.*"}, True),
            ({"com.apple.application-identifier": VALIDATION.TEAM + ".io.darkbloom.other"}, False),
            ({"application-identifier": "OTHERTEAM." + VALIDATION.APP_ID}, False),
            ({"application-identifier": VALIDATION.TEAM + ".unrelated.*"}, False),
            ({"application-identifier": "*"}, False),
            ({"application-identifier": ""}, False),
            ({"application-identifier": [expected]}, False),
            ({"com.apple.application-identifier": expected,
              "application-identifier": VALIDATION.TEAM + ".other"}, False),
        ]
        for app_ids, valid in cases:
            with self.subTest(app_ids=app_ids), tempfile.TemporaryDirectory() as temporary:
                value = {"TeamIdentifier": [VALIDATION.TEAM],
                    "ExpirationDate": datetime.now(timezone.utc).replace(tzinfo=None) + timedelta(days=60),
                    "Entitlements": {"keychain-access-groups": [VALIDATION.TEAM + ".*"],
                        "com.apple.developer.aps-environment": "production", **app_ids}}
                path = Path(temporary) / "profile.plist"
                path.write_bytes(plistlib.dumps(value))
                if valid:
                    VALIDATION.profile(argparse.Namespace(profile=path))
                else:
                    with self.assertRaisesRegex(ValueError, "application identifier mismatch"):
                        VALIDATION.profile(argparse.Namespace(profile=path))

    # codesign stand-in for the synthetic app, whose executables are only Mach-O
    # headers: prints the entitlements recorded for the file it is asked about,
    # and fails like codesign for an unsigned one.
    CODESIGN_STUB = """#!/usr/bin/env python3
import json, os, sys
signed = json.load(open(os.environ["STUB_ENTITLEMENTS"]))
kinds = json.load(open(os.environ["STUB_SIGNATURES"]))
path = sys.argv[-1]
if path not in signed:
    sys.exit("code object is not signed at all")
if "-dv" in sys.argv:
    directory = {"developer-id": "flags=0x10000(runtime)", "other-team": "flags=0x10000(runtime)",
                 "no-runtime": "flags=0x0(none)", "kill-only": "flags=0x200(kill)",
                 "adhoc": "flags=0x2(adhoc)", "linker-signed": "flags=0x20002(adhoc,linker-signed)"}
    kind = kinds.get(path, "developer-id")
    lines = ["Executable=" + path, "CodeDirectory v=20500 size=1 " + directory[kind] + " hashes=1+7 location=embedded"]
    if kind in ("adhoc", "linker-signed"):
        lines += ["Signature=adhoc", "TeamIdentifier=not set"]
    else:
        lines += ["Authority=Developer ID Application", "TeamIdentifier=" + ("OTHERTEAM1" if kind == "other-team" else "SLDQ2GJ6TL")]
    sys.stderr.write("\\n".join(lines) + "\\n")
    sys.exit(0)
sys.stdout.write(signed[path])
"""

    def write_signed_app(self, root):
        """An app with the CLI, the enclave and fan helpers, and both cluster helpers."""
        app = root / "Darkbloom.app"
        write_app_with_cluster_helpers(app)
        for name in ["MacOS/darkbloom", "MacOS/darkbloom-enclave", "Helpers/darkbloom-fan-helper"]:
            (app / "Contents" / name).write_bytes(MACHO_ARM64)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleExecutable": "darkbloom", "MetalCaptureEnabled": False}))
        return app

    def check_bundle_with_stub(self, app, entitlements, signatures=None, record=None, flags=None):
        directory = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, directory)
        stub = directory / "codesign"
        stub.write_text(self.CODESIGN_STUB)
        stub.chmod(0o755)
        (directory / "signed.json").write_text(json.dumps(
            {str(app / "Contents" / name): value for name, value in entitlements.items()}))
        (directory / "signatures.json").write_text(json.dumps(
            {str(app / "Contents" / name): kind for name, kind in (signatures or {}).items()}))
        environment = {"PATH": f"{directory}:{os.environ['PATH']}",
                       "STUB_ENTITLEMENTS": str(directory / "signed.json"),
                       "STUB_SIGNATURES": str(directory / "signatures.json")}
        with mock.patch.dict(os.environ, environment), mock.patch("sys.stdout", new=io.StringIO()):
            if flags is None:
                VALIDATION.bundle_entitlements(argparse.Namespace(app=app, record=record))
            else:
                command = ["provider-signing-validation.py", "bundle-entitlements", "--app", str(app), *flags]
                with mock.patch.object(sys, "argv", command):
                    VALIDATION.main()

    def test_measurement_modes_propagate_through_cli_and_bundle(self):
        guard = VALIDATION.NO_GUARD_OBJECTS_ENTITLEMENT
        soft_mode = VALIDATION.CHECKED_ALLOCATIONS_SOFT_MODE_ENTITLEMENT
        hardened = VALIDATION.HARDENED_PROCESS_ENTITLEMENT
        shared = VALIDATION.TEAM + "." + VALIDATION.APP_ID
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = self.write_signed_app(root)
            signed_cli = root / "signed.plist"
            paths = [name.removeprefix("Contents/") for name in VALIDATION.bundle_executables(app)]
            for strict in (False, True):
                for soft in (False, True):
                    flags = {"strict_guard_objects": strict, "checked_allocations_soft_mode": soft}
                    restrictions = dict(PLATFORM_RESTRICTIONS)
                    if strict:
                        del restrictions[guard]
                    if soft:
                        restrictions[soft_mode] = True
                    for scenario in ("valid", "wrong-guard-objects", "wrong-soft-mode", "missing-hardened-process"):
                        with self.subTest(strict=strict, soft=soft, scenario=scenario):
                            value = dict(restrictions)
                            if scenario == "wrong-guard-objects":
                                value[guard] = False
                            if scenario == "wrong-soft-mode":
                                value[soft_mode] = False
                            if scenario == "missing-hardened-process":
                                del value[hardened]
                            signed_cli.write_bytes(plistlib.dumps({
                                **value, "com.apple.developer.aps-environment": "production",
                                "keychain-access-groups": [shared + ".keys.e2", shared],
                            }))
                            cli_flags = [f"--{name.replace('_', '-')}" for name, enabled in flags.items() if enabled]
                            cli = subprocess.run([sys.executable, str(SPEC.origin), "cli-entitlements",
                                                  "--plist", str(signed_cli), *cli_flags], capture_output=True, text=True)
                            entitlements = dict.fromkeys(paths, plistlib.dumps(value).decode())
                            if scenario == "valid":
                                self.assertEqual(cli.returncode, 0, cli.stderr)
                                self.check_bundle_with_stub(app, entitlements, flags=cli_flags)
                            else:
                                self.assertNotEqual(cli.returncode, 0)
                                self.assertIn("does not opt in to platform restrictions", cli.stderr)
                                with self.assertRaisesRegex(ValueError, "does not opt in to platform restrictions"):
                                    self.check_bundle_with_stub(app, entitlements, flags=cli_flags)

    def test_bundle_entitlements_cover_every_executable_in_the_app(self):
        network = plistlib.dumps({"com.apple.security.network.client": True, **PLATFORM_RESTRICTIONS}).decode()
        executables = ["MacOS/darkbloom", "MacOS/darkbloom-enclave", "Helpers/darkbloom-fan-helper",
                       "Helpers/darkbloom-cluster-worker", "Helpers/darkbloom-cluster-plan"]
        refused = [("debug", plistlib.dumps({"com.apple.security.get-task-allow": True}).decode()),
                   ("legacy-debug", plistlib.dumps({"get-task-allow": True}).decode()),
                   ("malformed-debug", plistlib.dumps({"get-task-allow": "false"}).decode()),
                   ("unsigned", None),
                   ("unrestricted", plistlib.dumps({"com.apple.security.network.client": True}).decode()),
                   ("no-entitlements", ""),
                   # Each hardened-runtime exception, beside an ordinary entitlement, whatever its value.
                   *((key, plistlib.dumps({"com.apple.security.network.client": True, key: value}).decode())
                     for key in RUNTIME_EXCEPTIONS for value in (True, False))]
        with tempfile.TemporaryDirectory() as temporary:
            app = self.write_signed_app(Path(temporary))
            # The fan helper's only entitlements are the platform restrictions.
            clean = {name: network for name in executables} | {
                "Helpers/darkbloom-fan-helper": plistlib.dumps(PLATFORM_RESTRICTIONS).decode()}
            self.check_bundle_with_stub(app, clean)
            for name in executables:
                for scenario, value in refused:
                    with self.subTest(executable=name, scenario=scenario):
                        entitlements = dict(clean)
                        if value is None:
                            del entitlements[name]
                            expected = "is not signed"
                        elif scenario in RUNTIME_EXCEPTIONS:
                            entitlements[name] = value
                            expected = "carries a hardened-runtime exception: " + re.escape(scenario)
                        elif scenario in ("unrestricted", "no-entitlements"):
                            entitlements[name] = value
                            expected = "does not opt in to platform restrictions"
                        else:
                            entitlements[name] = value
                            expected = "enables or malforms get-task-allow"
                        with self.assertRaisesRegex(ValueError, f"Contents/{name} {expected}"):
                            self.check_bundle_with_stub(app, entitlements)
                # A signature that is not the team's Developer ID: ad hoc, the linker's own, another team's.
                for kind in ("adhoc", "linker-signed", "other-team"):
                    with self.subTest(executable=name, signature=kind):
                        with self.assertRaisesRegex(ValueError, f"Contents/{name} is not signed by the Developer ID"):
                            self.check_bundle_with_stub(app, clean, {name: kind})
                # The team's Developer ID without the hardened runtime flag.
                for kind in ("no-runtime", "kill-only"):
                    with self.subTest(executable=name, signature=kind):
                        with self.assertRaisesRegex(ValueError, f"Contents/{name} is signed without the hardened runtime"):
                            self.check_bundle_with_stub(app, clean, {name: kind})

    def test_bundle_entitlements_refuse_anything_but_thin_arm64(self):
        network = plistlib.dumps({"com.apple.security.network.client": True, **PLATFORM_RESTRICTIONS}).decode()
        executables = ["MacOS/darkbloom", "MacOS/darkbloom-enclave", "Helpers/darkbloom-fan-helper",
                       "Helpers/darkbloom-cluster-worker", "Helpers/darkbloom-cluster-plan"]
        with tempfile.TemporaryDirectory() as temporary:
            app = self.write_signed_app(Path(temporary))
            clean = {name: network for name in executables}
            for name in executables:
                # Universal (32- and 64-bit, either byte order) and a thin x86_64 file.
                for header in ("cafebabe", "bebafeca", "cafebabf", "bfbafeca", "cffaedfe07000001"):
                    with self.subTest(executable=name, header=header):
                        path = app / "Contents" / name
                        original = path.read_bytes()
                        prefix = bytes.fromhex(header)
                        path.write_bytes(prefix + original[len(prefix):])
                        try:
                            with self.assertRaisesRegex(ValueError, f"Contents/{name} is not a thin arm64 Mach-O file"):
                                self.check_bundle_with_stub(app, clean)
                        finally:
                            path.write_bytes(original)

    def test_bundle_entitlements_account_for_every_file_that_could_run(self):
        # Discovery rests on the header, the execute bit and the location: a file
        # cannot leave the check by its header alone.
        network = plistlib.dumps({"com.apple.security.network.client": True, **PLATFORM_RESTRICTIONS}).decode()
        executables = ["MacOS/darkbloom", "MacOS/darkbloom-enclave", "Helpers/darkbloom-fan-helper",
                       "Helpers/darkbloom-cluster-worker", "Helpers/darkbloom-cluster-plan"]
        clean = {name: network for name in executables}
        cases = {
            "an executable shell script in Helpers": ("Helpers/darkbloom-tool", b"#!/bin/sh\nexit 0\n", 0o755,
                                                      "is not a thin arm64 Mach-O file"),
            "an unknown header with the execute bit": ("Resources/tool", b"\x7fELF" + b"\0" * 28, 0o755,
                                                       "is not a thin arm64 Mach-O file"),
            "an extra 64-bit universal executable": ("Resources/extra", bytes.fromhex("cafebabf") + b"\0" * 28,
                                                     0o644, "is not a thin arm64 Mach-O file"),
            "an unlisted data file in MacOS": ("MacOS/notes.txt", b"text", 0o644,
                                               "is not a thin arm64 Mach-O file"),
            "a listed data file with an execute bit": ("Helpers/mlx.metallib", b"MTLB metal kernels", 0o755,
                                                       "is a listed data file with an execute bit"),
            "a dylib at a listed path": ("Helpers/pagedattention.metal", MACHO_ARM64, 0o644,
                                         "is a listed data file with a Mach-O header"),
            "a dylib at a listed Metal library path": ("MacOS/mlx.metallib", MACHO_ARM64, 0o644,
                                                       "is a listed data file with a Mach-O header"),
            "a listed Metal library without its header": ("Helpers/mlx.metallib", b"metal kernels", 0o644,
                                                          "is a listed Metal library without the Metal library header"),
            "a listed source file that is not text": ("Helpers/pagedattention.metal", b"\xff\xfe\x00binary", 0o644,
                                                      "is a listed source file that is not UTF-8 text"),
            "a listed source file with a NUL byte": ("Helpers/pagedattention.metal", b"kernel\x00void", 0o644,
                                                     "is a listed source file that is not UTF-8 text"),
        }
        for label, (name, data, mode, expected) in cases.items():
            with self.subTest(case=label), tempfile.TemporaryDirectory() as temporary:
                app = self.write_signed_app(Path(temporary))
                path = app / "Contents" / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
                path.chmod(mode)
                with self.assertRaisesRegex(ValueError, re.escape(f"Contents/{name} ") + expected):
                    self.check_bundle_with_stub(app, clean)
        # A missing listed Metal library: the app cannot run without it.
        for name in ("MacOS/mlx.metallib", "Helpers/mlx.metallib"):
            with self.subTest(missing=name), tempfile.TemporaryDirectory() as temporary:
                app = self.write_signed_app(Path(temporary))
                (app / "Contents" / name).unlink()
                with self.assertRaisesRegex(ValueError, re.escape(f"Contents/{name} is missing")):
                    self.check_bundle_with_stub(app, clean)
        # Symbolic links: none in MacOS or Helpers, and none elsewhere that leaves the app.
        links = {
            "a link in Helpers": ("Helpers/darkbloom-link", lambda app, outside: "darkbloom-fan-helper",
                                  "is a symbolic link"),
            "a link in MacOS": ("MacOS/mlx-link.metallib", lambda app, outside: "mlx.metallib",
                                "is a symbolic link"),
            "a link in Resources that leaves the app": ("Resources/tool", lambda app, outside: str(outside),
                                                        "is a symbolic link that resolves outside the app"),
        }
        for label, (name, target, expected) in links.items():
            with self.subTest(case=label), tempfile.TemporaryDirectory() as temporary:
                app = self.write_signed_app(Path(temporary))
                outside = Path(temporary) / "outside-tool"
                outside.write_bytes(MACHO_ARM64)
                link = app / "Contents" / name
                link.parent.mkdir(parents=True, exist_ok=True)
                link.symlink_to(target(app, outside))
                with self.assertRaisesRegex(ValueError, re.escape(f"Contents/{name} ") + expected):
                    self.check_bundle_with_stub(app, clean)
        # The reviewed data files themselves, and a link in Resources that stays inside the app, pass.
        with tempfile.TemporaryDirectory() as temporary:
            app = self.write_signed_app(Path(temporary))
            (app / "Contents/Resources/Current").symlink_to("mlx-swift-lm_MLXLMCommon.bundle")
            self.check_bundle_with_stub(app, clean)

    def test_the_coordinator_pin_source_holds_current_and_backup_authorities(self):
        entries = VALIDATION.pinned_authorities(VALIDATION.PINNED_AUTHORITIES_SOURCE)
        self.assertEqual(len(entries), 8)
        self.assertEqual([name for name, *_, backup in entries if not backup],
                         ["ISRG Root X1", "ISRG Root X2", "ISRG Root YE", "ISRG Root YR"])
        self.assertEqual(sum(backup for *_, backup in entries), 4)

    def test_coordinator_pin_requires_every_key_in_the_signed_cli(self):
        source = VALIDATION.PINNED_AUTHORITIES_SOURCE
        entries = VALIDATION.pinned_authorities(source)
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "Darkbloom.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            with (app / "Contents/Info.plist").open("wb") as info:
                plistlib.dump({"CFBundleExecutable": "darkbloom"}, info)
            texts = [text for _, digest, pieces, _ in entries for text in [digest, *pieces]]
            (app / "Contents/MacOS/darkbloom").write_bytes(MACHO_ARM64 + "\0".join(texts).encode())
            VALIDATION.coordinator_pin(argparse.Namespace(app=app, source=source))
            (app / "Contents/MacOS/darkbloom").write_bytes(MACHO_ARM64 + "\0".join(texts[1:]).encode())
            with self.assertRaisesRegex(ValueError, "ISRG Root X1"):
                VALIDATION.coordinator_pin(argparse.Namespace(app=app, source=source))
            changed = Path(directory) / "pins.swift"
            changed.write_text(source.read_text().replace(entries[0][1], entries[1][1]))
            with self.assertRaisesRegex(ValueError, "not the SHA-256 of its key"):
                VALIDATION.pinned_authorities(changed)
            backups_only = Path(directory) / "backups.swift"
            backups_only.write_text(source.read_text().replace("false),", "true),"))
            with self.assertRaisesRegex(ValueError, "current and a backup"):
                VALIDATION.pinned_authorities(backups_only)

    def test_the_read_back_set_is_the_set_bundle_entitlements_checks(self):
        # One rule for both: every file bundle_files finds, less the reviewed data files.
        with tempfile.TemporaryDirectory() as temporary:
            app = self.write_signed_app(Path(temporary))
            self.assertEqual(VALIDATION.bundle_executables(app), [
                "Contents/Helpers/darkbloom-cluster-plan", "Contents/Helpers/darkbloom-cluster-worker",
                "Contents/Helpers/darkbloom-fan-helper", "Contents/MacOS/darkbloom", "Contents/MacOS/darkbloom-enclave"])
            # A sixth executable, wherever it is and whatever it is, joins the set.
            for name, data, mode in [("Helpers/darkbloom-sixth", MACHO_ARM64, 0o755),
                                     ("Resources/extra.bundle/tool", b"#!/bin/sh\n", 0o755),
                                     ("Resources/plugin.dylib", MACHO_ARM64, 0o644)]:
                path = app / "Contents" / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
                path.chmod(mode)
                self.assertIn("Contents/" + name, VALIDATION.bundle_executables(app))
            self.assertEqual(len(VALIDATION.bundle_executables(app)), 8)
            self.assertNotIn("Contents/MacOS/mlx.metallib", VALIDATION.bundle_executables(app))

    def test_bundle_entitlements_records_exactly_the_executables_it_checked(self):
        network = plistlib.dumps({"com.apple.security.network.client": True, **PLATFORM_RESTRICTIONS}).decode()
        five = ["MacOS/darkbloom", "MacOS/darkbloom-enclave", "Helpers/darkbloom-fan-helper",
                "Helpers/darkbloom-cluster-worker", "Helpers/darkbloom-cluster-plan"]
        with tempfile.TemporaryDirectory() as temporary:
            app = self.write_signed_app(Path(temporary))
            record = Path(temporary) / "checked.txt"
            self.check_bundle_with_stub(app, {name: network for name in five}, record=record)
            self.assertEqual(record.read_text().splitlines(), VALIDATION.bundle_executables(app))
            self.assertEqual(len(record.read_text().splitlines()), 5)
            # A signed sixth executable is checked and recorded.
            sixth = app / "Contents/Helpers/darkbloom-sixth"
            sixth.write_bytes(MACHO_ARM64)
            sixth.chmod(0o755)
            self.check_bundle_with_stub(app, {name: network for name in five + ["Helpers/darkbloom-sixth"]},
                                        record=record)
            self.assertIn("Contents/Helpers/darkbloom-sixth", record.read_text().splitlines())
            self.assertEqual(len(record.read_text().splitlines()), 6)
            # A refused app leaves no record.
            record.unlink()
            with self.assertRaisesRegex(ValueError, "Contents/Helpers/darkbloom-sixth is not signed"):
                self.check_bundle_with_stub(app, {name: network for name in five}, record=record)
            self.assertFalse(record.exists())

    def test_the_read_back_refuses_an_app_without_executables_or_unlike_the_record(self):
        def listing(app, expect=None):
            output = io.StringIO()
            with mock.patch("sys.stdout", new=output):
                VALIDATION.executables_to_read_back(argparse.Namespace(app=app, expect=expect))
            return output.getvalue().splitlines()
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = self.write_signed_app(root)
            record = root / "checked.txt"
            record.write_text("".join(name + "\n" for name in VALIDATION.bundle_executables(app)))
            self.assertEqual(listing(app), VALIDATION.bundle_executables(app))
            self.assertEqual(listing(app, record), VALIDATION.bundle_executables(app))
            # An executable the static check never saw.
            sixth = app / "Contents/Helpers/darkbloom-sixth"
            sixth.write_bytes(MACHO_ARM64)
            sixth.chmod(0o755)
            with self.assertRaisesRegex(ValueError, "Contents/Helpers/darkbloom-sixth is in the app but "
                                                    "bundle-entitlements did not check it"):
                listing(app, record)
            # One the static check saw that is gone.
            sixth.unlink()
            (app / "Contents/Helpers/darkbloom-cluster-plan").unlink()
            with self.assertRaisesRegex(ValueError, "Contents/Helpers/darkbloom-cluster-plan was checked by "
                                                    "bundle-entitlements but is not in the app"):
                listing(app, record)
            # No executable at all, with or without a record.
            empty = root / "Empty.app"
            (empty / "Contents/Resources").mkdir(parents=True)
            (empty / "Contents/Info.plist").write_bytes(plistlib.dumps({}))
            (empty / "Contents/Resources/notes.txt").write_text("text")
            nothing = root / "nothing.txt"
            nothing.touch()
            for expect in (None, record, nothing):
                with self.subTest(expect=expect), self.assertRaisesRegex(ValueError, "has no executable to read back"):
                    listing(empty, expect)

    def test_code_directory_flags_read_the_runtime_bit(self):
        cases = {"CodeDirectory v=20500 size=1 flags=0x10000(runtime) hashes=1+7 location=embedded": 0x10000,
                 "CodeDirectory v=20500 size=1 flags=0x10200(kill,runtime) hashes=1+7 location=embedded": 0x10200,
                 "CodeDirectory v=20400 size=1 flags=0x0(none) hashes=1+7 location=embedded": 0,
                 "Executable=/tmp/x": None, "Signature=adhoc": None}
        for line, expected in cases.items():
            with self.subTest(line=line):
                self.assertEqual(VALIDATION.code_directory_flags(["Executable=/tmp/x", line]), expected)

    def test_bundle_entitlements_require_metal_capture_to_be_boolean_false(self):
        for value in [None, True, 0, "false"]:
            with self.subTest(value=value), tempfile.TemporaryDirectory() as temporary:
                app = self.write_signed_app(Path(temporary))
                path = app / "Contents/Info.plist"
                info = plistlib.loads(path.read_bytes())
                if value is None:
                    info.pop("MetalCaptureEnabled")
                else:
                    info["MetalCaptureEnabled"] = value
                path.write_bytes(plistlib.dumps(info))
                with self.assertRaisesRegex(ValueError, "MetalCaptureEnabled"):
                    VALIDATION.bundle_entitlements(argparse.Namespace(app=app, record=None))

    def test_bundle_entitlements_require_the_main_executable(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = self.write_signed_app(Path(temporary))
            (app / "Contents/MacOS/darkbloom").write_bytes(b"#!/bin/sh\n")
            with self.assertRaisesRegex(ValueError, "Contents/MacOS/darkbloom is not a Mach-O executable"):
                self.check_bundle_with_stub(app, {})

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("codesign") and shutil.which("clang"),
                         "needs macOS codesign and clang")
    def test_bundle_entitlements_read_real_signatures(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = root / "Darkbloom.app"
            for directory in ["MacOS", "Helpers"]:
                (app / "Contents" / directory).mkdir(parents=True)
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
                "CFBundleExecutable": "darkbloom", "MetalCaptureEnabled": False}))
            (root / "main.c").write_text("int main(void) { return 0; }\n")
            debug = root / "debug.plist"
            debug.write_bytes(plistlib.dumps({"com.apple.security.get-task-allow": True}))
            names = ["Helpers/darkbloom-fan-helper", "Helpers/darkbloom-cluster-worker",
                     "Helpers/darkbloom-cluster-plan", "MacOS/darkbloom-enclave", "MacOS/darkbloom"]
            for name in names:
                subprocess.run(["clang", "-o", str(app / "Contents" / name), str(root / "main.c")], check=True)
            # Only the linker's signature (arm64 always has one): not the Developer ID.
            linked = app / "Contents/Helpers/darkbloom-fan-helper"
            self.assertEqual(VALIDATION.developer_id_problem(linked), "is not signed by the Developer ID")
            # An ad-hoc signature is not the Developer ID either; its entitlements are still read exactly.
            worker = app / "Contents/Helpers/darkbloom-cluster-worker"
            subprocess.run(["codesign", "--force", "--options", "runtime", "--sign", "-", str(worker)],
                           check=True, capture_output=True)
            self.assertEqual(VALIDATION.developer_id_problem(worker), "is not signed by the Developer ID")
            self.assertEqual(VALIDATION.entitlement_problem(worker), "does not opt in to platform restrictions")
            shipped = ROOT / "provider-swift/entitlements-cluster-worker.plist"
            subprocess.run(["codesign", "--force", "--options", "runtime", "--entitlements", str(shipped),
                            "--sign", "-", str(worker)], check=True, capture_output=True)
            self.assertIsNone(VALIDATION.entitlement_problem(worker))
            def flags(path):
                shown = subprocess.run(["codesign", "-dv", "--verbose=2", str(path)], capture_output=True, text=True)
                return VALIDATION.code_directory_flags((shown.stderr + shown.stdout).splitlines())
            self.assertTrue(flags(worker) & VALIDATION.HARDENED_RUNTIME_FLAG)
            plan = app / "Contents/Helpers/darkbloom-cluster-plan"
            subprocess.run(["codesign", "--force", "--sign", "-", str(plan)], check=True, capture_output=True)
            self.assertFalse(flags(plan) & VALIDATION.HARDENED_RUNTIME_FLAG)
            exception = root / "exception.plist"
            exception.write_bytes(plistlib.dumps({"com.apple.security.cs.allow-jit": True}))
            subprocess.run(["codesign", "--force", "--options", "runtime", "--entitlements", str(exception),
                            "--sign", "-", str(plan)], check=True, capture_output=True)
            self.assertEqual(VALIDATION.entitlement_problem(plan),
                             "carries a hardened-runtime exception: com.apple.security.cs.allow-jit")
            subprocess.run(["codesign", "--force", "--options", "runtime", "--entitlements", str(debug),
                            "--sign", "-", str(worker)], check=True, capture_output=True)
            self.assertEqual(VALIDATION.entitlement_problem(worker), "enables or malforms get-task-allow")
            with self.assertRaisesRegex(ValueError, "Contents/Helpers/darkbloom-fan-helper is not signed by the Developer ID"), \
                    mock.patch("sys.stdout", new=io.StringIO()):
                VALIDATION.bundle_entitlements(argparse.Namespace(app=app, record=None))

    # The parent constraint `codesign --launch-constraint-parent` embedded for
    # {"signing-identifier": "io.test.parent"} (slot 9 blob payload, after its
    # 8-byte header), read from an ad hoc signature made on macOS 27.
    FIXED_PARENT_CONSTRAINT = bytes.fromhex(
        "7056020101b05130090c046363617402010030090c04636f6d70020101302e0c0472657173b02630240c127369676e69"
        "6e672d6964656e7469666965720c0e696f2e746573742e706172656e7430090c0476657273020101")

    def test_launch_constraint_der_decodes_a_fixed_reading(self):
        self.assertEqual(VALIDATION.der(self.FIXED_PARENT_CONSTRAINT),
                         [1, {"ccat": 0, "comp": 1, "reqs": {"signing-identifier": "io.test.parent"}, "vers": 1}])
        for broken in (self.FIXED_PARENT_CONSTRAINT[:-1], self.FIXED_PARENT_CONSTRAINT + b"\0",
                       bytes.fromhex("b0053003020101")):
            with self.assertRaises((ValueError, IndexError)):
                VALIDATION.der(broken)

    def test_worker_parent_constraint_names_the_provider_of_the_team(self):
        self.assertEqual(VALIDATION.worker_parent_constraint("SLDQ2GJ6TL"),
                         {"team-identifier": "SLDQ2GJ6TL", "signing-identifier": "io.darkbloom.provider",
                          "validation-category": 6})
        self.assertEqual(VALIDATION.CONSTRAINED_EXECUTABLES, {"Contents/Helpers/darkbloom-cluster-worker": "parent"})

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("codesign") and shutil.which("clang"),
                         "needs macOS codesign and clang")
    def test_launch_constraints_read_real_signatures(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = root / "Darkbloom.app"
            for directory in ["MacOS", "Helpers"]:
                (app / "Contents" / directory).mkdir(parents=True)
            (root / "main.c").write_text("int main(void) { return 0; }\n")
            names = ["Helpers/darkbloom-fan-helper", "Helpers/darkbloom-cluster-worker",
                     "Helpers/darkbloom-cluster-plan", "MacOS/darkbloom-enclave", "MacOS/darkbloom"]
            for name in names:
                path = app / "Contents" / name
                subprocess.run(["clang", "-o", str(path), str(root / "main.c")], check=True)
                subprocess.run(["codesign", "--force", "--sign", "-", str(path)], check=True, capture_output=True)
            constraint = root / "worker-parent.plist"
            VALIDATION.parent_constraint_plist(argparse.Namespace(team="SLDQ2GJ6TL", output=constraint))
            worker = app / "Contents/Helpers/darkbloom-cluster-worker"

            def sign(path, plist, option="--launch-constraint-parent"):
                subprocess.run(["codesign", "--force", "--sign", "-", option, str(plist), str(path)],
                               check=True, capture_output=True)

            def check(**kwargs):
                with mock.patch("sys.stdout", new=io.StringIO()):
                    VALIDATION.check_launch_constraints(app, "SLDQ2GJ6TL", **kwargs)

            # Without the worker's constraint the app is refused; with it, accepted.
            with self.assertRaisesRegex(ValueError, "darkbloom-cluster-worker carries launch constraints \\{\\}"):
                check()
            self.assertEqual(VALIDATION.launch_constrained(app), [])
            sign(worker, constraint)
            self.assertEqual(VALIDATION.launch_constraints(worker), {"parent": VALIDATION.worker_parent_constraint("SLDQ2GJ6TL")})
            check()
            # The runtime read-back treats exactly the constrained worker apart.
            self.assertEqual(VALIDATION.launch_constrained(app), ["Contents/Helpers/darkbloom-cluster-worker"])
            check(only=["Contents/Helpers/darkbloom-cluster-worker", "Contents/Helpers/darkbloom-cluster-plan"])
            # Another team's provider as the parent is refused.
            with self.assertRaisesRegex(ValueError, "darkbloom-cluster-worker carries launch constraints"), \
                    mock.patch("sys.stdout", new=io.StringIO()):
                VALIDATION.check_launch_constraints(app, "AAAAAAAAAA")
            # The CLI runs from terminals: any constraint on it (or on another helper) is refused.
            sign(app / "Contents/MacOS/darkbloom", constraint, "--launch-constraint-self")
            with self.assertRaisesRegex(ValueError, "MacOS/darkbloom carries launch constraints \\{'self'"):
                check()
            check(only=["Contents/Helpers/darkbloom-cluster-worker"])
            # A constraint on another executable is no reason to spare it from the read-back.
            self.assertEqual(VALIDATION.launch_constrained(app), ["Contents/Helpers/darkbloom-cluster-worker"])
            # A missing worker is named when it is asked for.
            worker.unlink()
            with self.assertRaisesRegex(ValueError, "darkbloom-cluster-worker is missing"):
                check(only=["Contents/Helpers/darkbloom-cluster-worker"])

    def test_cluster_helper_signing_constrains_the_worker_and_verifies_the_final_bytes(self):
        signer = (ROOT / "scripts/sign-cluster-helpers.sh").read_text()
        self.assertIn("parent-constraint-plist", signer)
        self.assertIn('--launch-constraint-parent "$constraint"', signer)
        self.assertIn('[[ "$name" == darkbloom-cluster-worker ]]', signer)
        verify = signer.split('else\n  # The final app', 1)[1]
        self.assertIn('launch-constraints --app "$app" --team "$team"\n', verify)
        self.assertIn('"$directory/darkbloom-cluster-worker" --report-startup-hardening', verify)
        self.assertIn('"$status" != 137', verify)
        # The refusal is judged against a control with the same constraint: a machine that does not enforce
        # launch constraints must still show the parent constraint in the worker's kernel-validated image.
        self.assertIn('--launch-constraint-parent "$control_dir/parent.plist"', verify)
        self.assertLess(verify.index('"$control_status" == 137'), verify.index('"$status" != 137'))
        self.assertIn('"launch_constraints":["parent"]', verify)
        # Both workflows verify the final signed app with the script.
        for workflow in ["release-provider.yml", "provider-signing-validation.yml"]:
            self.assertIn("sign-cluster-helpers.sh --verify", (ROOT / ".github/workflows" / workflow).read_text())

    def test_release_checks_every_executable_after_signing_and_before_notarization(self):
        release = (ROOT / ".github/workflows/release-provider.yml").read_text()
        signed = release.index('--sign "$DEVELOPER_ID" "$APP"\n')
        check = release.index('provider-signing-validation.py bundle-entitlements --app "$APP"')
        notarize = release.index("xcrun notarytool submit")
        self.assertLess(signed, check)
        self.assertLess(check, notarize)

    def test_signing_validation_checks_every_executable_after_signing_and_before_notarization(self):
        validation = (ROOT / ".github/workflows/provider-signing-validation.yml").read_text()
        signed = validation.index('--sign "$DEVELOPER_ID" "$app"\n')
        check = validation.index('provider-signing-validation.py bundle-entitlements --app "$app"')
        notarize = validation.index("xcrun notarytool submit")
        self.assertLess(signed, check)
        self.assertLess(check, notarize)

    def test_every_signing_entitlements_file_opts_in_to_platform_restrictions(self):
        for name in VALIDATION.SIGNING_ENTITLEMENTS:
            with self.subTest(file=name), (ROOT / "provider-swift" / name).open("rb") as source:
                self.assertTrue(VALIDATION.platform_restricted(plistlib.load(source)), name)

    def test_every_signing_step_gives_the_fan_helper_its_entitlements(self):
        for path, expected in [
                (".github/workflows/release-provider.yml", "--entitlements provider-swift/entitlements-fan-helper.plist"),
                (".github/workflows/provider-signing-validation.yml",
                 "--entitlements tooling/provider-swift/entitlements-fan-helper.plist"),
                ("scripts/nativequalification/stage-signed-app.sh",
                 '--entitlements "$source_directory/provider-swift/entitlements-fan-helper.plist"')]:
            with self.subTest(file=path):
                self.assertIn(expected, (ROOT / path).read_text())

    def test_native_qualification_stages_and_signs_the_cluster_helpers(self):
        # The local candidate must be the release's bytes: `stage` requires the
        # cluster helpers, and each is signed with the cluster entitlements
        # before the whole bundle is checked and read back from the kernel.
        script = (ROOT / "scripts/nativequalification/stage-signed-app.sh").read_text()
        self.assertIn('--cluster-helpers "$cluster_helpers"', script)
        self.assertIn('--entitlements "$source_directory/provider-swift/entitlements-cluster-worker.plist"', script)
        for name in ("darkbloom-cluster-worker darkbloom-cluster-plan", "mlx.metallib pagedattention.metal"):
            self.assertIn("for name in " + name, script)
        signed = script.index('--sign "$identity" "$app"\n')
        self.assertLess(script.index("entitlements-cluster-worker.plist"), signed)
        self.assertLess(signed, script.index("provider-signing-validation.py\" bundle-entitlements"))
        self.assertLess(signed, script.index("check-platform-restrictions.sh"))

    def test_release_and_validation_check_the_running_restrictions_after_signing(self):
        # On the final signed bytes, each executable started as a launchd job
        # (--signed) must also meet the release serving gate.
        release = (ROOT / ".github/workflows/release-provider.yml").read_text()
        self.assertLess(release.index("xcrun notarytool submit"),
                        release.index('./scripts/check-platform-restrictions.sh --signed "$SMOKE_ROOT/$APP_NAME"'))
        validation = (ROOT / ".github/workflows/provider-signing-validation.yml").read_text()
        self.assertLess(validation.index("xcrun stapler staple"),
                        validation.index('tooling/scripts/check-platform-restrictions.sh --signed "$app"'))
        staged = (ROOT / "scripts/nativequalification/stage-signed-app.sh").read_text()
        self.assertIn('check-platform-restrictions.sh" --signed "$app"', staged)
        for text in (release, validation, staged):
            self.assertEqual(text.count("check-platform-restrictions.sh"), text.count("check-platform-restrictions.sh --signed")
                             + text.count('check-platform-restrictions.sh" --signed'))

    def test_every_lane_reads_back_exactly_what_the_static_check_recorded(self):
        # The read-back takes no fixed names: it runs the executables of the
        # final bytes, which must be the ones bundle-entitlements recorded.
        lanes = {
            ".github/workflows/release-provider.yml":
                ('bundle-entitlements --app "$APP" --record "$RUNNER_TEMP/darkbloom-checked-executables.txt"',
                 'check-platform-restrictions.sh --signed "$SMOKE_ROOT/$APP_NAME" '
                 '"$RUNNER_TEMP/darkbloom-checked-executables.txt"'),
            ".github/workflows/provider-signing-validation.yml":
                ('bundle-entitlements --app "$app" --record "$RUNNER_TEMP/checked-executables.txt"',
                 'check-platform-restrictions.sh --signed "$app" "$RUNNER_TEMP/checked-executables.txt"'),
            "scripts/nativequalification/stage-signed-app.sh":
                ('bundle-entitlements --app "$app" --record "$output/checked-executables.txt"',
                 'check-platform-restrictions.sh" --signed "$app" "$output/checked-executables.txt"'),
        }
        for path, (static, read_back) in lanes.items():
            with self.subTest(file=path):
                lines = re.sub(r"[ \t]*\\\n[ \t]*", " ", (ROOT / path).read_text()).splitlines()
                static_line = [i for i, line in enumerate(lines) if line.endswith(static)]
                read_back_line = [i for i, line in enumerate(lines) if line.endswith(read_back)]
                self.assertEqual(len(static_line), 1)
                self.assertEqual(len(read_back_line), 1)
                self.assertLess(static_line[0], read_back_line[0])
                self.assertEqual(sum("check-platform-restrictions.sh" in line for line in lines), 1)

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("codesign") and shutil.which("clang"),
                         "needs macOS codesign and clang")
    def test_kernel_applies_platform_restrictions_from_the_shipped_entitlements(self):
        # The kernel's own record (TASK_IPC_SPACE_POLICY_INFO, as MachIPCPolicy
        # reads it): the enhanced policy (0x2) at version 1 (0x200) or 2 (0x400)
        # with the shipped entitlements, and not without them.
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "policy.c").write_text(
                "#include <mach/mach.h>\n#include <stdio.h>\n"
                "int main(void) { uint32_t policy = 0; mach_msg_type_number_t count = 1;\n"
                "  kern_return_t result = task_info(mach_task_self(), 33, (task_info_t)&policy, &count);\n"
                "  printf(\"%d %u\\n\", result, policy); return 0; }\n")
            program = root / "policy"
            subprocess.run(["clang", "-o", str(program), str(root / "policy.c")], check=True)

            def policy(entitlements):
                arguments = ["codesign", "--force", "--options", "runtime", "--sign", "-"]
                if entitlements is not None:
                    arguments[2:2] = ["--entitlements", str(entitlements)]
                subprocess.run(arguments + [str(program)], check=True, capture_output=True)
                result, value = subprocess.run([str(program)], check=True, capture_output=True,
                                               text=True).stdout.split()
                return int(result), int(value)

            result, unrestricted = policy(None)
            if result != 0 or unrestricted == 0:
                self.skipTest("this kernel does not report the IPC policy (before macOS 26)")
            # The level is an enumerated field (osfmk/ipc/ipc_types.h): V0 0x100,
            # V1 0x200, V2 0x300, V3 0x400, mask 0x700. The hardened runtime alone is V0.
            self.assertEqual(unrestricted & 0x700, 0x100, hex(unrestricted))
            for name in VALIDATION.SIGNING_ENTITLEMENTS:
                with self.subTest(file=name):
                    # An ad-hoc signature may carry only the keys that need no
                    # provisioning profile (the CLI's keychain group, identifier
                    # and APNs keys need one): the com.apple.security ones.
                    with (ROOT / "provider-swift" / name).open("rb") as source:
                        shipped = plistlib.load(source)
                    unprofiled = root / ("unprofiled-" + name)
                    unprofiled.write_bytes(plistlib.dumps(
                        {key: value for key, value in shipped.items() if key.startswith("com.apple.security.")}))
                    result, restricted = policy(unprofiled)
                    self.assertEqual(result, 0)
                    # Enhanced (0x2) at exactly V2 (0x300), not relaxed (0xE0).
                    self.assertTrue(restricted & 0x2, hex(restricted))
                    self.assertEqual(restricted & 0x700, 0x300, hex(restricted))
                    self.assertEqual(restricted & 0xE0, 0, hex(restricted))
            # The field is a number, not one bit per level: level "3" reads V3 (0x400).
            higher = root / "level-3.plist"
            higher.write_bytes(plistlib.dumps({**PLATFORM_RESTRICTIONS,
                "com.apple.security.hardened-process.platform-restrictions-string": "3"}))
            result, level3 = policy(higher)
            self.assertEqual(result, 0)
            self.assertEqual(level3 & 0x700, 0x400, hex(level3))


def otool_output(binary, *paths):
    return f"{binary}:\n" + "".join(
        f"\t{path} (compatibility version 1.0.0, current version 1.2.3)\n" for path in paths)


class BinaryPolicyTests(unittest.TestCase):
    def command(self, *args, env=None):
        return subprocess.run([sys.executable, str(SPEC.origin), "binary-policy", *args],
                              env=env, capture_output=True, text=True)

    def test_exact_framework_path_components(self):
        links = [
            "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit",
            "/System/Library/Frameworks/Carbon.framework/Versions/A/Frameworks/HIToolbox.framework/HIToolbox",
            "@rpath/GPUToolsCapture.framework/Versions/A/GPUToolsCapture",
            "MetalTools.framework/Versions/A/MetalTools",
        ]
        self.assertEqual(VALIDATION.forbidden_linked_dylibs(otool_output("binary", *links)),
                         list(VALIDATION.FORBIDDEN_LINKED_DYLIBS))
        clean = [f"/System/Library/Frameworks/{framework}.framework/Versions/A/{framework}"
                 for framework in ("Metal", "Foundation", "Security", "CryptoKit", "FakeAppKit")]
        clean += ["/usr/lib/libSystem.B.dylib", "@rpath/AppKit.framework.backup/file"]
        self.assertEqual(VALIDATION.forbidden_linked_dylibs(otool_output("binary", *clean)), [])

    def test_stubbed_otool_and_the_cli_alone_may_link_appkit(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = root / "Darkbloom Dev.app"
            write_app_with_cluster_helpers(app)
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "darkbloom-dev"}))
            main = app / "Contents/MacOS/darkbloom-dev"
            enclave = app / "Contents/MacOS/darkbloom-enclave-dev"
            fan_helper = app / "Contents/Helpers/darkbloom-fan-helper"
            worker = app / "Contents/Helpers/darkbloom-cluster-worker"
            for path in (main, enclave, fan_helper):
                path.write_bytes(MACHO_ARM64[:8])
            built = root / "bin"
            built.mkdir()
            cli, built_enclave = built / "darkbloom", built / "darkbloom-enclave"
            for path in (cli, built_enclave):
                path.write_bytes(MACHO_ARM64)
            # otool -L, linking libSystem and the frameworks STUB_LINKS names for the file's name.
            stub = root / "otool"
            stub.write_text(f"""#!{sys.executable}
import json, os, sys
if sys.argv[1:2] != ["-L"]:
    sys.exit(2)
case = os.environ["STUB_OTOOL"]
if case == "failed":
    sys.exit(1)
if case == "empty":
    sys.exit(0)
path = sys.argv[2]
if case == "malformed":
    print(path + ":\\n\\tgarbage")
    sys.exit(0)
print(path + ":")
print("\\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1.0.0)")
for name in json.loads(os.environ["STUB_LINKS"]).get(os.path.basename(path), []):
    print(f"\\t/System/Library/Frameworks/{{name}}.framework/Versions/A/{{name}} "
          "(compatibility version 1.0.0, current version 1.0.0)")
""")
            stub.chmod(0o755)

            def run(*args, links=None, case="clean"):
                env = {**os.environ, "PATH": f"{root}:{os.environ['PATH']}", "STUB_OTOOL": case,
                       "STUB_LINKS": json.dumps(links or {})}
                return self.command(*args, env=env)

            def refused(result, problem):
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn(problem, result.stderr)

            # The main CLI, staged or built, may link AppKit.
            appkit = {"darkbloom-dev": ["AppKit"], "darkbloom": ["AppKit"]}
            for args in (("--app", app), ("--cli", cli, "--binary", built_enclave, "--binary", worker),
                         ("--app", app, "--cli", cli)):
                result = run(*args, links=appkit)
                self.assertEqual(result.returncode, 0, result.stderr)
            # No other executable may, staged or built.
            for other in (enclave, fan_helper, worker, app / "Contents/Helpers/darkbloom-cluster-plan"):
                with self.subTest(executable=other.name):
                    refused(run("--app", app, links={**appkit, other.name: ["AppKit"]}),
                            f"{other.relative_to(app)} links forbidden frameworks: AppKit.framework")
            refused(run("--cli", cli, "--binary", built_enclave, links={**appkit, "darkbloom-enclave": ["AppKit"]}),
                    "darkbloom-enclave links forbidden frameworks: AppKit.framework")
            refused(run("--binary", cli, links=appkit), "bin/darkbloom links forbidden frameworks: AppKit.framework")
            refused(run("--cli", built_enclave), "darkbloom-enclave is not a provider CLI")
            # The APNs relay helper is not shipped and has no exemption.
            for relay in (app / "Contents/Helpers/darkbloom-apns-relay", app / "Contents/MacOS/darkbloom-apns-relay"):
                relay.write_bytes(MACHO_ARM64)
                refused(run("--app", app, links={**appkit, "darkbloom-apns-relay": ["AppKit"]}),
                        f"{relay.relative_to(app)} links forbidden frameworks: AppKit.framework")
                relay.unlink()
            # Info.plist cannot make another executable the CLI.
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "darkbloom-enclave-dev"}))
            refused(run("--app", app), "Info.plist names darkbloom-enclave-dev, which is not a provider CLI")
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "darkbloom-dev"}))
            # The CLI still may not link HIToolbox, Carbon, GPUToolsCapture or MetalTools.
            for framework in ("HIToolbox", "Carbon", "GPUToolsCapture", "MetalTools"):
                with self.subTest(framework=framework):
                    for args in (("--app", app), ("--cli", cli)):
                        result = run(*args, links={name: ["AppKit", framework] for name in appkit})
                        refused(result, f"links forbidden frameworks: {framework}.framework\n")
                        self.assertNotIn("AppKit.framework", result.stderr)
            metallib = app / "Contents/MacOS/mlx.metallib"
            metallib.write_bytes(MACHO_ARM64)
            refused(run("--app", app), "is a listed data file with a Mach-O header")
            metallib.write_bytes(b"MTLB metal kernels")
            for case in ("failed", "empty", "malformed"):
                for args in (("--binary", main), ("--cli", cli)):
                    refused(run(*args, case=case), "otool -L")
            for path in (worker, main):
                path.unlink()
                refused(run("--app", app), f"{path.relative_to(app)} is missing")
                path.write_bytes(MACHO_ARM64)
            for args in ((), ("--binary", root / "absent"), ("--cli", built / "absent" / "darkbloom")):
                self.assertNotEqual(run(*args).returncode, 0)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS clang and otool")
    def test_real_arm64_macho(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "main.c"
            source.write_text("int main(void) { return 0; }\n")

            def build(name, *frameworks):
                binary = root / name
                binary.parent.mkdir(parents=True, exist_ok=True)
                command = ["xcrun", "clang", "-arch", "arm64", str(source), "-o", str(binary)]
                for framework in frameworks:
                    command += ["-framework", framework]
                subprocess.run(command, check=True, capture_output=True)
                return binary

            clean = self.command("--binary", build("clean", "Foundation", "Metal"))
            self.assertEqual(clean.returncode, 0, clean.stderr)
            cli = build("cli/darkbloom", "AppKit")
            for args, framework in ((("--binary", build("appkit", "AppKit")), "AppKit"),
                                    (("--binary", build("carbon", "Carbon")), "Carbon"),
                                    (("--binary", cli), "AppKit"),
                                    (("--cli", build("cli-carbon/darkbloom", "AppKit", "Carbon")), "Carbon")):
                with self.subTest(args=args):
                    result = self.command(*args)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(f"links forbidden frameworks: {framework}.framework\n", result.stderr)
            allowed = self.command("--cli", cli)
            self.assertEqual(allowed.returncode, 0, allowed.stderr)

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "requires macOS swiftc and otool")
    def test_swift_appkit_host_links_appkit_and_no_other_refused_framework(self):
        # The serving host's AppKit use (ProviderAppKitHost): importing AppKit
        # and registering for remote notifications adds AppKit as the only
        # refused framework the executable loads directly. AppKit's own
        # dependencies, HIToolbox among them, load transitively at run time.
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "main.swift"
            source.write_text(
                "import AppKit\n"
                "@MainActor final class Host: NSObject, NSApplicationDelegate {\n"
                "    func applicationDidFinishLaunching(_: Notification) {\n"
                "        NSApplication.shared.registerForRemoteNotifications()\n"
                "    }\n"
                "    func application(_: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {\n"
                "        print(userInfo.count)\n"
                "    }\n"
                "}\n"
                "if CommandLine.arguments.count > 9 {\n"
                "    let host = Host()\n"
                "    NSApplication.shared.delegate = host\n"
                "    NSApplication.shared.setActivationPolicy(.accessory)\n"
                "    withExtendedLifetime(host) { NSApplication.shared.run() }\n"
                "}\n")
            cli = root / "darkbloom"
            subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-O", str(source), "-o", str(cli)],
                           check=True, capture_output=True)
            self.assertEqual(VALIDATION.forbidden_frameworks(VALIDATION.linked_dylibs(cli)), ["AppKit.framework"])
            allowed = self.command("--cli", cli)
            self.assertEqual(allowed.returncode, 0, allowed.stderr)

    def test_workflows_gate_unsigned_apps_before_archiving_and_before_signing(self):
        for name, staging, unpacked in (("provider-signing-validation", "unsigned-stage", "signing-stage"),
                                        ("release-provider", "unsigned-provider", "qualified-unsigned")):
            with self.subTest(workflow=name):
                workflow = (ROOT / f".github/workflows/{name}.yml").read_text()
                stage = workflow.index("scripts/provider-signing-validation.py stage")
                gate = workflow.index(
                    f'scripts/provider-signing-validation.py binary-policy --app "$RUNNER_TEMP/{staging}/$APP_NAME"')
                archive = workflow.index("tar czf", stage)
                self.assertLess(stage, gate)
                self.assertLess(gate, archive)
                unpack = workflow.index("scripts/provider-signing-validation.py unpack")
                recheck = workflow.index(
                    f'scripts/provider-signing-validation.py binary-policy --app "$RUNNER_TEMP/{unpacked}/$APP_NAME"')
                self.assertLess(unpack, recheck)
                self.assertLess(recheck, workflow.index("secrets.PROVISIONING_PROFILE_BASE64", unpack))

    def test_release_and_validation_builds_gate_linked_binaries_immediately(self):
        action = (ROOT / ".github/actions/provider-release-build/action.yml").read_text()
        # The CLI alone with --cli; the enclave and fan helper are refused AppKit.
        self.assertIn(
            'python3 ../scripts/provider-signing-validation.py binary-policy --cli "$BIN_DIR/$PRODUCT_CLI_NAME" \\\n'
            '          --binary "$BIN_DIR/$PRODUCT_ENCLAVE_NAME" --binary "$BIN_DIR/darkbloom-fan-helper"',
            action,
        )
        self.assertLess(action.index("binary-policy --cli"), action.index('echo "bin_dir=$BIN_DIR"'))
        validation = (ROOT / ".github/workflows/provider-signing-validation.yml").read_text()
        linked_check = validation.index("tooling/scripts/provider-signing-validation.py binary-policy \\\n"
                                        '            --cli "$bin_dir/$PRODUCT_CLI_NAME" \\\n'
                                        '            --binary "$bin_dir/$PRODUCT_ENCLAVE_NAME" \\\n'
                                        '            --binary "$bin_dir/darkbloom-fan-helper"')
        stage = validation.index("scripts/provider-signing-validation.py stage")
        self.assertLess(linked_check, stage)
        helper_check = validation.index("tooling/scripts/provider-signing-validation.py binary-policy \\\n"
                                        '            --binary "$RUNNER_TEMP/cluster-helpers/darkbloom-cluster-worker"')
        self.assertLess(helper_check, stage)


# A launchd job of a signed release on macOS 27, as ProcessStartupHardening.record
# writes it (provider-swift StartupRecordTests checks the same string).
GOOD_RECORD = ('{"applied":true,"clean":true,"inherited_exposing_task":0,"inherited_exposing_thread":0,'
               '"inherited_task":8192,"inherited_thread":0,"ipc_policy":771,"ipc_policy_relaxed":false,'
               '"ipc_policy_version":2,"platform_restrictions":true,"process_integrity_problems":[],'
               '"remaining_task":0,"remaining_thread":0}')


class PlatformRestrictionsCheckTests(unittest.TestCase):
    """scripts/check-platform-restrictions.sh against fixed startup records."""
    SCRIPT = ROOT / "scripts/check-platform-restrictions.sh"

    def check(self, record, signed):
        arguments = ["bash", str(self.SCRIPT), "--check-record"] + (["--signed"] if signed else []) + ["Contents/X", record]
        return subprocess.run(arguments, capture_output=True, text=True)

    def test_a_good_record_passes_either_way(self):
        for signed in (False, True):
            result = self.check(GOOD_RECORD, signed)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, "Contents/X: " + GOOD_RECORD + "\n")

    def test_signed_bytes_need_the_serving_gate_facts(self):
        failing = {
            "integrity problem": GOOD_RECORD.replace('"process_integrity_problems":[]',
                                                     '"process_integrity_problems":["traced","no_aslr"]'),
            "integrity unread": GOOD_RECORD.replace('"process_integrity_problems":[],', ""),
            "exposing task handler": GOOD_RECORD.replace('"inherited_exposing_task":0', '"inherited_exposing_task":2'),
            "exposing thread handler": GOOD_RECORD.replace('"inherited_exposing_thread":0', '"inherited_exposing_thread":4'),
            "handlers unread": GOOD_RECORD.replace('"inherited_exposing_task":0,"inherited_exposing_thread":0,'
                                                   '"inherited_task":8192,"inherited_thread":0,', ""),
            "no restrictions": GOOD_RECORD.replace('"platform_restrictions":true', '"platform_restrictions":false'),
            "not a record": "process startup hardening could not be applied",
            "two lines": GOOD_RECORD + "\n" + GOOD_RECORD,
        }
        for name, record in failing.items():
            with self.subTest(case=name):
                self.assertNotEqual(record, GOOD_RECORD)
                result = self.check(record, signed=True)
                self.assertEqual(result.returncode, 1)
                self.assertIn("::error::Contents/X ", result.stderr)
                self.assertEqual(result.stdout, "")

    def test_a_local_unsigned_build_needs_only_the_restrictions(self):
        # A local build reports integrity problems (ad hoc, not hardened) and
        # may come from an older record: the check stays as it was.
        local = GOOD_RECORD.replace('"process_integrity_problems":[]', '"process_integrity_problems":["not_hardened"]')
        older = '{"applied":true,"clean":true,"platform_restrictions":true,"remaining_task":0,"remaining_thread":0}'
        for record in (local, older):
            self.assertEqual(self.check(record, signed=False).returncode, 0)
        off = GOOD_RECORD.replace('"platform_restrictions":true', '"platform_restrictions":false')
        result = self.check(off, signed=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("does not run under Apple's platform restrictions", result.stderr)

    FIVE = ["Helpers/darkbloom-cluster-plan", "Helpers/darkbloom-cluster-worker", "Helpers/darkbloom-fan-helper",
            "MacOS/darkbloom", "MacOS/darkbloom-enclave"]

    def write_app(self, root, names, record=GOOD_RECORD):
        """A fake app whose executables print RECORD when asked for their
        startup hardening, and leave a mark in RAN when anything runs them."""
        app = root / "Fake.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        for name in names:
            self.write_executable(app, name, record)
        (app / "Contents/MacOS/mlx.metallib").write_bytes(b"MTLB metal kernels")
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "darkbloom"}))
        return app

    def write_executable(self, app, name, record):
        path = app / "Contents" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('#!/bin/sh\necho "$0" >> "$RAN"\n[ "$*" = --report-startup-hardening ] || exit 3\n'
                        "printf '%s\\n' '" + record + "'\n")
        path.chmod(0o755)

    def run_check(self, root, *arguments):
        environment = {**os.environ, "RAN": str(root / "ran.txt")}
        return subprocess.run(["bash", str(self.SCRIPT), *map(str, arguments)], capture_output=True, text=True,
                              env=environment)

    def checked(self, root, names):
        """A record of NAMES, as bundle-entitlements --record writes it."""
        path = root / "checked.txt"
        path.write_text("".join("Contents/" + name + "\n" for name in sorted(names)))
        return path

    def test_the_unsigned_loop_runs_each_shipped_executable(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = self.write_app(root, self.FIVE)
            for arguments in ([app], [app, self.checked(root, self.FIVE)]):
                with self.subTest(arguments=len(arguments)):
                    result = self.run_check(root, *arguments)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual([line.split(": ")[0] for line in result.stdout.splitlines()],
                                     ["Contents/" + name for name in self.FIVE])
            self.write_executable(app, "Helpers/darkbloom-cluster-plan",
                                  GOOD_RECORD.replace('"platform_restrictions":true', '"platform_restrictions":false'))
            result = self.run_check(root, app)
            self.assertEqual(result.returncode, 1)
            self.assertIn("::error::Contents/Helpers/darkbloom-cluster-plan does not run", result.stderr)

    def test_a_sixth_executable_is_read_back(self):
        # Not one of the five, and not where they are: each is still run and checked.
        added = ["Helpers/darkbloom-sixth", "Resources/extra.bundle/tool"]
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = self.write_app(root, self.FIVE + added)
            result = self.run_check(root, app, self.checked(root, self.FIVE + added))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual([line.split(": ")[0] for line in result.stdout.splitlines()],
                             ["Contents/" + name for name in sorted(self.FIVE + added)])
            self.write_executable(app, "Resources/extra.bundle/tool",
                                  GOOD_RECORD.replace('"platform_restrictions":true', '"platform_restrictions":false'))
            result = self.run_check(root, app)
            self.assertEqual(result.returncode, 1)
            self.assertIn("::error::Contents/Resources/extra.bundle/tool does not run under Apple's platform "
                          "restrictions", result.stderr)

    def test_executables_unlike_the_static_checks_record_are_refused_before_any_runs(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = self.write_app(root, self.FIVE + ["Helpers/darkbloom-sixth"])
            cases = {"one the static check did not check": (
                         self.FIVE, "Contents/Helpers/darkbloom-sixth is in the app but bundle-entitlements did not check it"),
                     "one the static check checked that is gone": (
                         self.FIVE + ["Helpers/darkbloom-sixth", "Helpers/darkbloom-seventh"],
                         "Contents/Helpers/darkbloom-seventh was checked by bundle-entitlements but is not in the app")}
            for label, (recorded, expected) in cases.items():
                for signed in ([], ["--signed"]):
                    with self.subTest(case=label, signed=bool(signed)):
                        result = self.run_check(root, *signed, app, self.checked(root, recorded))
                        self.assertEqual(result.returncode, 1)
                        self.assertIn(expected, result.stderr)
                        self.assertIn("::error::", result.stderr)
                        self.assertEqual(result.stdout, "")
                        self.assertFalse((root / "ran.txt").exists())

    def test_an_app_without_executables_is_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = self.write_app(root, [])
            (app / "Contents/Resources").mkdir()
            (app / "Contents/Resources/notes.txt").write_text("text")
            for arguments in ([app], [app, self.checked(root, [])], ["--signed", app, self.checked(root, [])]):
                with self.subTest(arguments=[str(argument) for argument in arguments]):
                    result = self.run_check(root, *arguments)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn("has no executable to read back", result.stderr)
                    self.assertEqual(result.stdout, "")

    def test_usage(self):
        # --signed needs the static check's record; no form takes the old fixed names.
        for arguments in ([], ["--signed"], ["--signed", "A.app"], ["A.app", "checked.txt", "extra"],
                          ["A.app", "cli", "enclave", "fan"], ["--signed", "A.app", "cli", "enclave", "fan"],
                          ["--check-record"], ["--check-record", "--signed", "X"]):
            with self.subTest(arguments=arguments):
                self.assertEqual(subprocess.run(["bash", str(self.SCRIPT)] + arguments, capture_output=True).returncode, 2)


if __name__ == "__main__":
    unittest.main()
