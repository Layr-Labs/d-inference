#!/usr/bin/env python3
"""Contract test for the isolated-HOME rollout qualification harness.

Runs scripts/rollout-qualification/run.sh, validates the combined receipt
schema, scenario counts, source provenance hashes and isolation invariants.
No launchd job, installed provider or real HOME path is touched.
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))

REQUIRED_LAUNCHAGENT = {
    "fresh-install-plist-and-launch-sequence",
    "reinstall-while-loaded-reloads-plist",
    "restart-loaded-kickstart-in-place",
    "restart-installed-not-loaded-bootstraps",
    "restart-not-installed-refuses",
    "stop-disables-and-boots-out-keeps-plist",
    "restart-after-drain-refreshes-exit-timeout",
    "uninstall-removes-plist",
    "kickstart-if-loaded-false-when-unloaded",
    "bootstrap-error-and-already-loaded",
    "bootout-missing-service-tolerated",
    "kickstart-missing-falls-back-to-bootstrap",
    "disable-failure-surfaces-in-stop",
    "plist-environment-exact-values-and-parity",
    "plist-inspection-helpers",
    "plist-valid-xml-and-confined-paths",
}
REQUIRED_UPDATE = {
    "commit-update-then-rollback-restores-byte-for-byte",
    "newer-release-installs-normally-after-quarantine",
    "rollback-refuses-without-predecessor-and-when-busy",
    "rollback-refuses-after-completed-rollback",
    "rollback-refuses-install-changed-outside-updater",
    "rollback-refuses-tampered-predecessor",
    "rollback-refuses-changed-since-confirmation",
    "interrupted-rollback-recovers-after-transactionPersisted",
    "interrupted-rollback-recovers-after-liveLayoutExchanged",
    "interrupted-rollback-recovers-after-liveLayoutReplaced",
    "interrupted-rollback-recovers-after-statePersisted",
    "interrupted-rollback-recovers-after-transactionRemoved",
    "interrupted-install-recovers-after-predecessorPromoted",
    "interrupted-install-recovers-after-transactionPersisted",
    "interrupted-install-recovers-after-liveLayoutExchanged",
    "interrupted-install-recovers-after-liveLayoutReplaced",
    "interrupted-install-recovers-after-statePersisted",
    "interrupted-install-recovers-after-transactionRemoved",
}
ALLOWED_VERBS = {"print", "enable", "disable", "bootstrap", "bootout", "kickstart"}


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def fail(message):
    print(f"CONTRACT FAIL: {message}", file=sys.stderr)
    raise AssertionError(message)


def validate(combined, work_dir, root):
    if combined.get("suite") != "rollout-qualification":
        fail("unexpected suite name")
    if combined.get("status") != "PASS":
        fail("qualification status is not PASS")
    if combined.get("failed") != 0:
        fail("combined failed count is not zero")
    isolated_home = combined.get("isolated_home", "")
    if not isolated_home.startswith(work_dir + os.sep):
        fail(f"isolated_home outside work dir: {isolated_home}")
    if combined.get("work_dir") != work_dir:
        fail("work_dir mismatch in receipt")

    la = combined["launchagent"]
    if la["isolated"] is not True:
        fail("launchagent suite not marked isolated")
    if "runnerForTesting" not in la["launchctlOverride"]:
        fail("launchagent suite does not record scripted launchctl override")
    if la["failed"] != 0 or la["passed"] != len(la["scenarios"]):
        fail("launchagent suite has failures")
    names = {s["name"] for s in la["scenarios"]}
    missing = REQUIRED_LAUNCHAGENT - names
    if missing:
        fail(f"missing launchagent scenarios: {sorted(missing)}")
    total_checks = 0
    for scenario in la["scenarios"]:
        if scenario["status"] != "PASS":
            fail(f"launchagent scenario failed: {scenario['name']}")
        if not scenario["checks"]:
            fail(f"launchagent scenario has no checks: {scenario['name']}")
        for check in scenario["checks"]:
            if not check["ok"]:
                fail(f"failed check in {scenario['name']}: {check['name']}")
        total_checks += len(scenario["checks"])
        home = scenario["observed"].get("isolatedHome", "")
        if not home.startswith(work_dir + os.sep):
            fail(f"scenario home outside work dir: {scenario['name']} {home}")
        plist_path = scenario.get("plistPath") or ""
        if plist_path and not plist_path.startswith(home + os.sep):
            fail(f"plist path outside isolated home: {scenario['name']} {plist_path}")
        for command in scenario["commands"]:
            if not command or command[0] not in ALLOWED_VERBS:
                fail(f"unexpected launchctl verb in {scenario['name']}: {command}")
            for arg in command[1:]:
                if arg.startswith("/"):
                    if not arg.startswith(work_dir + os.sep):
                        fail(f"launchctl argument outside isolated work dir: {scenario['name']} {arg}")
                    if "/Library/LaunchAgents/" in arg and not arg.startswith(home + os.sep):
                        fail(f"launchctl plist argument outside scenario home: {scenario['name']} {arg}")
    if total_checks < 100:
        fail(f"too few launchagent checks ({total_checks}); harness may be vacuous")

    ur = combined["update_rollback"]
    if ur["isolated"] is not True:
        fail("update suite not marked isolated")
    if ur["failed"] != 0 or ur["passed"] != len(ur["scenarios"]):
        fail("update-rollback suite has failures")
    names = {s["name"] for s in ur["scenarios"]}
    missing = REQUIRED_UPDATE - names
    if missing:
        fail(f"missing update-rollback scenarios: {sorted(missing)}")
    update_checks = 0
    for scenario in ur["scenarios"]:
        if scenario["status"] != "PASS":
            fail(f"update scenario failed: {scenario['name']}")
        if not scenario["checks"]:
            fail(f"update scenario has no checks: {scenario['name']}")
        for check in scenario["checks"]:
            if not check["ok"]:
                fail(f"failed update check in {scenario['name']}: {check['name']}")
        update_checks += len(scenario["checks"])
        install_root = scenario["observed"].get("installRoot", "")
        if not install_root.startswith(work_dir + os.sep):
            fail(f"install root outside work dir: {scenario['name']} {install_root}")
        leftovers = scenario["observed"].get("stagingLeftovers", "")
        if "transactionRemoved" in scenario["name"]:
            if not leftovers:
                fail(f"expected documented swapped-out staging copy after transactionRemoved: {scenario['name']}")
        elif leftovers:
            fail(f"unexpected staging leftovers in {scenario['name']}: {leftovers}")
    if update_checks < 120:
        fail(f"too few update checks ({update_checks}); harness may be vacuous")

    for suite_name in ("launchagent", "update_rollback"):
        for relpath, digest in combined[suite_name]["sourceFiles"].items():
            actual = sha256_file(os.path.join(root, relpath))
            if digest != actual:
                fail(f"source provenance mismatch for {relpath}: receipt={digest} actual={actual}")
    if combined["launchagent"]["sourceFiles"].get("LaunchAgent.swift") == "missing":
        fail("LaunchAgent.swift hash missing")


def main():
    if sys.platform != "darwin":
        print("skip: rollout qualification requires macOS")
        return 0
    if len(sys.argv) > 2:
        print("usage: test_qualification.py [receipt.json]", file=sys.stderr)
        return 2
    tmp = tempfile.mkdtemp(prefix="darkbloom-rollout-qual-test-")
    try:
        if len(sys.argv) == 2:
            with open(sys.argv[1]) as fh:
                combined = json.load(fh)
            work_dir = combined["work_dir"]
            validate(combined, work_dir, ROOT)
            print("qualification contract tests: PASS (existing receipt)")
            return 0
        work = os.path.join(tmp, "work")
        out = os.path.join(tmp, "receipts")
        env = dict(os.environ)
        env["QUAL_WORK_DIR"] = work
        env["QUAL_NO_NICE"] = "1"
        result = subprocess.run(
            ["bash", os.path.join(HERE, "run.sh"), out],
            cwd=ROOT, env=env, capture_output=True, text=True, timeout=600,
        )
        if result.returncode != 0:
            print(result.stdout)
            print(result.stderr, file=sys.stderr)
            fail(f"run.sh exited {result.returncode}")
        receipt_path = os.path.join(out, "rollout-qualification-receipt.json")
        if not os.path.isfile(receipt_path):
            fail("combined receipt missing")
        with open(receipt_path) as fh:
            combined = json.load(fh)
        validate(combined, work, ROOT)
        for relpath in combined["launchagent"]["sourceFiles"]:
            if relpath.endswith(".swift") and not os.path.isfile(os.path.join(ROOT, relpath)):
                fail(f"missing source file {relpath}")
        print(
            "qualification contract tests: PASS "
            f"(launchagent {combined['launchagent']['passed']} scenarios, "
            f"update-rollback {combined['update_rollback']['passed']} scenarios)"
        )
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except AssertionError:
        sys.exit(1)
