#!/usr/bin/env python3
import importlib.util
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import provider_release_identity  # noqa: E402

SPEC = importlib.util.spec_from_file_location("prepare", Path(__file__).with_name("prepare-app-attest-entitlements.py"))
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


VERSION = "0.10.22"
SHARED = "SLDQ2GJ6TL.io.darkbloom.provider"
EPOCH_GROUP = SHARED + ".keys.e2"


def base_entitlements(**extra):
    return {"com.apple.developer.aps-environment": "production", "keychain-access-groups": [SHARED], **extra}


class KeychainGroupTests(unittest.TestCase):
    def test_the_cli_lists_its_current_epoch_before_the_shared_group(self):
        result, _ = MODULE.prepare(base_entitlements(), {"Entitlements": {}}, VERSION)
        self.assertEqual(result["keychain-access-groups"], [EPOCH_GROUP, SHARED])

    def test_the_group_names_the_environment_and_the_epoch(self):
        # The same spelling as KeychainAccessGroup.keyGroup(environment:epoch:) (KeychainAccessGroupTests).
        for version, group in [("0.10.22", SHARED + ".keys.e2"), ("0.10.22-dev.7", SHARED + ".dev.keys.e2"),
                               ("0.10.22-dev.branch.7", SHARED + ".dev.keys.e2"),
                               ("0.10.22-staging.7", SHARED + ".staging.keys.e2"),
                               ("0.10.22-pentest.7", SHARED + ".pentest.keys.e2"), ("1.0.0", SHARED + ".keys.e2")]:
            with self.subTest(version=version):
                self.assertEqual(MODULE.keychain_groups(base_entitlements(), version), [group, SHARED])
        # The environment is the one the release build compiles for the version.
        for version in ["0.10.22", "0.10.22-dev.7", "0.10.22-staging.7", "0.10.22-pentest.7"]:
            self.assertEqual(MODULE.build_environment(version), provider_release_identity.environment(version))
        # From epoch 3 on, the previous epoch's group follows, only to delete the keys there.
        self.assertEqual(MODULE.keychain_groups(base_entitlements(), "0.10.22-dev.7", epoch=3),
                         [SHARED + ".dev.keys.e3", SHARED, SHARED + ".dev.keys.e2"])

    def test_the_epoch_is_read_from_the_swift_source(self):
        self.assertEqual(MODULE.key_epoch(), 2)
        for text in ["", "    public static let keyEpoch = 1\n", "    public static let keyEpoch = 2\n" * 2,
                     "    public static let keyEpoch = two\n", "public static let keyEpoch = 2\n"]:
            with self.subTest(text=text), tempfile.TemporaryDirectory() as directory:
                source = Path(directory) / "KeychainAccessGroup.swift"
                source.write_text(text)
                with self.assertRaises(ValueError):
                    MODULE.key_epoch(source)

    def test_a_version_no_build_has_is_refused(self):
        for version in ["", "0.10", "v0.10.22", "0.10.22+build", "0.10.22 ", "0.10.22/x", "0.10.22*", "01.2.3", None]:
            with self.subTest(version=version), self.assertRaises(ValueError):
                MODULE.prepare(base_entitlements(), {"Entitlements": {}}, version)

    def test_the_base_lists_exactly_the_shared_group(self):
        for groups in [None, [], ["TEAM.app"], [SHARED, "SLDQ2GJ6TL.*"], [EPOCH_GROUP, SHARED]]:
            with self.subTest(groups=groups), self.assertRaises(ValueError):
                base = base_entitlements()
                if groups is None:
                    base.pop("keychain-access-groups")
                else:
                    base["keychain-access-groups"] = groups
                MODULE.prepare(base, {"Entitlements": {}}, VERSION)

    def test_the_repository_base_is_accepted(self):
        with (Path(__file__).resolve().parent.parent / "provider-swift" / "entitlements.plist").open("rb") as source:
            base = plistlib.load(source)
        result, _ = MODULE.prepare(base, {"Entitlements": {}}, VERSION)
        self.assertEqual(result["keychain-access-groups"], [EPOCH_GROUP, SHARED])

    def test_verify_compares_the_keychain_groups(self):
        self.assertIn("keychain-access-groups", MODULE.VERIFIED)

    def test_key_group_prints_the_versions_group(self):
        script = Path(__file__).with_name("prepare-app-attest-entitlements.py")
        for version, group in [("0.10.22", EPOCH_GROUP), ("0.10.22-staging.3", SHARED + ".staging.keys.e2")]:
            with self.subTest(version=version):
                printed = subprocess.run([sys.executable, str(script), "--key-group", "--version", version],
                                         capture_output=True, text=True, check=True).stdout
                self.assertEqual(printed, group + "\n")
        refused = subprocess.run([sys.executable, str(script), "--version", VERSION], capture_output=True, text=True)
        self.assertNotEqual(refused.returncode, 0)


class AppAttestSigningTests(unittest.TestCase):
    def test_legacy_profile_preserves_apns_and_keychain(self):
        base = base_entitlements()
        result, configured = MODULE.prepare(base, {"Entitlements": {}}, VERSION)
        self.assertFalse(configured)
        self.assertEqual(result, dict(base, **{"keychain-access-groups": [EPOCH_GROUP, SHARED]}))

    def test_only_profile_authorized_grants_are_added(self):
        base = base_entitlements()
        for grant in ["production", "*", ["development", "production"]]:
            result, configured = MODULE.prepare(base, {"Entitlements": {MODULE.ENVIRONMENT: grant, MODULE.OPT_IN: "CDhash"}}, VERSION)
            self.assertTrue(configured)
            self.assertEqual(result[MODULE.ENVIRONMENT], "production")
            self.assertEqual(result[MODULE.OPT_IN], "CDhash")
            self.assertEqual(result["com.apple.developer.aps-environment"], "production")
        for grant in [None, "development", True, {}, ["development"]]:
            result, configured = MODULE.prepare(base, {"Entitlements": {MODULE.ENVIRONMENT: grant}}, VERSION)
            self.assertFalse(configured)
            self.assertNotIn(MODULE.ENVIRONMENT, result)

    def test_does_not_copy_unrelated_private_entitlement(self):
        result, _ = MODULE.prepare(base_entitlements(), {"Entitlements": {
            MODULE.ENVIRONMENT: "production", "com.apple.devicecheck.daemon-client": True}}, VERSION)
        self.assertNotIn("com.apple.devicecheck.daemon-client", result)

    def test_removing_apns_is_an_error(self):
        with self.assertRaises(ValueError):
            MODULE.prepare({"keychain-access-groups": [SHARED]}, {"Entitlements": {MODULE.ENVIRONMENT: "production"}}, VERSION)

    def test_macos_opt_in_array_does_not_require_environment_grant(self):
        # Shape observed in the regenerated Developer ID profile. No profile
        # certificate, UUID, or user-specific data is needed in this fixture.
        base = base_entitlements()
        profile = {"Entitlements": {MODULE.OPT_IN: ["CDhash"]}}
        result, configured = MODULE.prepare(base, profile, VERSION)
        self.assertTrue(configured)
        self.assertEqual(result[MODULE.OPT_IN], ["CDhash"])
        self.assertNotIn(MODULE.ENVIRONMENT, result)
        self.assertEqual(result["com.apple.developer.aps-environment"], "production")
        # Re-running preparation must not mutate the profile's grant array.
        result[MODULE.OPT_IN].append("changed")
        self.assertEqual(profile["Entitlements"][MODULE.OPT_IN], ["CDhash"])

    def test_opt_in_string_and_array_preserve_their_types(self):
        for grant in ["CDhash", ["CDhash", "future-mode"]]:
            with self.subTest(grant=grant):
                result, configured = MODULE.prepare(
                    base_entitlements(), {"Entitlements": {MODULE.OPT_IN: grant}}, VERSION)
                self.assertTrue(configured)
                self.assertEqual(result[MODULE.OPT_IN], "CDhash" if isinstance(grant, str) else ["CDhash"])

    def test_unrecognized_opt_in_is_not_configured(self):
        for grant in [None, True, "*", [], ["future-mode"], ["CDhash", True], {"CDhash": True}]:
            with self.subTest(grant=grant):
                result, configured = MODULE.prepare(
                    base_entitlements(), {"Entitlements": {MODULE.OPT_IN: grant}}, VERSION)
                self.assertFalse(configured)
                self.assertNotIn(MODULE.OPT_IN, result)


class MeasurementEntitlementTests(unittest.TestCase):
    def test_prepare_and_verify_all_measurement_combinations(self):
        script = Path(__file__).with_name("prepare-app-attest-entitlements.py")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            base, profile, output = (root / name for name in ("base.plist", "profile.plist", "prepared.plist"))
            base.write_bytes(plistlib.dumps(base_entitlements(**{
                MODULE.HARDENED_PROCESS: True, MODULE.NO_GUARD_OBJECTS: True,
            })))
            profile.write_bytes(plistlib.dumps({}))
            command = [sys.executable, str(script), "--version", VERSION, "--base", str(base),
                       "--profile", str(profile), "--output", str(output)]
            for strict in (False, True):
                for soft in (False, True):
                    with self.subTest(strict=strict, soft=soft):
                        flags = (["--strict-guard-objects"] if strict else []) + (
                            ["--checked-allocations-soft-mode"] if soft else [])
                        subprocess.run(command + flags, capture_output=True, check=True)
                        prepared = plistlib.loads(output.read_bytes())
                        self.assertEqual(prepared.get(MODULE.NO_GUARD_OBJECTS), None if strict else True)
                        self.assertEqual(prepared.get(MODULE.CHECKED_ALLOCATIONS_SOFT_MODE), True if soft else None)
                        signed = root / "signed.plist"
                        signed.write_bytes(plistlib.dumps(prepared))
                        verify = command + flags + ["--verify", str(signed)]
                        subprocess.run(verify, capture_output=True, check=True)
                        for key in (MODULE.NO_GUARD_OBJECTS, MODULE.CHECKED_ALLOCATIONS_SOFT_MODE):
                            signed.write_bytes(plistlib.dumps({**prepared, key: False}))
                            result = subprocess.run(verify, capture_output=True, text=True)
                            self.assertNotEqual(result.returncode, 0)
                            self.assertIn("Signed entitlement differs from prepared grant: " + key, result.stderr)
                            if key not in prepared:
                                signed.write_bytes(plistlib.dumps({**prepared, key: None}, fmt=plistlib.FMT_BINARY))
                                result = subprocess.run(verify, capture_output=True, text=True)
                                self.assertNotEqual(result.returncode, 0)
                                self.assertIn("Signed entitlement differs from prepared grant: " + key, result.stderr)

    def test_measurement_requires_hardened_process_and_explicit_soft_mode(self):
        for flags in ({"strict_guard_objects": True}, {"checked_allocations_soft_mode": True},
                      {"strict_guard_objects": True, "checked_allocations_soft_mode": True}):
            for base in (base_entitlements(), base_entitlements(**{MODULE.HARDENED_PROCESS: 1})):
                with self.subTest(flags=flags, base=base), self.assertRaisesRegex(ValueError, MODULE.HARDENED_PROCESS):
                    MODULE.prepare(base, {}, VERSION, **flags)
        for value in (True, False, "true"):
            base = base_entitlements(**{MODULE.HARDENED_PROCESS: True, MODULE.CHECKED_ALLOCATIONS_SOFT_MODE: value})
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "without opting in"):
                MODULE.prepare(base, {}, VERSION)


if __name__ == "__main__":
    unittest.main()
