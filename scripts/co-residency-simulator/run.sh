#!/usr/bin/env bash
# Standalone runner for the modeled co-residency hardware simulator.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PLANNER="$ROOT/provider-swift/Sources/ProviderCore/Inference/Memory/CoResidencyMemoryManager.swift"
SIMULATOR="$ROOT/provider-swift/Sources/ProviderCore/Inference/Memory/CoResidencySimulator.swift"
MAIN="$ROOT/scripts/co-residency-simulator/main.swift"
if [[ ! -f "$PLANNER" || ! -f "$SIMULATOR" || ! -f "$MAIN" ]]; then
  echo "coresidency-simulator: required sources are missing under $ROOT" >&2
  exit 2
fi
TMP="$(mktemp -d "${TMPDIR:-/tmp}/coresidency-sim.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
xcrun swiftc -Onone "$PLANNER" "$SIMULATOR" "$MAIN" -o "$TMP/coresidency-sim"
command="${1:-selftest}"
if [[ "$command" == "receipts" ]]; then
  planner_sha="$(shasum -a 256 "$PLANNER" | awk '{print $1}')"
  simulator_sha="$(shasum -a 256 "$SIMULATOR" | awk '{print $1}')"
  "$TMP/coresidency-sim" receipts "${@:2}" --planner-sha256 "$planner_sha" --simulator-sha256 "$simulator_sha"
else
  "$TMP/coresidency-sim" "$@"
fi
