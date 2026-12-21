import DarkbloomProcessHardening
import os

private let envLogger = Logger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "security")

/// Scrub environment variables that could enable library injection or debugging.
public func scrubDangerousEnvironment() {
    for name in PreDyldTrampoline.scrubCurrentEnvironmentPOSIX() {
        envLogger.warning("Scrubbing dangerous env var: \(name, privacy: .public)")
    }
}
