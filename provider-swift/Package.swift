// swift-tools-version: 6.1

import PackageDescription
import Foundation

// Release builds select the default coordinator, model CDN and install
// identity (BuildEnvironment). The release workflow sets
// DARKBLOOM_RELEASE_ENVIRONMENT. On the dev branch every other build is dev:
// it talks to the DevNet coordinator. On master it is prod.
let releaseEnvironment = ProcessInfo.processInfo.environment["DARKBLOOM_RELEASE_ENVIRONMENT"]
    .flatMap { $0.isEmpty ? nil : $0 } ?? "prod"
precondition(["prod", "dev", "staging", "pentest"].contains(releaseEnvironment),
             "DARKBLOOM_RELEASE_ENVIRONMENT must be prod, dev, staging or pentest")
let buildEnvironmentSwiftSettings: [SwiftSetting]
switch releaseEnvironment {
case "dev": buildEnvironmentSwiftSettings = [.define("DARKBLOOM_ENV_DEV")]
case "staging": buildEnvironmentSwiftSettings = [.define("DARKBLOOM_ENV_STAGING")]
case "pentest": buildEnvironmentSwiftSettings = [.define("DARKBLOOM_ENV_PENTEST")]
default: buildEnvironmentSwiftSettings = []
}

let package = Package(
    name: "DarkbloomProvider",
    // macOS 14 (Sonoma) — matches libs/mlx-swift-lm and libs/mlx-swift declared
    // platforms.
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ProviderCoreFoundation", targets: ["ProviderCoreFoundation"]),
        .library(name: "ProviderCore", targets: ["ProviderCore"]),
        .library(name: "DarkbloomFanCore", targets: ["DarkbloomFanCore"]),
        .library(name: "DarkbloomFanProtocol", targets: ["DarkbloomFanProtocol"]),
        .library(name: "DarkbloomFanService", targets: ["DarkbloomFanService"]),
        .executable(name: "darkbloom", targets: ["darkbloom"]),
        .executable(name: "darkbloom-fan-helper", targets: ["DarkbloomFanHelper"]),
        .executable(name: "darkbloom-enclave", targets: ["DarkbloomEnclaveCLI"]),
        .executable(name: "darkbloom-publish", targets: ["darkbloom-publish"]),
        .executable(name: "darkbloom-apns-relay", targets: ["darkbloom-apns-relay"]),
    ],
    dependencies: [
        .package(path: "../libs/mlx-swift"),
        // Without the SDK's default `FoundationModelsIntegration` trait. No
        // provider code uses its Apple FoundationModels adapter, and the trait
        // would link that adapter, a weak FoundationModels.framework load and
        // the vendored xgrammar C++ (MLXGuidedGeneration) into the binary.
        .package(path: "../libs/mlx-swift-lm", traits: []),
        // Private cluster foundation (slice 1 staging): MLX-free membership
        // protocol module mirrored by the native-pair public control codec.
        // Build-graph only; no serving call site consumes it yet.
        .package(path: "../libs/darkbloom-cluster"),
        .package(path: "../libs/darkbloom-process-hardening"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.4.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "4.0.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.5.0"),
        // swift-transformers 1.3.0 (2026-03-23) is the first release with
        // `TokenizersBackend` in `TokenizerModel.knownTokenizers`, which is
        // the tokenizer-class string emitted by Qwen 3.5 / Qwen3-VL
        // checkpoints (see PR #296). Sticking on 0.1.x makes Qwen 3.5
        // models fail to load with `.unsupportedTokenizer("TokenizersBackend")`.
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.0"),
        // The JSON reader swift-transformers already brings, at the version Package.resolved has: FastTokenizerJSON.
        .package(url: "https://github.com/ibireme/yyjson.git", exact: "0.12.0"),
        // swift-huggingface 0.13.0 isolates the OAuth UI (which imports AppKit
        // for NSApp/NSWindow) in the separate HuggingFaceOAuth product so Hub
        // and Tokenizers link zero AppKit into darkbloom and darkbloom-enclave.
        .package(url: "https://github.com/huggingface/swift-huggingface.git", from: "0.13.0"),
        // Direct pin of the Jinja engine that swift-transformers already vends
        // transitively (same source URL; Package.resolved stays at 2.3.5).
        // ProviderCoreFoundation's template-render self-check compiles model
        // chat templates with the exact engine the runtime tokenizer uses, so
        // "renders here" == "renders at request time". Pure Foundation +
        // OrderedCollections — keeps ProviderCoreFoundation Linux-buildable.
        .package(url: "https://github.com/huggingface/swift-jinja.git", exact: "2.3.6"),
        // EventSource 1.4.x uses a Swift 6.1 traits manifest that enables an
        // AsyncHTTPClient/NIO dependency path in release builds. Xcode 26.4's
        // native SwiftPM builder then drops required transitive C module maps
        // while compiling EventSource. swift-huggingface only needs the core
        // EventSource library here, so pin to the simpler 1.3.0 manifest.
        .package(url: "https://github.com/mattt/EventSource.git", exact: "1.3.0"),
        .package(url: "https://github.com/jedisct1/swift-sodium.git", from: "0.9.1"),
        // TOMLKit 0.6.0 (the latest release) never frees the tree a parse builds; this copy of it does
        // (libs/TOMLKit/README.md).
        .package(path: "../libs/TOMLKit"),
        // Bumped 2.22.0 -> 2.23.0 to satisfy mlx-swift-lm's MLXLMServer
        // target which declares `from: "2.23.0"` (introduced in upstream
        // PR #26, "Add OpenAI-compatible inference server").
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.23.0"),
        // Pinned for the local server's transport and the embedded-channel tests;
        // swift-nio-extras and swift-nio-http2 follow it in Package.resolved.
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.100.0"),
        // Test-only: WebSocket upgrade support so the mock coordinator under
        // Tests/ProviderCoreTests/Helpers can host a `/ws/provider` route.
        .package(url: "https://github.com/hummingbird-project/hummingbird-websocket.git", exact: "2.6.0"),
    ],
    targets: [
        // BuildEnvironment only. ProviderAppAttest and ProviderCore both need
        // the install identity, and ProviderCore re-exports this module.
        .target(
            name: "ProviderBuildEnvironment",
            path: "Sources/ProviderBuildEnvironment",
            swiftSettings: buildEnvironmentSwiftSettings
        ),
        .target(
            name: "ProviderAppAttest",
            dependencies: [
                "ProviderBuildEnvironment",
                .product(name: "Sodium", package: "swift-sodium"),
            ],
            path: "Sources/ProviderAppAttest",
            linkerSettings: [.linkedFramework("DeviceCheck"), .linkedFramework("Security"), .linkedLibrary("bsm")]
        ),
        .testTarget(
            name: "ProviderAppAttestTests",
            dependencies: ["ProviderBuildEnvironment", "ProviderAppAttest"],
            path: "Tests/ProviderAppAttestTests"
        ),
        .target(
            name: "DarkbloomFanCore",
            path: "Sources/DarkbloomFanCore",
            linkerSettings: [.linkedFramework("IOKit")]
        ),
        .target(
            name: "DarkbloomFanProtocol",
            path: "Sources/DarkbloomFanProtocol"
        ),
        // The certificates that may sign Darkbloom code, and the code-signing
        // requirement built from them. Dependency-free: the provider and the
        // root fan helper both link it.
        .target(
            name: "DarkbloomSigningIdentity",
            path: "Sources/DarkbloomSigningIdentity"
        ),
        .testTarget(
            name: "DarkbloomSigningIdentityTests",
            dependencies: ["DarkbloomSigningIdentity"],
            path: "Tests/DarkbloomSigningIdentityTests"
        ),
        .target(
            name: "DarkbloomFanService",
            dependencies: ["DarkbloomFanCore", "DarkbloomFanProtocol", "DarkbloomSigningIdentity"],
            path: "Sources/DarkbloomFanService",
            linkerSettings: [.linkedFramework("Security")]
        ),
        .executableTarget(
            name: "DarkbloomFanHelper",
            dependencies: [
                .product(name: "DarkbloomProcessHardening", package: "darkbloom-process-hardening"),
                "DarkbloomFanCore",
                "DarkbloomFanProtocol",
                "DarkbloomFanService",
            ],
            path: "Sources/DarkbloomFanHelper"
        ),

        // ----------------------------------------------------------------
        // DarkbloomHardwareLoad: sudoless whole-machine load sampling for the
        // desktop control API (per-core CPU, GPU, ANE, memory, best-effort
        // IOReport SoC counters). MLX-free so its tests build in seconds.
        // ----------------------------------------------------------------
        .target(
            name: "DarkbloomHardwareLoad",
            path: "Sources/DarkbloomHardwareLoad",
            linkerSettings: [.linkedFramework("IOKit")]
        ),
        .testTarget(
            name: "DarkbloomHardwareLoadTests",
            dependencies: ["DarkbloomHardwareLoad"],
            path: "Tests/DarkbloomHardwareLoadTests"
        ),

        // ----------------------------------------------------------------
        // ProviderHardwareTelemetry: read-only load, power, thermal and fan
        // telemetry rendered for the provider-local /metrics endpoint. MLX-free
        // so its tests build in seconds.
        // ----------------------------------------------------------------
        .target(
            name: "ProviderHardwareTelemetry",
            dependencies: ["DarkbloomHardwareLoad", "DarkbloomFanCore"],
            path: "Sources/ProviderHardwareTelemetry"
        ),
        .testTarget(
            name: "ProviderHardwareTelemetryTests",
            dependencies: ["ProviderHardwareTelemetry", "DarkbloomHardwareLoad", "DarkbloomFanCore"],
            path: "Tests/ProviderHardwareTelemetryTests"
        ),

        // ----------------------------------------------------------------
        // ProviderCoreFoundation: Linux-buildable subset containing the
        // model hashing primitives (ModelScanner file discovery,
        // WeightHasher) and the registry manifest types. Has NO Apple-
        // only dependencies (no CryptoKit, no os.Logger, no MLX) so it
        // can be linked into `darkbloom-publish` on Linux GCP VMs.
        // ----------------------------------------------------------------
        .target(
            name: "ProviderCoreFoundation",
            dependencies: [
                "ProviderBuildEnvironment",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Jinja", package: "swift-jinja"),
            ],
            path: "Sources/ProviderCoreFoundation"
        ),

        // `sandbox_check` on this process, called through its variadic C
        // prototype (`ProcessSandbox`).
        .target(
            name: "ProviderSandboxCheck",
            path: "Sources/ProviderSandboxCheck",
            publicHeadersPath: "include"
        ),

        // Kernels to compile at the start of a model load (`KernelWarmup`),
        // embedded in the executable by `#embed`.
        .target(
            name: "CKernelLists",
            path: "Sources/CKernelLists",
            exclude: ["qwen4-m5-ultra.jsonl.xz", "qwen4-m5-max.jsonl.xz", "gemma4-m5-ultra.jsonl.xz",
                      "gemma4-m3-ultra.jsonl.xz", "inkling2-m5-ultra.jsonl.xz", "inkling2-m3-ultra.jsonl.xz"],
            publicHeadersPath: "include"
        ),

        .target(
            name: "CSovereignHardware",
            path: "Sources/CSovereignHardware",
            publicHeadersPath: "include"
        ),

        // ----------------------------------------------------------------
        // ProviderCore: shared library that holds protocol, hardware,
        // crypto, models, security, telemetry, coordinator client,
        // batch scheduler, and the main ProviderLoop. Linked by both
        // `darkbloom` (provider CLI) and `darkbloom-enclave` (Secure
        // Enclave helper).
        // ----------------------------------------------------------------
        .target(
            name: "ProviderCore",
            dependencies: [
                "CKernelLists",
                "CSovereignHardware",
                .product(name: "DarkbloomProcessHardening", package: "darkbloom-process-hardening"),
                "DarkbloomSigningIdentity",
                "ProviderAppAttest",
                "ProviderBuildEnvironment",
                "ProviderCoreFoundation",
                "ProviderHardwareTelemetry",
                "ProviderSandboxCheck",
                .product(name: "DarkbloomProcessHardening", package: "darkbloom-process-hardening"),
                .product(name: "DarkbloomClusterProtocol", package: "darkbloom-cluster"),
                .product(name: "DarkbloomClusterProcess", package: "darkbloom-cluster"),
                .product(name: "DarkbloomClusterSecurity", package: "darkbloom-cluster"),
                .product(name: "DarkbloomClusterRemote", package: "darkbloom-cluster"),
                .product(name: "DarkbloomClusterPlacement", package: "darkbloom-cluster"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXLMServer", package: "mlx-swift-lm"),
                .product(name: "Transformers", package: "swift-transformers"),
                // Tokenizer configurations for the prompt token cache.
                .product(name: "Hub", package: "swift-transformers"),
                .product(name: "yyjson", package: "yyjson"),
                .product(name: "Jinja", package: "swift-jinja"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Sodium", package: "swift-sodium"),
                .product(name: "TOMLKit", package: "TOMLKit"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "NIOCore", package: "swift-nio"),
            ],
            path: "Sources/ProviderCore"
        ),

        // ----------------------------------------------------------------
        // ProviderBenchmark: LIGHTWEIGHT benchmark runners that the shipped
        // `darkbloom benchmark` command needs — ModelBenchmark (prefill/decode
        // latency), ThroughputSweep (+ report), and DecodeBandwidthModel.
        // Engines are constructed through the production
        // EngineV2Factory.makeProductionEngine, so the perf gate measures
        // exactly what serving slots run.
        // ----------------------------------------------------------------
        .target(
            name: "ProviderBenchmark",
            dependencies: [
                "ProviderCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            ],
            path: "Sources/ProviderBenchmark"
        ),
        .target(
            name: "ProviderBenchmarkHarness",
            path: "Sources/ProviderBenchmarkHarness"
        ),

        // ----------------------------------------------------------------
        // darkbloom: command-line entry point. Subcommands: serve / start /
        // stop / status / doctor / models / login / logout / benchmark /
        // update / verify (Phase 0 fidelity check).
        //
        // The Swift cutover is CLI-only — the legacy `app/EigenInference/`
        // SwiftUI menu bar app has been deleted from the repo. No in-process
        // GUI integration is planned in this migration.
        // ----------------------------------------------------------------
        .executableTarget(
            name: "darkbloom",
            dependencies: [
                .product(name: "DarkbloomProcessHardening", package: "darkbloom-process-hardening"),
                "DarkbloomFanCore",
                "DarkbloomFanProtocol",
                "DarkbloomFanService",
                "DarkbloomHardwareLoad",
                "ProviderAppAttest",
                "ProviderCore",
                "ProviderBenchmark",
                "ProviderBenchmarkHarness",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/darkbloom"
        ),

        // ----------------------------------------------------------------
        // darkbloom-enclave: small CLI wrapper around the Secure Enclave
        // identity helpers in ProviderCore (the Secure Enclave FFI bridge
        // lives in ProviderCore/Security). install.sh runs its `info`
        // command to check the Secure Enclave identity before the main
        // provider is running. It ships inside Darkbloom.app and install.sh
        // links it as bin/darkbloom-enclave.
        // ----------------------------------------------------------------
        .executableTarget(
            name: "DarkbloomEnclaveCLI",
            dependencies: [
                .product(name: "DarkbloomProcessHardening", package: "darkbloom-process-hardening"),
                "ProviderCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/darkbloom-enclave-cli"
        ),

        // ----------------------------------------------------------------
        // darkbloom-publish: Linux-friendly executable that runs on the
        // GCP publish VM. Subcommands today: `hash` (emit manifest.json
        // for a HuggingFace snapshot directory). Depends only on
        // ProviderCoreFoundation so it can build on Linux without MLX.
        // ----------------------------------------------------------------
        .executableTarget(
            name: "darkbloom-publish",
            dependencies: [
                "ProviderCoreFoundation",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/darkbloom-publish"
        ),
        .executableTarget(name: "darkbloom-apns-relay", path: "Sources/darkbloom-apns-relay"),

        // ----------------------------------------------------------------
        // Tests — protocol round-trip, hardware detection, crypto interop
        // (incl. NaCl-box golden vectors generated by Go), security posture,
        // batch planner, standalone HTTP server, inference engine, and
        // Swift runtime wire contracts.
        // ----------------------------------------------------------------
        .testTarget(
            name: "ServingQualificationTests",
            dependencies: [
                "ProviderCore", "ProviderCoreFoundation",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXLMServer", package: "mlx-swift-lm"),
            ],
            path: "Tests/ServingQualificationTests"
        ),

        // Test-only: prints `provider_sandbox_check_self()` for the process it
        // runs in (`ProcessSandboxFixtureTests`). SwiftPM synthesizes an
        // executable product for it; release builds name their products, so
        // none builds or ships it.
        .executableTarget(
            name: "process-sandbox-check-fixture",
            dependencies: ["ProviderSandboxCheck"],
            path: "Tests/ProcessSandboxCheckFixture"
        ),

        // Test-only: decodes images through ImageIO and prints the XPC services launchd
        // started for its own process (`InProcessImageDecodeTests`). Not a product, so
        // no release build ships it.
        .executableTarget(
            name: "image-decode-service-fixture",
            path: "Tests/ImageDecodeServiceFixture"
        ),

        // Test-only: runs the serve loop's startup collector with boot-settings command
        // results a scenario names, then the loop's own gate and registration report
        // (`BootSettingsCollectorFixtureTests`). Not a product, so no release build
        // ships it.
        .executableTarget(
            name: "boot-settings-collector-fixture",
            dependencies: [
                "ProviderCore",
                .product(name: "DarkbloomProcessHardening", package: "darkbloom-process-hardening"),
            ],
            path: "Tests/BootSettingsCollectorFixture"
        ),

        // Test-only: runs the live Metal capture guard in its own process with a named build
        // environment's rule and the Metal environment the test gives it
        // (`MetalCaptureGuardLiveTests`). Not a product, so no release build ships it.
        .executableTarget(
            name: "metal-capture-guard-fixture",
            dependencies: ["ProviderCore"],
            path: "Tests/MetalCaptureGuardFixture"
        ),

        // Test-only: runs one request-body rewrite, or the SDK's JSON tool-call
        // parser, on bytes from standard input in its own process
        // (`RequestJSONRewriteFixtureTests`), so a value that makes Foundation's
        // JSON writer raise ends the child, not the test run.
        // Not a product, so no release build ships it.
        .executableTarget(
            name: "request-json-rewrite-fixture",
            dependencies: [
                "ProviderCore",
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            ],
            path: "Tests/RequestJSONRewriteFixture"
        ),

        // Test-only stand-in for an installed owner and its native child, run
        // by the native-pair member control tests over the real owner pipe and
        // key prelude. CPU only: no model, mesh or GPU. Not a product, so no
        // release build ships it.
        .executableTarget(
            name: "cluster-member-fixture-child",
            dependencies: [
                .product(name: "DarkbloomClusterBootstrap", package: "darkbloom-cluster"),
                .product(name: "DarkbloomClusterProtocol", package: "darkbloom-cluster"),
                .product(name: "DarkbloomClusterProcess", package: "darkbloom-cluster"),
                .product(name: "DarkbloomClusterRemote", package: "darkbloom-cluster"),
                .product(name: "DarkbloomClusterSecurity", package: "darkbloom-cluster"),
            ],
            path: "Tests/ClusterMemberFixtureChild"
        ),

        .testTarget(
            name: "ProviderCoreTests",
            dependencies: [
                "ProviderAppAttest",
                "ProviderHardwareTelemetry",
                "ProviderCore",
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                "ProviderBenchmark",
                "boot-settings-collector-fixture",
                "metal-capture-guard-fixture",
                "cluster-member-fixture-child",
                "process-sandbox-check-fixture",
                "request-json-rewrite-fixture",
                "image-decode-service-fixture",
                // Exercise the actual pure capability producer in image-policy tests.
                // The normal provider target continues to exclude this runtime.
                .product(name: "DarkbloomClusterRuntime", package: "darkbloom-cluster"),
                .product(name: "DarkbloomProcessHardening", package: "darkbloom-process-hardening"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "HummingbirdTesting", package: "hummingbird"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"),
                // Direct Jinja access for the served-template render
                // regression (Gemma4ServedTemplateRenderTests) — the
                // normalizers under test live in ProviderCore, which
                // ProviderCoreFoundationTests cannot link.
                .product(name: "Jinja", package: "swift-jinja"),
            ],
            path: "Tests/ProviderCoreTests",
            resources: [.copy("Fixtures")]
        ),

        // ----------------------------------------------------------------
        // ProviderCoreFoundationTests — Linux-buildable tests for the
        // hashing primitives, role classification, allow-list regression,
        // subdirectory recursion, and the manifest golden vector.
        // ----------------------------------------------------------------
        .testTarget(
            name: "ProviderCoreFoundationTests",
            dependencies: ["ProviderBuildEnvironment", "ProviderCoreFoundation"],
            path: "Tests/ProviderCoreFoundationTests"
        ),

        .testTarget(
            name: "ProviderBenchmarkHarnessTests",
            dependencies: ["ProviderBenchmarkHarness"],
            path: "Tests/ProviderBenchmarkHarnessTests"
        ),

        .testTarget(
            name: "DarkbloomFanCoreTests",
            dependencies: ["DarkbloomFanCore"],
            path: "Tests/DarkbloomFanCoreTests"
        ),
        .testTarget(
            name: "DarkbloomFanServiceTests",
            dependencies: [
                "DarkbloomFanCore",
                "DarkbloomFanProtocol",
                "DarkbloomFanService",
                "DarkbloomSigningIdentity",
            ],
            path: "Tests/DarkbloomFanServiceTests"
        ),
        .testTarget(
            name: "DarkbloomFanHelperTests",
            dependencies: [
                "DarkbloomFanCore",
                "DarkbloomFanHelper",
                "DarkbloomFanProtocol",
                "DarkbloomFanService",
            ],
            path: "Tests/DarkbloomFanHelperTests"
        ),

        // ----------------------------------------------------------------
        // DarkbloomCLITests — unit tests for the `darkbloom` executable
        // target's pure helpers. The CLI's command types live in the
        // executable target (which uses `@main`, so it is importable via
        // `@testable import darkbloom`). Currently covers the `log` argv
        // builders in LogsCommand.
        // ----------------------------------------------------------------
        .testTarget(
            name: "DarkbloomCLITests",
            dependencies: [
                "darkbloom", "DarkbloomHardwareLoad",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "DarkbloomProcessHardening", package: "darkbloom-process-hardening"),
                .product(name: "HummingbirdTesting", package: "hummingbird"),
            ],
            path: "Tests/DarkbloomCLITests"
        ),

        // ----------------------------------------------------------------
        // DarkbloomPublishTests — exercises the `darkbloom-publish` CLI
        // entrypoint (the `hash` subcommand) end-to-end against a temp
        // snapshot dir: argument validation + manifest.json emission. The
        // manifest-hashing library itself (ManifestBuilder) is covered by
        // ProviderCoreFoundationTests.
        // ----------------------------------------------------------------
        .testTarget(
            name: "DarkbloomPublishTests",
            dependencies: [
                "darkbloom-publish",
                "ProviderCoreFoundation",
            ],
            path: "Tests/DarkbloomPublishTests"
        ),
    ],
    cxxLanguageStandard: .cxx17
)

// Existing correctness suites intentionally exercise DEBUG-only seams. This
// explicit release qualification graph leaves production targets/settings
// unchanged and links only the supervised, opt-in hardware receipt harness.
if ProcessInfo.processInfo.environment["DARKBLOOM_SERVING_QUALIFICATION_BUILD"] == "1" {
    package.targets.removeAll { $0.type == .test && $0.name != "ServingQualificationTests" }
}
