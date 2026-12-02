/// Environment variable scrubbing to prevent library injection, Metal GPU
/// capture/debug wrapper loading, and runtime inspection.

import DarkbloomProcessHardening
import Foundation
import os

private let envLogger = Logger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "security")

/// Canonical pre-Metal and runtime environment scrubber.
///
/// Mirrors `StartupEnvironmentScrubber` (which runs as part of
/// `ProcessStartupHardening.applyAtLaunch()` at the very first statement of
/// `main()` before any Metal/MLX initialization) and provides a pure testable
/// API plus runtime re-scrubbing.
public enum EnvironmentScrubber {
    /// Exact environment variable names always scrubbed via `unsetenv()`.
    public static let dangerousExactVariables: [String] = StartupEnvironmentScrubber.exactVariableNames

    /// Prefixes (`DYLD_*`, `MALLOC_*`, `Malloc*`) whose matching variables are
    /// always scrubbed via `unsetenv()`.
    public static let dangerousPrefixes: [String] = StartupEnvironmentScrubber.forbiddenPrefixes

    /// Returns true if `name` is dangerous and must be scrubbed.
    public static func shouldScrub(_ name: String) -> Bool {
        StartupEnvironmentScrubber.shouldScrub(name)
    }

    /// Returns the sorted names of all variables in `environment` that match
    /// the scrub policy (never returns values).
    public static func matchingVariableNames(in environment: [String: String]) -> [String] {
        StartupEnvironmentScrubber.matchingVariableNames(in: environment)
    }

    /// Scrubs all matching variables from the current process environment via
    /// `unsetenv()`, logging variable names (never values).
    @discardableResult
    public static func scrubAll(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let scrubbed = StartupEnvironmentScrubber.scrubAll(environment: environment)
        for name in scrubbed {
            envLogger.warning("Scrubbing dangerous env var: \(name, privacy: .public)")
        }
        return scrubbed
    }
}

/// Scrub environment variables that could enable library injection, Metal GPU
/// capture/debug wrapping, TLS key logging, or process inspection.
///
/// Called automatically at process entry via `ProcessStartupHardening.applyAtLaunch()`
/// (before any Metal/MLX initialization) and re-invoked during security posture
/// collection as belt-and-suspenders.
public func scrubDangerousEnvironment() {
    _ = EnvironmentScrubber.scrubAll()
}
