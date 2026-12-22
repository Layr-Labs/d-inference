// swift-tools-version: 6.1
import PackageDescription

// Startup hardening that every shipped Darkbloom executable (provider, enclave
// and fan helpers, cluster worker and planner) runs first in `main`, and the
// read-once `mlx.metallib` image that the provider and the worker give MLX. No
// dependencies, so the MLX-free executables and their parallel test lanes can
// link it.
let package = Package(
    name: "DarkbloomProcessHardening",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DarkbloomProcessHardening", targets: ["DarkbloomProcessHardening"]),
    ],
    targets: [
        .target(name: "DarkbloomProcessHardening"),
        .executableTarget(name: "HardeningProbe", dependencies: ["DarkbloomProcessHardening"],
                          path: "Tests/HardeningProbe"),
        .testTarget(name: "DarkbloomProcessHardeningTests", dependencies: ["DarkbloomProcessHardening", "HardeningProbe"]),
    ]
)
