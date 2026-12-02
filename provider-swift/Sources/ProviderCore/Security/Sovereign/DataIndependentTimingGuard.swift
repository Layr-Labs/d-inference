import CSovereignHardware
import Foundation

/// ARM64 `PSTATE.DIT` (Data Independent Timing) guard for GoFetch DMP mitigation
/// around sensitive cryptographic private-key operations (X25519, Ed25519,
/// AES-256-GCM).
///
/// On Apple Silicon M3+ (with `hw.optional.arm.FEAT_DIT == 1`), setting
/// `PSTATE.DIT = 1` disables the Data Memory-Dependent Prefetcher (DMP) for the
/// duration of the critical section, eliminating GoFetch-class pointer-chasing
/// key extraction side channels with negligible (~2-cycle) overhead.
///
/// Nested calls safely preserve the outer `PSTATE.DIT` state. On architectures
/// or CPUs without `FEAT_DIT`, the guard executes `body` directly as a no-op.
public enum DataIndependentTimingGuard: Sendable {
    /// True when compiled for Apple Silicon ARM64 and `hw.optional.arm.FEAT_DIT == 1`.
    public static var isHardwareSupported: Bool {
        sovereign_dit_supported()
    }

    /// True when the calling thread currently has `PSTATE.DIT == 1`.
    public static var isActive: Bool {
        sovereign_dit_read() != 0
    }

    /// Executes `body` with `PSTATE.DIT = 1` enabled and restores the prior
    /// `PSTATE.DIT` state on exit (including when `body` throws).
    @inline(__always)
    public static func withDataIndependentTiming<T>(_ body: () throws -> T) rethrows -> T {
        let previousState = sovereign_dit_enter()
        defer { sovereign_dit_leave(previousState) }
        return try body()
    }
}

/// Top-level convenience wrapper executing sensitive private-key operations
/// under ARM64 `PSTATE.DIT = 1` (GoFetch DMP mitigation on M3+).
@inline(__always)
public func withDataIndependentTiming<T>(_ body: () throws -> T) rethrows -> T {
    try DataIndependentTimingGuard.withDataIndependentTiming(body)
}
