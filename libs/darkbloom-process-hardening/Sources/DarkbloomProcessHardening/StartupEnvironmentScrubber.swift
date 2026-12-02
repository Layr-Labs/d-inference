import Darwin
import Foundation

/// Pre-Metal environment scrubber executed as part of `ProcessStartupHardening.applyAtLaunch()`
/// before any Metal, MLX, or TLS subsystem initializes.
///
/// Removing `METAL_CAPTURE_ENABLED`, `MTL_CAPTURE_ENABLED`, `MTL_DEBUG_LAYER`, and related
/// Apple GPU tooling variables via `unsetenv()` prior to `MTLCreateSystemDefaultDevice()`
/// prevents Apple-signed `GPUToolsCapture.framework` / `MetalTools.framework` from wrapping
/// the native `AGX*` device in `CaptureMTLDevice` or `MTLDebugDevice` even under Hardened
/// Runtime (where Library Validation still admits Apple-signed private frameworks).
public enum StartupEnvironmentScrubber {
    /// Exact environment variable names scrubbed unconditionally at process entry.
    public static let exactVariableNames: [String] = [
        // Metal GPU capture / debug / shader-validation wrappers (bypass Library Validation
        // because GPUToolsCapture.framework and MetalTools.framework are Apple-signed).
        "METAL_CAPTURE_ENABLED",
        "MTL_CAPTURE_ENABLED",
        "MTL_DEBUG_LAYER",
        "MTL_SHADER_VALIDATION",
        "METAL_DEVICE_WRAPPER_TYPE",
        "GT_HOST_URL_MTL",
        "GPUTOOLS_CAPTURE_ENABLED",
        "MTL_CAPTURE_TO_FILE",
        "MLX_METAL_DEBUG",
        // TLS key logging defense-in-depth.
        "SSLKEYLOGFILE",
        // Dynamic linker & runtime inspection variables.
        "LD_PRELOAD",
        "NSZombieEnabled",
        "OBJC_DEBUG_POOL_ALLOCATION",
        "CFNETWORK_DIAGNOSTICS",
    ]

    /// Case-sensitive prefixes whose matching environment variables are always scrubbed.
    /// Covers `DYLD_*`, `MALLOC_*`, and Apple's camel-case `Malloc*` diagnostics.
    public static let forbiddenPrefixes: [String] = [
        "DYLD_",
        "MALLOC_",
        "Malloc",
    ]

    private static let exactVariableSet: Set<String> = Set(exactVariableNames)

    /// Returns whether `name` must be scrubbed prior to Metal/MLX initialization.
    public static func shouldScrub(_ name: String) -> Bool {
        if exactVariableSet.contains(name) { return true }
        return forbiddenPrefixes.contains { name.hasPrefix($0) }
    }

    /// Pure helper returning the sorted list of variable names in `environment`
    /// that match the scrub policy (values are never returned or logged).
    public static func matchingVariableNames(in environment: [String: String]) -> [String] {
        environment.keys.filter(shouldScrub).sorted()
    }

    /// Scrubs all matching variables from the current process environment using `unsetenv()`.
    /// Returns the sorted names of variables that were present and scrubbed.
    @discardableResult
    public static func scrubAll(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let targets = matchingVariableNames(in: environment)
        for name in targets {
            unsetenv(name)
        }
        // Belt-and-suspenders: explicitly unset every exact variable even if
        // ProcessInfo's cached dictionary missed a late `setenv` mutation.
        for name in exactVariableNames {
            unsetenv(name)
        }
        return targets
    }
}
