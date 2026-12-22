#!/bin/bash
# Checkpoint verification checks: compiles the model-free Runtime closure
# (stage metadata, manifest schema, verified checkpoint, aligned reader) with
# Swift 6 and warnings as errors, then runs real-file checks: manifest
# agreement/refusal, descriptor pinning, tamper detection, aligned reads,
# EINTR retry, short-read refusal, the weight files' cached pages dropped
# before uncached payload reads, runs that share pages read together, and
# reads checked against the verifying read's chunk digests.
# No model, no GPU, no MLX, no network.
set -euo pipefail
task_root="$(cd "$(dirname "$0")/../.." && pwd)"
source "$task_root/Tests/Support/check-phases.sh"
check_build_directory task_build "${TMPDIR:-/tmp}/cluster-checkpoint.XXXXXX"
target="$(uname -m)-apple-macos14.0"
R="$task_root/Sources/DarkbloomClusterRuntime"
compile_checks() {
  xcrun swiftc -swift-version 6 -warnings-as-errors -target "$target" \
    -emit-library -emit-module -module-name DarkbloomClusterProtocol \
    -emit-module-path "$task_build/DarkbloomClusterProtocol.swiftmodule" \
    "$task_root"/Sources/DarkbloomClusterProtocol/*.swift -o "$task_build/libDarkbloomClusterProtocol.dylib"
  xcrun swiftc -swift-version 6 -warnings-as-errors -target "$target" \
    -I "$task_build" -L "$task_build" -lDarkbloomClusterProtocol \
    -Xlinker -rpath -Xlinker "$task_build" \
    -enable-testing -emit-library -emit-module -module-name DarkbloomClusterRuntimeChecks \
    -emit-module-path "$task_build/DarkbloomClusterRuntimeChecks.swiftmodule" \
    "$R/Support/WorkerJSONScanner.swift" \
    "$R/Support/BoundedProbeInput.swift" \
    "$R/Models/Qwen/Metadata/QwenLayerStageMetadata.swift" \
    "$R/Models/Qwen/Metadata/QwenRoutedExpertStageMetadata.swift" \
    "$R/Models/Qwen/Metadata/QwenLayerStagePlan.swift" \
    "$R/Models/Qwen/Prism/QwenPrismStageConfiguration.swift" \
    "$R/Models/Qwen/Prism/QwenRegisteredPack.swift" \
    "$R/Models/Nemotron/NemotronStageMetadata.swift" \
    "$R/Models/Nemotron/NemotronLayerStagePlan.swift" \
    "$R/Models/Qwen/Metadata/QwenDenseProfileTypes.swift" \
    "$R/Models/Qwen/Resources/QwenLongPrefillTensorBudget.swift" \
    "$R/Support/CanonicalJSON.swift" \
    "$R/Support/ClusterMetadataHashing.swift" \
    "$R/Support/ClusterRuntimeError.swift" \
    "$R/Support/ClusterLoadPhaseClock.swift" \
    "$R/Models/Metadata/LayerStageTensorMetadata.swift" \
    "$R/Models/Metadata/LayerStageStorageConservation.swift" \
    "$R/Models/Metadata/LayerStageCapturedTensorHeaders.swift" \
    "$R/Models/Gemma/Gemma4TextMetadata.swift" \
    "$R/Models/Gemma/Gemma4TensorInventory.swift" \
    "$R/Models/Gemma/Gemma4ArtifactMetadata.swift" \
    "$R/Models/Gemma/Gemma4StageConstructionDescriptor.swift" \
    "$R/Models/Gemma/Gemma4LayerStagePlan.swift" \
    "$R/Checkpoints/CheckpointManifest.swift" \
    "$R/Checkpoints/CheckpointChunkDigests.swift" \
    "$R/Checkpoints/VerifiedCheckpoint.swift" \
    "$R/Checkpoints/CheckpointAlignedReader.swift" \
    "$R/Checkpoints/CheckpointAlignedReadAccounting.swift" \
    "$R/Models/Qwen/Loading/QwenCheckpointManifestPin.swift" \
    -o "$task_build/libDarkbloomClusterRuntimeChecks.dylib"
  xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library -target "$target" \
    -I "$task_build" -L "$task_build" -lDarkbloomClusterRuntimeChecks -lDarkbloomClusterProtocol \
    -Xlinker -rpath -Xlinker "$task_build" \
    "$task_root/Tests/CheckpointChecks/main.swift" \
    "$task_root/Tests/DarkbloomClusterRuntimeTests/CheckpointPayloadCacheCheck.swift" \
    "$task_root/Tests/DarkbloomClusterRuntimeTests/CheckpointStridedReadCheck.swift" -o "$task_build/check"
}
check_phases compile_checks
"$task_build/check"
