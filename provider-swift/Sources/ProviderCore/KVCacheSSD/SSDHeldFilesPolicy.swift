// Copyright © 2026 Eigen Labs.

import Foundation

/// Switches and sizes for new checkpoints that wait in memory (`SSDHeldFiles`).
enum SSDHeldFilesPolicy {
    /// Opt-in (`1`/`true`/`yes`/`on`) until a full budget has given way fast
    /// enough to a program that takes memory at 15 GiB a second. Off, every
    /// admitted checkpoint is written at once.
    static let flag = "DARKBLOOM_PREFIX_CACHE_SSD_HOLD_NEW"
    /// A positive whole number of MiB replaces `defaultCapBytes(physicalMemoryBytes:)`.
    static let capFlag = "DARKBLOOM_PREFIX_CACHE_SSD_HOLD_MAX_MB"
    /// Opt-in: files may also wait where only `smallBudgetBytes` fit, as beside
    /// a third model on a 96 GB Mac. Without it such a Mac writes everything.
    static let smallFlag = "DARKBLOOM_PREFIX_CACHE_SSD_HOLD_SMALL"

    /// Calculated for the busiest tenth of the Macs with long agent
    /// conversations: 256 GB would write 590 GB a day with 24 GiB, 30 with 48.
    static func defaultCapBytes(physicalMemoryBytes: UInt64) -> Int {
        physicalMemoryBytes >= 256 << 30 ? 48 << 30 : 24 << 30
    }
    /// The files may use two thirds of the serving set's KV headroom at most:
    /// a 96 GB Mac with Gemma and Qwen4 has 31 GiB of it.
    static func share(ofHeadroom bytes: UInt64) -> UInt64 { bytes / 3 * 2 }
    /// Below this a busy Mac's files leave before they are read (live files,
    /// both models in one memory: 16 GiB keep 94% of Gemma's hits), so all
    /// stays as with the switch off. An owner's own size may be smaller.
    static let minimumBudgetBytes = 16 << 30
    /// Replayed from live requests, a room of 10.5 GiB beside Gemma and Qwen4
    /// costs Gemma 2.0 points of reused tokens, one of 8 GiB 3.2.
    static let smallBudgetBytes = 10 << 30
    static let minimumOwnBudgetBytes = 1 << 30
    /// Smaller Macs need their memory for other things.
    static let minimumPhysicalBytes: UInt64 = 96 << 30
    /// A file nobody read by then is let go.
    static let unreadSeconds: Int64 = 1_200
    /// How long a model switch may spend writing used files, its unload and its
    /// load together. What is not written by then is let go, so a slow disk
    /// costs saved work and not the time until the new model answers.
    static let settleLimit: Duration = .seconds(3)
    /// A settlement this soon after another one belongs to the same switch.
    static let settlementsShareLimit: Duration = .seconds(15)
    static let sleepSettleLimit: Duration = .seconds(3)
    /// A file with a sign of reuse leaves this much later than one without.
    static let likelyReuseBonusSeconds: Int64 = 240
    /// A file that has to leave goes to disk only if it was read this recently.
    static let warmSeconds: Int64 = 600

    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        PrefixCachePolicy.isGloballyEnabled(environment: environment) && isOn(flag, environment)
    }

    private static func isOn(_ name: String, _ environment: [String: String]) -> Bool {
        let value = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["1", "true", "yes", "on"].contains(value ?? "")
    }

    /// Files wait only while their key ends with the process, as network
    /// serving's does: whatever still waits at a stop could not be read again
    /// anyway. Only me keeps its key, so its caches outlive a restart and every
    /// checkpoint is written at once.
    static func applies(material: SSDCacheKeyMaterial, environment: [String: String]) -> Bool {
        material.ephemeral && isEnabled(environment: environment)
    }

    /// `fleetKVHeadroomBytes`: the unified-memory cap minus resident weights
    /// and the activation reserve, as for `MemoryOnlyPrefixCachePolicy`.
    static func budgetBytes(
        fleetKVHeadroomBytes: UInt64, physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int {
        guard isEnabled(environment: environment) else { return 0 }
        let own = environment[capFlag].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            .flatMap { $0 > 0 && $0 <= Int.max >> 20 ? $0 << 20 : nil }
        guard own != nil || physicalMemoryBytes >= minimumPhysicalBytes else { return 0 }
        let budget = min(own ?? defaultCapBytes(physicalMemoryBytes: physicalMemoryBytes), Int(clamping: share(ofHeadroom: fleetKVHeadroomBytes)))
        let minimum = own != nil ? minimumOwnBudgetBytes : isOn(smallFlag, environment) ? smallBudgetBytes : minimumBudgetBytes
        return budget >= minimum ? budget : 0
    }

    static let longestLook: Duration = .seconds(1)
    /// How soon to look again at what macOS has free: before a program that
    /// takes 30 GiB a second could have used up the spare part, and at least
    /// twenty times a second when there is none.
    static func nextLook(spare: UInt64) -> Duration {
        min(longestLook, max(.milliseconds(50), .milliseconds(Int64(clamping: spare / (30 << 30 / 1_000)))))
    }

    /// Ledger room a new file leaves free for requests, and what stays free
    /// beside the waiting files when other programs need memory.
    static func headroomBytes(budget: Int) -> UInt64 { UInt64(max(0, budget) / 4) }
}
