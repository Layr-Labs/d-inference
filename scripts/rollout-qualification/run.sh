#!/usr/bin/env bash
# Qualified in an isolated HOME: builds two standalone harnesses against the
# repository's real LaunchAgent/update sources plus minimal stubs, runs the
# scenarios, and writes JSON receipts. launchd is replaced by the task-local
# scripted runner in LaunchctlControl before any process would be spawned.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
OUT_DIR="${1:-}"
if [ "$(uname -s)" != "Darwin" ]; then
  echo "rollout qualification requires macOS (Darwin)" >&2
  exit 77
fi

if [ -n "${QUAL_WORK_DIR:-}" ]; then
  WORK_DIR="$QUAL_WORK_DIR"
  rm -rf "$WORK_DIR"
  mkdir -p "$WORK_DIR"
else
  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/darkbloom-rollout-qual.XXXXXX")"
fi
mkdir -p "$WORK_DIR/home" "$WORK_DIR/tmp" "$WORK_DIR/build" "$WORK_DIR/results"

# Every compile and harness process sees only the isolated HOME under WORK_DIR.
export HOME="$WORK_DIR/home"
export CFFIXED_USER_HOME="$WORK_DIR/home"
export TMPDIR="$WORK_DIR/tmp"
unset DARKBLOOM_PREFIX_CACHE DARKBLOOM_GRAMMAR_ONLY_TOOL_PARSING DARKBLOOM_GEMMA_PROMPT_CONTRACT || true

if command -v xcrun >/dev/null 2>&1; then
  SWIFT=(xcrun swiftc)
else
  SWIFT=(swiftc)
fi
run_swift() {
  if command -v taskpolicy >/dev/null 2>&1 && [ "${QUAL_NO_NICE:-0}" != 1 ]; then
    taskpolicy -b nice -n 19 "${SWIFT[@]}" "$@"
  else
    "${SWIFT[@]}" "$@"
  fi
}

SRC="$ROOT/provider-swift/Sources"
Q="$SCRIPT_DIR"
B="$WORK_DIR/build"

run_swift -parse-as-library -emit-module -emit-object -module-name MLXLMCommon \
  -emit-module-path "$B/MLXLMCommon.swiftmodule" "$Q/StubMLXLMCommon.swift" -o "$B/MLXLMCommon.o"
run_swift -parse-as-library -emit-module -emit-object -module-name ProviderAppAttest \
  -emit-module-path "$B/ProviderAppAttest.swiftmodule" "$Q/StubProviderAppAttest.swift" -o "$B/ProviderAppAttest.o"
run_swift -parse-as-library -emit-module -emit-object -module-name ProviderHardwareTelemetry \
  -emit-module-path "$B/ProviderHardwareTelemetry.swiftmodule" "$Q/StubProviderHardwareTelemetry.swift" -o "$B/ProviderHardwareTelemetry.o"
run_swift -parse-as-library -emit-module -emit-object -module-name DarkbloomClusterSecurity \
  -emit-module-path "$B/DarkbloomClusterSecurity.swiftmodule" "$Q/StubDarkbloomClusterSecurity.swift" \
  -o "$B/DarkbloomClusterSecurity.o"

run_swift -O -parse-as-library -I "$B" -module-name LaunchAgentHarness \
  "$ROOT/libs/mlx-swift-lm/Libraries/MLXLMCommon/Qwen4ExpProductionArms.swift" \
  "$SRC/ProviderCore/Config/Qwen4KillSwitches.swift" \
  "$SRC/ProviderCore/Inference/Qwen4DetokBatch.swift" \
  "$SRC/ProviderBuildEnvironment/BuildEnvironment.swift" \
  "$SRC/ProviderBuildEnvironment/BuildPosture.swift" \
  "$SRC/ProviderBuildEnvironment/DeveloperSwitch.swift" \
  "$SRC/ProviderBuildEnvironment/Identity.generated.swift" \
  "$SRC/ProviderCore/Service/LaunchctlControl.swift" \
  "$SRC/ProviderCore/Service/EngineRollbackForwarding.swift" \
  "$SRC/ProviderCore/Service/LaunchAgentForwardingRegistry.swift" \
  "$SRC/ProviderCore/Service/LaunchAgent.swift" \
  "$Q/LaunchAgentStubs.swift" \
  "$Q/LaunchAgentHarness.swift" \
  "$B/MLXLMCommon.o" "$B/ProviderAppAttest.o" "$B/ProviderHardwareTelemetry.o" \
  -o "$B/LaunchAgentHarness"

run_swift -parse-as-library -I "$B" -module-name UpdateRollbackHarness \
  "$SRC/ProviderBuildEnvironment/BuildEnvironment.swift" \
  "$SRC/ProviderBuildEnvironment/Identity.generated.swift" \
  "$SRC/ProviderCore/Update/UpdateRecoveryStore.swift" \
  "$SRC/ProviderCore/Update/UpdateInstallLayout.swift" \
  "$SRC/ProviderCore/Update/UpdateSession.swift" \
  "$SRC/ProviderCore/Update/UpdateRecoveryState.swift" \
  "$SRC/ProviderCore/Update/UpdateAtomicFilesystem.swift" \
  "$SRC/ProviderCore/Update/UpdateProcessLock.swift" \
  "$SRC/ProviderCore/Update/SelfUpdater+Rollback.swift" \
  "$SRC/ProviderCore/Update/SemanticVersion.swift" \
  "$Q/UpdateStubs.swift" \
  "$Q/UpdateRollbackHarness.swift" \
  "$B/DarkbloomClusterSecurity.o" \
  -o "$B/UpdateRollbackHarness"

ISO_ENV=(HOME="$WORK_DIR/home" CFFIXED_USER_HOME="$WORK_DIR/home" TMPDIR="$WORK_DIR/tmp"
          PATH="/usr/bin:/bin:/usr/sbin:/sbin")

env -i "${ISO_ENV[@]}" "$B/LaunchAgentHarness" "$WORK_DIR/launchagent" \
  "$WORK_DIR/results/launchagent.json" "$ROOT"
env -i "${ISO_ENV[@]}" "$B/UpdateRollbackHarness" "$WORK_DIR/update" \
  "$WORK_DIR/results/update-rollback.json" "$ROOT"

python3 - "$ROOT" "$WORK_DIR" "$OUT_DIR" <<'PY'
import datetime, json, os, shutil, subprocess, sys
root, work, out_dir = sys.argv[1], sys.argv[2], sys.argv[3]
with open(os.path.join(work, "results", "launchagent.json"), encoding="utf-8") as fh:
    la = json.load(fh)
with open(os.path.join(work, "results", "update-rollback.json"), encoding="utf-8") as fh:
    ur = json.load(fh)
try:
    head = subprocess.check_output(["git", "-C", root, "rev-parse", "HEAD"], text=True).strip()
except Exception:
    head = None
combined = {
    "suite": "rollout-qualification",
    "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "repo_head": head,
    "work_dir": work,
    "isolated_home": os.path.join(work, "home"),
    "isolation": [
        "HOME/CFFIXED_USER_HOME/TMPDIR point inside work_dir for every compile and harness process",
        "LaunchAgent harness binds LaunchctlControl.homeDirectoryForTesting and LaunchctlControl.runnerForTesting; /bin/launchctl is never spawned",
        "Update harness uses explicit install roots under work_dir and verifyCodeSignatures=false test seam",
    ],
    "launchagent": la,
    "update_rollback": ur,
    "passed": la["passed"] + ur["passed"],
    "failed": la["failed"] + ur["failed"],
    "status": "PASS" if la["failed"] + ur["failed"] == 0 else "FAIL",
}
target_dir = out_dir if out_dir else os.path.join(work, "results")
os.makedirs(target_dir, exist_ok=True)
combined_path = os.path.join(target_dir, "rollout-qualification-receipt.json")
with open(combined_path, "w") as fh:
    json.dump(combined, fh, indent=2, sort_keys=True)
    fh.write("\n")
for name in ("launchagent.json", "update-rollback.json"):
    shutil.copy2(os.path.join(work, "results", name), os.path.join(target_dir, name))
print(f"launchagent: {la['passed']} passed, {la['failed']} failed")
print(f"update-rollback: {ur['passed']} passed, {ur['failed']} failed")
print(f"receipt: {combined_path}")
print(f"work_dir: {work}")
sys.exit(0 if combined["status"] == "PASS" else 1)
PY
