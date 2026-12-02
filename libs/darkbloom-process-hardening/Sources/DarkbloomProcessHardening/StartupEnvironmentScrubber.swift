import Darwin
import Foundation

/// Pre-Metal environment scrubber executed via pure POSIX `environ` + `unsetenv`
/// (zero Foundation `ProcessInfo` allocation) inside `ProcessStartupHardening.applyAtLaunch()`
/// immediately AFTER inherited Mach exception ports are removed.
///
/// Note on efficacy: Metal/MLX/dyld/libmalloc read some variables during image
/// initialization before `main()` runs; scrubbing here prevents lazy reads on
/// first `MTLCreateSystemDefaultDevice()` (empirically verified for
/// `METAL_CAPTURE_ENABLED` / `MTL_CAPTURE_ENABLED` / `MTL_DEBUG_LAYER` on macOS 27)
/// and protects spawned child processes. `MetalCaptureGuard.verifyNativeMetalDevice()`
/// is the fail-closed backstop for anything already loaded before `main()`.
public enum StartupEnvironmentScrubber {
    /// Exact environment variable names scrubbed via `unsetenv()`.
    public static let exactVariableNames: [String] = [
        "METAL_CAPTURE_ENABLED",
        "MTL_CAPTURE_ENABLED",
        "MTL_DEBUG_LAYER",
        "MTL_SHADER_VALIDATION",
        "METAL_DEVICE_WRAPPER_TYPE",
        "GT_HOST_URL_MTL",
        "GPUTOOLS_CAPTURE_ENABLED",
        "MTL_CAPTURE_TO_FILE",
        "MLX_METAL_DEBUG",
        "SSLKEYLOGFILE",
        "LD_PRELOAD",
        "NSZombieEnabled",
        "OBJC_DEBUG_POOL_ALLOCATION",
        "CFNETWORK_DIAGNOSTICS",
    ]

    /// Case-sensitive prefixes whose matching environment variables are scrubbed.
    public static let forbiddenPrefixes: [String] = [
        "DYLD_",
        "MALLOC_",
        "Malloc",
    ]

    private static let exactVariableSet: Set<String> = Set(exactVariableNames)

    /// Returns whether `name` must be scrubbed.
    public static func shouldScrub(_ name: String) -> Bool {
        if exactVariableSet.contains(name) { return true }
        return forbiddenPrefixes.contains { name.hasPrefix($0) }
    }

    /// Pure helper returning the sorted list of variable names in `environment`
    /// that match the scrub policy (values are never returned or logged).
    public static func matchingVariableNames(in environment: [String: String]) -> [String] {
        environment.keys.filter(shouldScrub).sorted()
    }

    /// Pure-POSIX scrub directly over the C `environ` table using `unsetenv()`
    /// without touching Foundation's `ProcessInfo.processInfo.environment`.
    /// Returns the sorted names of variables that were present and unset.
    @discardableResult
    public static func scrubAllPOSIX() -> [String] {
        var matched: [String] = []
        if var cursor = environ {
            while let entry = cursor.pointee {
                if let name = extractEnvKey(entry), shouldScrub(name) {
                    matched.append(name)
                }
                cursor = cursor.advanced(by: 1)
            }
        }
        matched.sort()
        for name in matched {
            unsetenv(name)
        }
        // Belt-and-suspenders: explicitly unset every exact variable name.
        for name in exactVariableNames {
            if getenv(name) != nil {
                if !matched.contains(name) { matched.append(name) }
                unsetenv(name)
            }
        }
        matched.sort()
        return matched
    }

    /// Dictionary-parameterized scrub helper (convenience for callers that
    /// already hold a snapshot; live launch uses `scrubAllPOSIX()`).
    @discardableResult
    public static func scrubAll(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let targets = matchingVariableNames(in: environment)
        for name in targets {
            unsetenv(name)
        }
        for name in exactVariableNames {
            unsetenv(name)
        }
        return targets
    }

    private static func extractEnvKey(_ entry: UnsafeMutablePointer<CChar>) -> String? {
        var len = 0
        while entry[len] != 0 && entry[len] != CChar(UInt8(ascii: "=")) {
            len += 1
        }
        guard len > 0 else { return nil }
        let bytes = UnsafeRawBufferPointer(start: entry, count: len)
        return String(decoding: bytes, as: UTF8.self)
    }
}
