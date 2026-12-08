// Copyright © 2026 Eigen Labs.

import Foundation

/// Muse Glimmer 30B runs locally on any Apple Silicon Mac with at least 48 GiB
/// of unified memory (M5 NAX activates automatically at runtime when present).
/// The provider reports `muse_glimmer_v1` only when this gate passes, so
/// smaller or non-Apple-Silicon Macs fail closed in catalog and local
/// eligibility (`ModelRuntimeRequirements`).
public enum MuseGlimmerHardwareRequirement {
    /// Physical unified memory in GiB as `HardwareDetector` reports it; Apple's
    /// "48 GB" configuration is exactly 48 GiB.
    public static let minimumMemoryGiB: UInt64 = 48

    /// Why this Mac may not run Muse Glimmer 30B locally, nil when it may.
    public static func refusal(
        chipFamily: ChipFamily, chipTier: ChipTier, memoryGiB: UInt64
    ) -> String? {
        guard chipFamily == .unknown || memoryGiB < minimumMemoryGiB else { return nil }
        let chip = chipFamily == .unknown
            ? chipFamily.rawValue
            : (chipTier == .base ? chipFamily.rawValue : "\(chipFamily.rawValue) \(chipTier.rawValue)")
        return "Muse Glimmer 30B requires an Apple Silicon Mac with at least \(minimumMemoryGiB) GB "
            + "unified memory; this Mac is \(chip) with \(memoryGiB) GB"
    }

    public static func refusal(hardware: HardwareInfo) -> String? {
        refusal(
            chipFamily: hardware.chipFamily, chipTier: hardware.chipTier,
            memoryGiB: hardware.memoryGb)
    }
}
