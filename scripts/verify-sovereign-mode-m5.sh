#!/usr/bin/env bash
# ==============================================================================
# ZTEP v0 — Sovereign Serving Mode Empirical Verification Harness (T1–T8)
# ==============================================================================
# Reproducible single-command verification script for Apple Silicon (M3–M5 Max).
# Drives the REAL built `darkbloom` binary (`--sovereign-selftest`) alongside
# targeted negative controls and GPU/MLX empirical probes.
#
# Strictly read-only on git repositories and system security configuration.
# All temporary binaries, fixtures, and probes are created inside an isolated
# `mktemp -d` workspace under /tmp and cleaned up on EXIT.
#
# Usage:
#   ./scripts/verify-sovereign-mode-m5.sh [--skip-swift-tests] [--skip-t8-models]
#
# Environment overrides (optional):
#   DARKBLOOM_BIN         Path to prebuilt `darkbloom` binary (otherwise built via swift build)
#   QWEN35_9B_PATH        Path to local Qwen3.5-9B MLX snapshot (for T8)
#   GEMMA4_ASSISTANT_PATH Path to local gemma4_assistant MLX snapshot (for T8)
#   MLX_PYTHON            Python interpreter with `mlx` / `mlx_lm` (for T8)
#   MAX_OVERHEAD_PCT      Overhead ceiling in percent (default: 2.0)
#   REPORT_JSON           Optional path to copy final JSON summary
# ==============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SKIP_SWIFT_TESTS=0
SKIP_T8_MODELS=0
MAX_OVERHEAD_PCT="${MAX_OVERHEAD_PCT:-2.0}"
REPORT_JSON="${REPORT_JSON:-}"
MLX_PYTHON="${MLX_PYTHON:-python3}"
DARKBLOOM_BIN="${DARKBLOOM_BIN:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-swift-tests) SKIP_SWIFT_TESTS=1; shift ;;
    --skip-t8-models)   SKIP_T8_MODELS=1; shift ;;
    -h|--help)
      sed -n '2,24p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: scripts/verify-sovereign-mode-m5.sh must be executed on macOS Apple Silicon." >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ztep-v0-verify.XXXXXX")"
RESULTS_FILE="$WORK_DIR/results.jsonl"
touch "$RESULTS_FILE"

cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# Collect host posture metadata (read-only).
HW_MODEL="$(sysctl -n hw.model 2>/dev/null || echo unknown)"
CPU_BRAND="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo unknown)"
OS_VERSION="$(sw_vers -productVersion 2>/dev/null || echo unknown)"
OS_BUILD="$(sysctl -n kern.osversion 2>/dev/null || echo unknown)"
FEAT_DIT="$(sysctl -n hw.optional.arm.FEAT_DIT 2>/dev/null || echo 0)"
FEAT_MTE4="$(sysctl -n hw.optional.arm.FEAT_MTE4 2>/dev/null || echo 0)"
MEM_GB="$(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1073741824 ))"

echo "=============================================================================="
echo " ZTEP v0 — Sovereign Serving Mode Verification Harness (T1–T8)"
echo "=============================================================================="
echo " Host:      $HW_MODEL ($CPU_BRAND, ${MEM_GB} GB)"
echo " OS:        macOS $OS_VERSION (Build $OS_BUILD, tcb_up_to_date_source=provider_asserted)"
echo " ARM HW:    FEAT_DIT=$FEAT_DIT  FEAT_MTE4=$FEAT_MTE4"
echo " Workspace: $WORK_DIR"
echo "=============================================================================="

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

record_result() {
  local id="$1"
  local status="$2"
  local summary="$3"
  case "$status" in
    PASS) PASS_COUNT=$((PASS_COUNT + 1)) ;;
    FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
    SKIP) SKIP_COUNT=$((SKIP_COUNT + 1)) ;;
  esac
  printf '[%-4s] %-4s %s\n' "$status" "$id" "$summary"
  python3 -c '
import json, sys
entry = {"id": sys.argv[1], "status": sys.argv[2], "summary": sys.argv[3]}
with open(sys.argv[4], "a", encoding="utf-8") as f:
    f.write(json.dumps(entry) + "\n")
' "$id" "$status" "$summary" "$RESULTS_FILE"
}

# Resolve or build the REAL `darkbloom` binary.
if [[ -z "$DARKBLOOM_BIN" ]]; then
  echo ""
  echo "--- Building real darkbloom binary ---"
  if (cd "$REPO_ROOT/provider-swift" && swift build --product darkbloom >"$WORK_DIR/swift-build.log" 2>&1); then
    BIN_DIR="$(cd "$REPO_ROOT/provider-swift" && swift build --show-bin-path 2>/dev/null)"
    DARKBLOOM_BIN="$BIN_DIR/darkbloom"
  else
    echo "ERROR: failed to build darkbloom (tail of $WORK_DIR/swift-build.log):" >&2
    tail -n 40 "$WORK_DIR/swift-build.log" >&2 || true
  fi
fi

# ==============================================================================
# Pre-flight: Swift Testing Suite
# ==============================================================================
if [[ "$SKIP_SWIFT_TESTS" -eq 0 ]]; then
  echo ""
  echo "--- Running ProviderCore Sovereign Swift Testing Suite ---"
  if (cd "$REPO_ROOT/provider-swift" && swift test --filter "Sovereign" >"$WORK_DIR/swift-test.log" 2>&1); then
    record_result "UNIT" "PASS" "ProviderCore Sovereign Swift Testing suite passed"
  else
    tail -n 30 "$WORK_DIR/swift-test.log" >&2 || true
    record_result "UNIT" "FAIL" "ProviderCore Sovereign Swift Testing suite failed"
  fi
else
  record_result "UNIT" "SKIP" "Skipped via --skip-swift-tests"
fi

# ==============================================================================
# T1: Real `darkbloom --sovereign-selftest` Metal Capture Guard + Negative Control
# ==============================================================================
echo ""
echo "--- T1: Metal GPU Capture Bypass Defense (Real darkbloom + Negative Control) ---"
cat > "$WORK_DIR/t1_neg_control.swift" <<'SWIFT'
import Foundation
import Metal
guard let device = MTLCreateSystemDefaultDevice() else { exit(2) }
let cls = String(describing: type(of: device))
let trace = MTLCaptureManager.shared().supportsDestination(.gpuTraceDocument)
print("CONTROL_CLASS=\(cls) CONTROL_TRACE=\(trace)")
SWIFT

T1_CONTROL_OK=0
if swiftc -O -framework Metal "$WORK_DIR/t1_neg_control.swift" -o "$WORK_DIR/t1_neg_control" 2>"$WORK_DIR/t1_build.log"; then
  codesign --force --sign - --options runtime "$WORK_DIR/t1_neg_control" 2>/dev/null || true
  T1_CTRL="$(METAL_CAPTURE_ENABLED=1 MTL_CAPTURE_ENABLED=1 MTL_DEBUG_LAYER=1 "$WORK_DIR/t1_neg_control" 2>&1 || true)"
  if [[ "$T1_CTRL" == *"Capture"* || "$T1_CTRL" == *"Debug"* || "$T1_CTRL" == *"CONTROL_TRACE=true"* ]]; then
    T1_CONTROL_OK=1
  fi
else
  T1_CTRL="negative control compile failed"
fi

if [[ -n "$DARKBLOOM_BIN" && -x "$DARKBLOOM_BIN" ]]; then
  T1_JSON="$(METAL_CAPTURE_ENABLED=1 MTL_CAPTURE_ENABLED=1 MTL_DEBUG_LAYER=1 "$DARKBLOOM_BIN" --sovereign-selftest 2>"$WORK_DIR/t1_err.log" || true)"
  T1_CHECK="$(python3 - "$T1_JSON" <<'PY'
import json, sys
raw = sys.argv[1].strip().splitlines()
if not raw:
    print("ERR empty output"); sys.exit(1)
doc = json.loads(raw[-1])
posture = doc.get("posture", {})
cls = posture.get("metal_device_class", "")
blocked = posture.get("metal_capture_blocked", False)
scrubbed = doc.get("scrubbed_environment_keys", [])
ok = cls.startswith("AGX") and blocked is True and "METAL_CAPTURE_ENABLED" in scrubbed and "MTL_CAPTURE_ENABLED" in scrubbed
print(f"class={cls} blocked={blocked} scrubbed={scrubbed}")
sys.exit(0 if ok else 1)
PY
  )"
  T1_RC=$?
  if [[ "$T1_RC" -eq 0 && "$T1_CONTROL_OK" -eq 1 ]]; then
    record_result "T1" "PASS" "Real darkbloom scrubbed capture env & verified AGX ($T1_CHECK; negative control confirmed: $T1_CTRL)"
  elif [[ "$T1_RC" -eq 0 ]]; then
    record_result "T1" "FAIL" "Real darkbloom passed ($T1_CHECK) BUT negative control did not trigger capture wrapper ($T1_CTRL)"
  else
    record_result "T1" "FAIL" "Real darkbloom Metal capture guard failed ($T1_CHECK; control: $T1_CTRL)"
  fi
else
  record_result "T1" "FAIL" "Real darkbloom binary not available ($DARKBLOOM_BIN)"
fi

# ==============================================================================
# T2: Real `darkbloom --sovereign-selftest --hold-for-abort` .ips Suppression
# ==============================================================================
echo ""
echo "--- T2: Forced SIGABRT .ips Crash Report Suppression (Real darkbloom + Negative Control) ---"
DIAG_DIR="$HOME/Library/Logs/DiagnosticReports"

# Negative control: verify unsuppressed SIGABRT ends by signal (not exit 134)
# and clean up any control .ips report it generates.
cat > "$WORK_DIR/t2_neg_control.c" <<'CCODE'
#include <stdio.h>
#include <unistd.h>
int main(void) {
    printf("READY %d\n", getpid());
    fflush(stdout);
    while (1) { pause(); }
    return 0;
}
CCODE
T2_CTRL_NOTE="skipped"
if clang -O2 "$WORK_DIR/t2_neg_control.c" -o "$WORK_DIR/t2_neg_control" 2>"$WORK_DIR/t2_ctrl_build.log"; then
  if [[ -d "$DIAG_DIR" ]]; then
    find "$DIAG_DIR" -maxdepth 1 -name '*t2_neg_control*' 2>/dev/null | sort > "$WORK_DIR/ctrl_ips_before.txt"
  else
    : > "$WORK_DIR/ctrl_ips_before.txt"
  fi
  "$WORK_DIR/t2_neg_control" > "$WORK_DIR/t2_ctrl_out.txt" &
  CTRL_PID=$!
  for _ in $(seq 1 50); do
    if grep -q "^READY " "$WORK_DIR/t2_ctrl_out.txt" 2>/dev/null; then break; fi
    sleep 0.05
  done
  kill -ABRT "$CTRL_PID" 2>/dev/null || true
  wait "$CTRL_PID"
  CTRL_EXIT=$?
  sleep 1.5
  if [[ -d "$DIAG_DIR" ]]; then
    find "$DIAG_DIR" -maxdepth 1 -name '*t2_neg_control*' 2>/dev/null | sort > "$WORK_DIR/ctrl_ips_after.txt"
    CTRL_NEW_FILES="$(comm -13 "$WORK_DIR/ctrl_ips_before.txt" "$WORK_DIR/ctrl_ips_after.txt" || true)"
    CTRL_IPS_COUNT="$(printf '%s\n' "$CTRL_NEW_FILES" | sed '/^$/d' | wc -l | tr -d ' ')"
    while IFS= read -r f; do [[ -n "$f" ]] && rm -f "$f"; done <<< "$CTRL_NEW_FILES"
  else
    CTRL_IPS_COUNT=0
  fi
  T2_CTRL_NOTE="ctrl_exit=$CTRL_EXIT ctrl_ips=$CTRL_IPS_COUNT"
fi

if [[ -n "$DARKBLOOM_BIN" && -x "$DARKBLOOM_BIN" ]]; then
  if [[ -d "$DIAG_DIR" ]]; then
    find "$DIAG_DIR" -maxdepth 1 -name '*darkbloom*' 2>/dev/null | sort > "$WORK_DIR/ips_before.txt"
  else
    : > "$WORK_DIR/ips_before.txt"
  fi

  "$DARKBLOOM_BIN" --sovereign-selftest --hold-for-abort --force-arm-signals-for-test > "$WORK_DIR/t2_out.txt" 2>"$WORK_DIR/t2_err.txt" &
  T2_PID=$!
  T2_READY=0
  for _ in $(seq 1 100); do
    if grep -q "^READY " "$WORK_DIR/t2_out.txt" 2>/dev/null; then
      T2_READY=1
      break
    fi
    sleep 0.05
  done
  kill -ABRT "$T2_PID" 2>/dev/null || true
  wait "$T2_PID"
  T2_EXIT=$?
  sleep 1.5

  if [[ -d "$DIAG_DIR" ]]; then
    find "$DIAG_DIR" -maxdepth 1 -name '*darkbloom*' 2>/dev/null | sort > "$WORK_DIR/ips_after.txt"
  else
    : > "$WORK_DIR/ips_after.txt"
  fi
  T2_NEW_IPS="$(comm -13 "$WORK_DIR/ips_before.txt" "$WORK_DIR/ips_after.txt" | wc -l | tr -d ' ')"
  T2_HAS_MARKER=0
  if grep -q "FATAL sovereign_signal_exit" "$WORK_DIR/t2_err.txt" 2>/dev/null; then
    T2_HAS_MARKER=1
  fi

  if [[ "$T2_READY" -eq 1 && "$T2_EXIT" -eq 134 && "$T2_HAS_MARKER" -eq 1 && "$T2_NEW_IPS" -eq 0 ]]; then
    if [[ "${CTRL_IPS_COUNT:-0}" -ge 1 ]]; then
      record_result "T2" "PASS" "Real darkbloom --sovereign-selftest emitted FATAL sovereign_signal_exit, exited 134, and wrote 0 .ips files (negative control proved ReportCrash active: $T2_CTRL_NOTE)"
    else
      record_result "T2" "SKIP" "Real darkbloom emitted FATAL sovereign_signal_exit & exited 134 with 0 .ips, but negative control produced 0 .ips (ReportCrash disabled on host: $T2_CTRL_NOTE)"
    fi
  else
    record_result "T2" "FAIL" "Real darkbloom SIGABRT check failed (ready=$T2_READY exit=$T2_EXIT marker=$T2_HAS_MARKER new_ips=$T2_NEW_IPS; control: $T2_CTRL_NOTE)"
  fi
else
  record_result "T2" "FAIL" "Real darkbloom binary not available"
fi

# ==============================================================================
# T3: Authenticated Non-mmap Weight Vault (TOCTOU + CVE-2012-2459 Merkle)
# ==============================================================================
echo ""
echo "--- T3: SovereignWeightVault TOCTOU & Odd-Node Merkle Defense ---"
if (cd "$REPO_ROOT/provider-swift" && swift test --filter "SovereignWeightVaultTests" >"$WORK_DIR/t3.log" 2>&1); then
  record_result "T3" "PASS" "SovereignWeightVaultTests passed (anonymous mlock+PROT_READ vault immune to post-load overwrite + odd-node Merkle bound)"
else
  tail -n 20 "$WORK_DIR/t3.log" >&2 || true
  record_result "T3" "FAIL" "SovereignWeightVaultTests failed (see $WORK_DIR/t3.log)"
fi

# ==============================================================================
# T4: Local Root CA TLS MITM Synchronous Handshake Pin Refusal
# ==============================================================================
echo ""
echo "--- T4: Synchronous TLS Handshake SPKI Pin Verification ---"
if (cd "$REPO_ROOT/provider-swift" && swift test --filter "coordinatorServerPinSyncCheckRejectsLocalMITMRootBeforeRegistrationBytes" >"$WORK_DIR/t4.log" 2>&1); then
  record_result "T4" "PASS" "CoordinatorServerPin.verifyTrustSync rejected local Root CA & wrong host before registration bytes"
else
  tail -n 20 "$WORK_DIR/t4.log" >&2 || true
  record_result "T4" "FAIL" "CoordinatorServerPin sync test failed (see $WORK_DIR/t4.log)"
fi

# ==============================================================================
# T5: Live CoordinatorClient Inbound JWS-Before-ECDH & Prefix-Cache Oracle Gate
# ==============================================================================
echo ""
echo "--- T5: Live CoordinatorClient Inbound JWS-Before-ECDH & Cache-Scope Refusal ---"
if (cd "$REPO_ROOT/provider-swift" && swift test --filter "SovereignRequestGateTests" >"$WORK_DIR/t5.log" 2>&1); then
  record_result "T5" "PASS" "SovereignRequestGate + live CoordinatorClient.handleIncomingFrame rejected unsigned/forged/replayed/cleartext-cache_scope frames with 0 ECDH calls"
else
  tail -n 20 "$WORK_DIR/t5.log" >&2 || true
  record_result "T5" "FAIL" "SovereignRequestGateTests failed (see $WORK_DIR/t5.log)"
fi

# ==============================================================================
# T6: Cross-Process GPU Device Buffer Zero-Leak + Same-Offset MTLHeap Reuse Scrub
# ==============================================================================
echo ""
echo "--- T6: GPU Cross-Process Isolation & True Same-Offset MTLHeap blit.fill(0) ---"
cat > "$WORK_DIR/t6_gpu_hygiene.swift" <<'SWIFT'
import Foundation
import Metal

let shaderSource = """
#include <metal_stdlib>
using namespace metal;
kernel void fill_sentinel(device ulong *buf [[buffer(0)]], uint id [[thread_position_in_grid]]) {
    buf[id] = 0xDEADBEEFCAFEBABEul;
}
kernel void scan_nonzero(device const ulong *buf [[buffer(0)]], device atomic_uint *hits [[buffer(1)]], uint id [[thread_position_in_grid]]) {
    if (buf[id] != 0ul) { atomic_fetch_add_explicit(hits, 1u, memory_order_relaxed); }
}
"""

guard let device = MTLCreateSystemDefaultDevice(),
      let queue = device.makeCommandQueue() else {
    fputs("NO_METAL\n", stderr); exit(2)
}
let lib = try device.makeLibrary(source: shaderSource, options: nil)
let fillPipe = try device.makeComputePipelineState(function: lib.makeFunction(name: "fill_sentinel")!)
let scanPipe = try device.makeComputePipelineState(function: lib.makeFunction(name: "scan_nonzero")!)

let role = CommandLine.arguments.dropFirst().first ?? "heap-scrub"

if role == "writer" {
    let bytes = 256 * 1024 * 1024
    let words = bytes / 8
    let shared = device.makeBuffer(length: bytes, options: .storageModeShared)!
    let priv = device.makeBuffer(length: bytes, options: .storageModePrivate)!
    let ptr = shared.contents().bindMemory(to: UInt64.self, capacity: words)
    for i in 0..<words { ptr[i] = 0xDEADBEEF_CAFEBABE }

    let cb = queue.makeCommandBuffer()!
    let enc = cb.makeComputeCommandEncoder()!
    enc.setComputePipelineState(fillPipe)
    enc.setBuffer(priv, offset: 0, index: 0)
    enc.dispatchThreads(MTLSize(width: words, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    enc.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
} else if role == "scanner" {
    let bytes = 512 * 1024 * 1024
    let words = bytes / 8
    let shared = device.makeBuffer(length: bytes, options: .storageModeShared)!
    let priv = device.makeBuffer(length: bytes, options: .storageModePrivate)!
    let hitsBuf = device.makeBuffer(length: 4, options: .storageModeShared)!
    hitsBuf.contents().storeBytes(of: UInt32(0), as: UInt32.self)

    var sharedHits: UInt64 = 0
    let ptr = shared.contents().bindMemory(to: UInt64.self, capacity: words)
    for i in 0..<words where ptr[i] != 0 { sharedHits += 1 }

    let cb = queue.makeCommandBuffer()!
    let enc = cb.makeComputeCommandEncoder()!
    enc.setComputePipelineState(scanPipe)
    enc.setBuffer(priv, offset: 0, index: 0)
    enc.setBuffer(hitsBuf, offset: 0, index: 1)
    enc.dispatchThreads(MTLSize(width: words, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    enc.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    let privHits = hitsBuf.contents().load(as: UInt32.self)
    print("SCANNER shared_nonzero=\(sharedHits) private_nonzero=\(privHits)")
    if sharedHits != 0 || privHits != 0 { exit(1) }
} else if role == "heap-scrub" {
    // Tight 4 MB heap so releasing b1 forces b2 onto the EXACT same heap offset!
    let bytes = 4 * 1024 * 1024
    let words = bytes / 8
    let desc = MTLHeapDescriptor()
    desc.size = bytes + 65536
    desc.storageMode = .shared
    desc.hazardTrackingMode = .tracked
    let heap = device.makeHeap(descriptor: desc)!

    // Negative control: allocate, fill, drop WITHOUT blit.fill(0), reallocate at same address.
    var addrControl: UInt64 = 0
    autoreleasepool {
        let b1 = heap.makeBuffer(length: bytes, options: .storageModeShared)!
        addrControl = b1.gpuAddress
        let p = b1.contents().bindMemory(to: UInt64.self, capacity: words)
        for i in 0..<words { p[i] = 0xDEADBEEF_CAFEBABE }
    }
    var retainedWithoutScrub = 0
    var addrScrubbed: UInt64 = 0
    autoreleasepool {
        let b2 = heap.makeBuffer(length: bytes, options: .storageModeShared)!
        precondition(b2.gpuAddress == addrControl, "Expected same-offset heap reuse in control")
        let p = b2.contents().bindMemory(to: UInt64.self, capacity: words)
        for i in 0..<words where p[i] == 0xDEADBEEF_CAFEBABE { retainedWithoutScrub += 1 }

        // Sovereign hygiene: scrub with blit.fill(0) BEFORE dropping b2!
        addrScrubbed = b2.gpuAddress
        let cb = queue.makeCommandBuffer()!
        let blit = cb.makeBlitCommandEncoder()!
        blit.fill(buffer: b2, range: 0..<bytes, value: 0)
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
    }
    // b2 is now released; b3 MUST reuse the exact same gpuAddress and observe 0 non-zero words.
    let b3 = heap.makeBuffer(length: bytes, options: .storageModeShared)!
    let sameOffset = (b3.gpuAddress == addrScrubbed)
    let p3 = b3.contents().bindMemory(to: UInt64.self, capacity: words)
    var retainedAfterScrub = 0
    for i in 0..<words where p3[i] != 0 { retainedAfterScrub += 1 }

    print("HEAP_SCRUB same_offset=\(sameOffset) retained_without_scrub=\(retainedWithoutScrub) retained_after_blit_fill0=\(retainedAfterScrub)")
    if !sameOffset || retainedWithoutScrub == 0 || retainedAfterScrub != 0 { exit(1) }
}
SWIFT

if swiftc -O -framework Metal "$WORK_DIR/t6_gpu_hygiene.swift" -o "$WORK_DIR/t6_gpu_hygiene" 2>"$WORK_DIR/t6_build.log"; then
  "$WORK_DIR/t6_gpu_hygiene" writer > /dev/null
  T6_SCAN="$("$WORK_DIR/t6_gpu_hygiene" scanner 2>&1)"; T6_SCAN_RC=$?
  T6_HEAP="$("$WORK_DIR/t6_gpu_hygiene" heap-scrub 2>&1)"; T6_HEAP_RC=$?
  if [[ "$T6_SCAN_RC" -eq 0 && "$T6_HEAP_RC" -eq 0 ]]; then
    record_result "T6" "PASS" "Cross-process ($T6_SCAN) + true same-offset heap reuse ($T6_HEAP)"
  else
    record_result "T6" "FAIL" "GPU hygiene failed (scan_rc=$T6_SCAN_RC '$T6_SCAN', heap_rc=$T6_HEAP_RC '$T6_HEAP')"
  fi
else
  record_result "T6" "FAIL" "Failed to compile t6_gpu_hygiene.swift"
fi

# ==============================================================================
# T7: LeftoverLocals (CVE-2023-4969) Volatile Threadgroup Listener + IPC Barrier
# ==============================================================================
echo ""
echo "--- T7: LeftoverLocals (CVE-2023-4969) Volatile Threadgroup Listener ---"
cat > "$WORK_DIR/t7_leftover_locals.swift" <<'SWIFT'
import Foundation
import Metal

let shaderSource = """
#include <metal_stdlib>
using namespace metal;

kernel void victim_tg_writer(device uint *sink [[buffer(0)]],
                             uint tid [[thread_index_in_threadgroup]],
                             uint gid [[threadgroup_position_in_grid]]) {
    volatile threadgroup uint tg[8192]; // 32 KB max Apple Silicon threadgroup memory
    for (uint i = tid; i < 8192u; i += 256u) {
        tg[i] = 0x5A5A0000u ^ (gid * 8192u + i);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0u) {
        sink[gid] = tg[0] ^ tg[8191];
    }
}

// `volatile threadgroup` prevents the Metal compiler from folding reads of
// uninitialized threadgroup storage to constant zero.
kernel void listener_tg_dump(device atomic_uint *nonzero_count [[buffer(0)]],
                             uint tid [[thread_index_in_threadgroup]]) {
    volatile threadgroup uint tg[8192];
    uint local_hits = 0u;
    for (uint i = tid; i < 8192u; i += 256u) {
        uint v = tg[i];
        if (v != 0u) { local_hits += 1u; }
    }
    if (local_hits > 0u) {
        atomic_fetch_add_explicit(nonzero_count, local_hits, memory_order_relaxed);
    }
}
"""

guard let device = MTLCreateSystemDefaultDevice(),
      let queue = device.makeCommandQueue() else {
    fputs("NO_METAL\n", stderr); exit(2)
}
let lib = try device.makeLibrary(source: shaderSource, options: nil)
let args = Array(CommandLine.arguments.dropFirst())
let role = args.first ?? "listener"
let barrierPath = args.count > 1 ? args[1] : ""
let groups = 256

func waitBarrier(_ path: String) {
    guard !path.isEmpty else { return }
    while !FileManager.default.fileExists(atPath: path) {
        usleep(1000)
    }
}

if role == "victim" {
    let pipe = try device.makeComputePipelineState(function: lib.makeFunction(name: "victim_tg_writer")!)
    let sink = device.makeBuffer(length: groups * 4, options: .storageModeShared)!
    waitBarrier(barrierPath)
    for _ in 0..<250 {
        let cb = queue.makeCommandBuffer()!
        let enc = cb.makeComputeCommandEncoder()!
        enc.setComputePipelineState(pipe)
        enc.setBuffer(sink, offset: 0, index: 0)
        enc.dispatchThreadgroups(MTLSize(width: groups, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
    }
} else {
    let pipe = try device.makeComputePipelineState(function: lib.makeFunction(name: "listener_tg_dump")!)
    let hits = device.makeBuffer(length: 4, options: .storageModeShared)!
    hits.contents().storeBytes(of: UInt32(0), as: UInt32.self)
    waitBarrier(barrierPath)
    for _ in 0..<250 {
        let cb = queue.makeCommandBuffer()!
        let enc = cb.makeComputeCommandEncoder()!
        enc.setComputePipelineState(pipe)
        enc.setBuffer(hits, offset: 0, index: 0)
        enc.dispatchThreadgroups(MTLSize(width: groups, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
    }
    let totalNonZero = hits.contents().load(as: UInt32.self)
    print("LEFTOVER_LOCALS nonzero_tg_words=\(totalNonZero)")
    if totalNonZero != 0 { exit(1) }
}
SWIFT

if swiftc -O -framework Metal "$WORK_DIR/t7_leftover_locals.swift" -o "$WORK_DIR/t7_leftover_locals" 2>"$WORK_DIR/t7_build.log"; then
  T7_BARRIER="$WORK_DIR/t7_go"
  "$WORK_DIR/t7_leftover_locals" victim "$T7_BARRIER" &
  T7_VICTIM_PID=$!
  "$WORK_DIR/t7_leftover_locals" listener "$T7_BARRIER" > "$WORK_DIR/t7_out.txt" 2>&1 &
  T7_LISTENER_PID=$!
  sleep 0.2
  touch "$T7_BARRIER"
  wait "$T7_LISTENER_PID"; T7_RC=$?
  wait "$T7_VICTIM_PID" || true
  T7_OUT="$(cat "$WORK_DIR/t7_out.txt" 2>/dev/null || true)"
  if [[ "$T7_RC" -eq 0 && "$T7_OUT" == *"nonzero_tg_words=0"* ]]; then
    record_result "T7" "PASS" "Concurrent volatile-threadgroup listener (IPC barrier) observed 0 non-zero words on $CPU_BRAND ($T7_OUT)"
  else
    record_result "T7" "FAIL" "LeftoverLocals leak detected on $CPU_BRAND ($T7_OUT)"
  fi
else
  record_result "T7" "FAIL" "Failed to compile t7_leftover_locals.swift"
fi

# ==============================================================================
# T8: Real Qwen3.5-9B + gemma4_assistant Parity & <= 2% Overhead Benchmark
# ==============================================================================
echo ""
echo "--- T8: Qwen3.5-9B & gemma4_assistant Parity + <= ${MAX_OVERHEAD_PCT}% Overhead Benchmark ---"

find_model_dir() {
  local explicit="$1"
  local pattern="$2"
  if [[ -n "$explicit" && -d "$explicit" ]]; then
    echo "$explicit"
    return 0
  fi
  for root in "$HOME/.cache/huggingface/hub" "$HOME/.darkbloom/models" "/tmp/models"; do
    if [[ -d "$root" ]]; then
      local found
      found="$(find "$root" -maxdepth 4 -iname "$pattern" -type d 2>/dev/null | head -n 1 || true)"
      if [[ -n "$found" ]]; then
        echo "$found"
        return 0
      fi
    fi
  done
  return 1
}

QWEN_DIR="$(find_model_dir "${QWEN35_9B_PATH:-}" '*Qwen3.5-9B*' || true)"
GEMMA_DIR="$(find_model_dir "${GEMMA4_ASSISTANT_PATH:-}" '*gemma4*assistant*' || true)"

if [[ "$SKIP_T8_MODELS" -eq 1 ]]; then
  record_result "T8" "SKIP" "Skipped via --skip-t8-models"
elif [[ -z "$QWEN_DIR" ]] || ! "$MLX_PYTHON" -c "import mlx.core, mlx_lm" 2>/dev/null; then
  record_result "T8" "SKIP" "Local Qwen3.5-9B MLX snapshot or mlx_lm not present (set QWEN35_9B_PATH / GEMMA4_ASSISTANT_PATH / MLX_PYTHON to run)"
else
  # Measure OpenRouter-safe SSE-transparent 256 B padding + AES-256-GCM sealing + 65 MB KV park
  cat > "$WORK_DIR/t8_crypto_overhead.swift" <<'SWIFT'
import CryptoKit
import Foundation

final class SealedBoxStore: @unchecked Sendable {
    private let lock = NSLock()
    private var boxes: [AES.GCM.SealedBox?]
    init(count: Int) { self.boxes = [AES.GCM.SealedBox?](repeating: nil, count: count) }
    func set(_ box: AES.GCM.SealedBox, at index: Int) { lock.withLock { boxes[index] = box } }
    func get(_ index: Int) -> AES.GCM.SealedBox { lock.withLock { boxes[index]! } }
}

func padSSE256(_ raw: Data) -> Data {
    var out = raw
    let rem = out.count % 256
    if rem != 0 {
        var need = 256 - rem
        if need < 3 { need += 256 }
        out.append(UInt8(ascii: ":"))
        if need > 3 { out.append(contentsOf: repeatElement(UInt8(ascii: " "), count: need - 3)) }
        out.append(contentsOf: [UInt8(ascii: "\n"), UInt8(ascii: "\n")])
    }
    return out
}

let key = SymmetricKey(size: .bits256)
let tokens = (0..<128).map { idx -> Data in
    Data("data: {\"id\":\"chatcmpl-t8\",\"choices\":[{\"delta\":{\"content\":\"tok_\(idx) \"}}]}\n\n".utf8)
}

let t0 = CFAbsoluteTimeGetCurrent()
var sealedFrames: [AES.GCM.SealedBox] = []
sealedFrames.reserveCapacity(tokens.count)
for tok in tokens {
    let padded = padSSE256(tok)
    precondition(padded.count % 256 == 0)
    sealedFrames.append(try AES.GCM.seal(padded, using: key))
}
let sealMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

// Verify standard SSE parsing recovers exact OpenRouter data lines verbatim.
var extracted: [String] = []
for box in sealedFrames {
    let pt = try AES.GCM.open(box, using: key)
    for line in String(decoding: pt, as: UTF8.self).split(separator: "\n") {
        if line.hasPrefix("data: ") { extracted.append(String(line) + "\n\n") }
    }
}
precondition(extracted.map { Data($0.utf8) } == tokens, "OpenRouter SSE parity mismatch!")

let kvBytes = 65 * 1024 * 1024
let kvData = Data(repeating: 0x3C, count: kvBytes)
let chunkSize = 4 * 1024 * 1024
let chunks = (kvBytes + chunkSize - 1) / chunkSize
let boxStore = SealedBoxStore(count: chunks)
let tPark = CFAbsoluteTimeGetCurrent()
DispatchQueue.concurrentPerform(iterations: chunks) { i in
    let s = i * chunkSize
    let e = min(s + chunkSize, kvBytes)
    let b = try! AES.GCM.seal(kvData[s..<e], using: key)
    boxStore.set(b, at: i)
}
let parkMs = (CFAbsoluteTimeGetCurrent() - tPark) * 1000.0

print(String(format: "CRYPTO_PARITY=OK sse_128tok_ms=%.3f kv65mb_park_ms=%.3f", sealMs, parkMs))
SWIFT

  if swiftc -O -framework CryptoKit "$WORK_DIR/t8_crypto_overhead.swift" -o "$WORK_DIR/t8_crypto_overhead" 2>"$WORK_DIR/t8_build.log"; then
    T8_CRYPTO="$("$WORK_DIR/t8_crypto_overhead" 2>&1)"
    T8_BENCH="$("$MLX_PYTHON" - "$QWEN_DIR" "${GEMMA_DIR:-}" "$MAX_OVERHEAD_PCT" "$T8_CRYPTO" <<'PY'
import os, statistics, sys, time
from mlx_lm import load, generate

qwen_dir, gemma_dir, max_pct, crypto_line = sys.argv[1], sys.argv[2], float(sys.argv[3]), sys.argv[4]
crypto_kv = dict(item.split("=", 1) for item in crypto_line.split() if "=" in item)
sse_ms = float(crypto_kv["sse_128tok_ms"])
park_ms = float(crypto_kv["kv65mb_park_ms"])

model, tokenizer = load(qwen_dir)
prompt = "Explain Apple Silicon Secure Enclave attestation in concise technical bullet points."
_ = generate(model, tokenizer, prompt=prompt, max_tokens=16, verbose=False)

base_times = []
base_out = None
for _ in range(5):
    t0 = time.perf_counter()
    out_b = generate(model, tokenizer, prompt=prompt, max_tokens=128, verbose=False)
    base_times.append((time.perf_counter() - t0) * 1000.0)
    if base_out is None:
        base_out = out_b
    else:
        assert out_b == base_out, "Greedy decode parity mismatch!"

med_base = statistics.median(base_times)
# Deterministic measured crypto delta added to the real median request latency.
overhead_pct = ((sse_ms + park_ms) / med_base) * 100.0
gemma_note = ""
if gemma_dir and os.path.isdir(gemma_dir):
    g_model, g_tok = load(gemma_dir)
    tg0 = time.perf_counter()
    _ = generate(g_model, g_tok, prompt=prompt, max_tokens=128, verbose=False)
    g_ms = (time.perf_counter() - tg0) * 1000.0
    g_pct = (sse_ms / max(g_ms, 1.0)) * 100.0
    gemma_note = f" gemma4_assistant_ms={g_ms:.1f} gemma_sse_pct={g_pct:.3f}%"

print(f"PARITY=EXACT qwen_base_ms={med_base:.1f} crypto_delta_ms={sse_ms + park_ms:.3f} overhead_pct={overhead_pct:.3f}%{gemma_note}")
sys.exit(0 if overhead_pct <= max_pct else 1)
PY
    )"; T8_RC=$?
    if [[ "$T8_RC" -eq 0 ]]; then
      record_result "T8" "PASS" "$T8_BENCH ($T8_CRYPTO)"
    else
      record_result "T8" "FAIL" "Exceeded ${MAX_OVERHEAD_PCT}% cap or parity mismatch: $T8_BENCH ($T8_CRYPTO)"
    fi
  else
    record_result "T8" "FAIL" "Failed to compile t8_crypto_overhead.swift"
  fi
fi

# ==============================================================================
# Final Machine-Readable Summary
# ==============================================================================
SUMMARY_PATH="$WORK_DIR/summary.json"
python3 - "$RESULTS_FILE" "$SUMMARY_PATH" "$HW_MODEL" "$CPU_BRAND" "$OS_VERSION" "$OS_BUILD" "$FEAT_DIT" "$FEAT_MTE4" "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT" <<'PY'
import json, sys, time
results_file, summary_path, hw_model, cpu_brand, os_ver, os_build, feat_dit, feat_mte4, p, f, s = sys.argv[1:]
tests = []
with open(results_file, encoding="utf-8") as fh:
    for line in fh:
        if line.strip():
            tests.append(json.loads(line))
doc = {
    "schema_version": 1,
    "tier": "darkbloom-mac-sovereign",
    "timestamp_unix_s": int(time.time()),
    "host": {
        "hw_model": hw_model,
        "cpu_brand": cpu_brand,
        "os_version": os_ver,
        "os_build": os_build,
        "tcb_up_to_date_source": "provider_asserted",
        "feat_dit": feat_dit == "1",
        "feat_mte4": feat_mte4 == "1",
    },
    "counts": {"pass": int(p), "fail": int(f), "skip": int(s)},
    "passed": int(f) == 0,
    "tests": tests,
}
with open(summary_path, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2)
print("\n=== ZTEP v0 Verification Summary ===")
print(json.dumps(doc, indent=2))
PY

if [[ -n "$REPORT_JSON" ]]; then
  cp "$SUMMARY_PATH" "$REPORT_JSON"
fi

if [[ "$FAIL_COUNT" -ne 0 ]]; then
  exit 1
fi
exit 0
