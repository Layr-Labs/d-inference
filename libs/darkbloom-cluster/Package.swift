// swift-tools-version: 6.1
import PackageDescription

// Private cluster-foundation staging slice 1: membership/protocol identity and
// the authenticated encrypted record channel. MLX-free, macOS 14, default-off:
// no production target depends on this package yet.
let package = Package(
    name: "DarkbloomCluster",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DarkbloomClusterSecurity", targets: ["DarkbloomClusterSecurity"]),
        .library(name: "DarkbloomClusterProtocol", targets: ["DarkbloomClusterProtocol"]),
        .library(name: "DarkbloomClusterBootstrap", targets: ["DarkbloomClusterBootstrap"]),
        .library(name: "DarkbloomClusterProcess", targets: ["DarkbloomClusterProcess"]),
        .library(name: "DarkbloomClusterRemote", targets: ["DarkbloomClusterRemote"]),
        .library(name: "DarkbloomClusterRuntime", targets: ["DarkbloomClusterRuntime"]),
        .library(name: "DarkbloomClusterPlacement", targets: ["DarkbloomClusterPlacement"]),
        // ARCH-05 prototype, default-off and not yet imported by the provider:
        // stage geometry, segmented activation/KV hand-off, stage-aware
        // scheduling, solo fallback and the stage-split exactness oracle.
        .library(name: "DarkbloomClusterStageServing", targets: ["DarkbloomClusterStageServing"]),
        // W2-17 proof harness and receipt schema, also unwired and default-off:
        // runs the offline proof matrix and emits a versioned JSON receipt.
        .library(name: "DarkbloomClusterStageServingProof", targets: ["DarkbloomClusterStageServingProof"]),
        .executable(name: "arch05-stage-lab", targets: ["StageLab"]),
        .executable(name: "arch05-stage-proof-harness", targets: ["StageProofHarness"]),
    ],
    dependencies: [
        // Pinned Darkbloom MLX build (same submodule the provider compiles);
        // used only by the Runtime target, never by the control modules or
        // the provider's normal dependency path.
        .package(path: "../mlx-swift"),
        // Without the SDK's default `FoundationModelsIntegration` trait, as the
        // provider declares it: SwiftPM enables a trait when any dependent
        // does, so a default here would link the FoundationModels adapter and
        // xgrammar into the provider binary.
        .package(path: "../mlx-swift-lm", traits: []),
    ],
    targets: [
        .target(name: "DarkbloomClusterSecurity", dependencies: ["DarkbloomClusterBootstrap"]),
        .target(name: "DarkbloomClusterProtocol"),
        .target(name: "DarkbloomClusterBootstrap"),
        // Placement from detected hardware: device profile, model layout, speed
        // estimate and the planner. Foundation only, so the provider can plan
        // without linking the MLX runtime.
        .target(name: "DarkbloomClusterPlacement", dependencies: ["DarkbloomClusterProtocol"]),
        // Foundation and CryptoKit only: no MLX, no provider linkage. Nothing
        // in the provider or worker imports this target at this stage.
        .target(name: "DarkbloomClusterStageServing"),
        // Foundation and CryptoKit only; depends on the stage-serving prototype
        // and is not imported by any existing target.
        .target(name: "DarkbloomClusterStageServingProof", dependencies: ["DarkbloomClusterStageServing"]),
        .target(name: "DarkbloomClusterProcess", dependencies: ["DarkbloomClusterProtocol"]),
        .target(name: "DarkbloomClusterRemote", dependencies: ["DarkbloomClusterProtocol", "DarkbloomClusterProcess", "DarkbloomClusterBootstrap", "DarkbloomClusterSecurity"]),
        // Staged subset: the model-free closure plus tensor-level
        // verification (safe tensor descriptors/reads, selection, local
        // correctness storage, model parameter layout). No GPU group
        // creation or distributed backend is staged. Qwen loading/resident
        // runtime, Transport and Generation remain unstaged.
        .target(name: "DarkbloomClusterRuntime", dependencies: [
            "DarkbloomClusterProtocol",
            "DarkbloomClusterSecurity",
            "DarkbloomClusterPlacement",
            .product(name: "MLX", package: "mlx-swift"),
            .product(name: "MLXNN", package: "mlx-swift"),
            .product(name: "MLXLLM", package: "mlx-swift-lm"),
            .product(name: "MLXVLM", package: "mlx-swift-lm"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            .product(name: "Cmlx", package: "mlx-swift"),
        ]),
        // `Inputs` holds fixtures the tests read by path (`#filePath`), not bundle resources.
        .testTarget(name: "DarkbloomClusterRuntimeTests", dependencies: ["DarkbloomClusterRuntime", "DarkbloomClusterProtocol", "DarkbloomClusterPlacement"],
                    exclude: ["Inputs"]),
        .testTarget(name: "DarkbloomClusterStageServingTests", dependencies: ["DarkbloomClusterStageServing"]),
        .testTarget(name: "DarkbloomClusterStageServingProofTests", dependencies: ["DarkbloomClusterStageServingProof", "DarkbloomClusterStageServing"]),
        // Offline receipt generator for the ARCH-05 stage-serving prototype:
        //   swift run arch05-stage-lab
        .executableTarget(name: "StageLab", dependencies: ["DarkbloomClusterStageServing"], path: "Sources/StageLab"),
        // Offline proof matrix and JSON receipt generator:
        //   swift run arch05-stage-proof-harness
        .executableTarget(name: "StageProofHarness", dependencies: ["DarkbloomClusterStageServingProof"], path: "Sources/StageProofHarness"),
        // Transport discovery + contract check (single process). Run manually:
        //   swift run cluster-loopback-check
        .executableTarget(name: "cluster-loopback-check", dependencies: [
            "DarkbloomClusterRuntime", "DarkbloomClusterSecurity",
        ], path: "Sources/LoopbackCheck"),
    ]
)
