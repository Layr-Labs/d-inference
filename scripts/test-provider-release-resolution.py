#!/usr/bin/env python3
"""Exercise release routing before the workflow can access signing credentials."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


def branch_push(branch):
    return {"GITHUB_EVENT_NAME": "push", "GITHUB_REF_TYPE": "branch",
            "GITHUB_REF": "refs/heads/" + branch, "GITHUB_REF_NAME": branch}


class ReleaseResolutionTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "scripts").mkdir()
        for name in ("resolve-provider-release.sh", "check-release-version.sh"):
            shutil.copy2(Path(__file__).parent / name, self.root / "scripts" / name)
        for name, content in (
            ("provider-swift/Sources/ProviderCore/ProviderCore.swift", 'public static let version = "0.9.0"'),
        ):
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content + "\n")

    def resolve(self, **overrides):
        output = self.root / "outputs"
        output.write_text("")
        env = {"PATH": os.environ["PATH"], "GITHUB_OUTPUT": str(output),
               "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF_TYPE": "branch",
               "GITHUB_REF_NAME": "candidate", "GITHUB_RUN_NUMBER": "42", "RELEASE_ENVIRONMENT": "dev"}
        env.update(overrides)
        result = subprocess.run(["bash", "scripts/resolve-provider-release.sh"], cwd=self.root,
                                env=env, capture_output=True, text=True, timeout=10)
        values = dict(line.split("=", 1) for line in output.read_text().splitlines())
        return result, values

    def test_dev_resolves_only_as_an_unpublished_validation_build(self):
        # Master publishes no dev release: DevNet's dev releases come from dev
        # pushes. A dispatched dev lane resolves only as a signed validation
        # build; a dev publication without a dev push fails closed.
        result, values = self.resolve(RELEASE_VALIDATION_ONLY="true")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(values, {"environment": "dev", "version": "0.9.0-dev.42", "publish": "false"})
        for validation in ("", "false"):
            with self.subTest(validation=validation):
                result, values = self.resolve(RELEASE_VALIDATION_ONLY=validation)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("A dev release requires a push to the dev branch", result.stderr)
                self.assertEqual(values, {})

    def test_pentest_resolves_only_from_a_master_dispatch(self):
        # The pen-test lane signs reviewed master source only: a dispatch on
        # master gives X.Y.Z-pentest.<run number>; every other trigger, a
        # version override and a validation build fail closed with no outputs.
        master = {"GITHUB_REF": "refs/heads/master", "GITHUB_REF_NAME": "master", "RELEASE_ENVIRONMENT": "pentest"}
        result, values = self.resolve(**master)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(values, {"environment": "pentest", "version": "0.9.0-pentest.42", "publish": "true"})
        refused = {
            "master push": dict(branch_push("master"), RELEASE_ENVIRONMENT="pentest"),
            "dev push": dict(branch_push("dev"), RELEASE_ENVIRONMENT="pentest"),
            "dev dispatch": dict(master, GITHUB_REF="refs/heads/dev", GITHUB_REF_NAME="dev"),
            "other branch dispatch": dict(master, GITHUB_REF="refs/heads/candidate", GITHUB_REF_NAME="candidate"),
            "tag": dict(master, GITHUB_EVENT_NAME="push", GITHUB_REF_TYPE="tag", GITHUB_REF="refs/tags/v0.9.0",
                        GITHUB_REF_NAME="v0.9.0"),
            "pentest tag": {"GITHUB_EVENT_NAME": "push", "GITHUB_REF_TYPE": "tag", "GITHUB_REF": "refs/tags/v0.9.0-pentest.1",
                            "GITHUB_REF_NAME": "v0.9.0-pentest.1", "RELEASE_ENVIRONMENT": "prod"},
            "version override": dict(master, RELEASE_VERSION_OVERRIDE="0.9.0"),
            "validation build": dict(master, RELEASE_VALIDATION_ONLY="true"),
            "no run number": dict(master, GITHUB_RUN_NUMBER=""),
        }
        for label, overrides in refused.items():
            with self.subTest(trigger=label):
                result, values = self.resolve(**overrides)
                self.assertNotEqual(result.returncode, 0, label)
                self.assertEqual(values, {})

    def test_master_push_publishes_staging_only(self):
        # A master push publishes staging only; the caller routes the lane and
        # passes RELEASE_ENVIRONMENT. The push itself carries no dispatch inputs,
        # so validation and version overrides are ignored.
        push = branch_push("master")
        for extra in ({}, {"RELEASE_VALIDATION_ONLY": "true"}, {"RELEASE_VERSION_OVERRIDE": "0.9.1"}):
            with self.subTest(extra=extra):
                result, values = self.resolve(**push, RELEASE_ENVIRONMENT="staging", **extra)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(values, {"environment": "staging", "version": "0.9.0-staging.42", "publish": "true"})
        # A push with no routed environment, or a push routed to dev or prod,
        # fails closed with no authorization outputs, also when it asks for a
        # validation build: a push never publishes dev and never reaches the
        # production signing identity.
        for environment in ("", "dev", "prod"):
            for extra in ({}, {"RELEASE_VALIDATION_ONLY": "true"}):
                with self.subTest(environment=environment, extra=extra):
                    result, values = self.resolve(**push, RELEASE_ENVIRONMENT=environment, **extra)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("Master pushes publish staging only", result.stderr)
                    self.assertEqual(values, {})

    def test_dev_push_publishes_a_dev_branch_build_only(self):
        # A dev push publishes dev only, stamped -dev.branch.N apart from the
        # -dev.N validation builds. The push carries no dispatch inputs, so
        # validation and version overrides are ignored.
        push = branch_push("dev")
        for extra in ({}, {"RELEASE_VALIDATION_ONLY": "true"}, {"RELEASE_VERSION_OVERRIDE": "0.9.1"}):
            with self.subTest(extra=extra):
                result, values = self.resolve(**push, RELEASE_ENVIRONMENT="dev", **extra)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(values, {"environment": "dev", "version": "0.9.0-dev.branch.42", "publish": "true"})
        # Prod or staging from a dev push, or no environment, fails closed.
        for environment in ("", "prod", "staging"):
            with self.subTest(environment=environment):
                result, values = self.resolve(**push, RELEASE_ENVIRONMENT=environment)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Dev branch pushes publish dev only", result.stderr)
                self.assertEqual(values, {})
        # Dev from any other branch fails closed.
        for ref in ("refs/heads/candidate", "refs/heads/devx", "refs/heads/dev/x", ""):
            with self.subTest(ref=ref):
                result, values = self.resolve(**dict(push, GITHUB_REF=ref), RELEASE_ENVIRONMENT="dev")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Branch pushes publish releases only from master or dev", result.stderr)
                self.assertEqual(values, {})
        # A dev push still needs a valid run number.
        result, values = self.resolve(**push, RELEASE_ENVIRONMENT="dev", GITHUB_RUN_NUMBER="0")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(values, {})
        # A workflow_dispatch on refs/heads/dev also publishes a dev-branch build
        # only, ignoring validation/version overrides and refusing non-dev envs.
        dev_dispatch = {"GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF_TYPE": "branch",
                        "GITHUB_REF": "refs/heads/dev", "GITHUB_REF_NAME": "dev"}
        for extra in ({}, {"RELEASE_VALIDATION_ONLY": "true"}, {"RELEASE_VERSION_OVERRIDE": "0.9.1"}):
            with self.subTest(dev_dispatch_extra=extra):
                result, values = self.resolve(**dev_dispatch, RELEASE_ENVIRONMENT="dev", **extra)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(values, {"environment": "dev", "version": "0.9.0-dev.branch.42", "publish": "true"})
        for environment in ("", "prod", "staging"):
            with self.subTest(dev_dispatch_env=environment):
                result, values = self.resolve(**dev_dispatch, RELEASE_ENVIRONMENT=environment)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Dev branch releases publish dev only", result.stderr)
                self.assertEqual(values, {})

    def test_prerelease_versions_carry_the_run_number_and_production_does_not(self):
        summary = self.root / "summary"
        result, values = self.resolve(**branch_push("master"), GITHUB_RUN_NUMBER="1077",
                                      RELEASE_ENVIRONMENT="staging", GITHUB_STEP_SUMMARY=str(summary))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(values["version"], "0.9.0-staging.1077")
        self.assertEqual(summary.read_text(), "### staging provider release 0.9.0-staging.1077\n")
        summary.unlink()
        # A dev push (the d-inference dev caller) stamps -dev.branch.<run number>.
        result, values = self.resolve(**branch_push("dev"), GITHUB_RUN_NUMBER="1077",
                                      RELEASE_ENVIRONMENT="dev", GITHUB_STEP_SUMMARY=str(summary))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(values, {"environment": "dev", "version": "0.9.0-dev.branch.1077", "publish": "true"})
        self.assertEqual(summary.read_text(), "### dev provider release 0.9.0-dev.branch.1077\n")
        summary.unlink()
        result, values = self.resolve(RELEASE_VALIDATION_ONLY="true", GITHUB_STEP_SUMMARY=str(summary))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(summary.read_text(),
                         "### dev provider validation build 0.9.0-dev.42 (not published)\n")
        result, values = self.resolve(GITHUB_EVENT_NAME="push", GITHUB_REF_TYPE="tag",
                                      GITHUB_REF_NAME="v0.9.0", RELEASE_ENVIRONMENT="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(values["version"], "0.9.0")

    def test_production_tag_keeps_source_version(self):
        result, values = self.resolve(GITHUB_EVENT_NAME="push", GITHUB_REF_TYPE="tag",
                                       GITHUB_REF_NAME="v0.9.0", RELEASE_ENVIRONMENT="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(values, {"environment": "prod", "version": "0.9.0", "publish": "true"})

    def test_retired_swift_tag_alias_is_rejected(self):
        # `v*.*.*` still matches these tags, so resolution must refuse them.
        for tag in ("v0.9.0-swift", "v0.9.0-swift.1"):
            with self.subTest(tag=tag):
                result, values = self.resolve(GITHUB_EVENT_NAME="push", GITHUB_REF_TYPE="tag",
                                               GITHUB_REF_NAME=tag, RELEASE_ENVIRONMENT="")
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(values, {})

    def test_invalid_routes_emit_no_authorization_outputs(self):
        # Dev cases ask for a validation build so that each one reaches the
        # check it names, past the refusal of a dev publication.
        validation = {"RELEASE_VALIDATION_ONLY": "true"}
        cases = [
            {"RELEASE_ENVIRONMENT": "prod"},
            {"RELEASE_ENVIRONMENT": "prod", "RELEASE_VALIDATION_ONLY": "true", "GITHUB_REF_TYPE": "tag"},
            {"RELEASE_VALIDATION_ONLY": "true", "GITHUB_EVENT_NAME": "push"},
            {**validation, "GITHUB_REF_TYPE": "tag", "GITHUB_REF_NAME": "v0.9.0-dev.1"},
            {"RELEASE_ENVIRONMENT": "staging", "GITHUB_REF_TYPE": "tag", "GITHUB_REF_NAME": "v0.9.0-staging.1"},
            {**validation, "RELEASE_VERSION_OVERRIDE": "0.9.1"},
            {"RELEASE_ENVIRONMENT": "dev\npublish=true"},
            {"RELEASE_VALIDATION_ONLY": "1"},
            {**validation, "RELEASE_VERSION_OVERRIDE": "$(touch unexpected-command)"},
            {**validation, "RELEASE_VERSION_OVERRIDE": "0.9.0-dev.1"},
            {**validation, "GITHUB_RUN_NUMBER": ""},
            {**validation, "GITHUB_RUN_NUMBER": "0"},
            {**validation, "GITHUB_RUN_NUMBER": "1\npublish=false"},
            {},
            {"GITHUB_EVENT_NAME": "push", "GITHUB_REF_TYPE": "branch", "GITHUB_REF": "refs/heads/candidate"},
            {"GITHUB_EVENT_NAME": "push", "GITHUB_REF_TYPE": "branch", "GITHUB_REF": ""},
        ]
        for case in cases:
            with self.subTest(case=case):
                result, values = self.resolve(**case)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(values, {})
        self.assertFalse((self.root / "unexpected-command").exists())

    def test_missing_malformed_or_ambiguous_provider_version_fails_before_outputs(self):
        source = self.root / "provider-swift/Sources/ProviderCore/ProviderCore.swift"
        for content in (None, "", 'public static let version = "invalid"',
                        'public static let version = "0.9.0"\npublic static let version = "0.9.0"'):
            with self.subTest(content=content):
                if content is None:
                    source.unlink()
                else:
                    source.write_text(content)
                result, values = self.resolve(RELEASE_VALIDATION_ONLY="true")
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(values, {})

    def test_retained_coordinator_version_does_not_control_provider_release(self):
        source = self.root / "coordinator/api/server.go"
        source.parent.mkdir(parents=True)
        source.write_text('var LatestProviderVersion = "0.9.1"\n')
        result, values = self.resolve(RELEASE_VALIDATION_ONLY="true")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(values["version"], "0.9.0-dev.42")
        self.assertEqual(values["publish"], "false")
        shutil.rmtree(self.root / "coordinator")
        result, values = self.resolve(GITHUB_EVENT_NAME="push", GITHUB_REF_TYPE="tag",
                                      GITHUB_REF_NAME="v0.9.0", RELEASE_ENVIRONMENT="prod")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(values["version"], "0.9.0")
        self.assertEqual(values["publish"], "true")

    def test_source_tag_and_binary_versions_must_match(self):
        cases = [
            ([], True),
            (["v0.9.0"], True),
            (["0.9.0", "darkbloom 0.9.0"], True),
            (["0.9.0", "0.9.0"], True),
            (["v0.9.1"], False),
            (["0.9.0", "darkbloom 0.9.1"], False),
            (["0.9.0", "unexpected 0.9.0"], False),
            (["0.9.0-dev.7"], True),
            (["0.9.0-dev.7", "darkbloom 0.9.0-dev.7"], True),
            (["0.9.0-dev.7", "darkbloom 0.9.0"], False),
            (["0.9.0", "darkbloom 0.9.0-dev.7"], False),
            (["0.9.0-dev.0"], False),
            (["0.9.0-dev.07"], False),
            (["0.9.0-dev."], False),
            (["0.9.1-dev.7"], False),
            (["0.9.0-rc.1"], False),
            (["0.9.0-dev.7-dev.8"], False),
            (["0X9X0-dev.7"], False),
        ]
        for arguments, succeeds in cases:
            with self.subTest(arguments=arguments):
                result = subprocess.run(["bash", "scripts/check-release-version.sh", *arguments],
                                        cwd=self.root, capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode == 0, succeeds, result.stderr)



if __name__ == "__main__":
    unittest.main()
