#!/usr/bin/env python3
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
AUDIT_SCRIPT = ROOT / "scripts/provider-release-determinism-audit.py"
SPEC = importlib.util.spec_from_file_location("pipeline_audit", AUDIT_SCRIPT)
AUDIT = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(AUDIT)

BASELINE_FINDINGS = {
    "archive.canonical-metadata",
    "archive.copyfile-disable",
    "notarization.credential-argv",
    "notarization.desktop-result-retained",
    "notarization.provenance-binding",
    "receipt.submodule-pins",
    "signing.desktop-certificate-pin",
}
PIN_CLAUSE = 'certificate leaf = H"95b67556e04653f56ba5411d20d33dd263ef6e2a"'


def copy_audited(destination):
    root = Path(destination)
    for relative in AUDIT.AUDITED_FILES:
        source = ROOT / relative
        target = root / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, target)
    return root


def edit_file(root, relative, old, new, count=1):
    path = Path(root) / relative
    text = path.read_text(encoding="utf-8")
    if old not in text:
        raise AssertionError(f"missing fixture text in {relative}: {old!r}")
    path.write_text(text.replace(old, new) if count is None else text.replace(old, new, count),
                    encoding="utf-8")


def has_time_key(value):
    if isinstance(value, dict):
        for key, child in value.items():
            if any(word in key.lower() for word in ("time", "date", "created", "generated")):
                return True
            if has_time_key(child):
                return True
    elif isinstance(value, list):
        return any(has_time_key(child) for child in value)
    return False


def by_id(receipt):
    return {item["id"]: item for item in receipt["checks"]}


class ReleasePipelineAuditTests(unittest.TestCase):
    maxDiff = 3000

    def test_baseline_receipt_is_strictly_deterministic_and_integrity_checked(self):
        first = AUDIT.build_receipt(ROOT)
        second = AUDIT.build_receipt(ROOT)
        self.assertEqual(AUDIT.pretty_receipt(first), AUDIT.pretty_receipt(second))
        self.assertEqual(first["receipt_sha256"], second["receipt_sha256"])
        self.assertEqual(first["schema"], 1)
        self.assertEqual(first["scope"], AUDIT.SCOPE)
        self.assertEqual(first["summary"], {
            "checks": 27, "pass": 20, "findings": 7, "fail": 0,
            "findings_by_severity": {"P1": 0, "P2": 3, "P3": 4},
        })
        self.assertEqual([item["id"] for item in first["checks"]],
                         sorted(item["id"] for item in first["checks"]))
        self.assertEqual({item["id"] for item in first["checks"] if item["status"] == "finding"},
                         BASELINE_FINDINGS)
        self.assertEqual([item["path"] for item in first["inputs"]],
                         sorted(item["path"] for item in first["inputs"]))
        for record in first["inputs"]:
            self.assertTrue(record["present"])
            self.assertEqual(record["sha256"], AUDIT.sha256_text((ROOT / record["path"]).read_text(encoding="utf-8")))
        value = dict(first)
        digest = value.pop("receipt_sha256")
        self.assertEqual(digest, AUDIT.sha256_text(AUDIT.canonical_json(value)))
        pretty = AUDIT.pretty_receipt(first)
        self.assertNotIn(str(ROOT), pretty)
        self.assertNotIn(str(Path.home()), pretty)
        self.assertFalse(has_time_key(first))
        with tempfile.TemporaryDirectory() as temporary:
            copy = copy_audited(temporary)
            copied = AUDIT.build_receipt(copy)
            self.assertEqual(copied["receipt_sha256"], first["receipt_sha256"])
            self.assertNotIn(str(copy), AUDIT.pretty_receipt(copied))
            receipt = Path(temporary) / "receipt.json"
            receipt.write_text(AUDIT.pretty_receipt(copied), encoding="utf-8")
            AUDIT.verify_receipt(receipt)
            receipt.write_text(AUDIT.pretty_receipt(copied).replace("pass", "pasz", 1), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "does not match"):
                AUDIT.verify_receipt(receipt)

    def test_cli_exit_codes_receipt_verification_and_format(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(Path(temporary) / "tree")
            receipt = Path(temporary) / "receipt.json"
            run = subprocess.run([sys.executable, str(AUDIT_SCRIPT), "--root", str(root),
                                  "--format", "json", "--receipt", str(receipt)],
                                 capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stderr)
            value = json.loads(run.stdout)
            self.assertEqual(value, json.loads(receipt.read_text(encoding="utf-8")))
            self.assertEqual(value["summary"]["fail"], 0)
            self.assertIn("receipt_sha256", value)
            checked = subprocess.run([sys.executable, str(AUDIT_SCRIPT), "--check-receipt", str(receipt)],
                                     capture_output=True, text=True)
            self.assertEqual(checked.returncode, 0, checked.stderr)
            self.assertIn("receipt digest verified", checked.stdout)

            strict = subprocess.run([sys.executable, str(AUDIT_SCRIPT), "--root", str(root), "--strict"],
                                    capture_output=True, text=True)
            self.assertEqual(strict.returncode, 1)
            self.assertIn("FINDING", strict.stdout)
            tampered = Path(temporary) / "tampered.json"
            tampered.write_text(receipt.read_text(encoding="utf-8").replace('"pass"', '"fail"', 1),
                                encoding="utf-8")
            bad = subprocess.run([sys.executable, str(AUDIT_SCRIPT), "--check-receipt", str(tampered)],
                                 capture_output=True, text=True)
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("does not match", bad.stderr)

            (root / "scripts/notarize-artifact.sh").unlink()
            missing = subprocess.run([sys.executable, str(AUDIT_SCRIPT), "--root", str(root),
                                      "--format", "json"], capture_output=True, text=True)
            self.assertEqual(missing.returncode, 1)
            missing_receipt = json.loads(missing.stdout)
            self.assertEqual(by_id(missing_receipt)["inputs.required-files"]["status"], "fail")
            self.assertIn("scripts/notarize-artifact.sh",
                          by_id(missing_receipt)["inputs.required-files"]["evidence"])

    def test_action_pinning_and_cold_cache_checks_detect_regressions(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/workflows/release-provider.yml",
                      "actions/checkout@11bd71901bbe5b1630ceea73d27597364c9af683",
                      "actions/checkout@v4")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["build.actions-pinned"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/workflows/release-provider.yml", "  CI_ACTIONS_CACHE: 'off'\n", "")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["build.cold-release-lanes"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/actions/provider-release-build/action.yml",
                      "      if: env.CI_ACTIONS_CACHE != 'off' && steps.metallib-cache.outputs.cache-hit != 'true'",
                      "      if: steps.metallib-cache.outputs.cache-hit != 'true'")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["build.cold-release-lanes"]["status"], "fail")

    def test_clean_source_toolchain_metallib_and_manifest_checks_detect_regressions(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/actions/provider-release-build/action.yml",
                      "        git diff --exit-code HEAD --ignore-submodules=none\n", "")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["build.clean-source-binding"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, "scripts/prepare-provider-release-toolchain.sh",
                      "sdk_versions=(27.2)\n    swift_version=6.4.2", "sdk_versions=(27.1)\n    swift_version=6.4.2")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["build.toolchain-pins"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/workflows/release-desktop.yml", "python-version: '3.12.10'",
                      "python-version: '3.12.9'")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["build.toolchain-pins"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/actions/provider-release-build/action.yml",
                      "-Xlinker -stack_size -Xlinker 0x800000", "-Xlinker -stack_size -Xlinker 0x400000")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["build.fixed-stack"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/actions/provider-release-build/action.yml",
                      "echo \"key=metallib-helper-v3-${MLX_SHA}-", "echo \"key=metallib-helper-v3-${MLX_SHAT}-")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["build.metallib-source-matched"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, "scripts/provider-signing-validation.py",
                      '    if actual != manifest["files"]:\n', '    if False:\n')
            self.assertEqual(by_id(AUDIT.build_receipt(root))["build.unsigned-manifest"]["status"], "fail")

    def test_artifact_identity_check_detects_name_downloads_and_missing_digest(self):
        for relative, old, new in [
            (".github/workflows/release-desktop.yml",
             "python3 scripts/provider-release-publication.py download",
             "gh run download"),
            (".github/workflows/release-provider.yml",
             '--run-id "$GITHUB_RUN_ID" --directory "$RUNNER_TEMP/unsigned-download"',
             '--directory "$RUNNER_TEMP/unsigned-download"'),
            (".github/workflows/provider-signing-validation.yml",
             '--run-id "$GITHUB_RUN_ID" --directory "$RUNNER_TEMP/incoming"',
             '--directory "$RUNNER_TEMP/incoming"'),
            (".github/workflows/provider-signing-validation.yml",
             '--artifact-id "$UNSIGNED_ARTIFACT_ID" --artifact-digest "$UNSIGNED_ARTIFACT_DIGEST" \\',
             '--artifact-id "$UNSIGNED_ARTIFACT_ID" \\'),
        ]:
            with self.subTest(file=relative, change=new[:24]), tempfile.TemporaryDirectory() as temporary:
                root = copy_audited(temporary)
                edit_file(root, relative, old, new)
                self.assertEqual(by_id(AUDIT.build_receipt(root))["build.artifact-identity"]["status"], "fail")

    def test_archive_checks_report_baseline_and_detect_fixed_workflows(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            checks = by_id(AUDIT.build_receipt(root))
            self.assertEqual(checks["archive.copyfile-disable"]["status"], "finding")
            self.assertEqual(checks["archive.copyfile-disable"]["severity"], "P2")
            workflow_lines = (ROOT / ".github/workflows/release-provider.yml").read_text(encoding="utf-8").splitlines()
            expected_evidence = [f".github/workflows/release-provider.yml:{number}"
                                 for number, line in enumerate(workflow_lines, 1)
                                 if AUDIT.re.search(r"\btar\s+czf\b", line)
                                 and "COPYFILE_DISABLE=1" not in line]
            self.assertGreaterEqual(len(expected_evidence), 2)
            for item in expected_evidence:
                self.assertIn(item, checks["archive.copyfile-disable"]["evidence"])
            self.assertEqual(checks["archive.canonical-metadata"]["status"], "finding")
            self.assertEqual(checks["archive.canonical-metadata"]["severity"], "P3")

            for relative in [".github/workflows/release-provider.yml",
                             ".github/workflows/provider-signing-validation.yml",
                             ".github/workflows/release-desktop.yml"]:
                path = Path(root) / relative
                lines = []
                for line in path.read_text(encoding="utf-8").splitlines(keepends=True):
                    if AUDIT.re.search(r"\btar\s+czf\b", line):
                        indent = line[:len(line) - len(line.lstrip())]
                        lines.append(indent + "COPYFILE_DISABLE=1 python3 scripts/provider-release-canonical-archive.py "
                                     "create --directory \"$STAGE\" --output /tmp/bundle.tar.gz\n")
                    else:
                        lines.append(line)
                path.write_text("".join(lines), encoding="utf-8")
            checks = by_id(AUDIT.build_receipt(root))
            self.assertEqual(checks["archive.copyfile-disable"]["status"], "pass")
            self.assertEqual(checks["archive.canonical-metadata"]["status"], "pass")

            other = copy_audited(Path(temporary) / "other")
            (other / "scripts/provider-release-canonical-archive.py").write_text("#!/usr/bin/env python3\n")
            self.assertEqual(by_id(AUDIT.build_receipt(other))["archive.canonical-helper"]["status"], "fail")

    def test_keychain_isolation_check_detects_script_and_order_regressions(self):
        cases = [
            ("scripts/import-signing-certificate.sh", "-T /usr/bin/codesign -f pkcs12 -x", "-T /usr/bin/codesign -f pkcs12"),
            ("scripts/import-signing-certificate.sh", "grep -Eq '^ +[1-9][0-9]* valid identities found'", "grep -Eq '^ +[1-9][0-9]* valid identities'"),
            ("scripts/remove-signing-keychain.sh", "test ! -e \"$keychain\"", "test -e \"$keychain\""),
            (".github/workflows/release-provider.yml", "- name: Remove the signing keychain", "- name: Remove signing key"),
            (".github/workflows/release-provider.yml",
             "run: ./scripts/remove-signing-keychain.sh \"$KEYCHAIN_PATH\" \"$DEVELOPER_ID\"",
             "run: ./scripts/remove-signing-keychain.sh \"$KEYCHAIN_PATH\" \"$DEVELOPER_ID\" && security find-identity --keychain \"$KEYCHAIN_PATH\""),
        ]
        for relative, old, new in cases:
            with self.subTest(file=relative, old=old), tempfile.TemporaryDirectory() as temporary:
                root = copy_audited(temporary)
                edit_file(root, relative, old, new)
                self.assertEqual(by_id(AUDIT.build_receipt(root))["signing.keychain-isolation"]["status"], "fail")

    def test_secret_scoping_check_detects_leaks_and_does_not_echo_values(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/workflows/release-provider.yml",
                      "  build-provider:\n    name: Build optimized SDK 27 provider\n",
                      "  build-provider:\n    name: Build optimized SDK 27 provider\n    env:\n      LEAK: ${{ secrets.APPLE_APP_PASSWORD }}\n")
            checks = by_id(AUDIT.build_receipt(root))
            self.assertEqual(checks["signing.secret-scoping"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/workflows/release-desktop.yml",
                      "          P12_BASE64: ${{ secrets.APPLE_CERTIFICATE_P12 }}\n",
                      "          P12_BASE64: ${{ secrets.APPLE_CERTIFICATE_P12 }}\n          EXTRA: ${{ secrets.APPLE_ID }}\n")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["signing.secret-scoping"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/workflows/release-desktop.yml",
                      "      - name: Sign the app\n        run: |\n",
                      "      - name: Sign the app\n        env:\n          UNLISTED: ${{ secrets.UNLISTED_SECRET }}\n        run: |\n")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["signing.secret-scoping"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/workflows/release-provider.yml",
                      "    name: Build optimized SDK 27 provider\n",
                      "    name: Build optimized SDK 27 provider\n    env:\n      LEAK: ${{ secrets.APPLE_APP_PASSWORD }}-SUPER_SECRET_VALUE_123\n")
            receipt = AUDIT.build_receipt(root)
            pretty = AUDIT.pretty_receipt(receipt)
            self.assertNotIn("SUPER_SECRET_VALUE_123", pretty)
            self.assertNotIn("secret-value", pretty.lower())

    def test_certificate_pin_checks_detect_tampering_and_accept_desktop_fix(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            checks = by_id(AUDIT.build_receipt(root))
            self.assertEqual(checks["signing.certificate-pin"]["status"], "pass")
            self.assertEqual(checks["signing.desktop-certificate-pin"]["status"], "finding")
            self.assertEqual(checks["signing.desktop-certificate-pin"]["severity"], "P2")
            pin_test_lines = (ROOT / "scripts/test-signing-certificate-pins.py").read_text(encoding="utf-8").splitlines()
            pin_evidence = next(f"scripts/test-signing-certificate-pins.py:{number}"
                                for number, line in enumerate(pin_test_lines, 1)
                                if "def test_release_workflows_verify_against_the_list" in line)
            self.assertIn(pin_evidence, checks["signing.desktop-certificate-pin"]["evidence"])

            edit_file(root, ".github/workflows/release-desktop.yml",
                      "  contents: read\n  actions: read # download this run's artifacts by id\n",
                      "  contents: read\n  actions: read # download this run's artifacts by id\n\n"
                      f"env:\n  SIGNING_CERTIFICATE_REQUIREMENT: '{PIN_CLAUSE}'\n")
            edit_file(root, ".github/workflows/release-desktop.yml",
                      "          codesign --verify --deep --strict --verbose=2 \"$APP\"\n",
                      "          codesign --verify --deep --strict --verbose=2 \\\n"
                      "            -R=\"anchor apple generic and identifier \\\"io.darkbloom.provider\\\" and "
                      "certificate leaf[subject.OU] = \\\"$APPLE_TEAM_ID\\\" and $SIGNING_CERTIFICATE_REQUIREMENT\" \\\n"
                      "            \"$APP\"\n")
            checks = by_id(AUDIT.build_receipt(root))
            self.assertEqual(checks["signing.desktop-certificate-pin"]["status"], "pass")
            self.assertEqual(checks["signing.certificate-pin"]["status"], "pass")

        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, "provider-swift/Sources/DarkbloomSigningIdentity/DarkbloomSigningIdentity.swift",
                      "95b67556e04653f56ba5411d20d33dd263ef6e2a", "a" * 40)
            self.assertEqual(by_id(AUDIT.build_receipt(root))["signing.certificate-pin"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/workflows/release-provider.yml",
                      '  SIGNING_CERTIFICATE_REQUIREMENT: \'certificate leaf = H"95b67556e04653f56ba5411d20d33dd263ef6e2a"\'\n', "")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["signing.certificate-pin"]["status"], "fail")

    def test_bundle_desktop_signer_and_source_gate_checks_detect_regressions(self):
        cases = [
            ("scripts/provider-signing-validation.py", "is_arm64_macho", "is_other_macho", None, "signing.bundle-verification"),
            (".github/workflows/release-provider.yml", "coordinator-pin --app \"$APP\"", "drop-pin --app \"$APP\"",
             1, "signing.bundle-verification"),
            ("scripts/sign-desktop-app.py", "refuse_provider_code", "accept_provider_code", None, "signing.desktop-signer"),
            (".github/workflows/release-provider.yml", "provider-release-resume.py verify-source",
             "provider-release-resume.py verify-src", 1, "signing.source-gate"),
        ]
        for relative, old, new, count, identifier in cases:
            with self.subTest(check=identifier, file=relative), tempfile.TemporaryDirectory() as temporary:
                root = copy_audited(temporary)
                edit_file(root, relative, old, new, count)
                self.assertEqual(by_id(AUDIT.build_receipt(root))[identifier]["status"], "fail")

    def test_notarization_checks_detect_regressions_and_accept_receipt_fixes(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/workflows/release-provider.yml",
                      "xcrun stapler validate", "xcrun stapler list", None)
            self.assertEqual(by_id(AUDIT.build_receipt(root))["notarization.accepted-and-stapled"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, "scripts/notarize-artifact.sh", "xcrun notarytool log", "echo skipped")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["notarization.accepted-and-stapled"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, "scripts/provider-release-publication.py",
                      "    provenance = {'source_commit': release_source(env), 'signing_workflow_commit': env['GITHUB_SHA'],\n",
                      "    provenance = {'source_commit': release_source(env), 'signing_workflow_commit': env['GITHUB_SHA'],\n"
                      "                  'notary_submission_id': env.get('NOTARY_SUBMISSION_ID', ''),\n"
                      "                  'submodules': [],\n")
            checks = by_id(AUDIT.build_receipt(root))
            self.assertEqual(checks["notarization.provenance-binding"]["status"], "pass")
            self.assertEqual(checks["receipt.submodule-pins"]["status"], "pass")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/workflows/release-desktop.yml",
                      "            ${{ runner.temp }}/release/SHA256SUMS\n",
                      "            ${{ runner.temp }}/release/SHA256SUMS\n"
                      "            ${{ runner.temp }}/signed/notary-app.json\n"
                      "            ${{ runner.temp }}/notary-dmg.json\n")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["notarization.desktop-result-retained"]["status"], "finding")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, ".github/workflows/release-desktop.yml",
                      "          path: ${{ runner.temp }}/desktop-signed.tar.gz\n",
                      "          path: |\n"
                      "            ${{ runner.temp }}/desktop-signed.tar.gz\n"
                      "            ${{ runner.temp }}/notary-app.json\n")
            edit_file(root, ".github/workflows/release-desktop.yml",
                      "            ${{ runner.temp }}/release/SHA256SUMS\n",
                      "            ${{ runner.temp }}/release/SHA256SUMS\n"
                      "            ${{ runner.temp }}/signed/notary-app.json\n"
                      "            ${{ runner.temp }}/notary-dmg.json\n")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["notarization.desktop-result-retained"]["status"], "pass")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            for relative in ["scripts/notarize-artifact.sh", ".github/workflows/release-provider.yml",
                             ".github/workflows/provider-signing-validation.yml"]:
                path = Path(root) / relative
                path.write_text(path.read_text(encoding="utf-8").replace(
                    '--password "$APPLE_APP_PASSWORD"', '--keychain-profile notary-profile'), encoding="utf-8")
            checks = by_id(AUDIT.build_receipt(root))
            self.assertEqual(checks["notarization.credential-argv"]["status"], "pass")

    def test_receipt_binding_and_validation_receipt_checks_detect_regressions(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, "scripts/provider-signing-validation.py",
                      '"notarization_status": notarization["status"]', '"status": notarization["status"]')
            checks = by_id(AUDIT.build_receipt(root))
            self.assertEqual(checks["notarization.validation-receipt"]["status"], "fail")
            self.assertEqual(checks["receipt.validation-deterministic"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, "scripts/provider-release-publication.py",
                      "        raise ValueError('Signed bundle changed after final verification')\n", "")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["receipt.publication-binding"]["status"], "fail")
        with tempfile.TemporaryDirectory() as temporary:
            root = copy_audited(temporary)
            edit_file(root, "scripts/provider_release_artifact.py",
                      "    if archive.is_symlink() or sha256(archive) != payload['bundle_hash']:\n", "    if False:\n")
            self.assertEqual(by_id(AUDIT.build_receipt(root))["receipt.publication-binding"]["status"], "fail")


if __name__ == "__main__":
    unittest.main()
