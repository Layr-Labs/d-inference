import Foundation

/// OS memory headroom under the process-start admission policy. Reclaimable
/// pages can belong to other processes or hold files they still read;
/// reclaimability does not guarantee free RAM.
public enum SystemMemory {
    public enum AvailabilityPolicy: String, Sendable {
        case reclaimable
        case freeOnly = "free-only"

        /// Preserve the default when unset. An invalid explicit value fails
        /// toward the stricter policy rather than granting reclaim credit.
        public static func resolve(_ value: String?) -> Self {
            guard let value else { return .reclaimable }
            return Self(rawValue: value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                ?? .freeOnly
        }
    }

    public static let availabilityEnvironmentKey = "DARKBLOOM_MEMORY_AVAILABILITY"
    public static let availabilityPolicy = AvailabilityPolicy.resolve(
        ProcessInfo.processInfo.environment[availabilityEnvironmentKey])

    /// Every live admission consumer uses the same policy. The default
    /// `reclaimable` policy counts the larger of free + inactive pages
    /// (`freeAndInactivePages`) and free pages plus the file-backed page cache
    /// and volatile purgeable pages (`freeAndPageCachePages`), so it never
    /// reports less than free + inactive. The kernel drops clean cache, and
    /// writes back dirty cache, without compressing or swapping any process
    /// memory, so cached model files never block a load even when they are
    /// active pages, which free + inactive counts as used. It returns nil on
    /// sampling failure. `free-only` counts only free pages and returns zero on
    /// failure, so callers' `?? .max` fallback cannot bypass the stricter gate.
    public static func availableBytes() -> UInt64? {
        availableBytes(
            stats: vmStatistics(), pageSize: UInt64(getpagesize()), policy: availabilityPolicy)
    }

    /// Reclaimable OS memory headroom independent of `DARKBLOOM_MEMORY_AVAILABILITY`.
    /// OOM containment uses this directly so `free-only` admission mode (which
    /// counts only raw Mach `free_count`, routinely below 2 GiB on healthy
    /// macOS) cannot trigger false containment shedding or request cancellation.
    /// Returns `nil` when `host_statistics64` fails.
    public static func reclaimableAvailableBytes() -> UInt64? {
        availableBytes(
            stats: vmStatistics(), pageSize: UInt64(getpagesize()), policy: .reclaimable)
    }

    /// Memory the kernel can hand out without compressing or swapping any
    /// process memory (`freeAndPageCachePages`); nil when sampling fails.
    static func freeAndPageCacheBytes() -> UInt64? {
        vmStatistics().map { freeAndPageCachePages($0) * UInt64(getpagesize()) }
    }

    /// `freeAndPageCacheBytes` (free pages alone under `free-only`) as it is
    /// now, read through `sysctl`: `host_statistics64` answers a program that
    /// asks often with figures up to a second old. Nil when a count can't be
    /// read. The kernel offers no such count of inactive pages. Unlike
    /// `vm_statistics64.free_count`, `vm.page_free_count` leaves the
    /// speculative pages out; they are among the file-backed ones. It also
    /// leaves out free pages that can hold memory tags (at most 1/32 of the
    /// memory, `vm_stat`'s "tag-storage free"), so it can only be too low.
    static func currentFreeAndPageCacheBytes(
        policy: AvailabilityPolicy = availabilityPolicy, pages: (String) -> UInt64? = currentPageCount
    ) -> UInt64? {
        guard let free = pages("vm.page_free_count") else { return nil }
        guard policy == .reclaimable else { return free * UInt64(getpagesize()) }
        guard let files = pages("vm.page_pageable_external_count"), let purgeable = pages("vm.page_purgeable_count")
        else { return nil }
        return (free + files + purgeable) * UInt64(getpagesize())
    }

    /// One of the kernel's page counts; they are 4 or 8 bytes wide.
    static func currentPageCount(_ name: String) -> UInt64? {
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 && size > 0 ? value : nil
    }

    /// The live Mach `HOST_VM_INFO64` sample, or nil when sampling fails.
    static func vmStatistics() -> vm_statistics64? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        return result == KERN_SUCCESS ? stats : nil
    }

    /// Pure conversion shared by the live sampler and regression tests. Sums of
    /// the 32-bit Mach page counters cannot overflow; only the byte conversion
    /// can.
    static func availableBytes(
        stats: vm_statistics64?, pageSize: UInt64, policy: AvailabilityPolicy
    ) -> UInt64? {
        guard let stats, pageSize > 0 else {
            return policy == .freeOnly ? 0 : nil
        }
        let pages = switch policy {
        case .freeOnly: UInt64(stats.free_count)
        case .reclaimable: max(freeAndInactivePages(stats), freeAndPageCachePages(stats))
        }
        let (bytes, overflow) = pages.multipliedReportingOverflow(by: pageSize)
        return overflow ? (policy == .freeOnly ? 0 : UInt64.max) : bytes
    }

    /// Free plus inactive pages. Inactive pages include anonymous pages, which
    /// macOS can reclaim only by compressing or swapping them.
    static func freeAndInactivePages(_ stats: vm_statistics64) -> UInt64 {
        UInt64(stats.free_count) + UInt64(stats.inactive_count)
    }

    /// Free pages plus reclaimable page cache, with no anonymous or compressed
    /// memory. Mach partitions pageable pages as `active + inactive +
    /// speculative + throttled == internal_page_count + external_page_count`,
    /// and `free_count` already includes the speculative pages (`vm_stat`
    /// prints "Pages free" as `free_count − speculative_count`). Speculative
    /// pages are file read-ahead, so they sit inside both `free_count` and
    /// `external_page_count`; this sum counts them once. `external_page_count`
    /// is pageable file-backed pages only (wired pages are excluded) and
    /// `purgeable_count` is unwired volatile purgeable pages.
    static func freeAndPageCachePages(_ stats: vm_statistics64) -> UInt64 {
        let free = UInt64(stats.free_count)
        return free - min(free, UInt64(stats.speculative_count))
            + UInt64(stats.external_page_count) + UInt64(stats.purgeable_count)
    }
}
