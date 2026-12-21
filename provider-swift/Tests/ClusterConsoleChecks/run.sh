#!/bin/bash
set -euo pipefail
task_provider="$(cd "$(dirname "$0")/../.." && pwd)"
task_repo="$(cd "$task_provider/.." && pwd)"
task_cluster="$task_repo/libs/darkbloom-cluster"
task_sources="$task_provider/Sources/ProviderCore"
task_fixtures="$task_provider/Tests/ClusterInstalledSessionChecks"
task_checks="$task_provider/Tests/ClusterConsoleChecks"
# The installed-file policy rejects symlinked path components. Resolve the
# temporary root instead of using the checkout, where file-sync services may
# change a fixture's metadata after its identity has been verified.
task_temporary="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
task_build="$(mktemp -d "$task_temporary/cluster-console.XXXXXXXX")"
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

# The two live operations files (the console's and the setup wizard's) are the
# console sources that need the whole provider (the doctor, the provider
# configuration reader and writer, the local endpoint token); the full Provider
# suite compiles them. Everything else is built here.
task_console=()
for task_source in "$task_sources"/Inference/Distributed/Console/*.swift; do
  case "$(basename "$task_source")" in
    ClusterConsoleLiveOperations.swift|ClusterSetupWizardLiveOperations.swift) ;;
    *) task_console+=("$task_source") ;;
  esac
done
# The setup record keeps the derived control leader (pure, Foundation only).
task_console+=("$task_sources/Inference/Distributed/Onboarding/ClusterControlLeadership.swift"
  "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingFlow.swift"
  "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingSoloServing.swift"
  "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingBrand.swift"
  "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingStartProgress.swift"
  "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingFollow.swift" "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingLeaderStep.swift"
  "$task_sources/Inference/Distributed/Onboarding/ClusterOnboardingPairServing.swift")
# The automatic batch setup's adoption transaction checks its replacement with
# the supervisor handoff, which the console never adopts; the installed-session
# checks build both and exercise them.
task_installed=()
for task_source in "$task_sources"/Inference/Distributed/Installed/*.swift; do
  case "$(basename "$task_source")" in
    ClusterAutomaticBatchSetupTransaction.swift) ;;
    *) task_installed+=("$task_source") ;;
  esac
done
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

build_module DarkbloomClusterProtocol "$task_cluster"/Sources/DarkbloomClusterProtocol/*.swift
build_module DarkbloomClusterPlacement "$task_cluster"/Sources/DarkbloomClusterPlacement/*.swift
build_module DarkbloomClusterBootstrap "$task_cluster"/Sources/DarkbloomClusterBootstrap/*.swift
build_module DarkbloomClusterSecurity "$task_cluster"/Sources/DarkbloomClusterSecurity/*.swift
build_module DarkbloomClusterProcess "$task_cluster"/Sources/DarkbloomClusterProcess/*.swift
build_module DarkbloomClusterRemote "$task_cluster"/Sources/DarkbloomClusterRemote/*.swift
build_module MLXLMCommon "$task_cluster/Tests/ProcessChecks/MLXLMCommonContractValues.swift"
build_module ProviderCoreFoundation "$task_provider/Sources/ProviderCoreFoundation/Manifest.swift"
# The installed helper checks read launch constraints with the startup-hardening module.
build_module DarkbloomProcessHardening "$task_repo"/libs/darkbloom-process-hardening/Sources/DarkbloomProcessHardening/*.swift
build_module InstalledContract \
  "$task_sources/Config/ClusterConfiguration.swift" \
  "$task_sources/Config/ClusterConfigurationCodec.swift" \
  "$task_sources/Config/ClusterConfigurationFiles.swift" \
  "$task_sources/Config/ClusterConfigurationPaths.swift" \
  "$task_sources/Config/ClusterConfigurationStore.swift" \
  "$task_sources/Config/ClusterNativeMemberAttachment.swift" "$task_sources/Config/ClusterLinkControlAttachment.swift" \
  "$task_sources/Config/ClusterPairApproval.swift" \
  "$task_sources/Config/ClusterRuntimeApproval.swift" "$task_sources/Protocol/ClusterRosterRegistration.swift" \
  "$task_sources/Inference/Distributed/Membership/ClusterApproval/ClusterApprovalFallback.swift" \
  "$task_sources/Diagnostics/GLM5NextGPULimitEligibility.swift" \
  "$task_fixtures/SpecDecStoreStandIn.swift" \
  "$task_sources/Coordinator/NativePairMemberServing.swift" "$task_fixtures/AttestationSignerStandIn.swift" \
  "$task_sources/Coordinator/NativePairMemberPolicy+NativeStart.swift" \
  "$task_sources/Config/ClusterGenerationSelection.swift" \
  "$task_sources/Config/ClusterCapabilityRecord.swift" \
  "$task_sources/Coordinator/NativePairMemberPolicy.swift" \
  "$task_sources/Inference/Distributed/Requests/DistributedRequestDeadlineContext.swift" \
  "$task_sources/Inference/Distributed/Requests/DistributedFirstTokenBudgetPolicy.swift" \
  "$task_sources/Inference/Distributed/DistributedResidentExecution.swift" \
  "$task_sources/Inference/Distributed/DistributedPipeExecutionOwner.swift" \
  "${task_installed[@]}" \
  "$task_sources/Protocol/ProviderExecutionRole.swift" \
  "$task_sources"/Inference/Distributed/LinkControl/*.swift \
  "$task_provider/Tests/ClusterInstalledSessionChecks/ClusterLinkSecureEnclaveSignerStandIn.swift" \
  "$task_sources/Inference/Distributed/Observability/ClusterObservability.swift" \
  "$task_sources/Inference/Distributed/Observability/ClusterIncidentLog+Install.swift" \
  "$task_provider"/Sources/ProviderBuildEnvironment/*.swift \
  "$task_sources/Inference/Distributed/Observability/ClusterLinkObservability.swift" \
  "${task_placement[@]}" \
  "$task_sources"/Inference/Distributed/Diagnostics/ClusterStatusValues.swift \
  "$task_sources"/Inference/Distributed/Diagnostics/ClusterStatusCodec.swift \
  "$task_sources"/Inference/Distributed/Diagnostics/ClusterStatusDiscovery.swift \
  "$task_sources"/Inference/Distributed/Diagnostics/ClusterStatusClient.swift \
  "$task_sources"/Inference/Distributed/Diagnostics/ClusterDeviceJournalObservation.swift \
  "$task_sources"/Inference/Distributed/Diagnostics/ClusterDiagnosticsReport.swift \
  "$task_sources"/Inference/Distributed/Diagnostics/ClusterInstalledMetadataChecks.swift \
  "$task_sources"/Inference/Distributed/Diagnostics/ClusterDeviceRecovery.swift \
  "$task_sources"/Inference/Distributed/Diagnostics/Link/*.swift \
  "${task_console[@]}" \
  "$task_sources/Inference/Distributed/Pairing/ClusterPairingStore+Install.swift" \
  "$task_sources/Inference/Distributed/Onboarding/ClusterModelProvisioning.swift" \
  "$task_sources/Inference/Distributed/Onboarding/ClusterModelProvisioningLink.swift"

task_fixture_links=("${task_links[@]}" -lDarkbloomClusterProtocol -lDarkbloomClusterPlacement -lDarkbloomClusterBootstrap \
  -lDarkbloomClusterProcess -lDarkbloomClusterSecurity -lDarkbloomClusterRemote -lMLXLMCommon -lProviderCoreFoundation -lDarkbloomProcessHardening -lInstalledContract)
for task_name in InstalledProbeFixture InstalledFakeOwner InstalledFakeWorker ConsoleSessionStandIn ClusterConsoleCheck; do
  task_defines=()
  case "$task_name" in
    InstalledProbeFixture) task_inputs=("$task_fixtures/InstalledProbeFixture.swift") ;;
    InstalledFakeOwner) task_inputs=("$task_fixtures/InstalledFixtureIdentity.swift" "$task_fixtures/InstalledFakeOwner.swift") ;;
    InstalledFakeWorker) task_inputs=("$task_fixtures/InstalledFixtureIdentity.swift" "$task_cluster/Tests/ProcessChecks/FakeClusterWorker.swift"); task_defines=(-D FAKE_WORKER_PRELUDE) ;;
    # The stand-in for `darkbloom start --local --distributed`: the real
    # installed session over the fabricated owner and worker children.
    ConsoleSessionStandIn) task_inputs=("$task_fixtures/InstalledFixture.swift" "$task_checks/StandIn/ConsoleSessionStandIn.swift") ;;
    ClusterConsoleCheck) task_inputs=("$task_fixtures/InstalledFixture.swift" "$task_checks"/*.swift) ;;
  esac
  xcrun swiftc "${task_flags[@]}" -parse-as-library "${task_fixture_links[@]}" ${task_defines[@]+"${task_defines[@]}"} \
    "${task_inputs[@]}" -o "$task_build/$task_name"
done

cd "$task_build"
"$task_build/ClusterConsoleCheck" "$task_build/InstalledProbeFixture" "$task_build/InstalledFakeOwner" \
  "$task_build/InstalledFakeWorker" "$task_build/ConsoleSessionStandIn" "$task_repo/handoff/TUI-wiring.md" \
  "$task_cluster/Sources/DarkbloomClusterProtocol/ClusterRuntimeCapability.swift"
