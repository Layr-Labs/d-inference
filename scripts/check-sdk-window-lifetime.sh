#!/usr/bin/env bash
# Run from the SDK checkout after building tests, with the same toolchain.
# Require evidence for every suite; a combined regex can hide a missing suite.
set -euo pipefail
runner="$(dirname "$0")/run-nested-suite.sh"
for suite in CBv2ElasticWindowStorageTests CBv2ElasticWindowModelParityTests \
    CBv2ElasticWindowCheckpointTests CBv2WindowLifetimeBackingTests BenchWindowLifetimeConfigurationTests; do
    bash "$runner" "$suite" --no-parallel "$@"
done
