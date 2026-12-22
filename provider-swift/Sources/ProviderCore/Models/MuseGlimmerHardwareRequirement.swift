// Copyright © 2026 Eigen Labs.

import Foundation
import Metal

/// Muse Glimmer 30B network serving requires an Apple M5 Ultra with at least
/// 96 GiB of unified memory: the Mac its row-exact kernels, numerics profile
/// and admission floors were qualified on. The provider reports
/// `muse_glimmer_v1` on the registration and attestation wire ONLY when this
/// gate passes, so non-M5-Ultra Macs never fail coordinator attestation or
/// advertise Muse Glimmer to the network pool (`ModelRuntimeRequirements`).
///
/// Both the hardware report (`machdep.cpu.brand_string` + physical memory) and
/// the Metal device the runtime would use must qualify.
public enum MuseGlimmerHardwareRequirement {
    public static let metalDeviceName = "Apple M5 Ultra"
    /// Physical unified memory in GiB as `HardwareDetector` reports it; Apple's
    /// "96 GB" configuration is exactly 96 GiB.
    public static let minimumMemoryGiB: UInt64 = 96

    /// Why this Mac may not serve Muse Glimmer on the network, nil when it may.
    /// The Metal device is read only once the hardware report names an M5 Ultra
    /// with at least `minimumMemoryGiB` of unified memory.
    public static func refusal(
        chipFamily: ChipFamily, chipTier: ChipTier, memoryGiB: UInt64, metalDeviceName: () -> String?
    ) -> String? {
        let chip = chipTier == .base ? chipFamily.rawValue : "\(chipFamily.rawValue) \(chipTier.rawValue)"
        guard chipFamily == .m5, chipTier == .ultra, memoryGiB >= minimumMemoryGiB else {
            return "Muse Glimmer 30B requires an \(Self.metalDeviceName) with at least \(minimumMemoryGiB) GB "
                + "unified memory; this Mac is \(chip) with \(memoryGiB) GB"
        }
        let device = metalDeviceName()
        guard device == Self.metalDeviceName else {
            return "Muse Glimmer 30B requires an \(Self.metalDeviceName) with at least \(minimumMemoryGiB) GB "
                + "unified memory; this Mac's Metal device is "
                + (device.map { "\"\($0)\"" } ?? "unavailable")
        }
        return nil
    }

    public static func refusal(hardware: HardwareInfo, metalDeviceName: () -> String? = liveMetalDeviceName) -> String? {
        refusal(
            chipFamily: hardware.chipFamily, chipTier: hardware.chipTier,
            memoryGiB: hardware.memoryGb, metalDeviceName: metalDeviceName)
    }

    /// The system default Metal device's name, the device MLX runs on.
    public static func liveMetalDeviceName() -> String? {
        MTLCreateSystemDefaultDevice()?.name
    }
}

/// Separate local-only hardware check for Muse Glimmer 30B (`--local` / Desktop
/// Studio / local-only catalog downloads). Intentionally NOT a
/// `ProviderRuntimeCapability` and never serialized onto the coordinator
/// registration or attestation wire.
public enum MuseGlimmerLocalHardwareRequirement {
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
        if let reason = refusal(
            chipFamily: hardware.chipFamily, chipTier: hardware.chipTier,
            memoryGiB: hardware.memoryGb) { return reason }
        // Match the inference budget of a minimum-spec Mac after the detector's OS reserve.
        let minimumBudget = minimumMemoryGiB - osMemoryReserveGB
        guard hardware.memoryAvailableGb >= minimumBudget else {
            return "Muse Glimmer needs at least \(minimumBudget) GiB of inference memory"
        }
        return nil
    }
}
