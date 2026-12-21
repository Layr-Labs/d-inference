#!/bin/bash
set -euo pipefail
task_provider="$(cd "$(dirname "$0")/../.." && pwd)"
task_repo="$(cd "$task_provider/.." && pwd)"
task_cluster="$task_repo/libs/darkbloom-cluster"
task_sources="$task_provider/Sources/ProviderCore"
task_fixtures="$task_provider/Tests/ClusterInstalledSessionChecks"
# The installed-file policy rejects symlinked path components. Resolve the
# temporary root instead of using the checkout, where file-sync services may
# change a fixture's metadata after its identity has been verified.
task_temporary="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
task_build="$(mktemp -d "$task_temporary/cluster-installed-session.XXXXXXXX")"
trap 'rm -rf "$task_build"' EXIT
task_target="$(uname -m)-apple-macos14.0"
task_flags=(-swift-version 6 -warnings-as-errors -target "$task_target")
task_links=(-I "$task_build" -L "$task_build" -Xlinker -rpath -Xlinker "$task_build")

# The installed contract is built with DARKBLOOM_CLUSTER_FIXTURE_ARTIFACTS: a fixture's own files stand for the
# registered artifact its model's qualification records ran (never in a product build).
build_module() {
  local task_name="$1"
  shift
  local task_dependencies=("${task_links[@]}")
  case "$task_name" in
    DarkbloomClusterProcess) task_dependencies+=(-lDarkbloomClusterProtocol) ;;
    DarkbloomClusterSecurity) task_dependencies+=(-lDarkbloomClusterBootstrap) ;;
    DarkbloomClusterRemote) task_dependencies+=(-lDarkbloomClusterProtocol -lDarkbloomClusterProcess -lDarkbloomClusterBootstrap -lDarkbloomClusterSecurity) ;;
    DarkbloomClusterPlacement) task_dependencies+=(-lDarkbloomClusterProtocol) ;;
    InstalledContract) task_dependencies+=(-D DARKBLOOM_CLUSTER_FIXTURE_ARTIFACTS -lDarkbloomClusterProtocol -lDarkbloomClusterPlacement -lDarkbloomClusterProcess -lDarkbloomClusterBootstrap -lDarkbloomClusterRemote -lDarkbloomClusterSecurity -lMLXLMCommon -lProviderCoreFoundation -lDarkbloomProcessHardening) ;;
  esac
  xcrun swiftc "${task_flags[@]}" -emit-library -emit-module -enable-testing \
    -module-name "$task_name" -emit-module-path "$task_build/$task_name.swiftmodule" \
    "${task_dependencies[@]}" "$@" \
    -o "$task_build/lib$task_name.dylib" \
    -Xlinker -install_name -Xlinker "@rpath/lib$task_name.dylib"
}

build_module DarkbloomClusterProtocol "$task_cluster"/Sources/DarkbloomClusterProtocol/*.swift
# The pipe owner asks the request router (DarkbloomClusterPlacement) for each request's route.
build_module DarkbloomClusterPlacement "$task_cluster"/Sources/DarkbloomClusterPlacement/*.swift
build_module DarkbloomClusterBootstrap "$task_cluster"/Sources/DarkbloomClusterBootstrap/*.swift
build_module DarkbloomClusterSecurity "$task_cluster"/Sources/DarkbloomClusterSecurity/*.swift
build_module DarkbloomClusterProcess "$task_cluster"/Sources/DarkbloomClusterProcess/*.swift
build_module DarkbloomClusterRemote "$task_cluster"/Sources/DarkbloomClusterRemote/*.swift
build_module MLXLMCommon "$task_cluster/Tests/ProcessChecks/MLXLMCommonContractValues.swift"
build_module ProviderCoreFoundation "$task_provider/Sources/ProviderCoreFoundation/Manifest.swift"
# The installed helper checks read launch constraints with the startup-hardening module.
build_module DarkbloomProcessHardening "$task_repo"/libs/darkbloom-process-hardening/Sources/DarkbloomProcessHardening/*.swift
# Include the real roster value and credential code, not the unrelated hardware
# profile sampler below it. No Metal device is opened by these CPU checks.
awk '/^\/\/\/ This Mac.s device profile v2/{exit} {print}' \
  "$task_sources/Coordinator/NativePairMemberRoster.swift" > "$task_build/NativePairMemberRoster.swift"
# The plan step's run and the embedded tensor assistant's discovery need the
# whole provider (the provider configuration's MTP mode, the speculative
# decoding store); the full Provider suite compiles them.
task_placement=()
for task_source in "$task_sources"/Inference/Distributed/Placement/*.swift; do
  case "$(basename "$task_source")" in
    ClusterPlacementFlow+Run.swift|ClusterPlacementTensorAssistantSelection.swift) ;;
    *) task_placement+=("$task_source") ;;
  esac
done
build_module InstalledContract \
  "$task_sources/Config/ClusterConfiguration.swift" \
  "$task_sources/Config/ClusterConfigurationCodec.swift" \
  "$task_sources/Config/ClusterGenerationSelection.swift" \
  "$task_sources/Config/ClusterCapabilityRecord.swift" \
  "$task_sources/Config/ClusterConfigurationFiles.swift" \
  "$task_sources/Config/ClusterConfigurationPaths.swift" \
  "$task_sources/Config/ClusterConfigurationStore.swift" \
  "$task_sources/Config/ClusterNativeMemberAttachment.swift" "$task_sources/Config/ClusterLinkControlAttachment.swift" \
  "$task_sources/Config/ClusterPairApproval.swift" \
  "$task_sources/Coordinator/NativePairMemberPolicy.swift" \
  "$task_sources/Coordinator/NativePairMemberInstallation.swift" \
  "$task_build/NativePairMemberRoster.swift" \
  "$task_sources/Protocol/ClusterMembership.swift" \
  "$task_sources/Config/ClusterRuntimeApproval.swift" "$task_sources/Protocol/ClusterRosterRegistration.swift" \
  "$task_fixtures/SpecDecStoreStandIn.swift" \
  "$task_provider/Tests/ClusterInstalledSessionChecks/AttestationSignerStandIn.swift" \
  "$task_sources/Coordinator/NativePairMemberServing.swift" "$task_sources/Coordinator/NativePairMemberPolicy+NativeStart.swift" \
  "$task_sources/Inference/Distributed/Requests/DistributedRequestDeadlineContext.swift" \
  "$task_sources/Inference/Distributed/Requests/DistributedFirstTokenBudgetPolicy.swift" \
  "$task_sources/Inference/Distributed/DistributedResidentExecution.swift" \
  "$task_sources/Inference/Distributed/DistributedPipeExecutionOwner.swift" \
  "$task_sources"/Inference/Distributed/Installed/*.swift \
  "$task_sources/Protocol/ProviderExecutionRole.swift" \
  "$task_sources/Inference/Distributed/Onboarding/ClusterControlLeadership.swift" \
  "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingFlow.swift" \
  "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingFollow.swift" "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingLeaderStep.swift" \
  "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingSoloServing.swift" \
  "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingBrand.swift" \
  "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingStartProgress.swift" \
  "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingPairServing.swift" \
  "$task_sources/Inference/Distributed/Onboarding/ClusterAutomaticSetupHandoff.swift" \
  "$task_sources/Inference/Distributed/Onboarding/DistributedAutomaticBatchAttempt.swift" \
  "$task_sources/Diagnostics/GLM5NextGPULimitEligibility.swift" \
  "${task_placement[@]}" \
  "$task_sources"/Inference/Distributed/LinkControl/*.swift \
  "$task_provider/Tests/ClusterInstalledSessionChecks/ClusterLinkSecureEnclaveSignerStandIn.swift" \
  "$task_sources/Inference/Distributed/Pairing/ClusterPairingStore+Install.swift" \
  "$task_sources/Inference/Distributed/Observability/ClusterObservability.swift" \
  "$task_sources/Inference/Distributed/Observability/ClusterIncidentLog+Install.swift" \
  "$task_provider"/Sources/ProviderBuildEnvironment/*.swift \
  "$task_sources/Inference/Distributed/Observability/ClusterLinkObservability.swift" \
  "$task_sources/Inference/Distributed/Console/ClusterDiagnosticRedaction.swift" \
  "$task_sources"/Inference/Distributed/Diagnostics/ClusterStatusValues.swift \
  "$task_sources"/Inference/Distributed/Diagnostics/ClusterStatusCodec.swift

task_fixture_links=("${task_links[@]}" -lDarkbloomClusterProtocol -lDarkbloomClusterPlacement -lDarkbloomClusterBootstrap \
  -lDarkbloomClusterProcess -lDarkbloomClusterSecurity -lDarkbloomClusterRemote -lMLXLMCommon -lProviderCoreFoundation -lDarkbloomProcessHardening -lInstalledContract)
for task_name in InstalledProbeFixture InstalledProbeFixtureWithoutFeatures InstalledFakeOwner InstalledFakeWorker InstalledOwnerEnvironmentProbe InstalledStdinRecorder InstalledSessionCheck; do
  task_defines=()
  case "$task_name" in
    InstalledProbeFixture) task_inputs=("$task_fixtures/InstalledProbeFixture.swift") ;;
    # The same stand-in built as a worker that predates the progress guard.
    InstalledProbeFixtureWithoutFeatures) task_inputs=("$task_fixtures/InstalledProbeFixture.swift"); task_defines=(-D FIXTURE_WITHOUT_WORKER_FEATURES) ;;
    InstalledFakeOwner) task_inputs=("$task_fixtures/InstalledFixtureIdentity.swift" "$task_fixtures/InstalledFakeOwner.swift") ;;
    InstalledFakeWorker) task_inputs=("$task_fixtures/InstalledFixtureIdentity.swift" "$task_cluster/Tests/ProcessChecks/FakeClusterWorker.swift"); task_defines=(-D FAKE_WORKER_PRELUDE -D INSTALLED_FIXTURE_DATA_PLANE) ;;
    InstalledOwnerEnvironmentProbe) task_inputs=("$task_fixtures/InstalledOwnerEnvironmentProbe.swift") ;;
    InstalledStdinRecorder) task_inputs=("$task_fixtures/InstalledStdinRecorder.swift") ;;
    InstalledSessionCheck) task_inputs=("$task_fixtures/InstalledFixture.swift" "$task_fixtures/InstalledSessionCheck.swift" "$task_fixtures/InstalledDataPlaneCheck.swift" "$task_fixtures/InstalledBatchLanesCheck.swift" "$task_fixtures/InstalledTensorQualificationCheck.swift" "$task_fixtures/AutomaticSetupHandoffCheck.swift" "$task_fixtures/AutomaticSetupTransactionCheck.swift" "$task_fixtures/InstalledLaunchImageCheck.swift" "$task_fixtures/InstalledCodeDirectoryCheck.swift" "$task_fixtures/InstalledHelperSignatureCheck.swift") ;;
  esac
  # The serving link's identity resolver (handshake v3).
  if [ "$task_name" = InstalledSessionCheck ]; then task_inputs+=("$task_fixtures/InstalledLinkIdentityCheck.swift"); fi
  xcrun swiftc "${task_flags[@]}" -parse-as-library "${task_fixture_links[@]}" ${task_defines[@]+"${task_defines[@]}"} \
    "${task_inputs[@]}" -o "$task_build/$task_name"
done

cd "$task_build"
"$task_build/InstalledSessionCheck" "$task_build/InstalledProbeFixture" \
  "$task_build/InstalledFakeOwner" "$task_build/InstalledFakeWorker" "$task_build/InstalledProbeFixtureWithoutFeatures" \
  "$task_build/InstalledStdinRecorder"
