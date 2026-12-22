import Foundation

/// What one Mac detects about itself when asked: its chip and cores as the
/// system names them, its OS build, its memory, what its GPU says it can keep
/// resident, and what the host memory gate would admit right now.
///
/// Nothing here is looked up by machine. It carries no host name, serial
/// number, address, user name or path, so it can be shown, logged and sent to
/// a peer. It is an observation, never an authority: a load is admitted by
/// the load gate on the Mac that loads, whatever a profile said earlier.
public struct ClusterDeviceProfile: Codable, Equatable, Sendable {
    public static let schemaName = "darkbloom_cluster_device_profile_v1"
    public static let maximumEncodedBytes = 16_384

    public let schema: String
    /// `machdep.cpu.brand_string`. A cache key and a label, never a planning input.
    public let chip: String
    public let performanceCores: Int
    public let efficiencyCores: Int
    /// The accelerator's core count when the system publishes it.
    public let gpuCores: Int?
    public let osVersion: String
    public let osBuild: String
    public let physicalMemoryBytes: Int
    /// What the GPU says an application may keep resident on this Mac.
    public let gpuRecommendedWorkingSetBytes: Int
    /// The largest single buffer the GPU accepts.
    public let gpuMaximumBufferBytes: Int
    /// The allocator's limit in a fresh worker process; the load gate's second comparison.
    public let allocatorLimitBytes: Int
    public let memory: ClusterDeviceMemory
    public let power: ClusterDevicePower
    /// `sysctl iogpu.wired_limit_mb` when the operator has set it (nonzero),
    /// in bytes; nil when it is the system default or the profile predates
    /// this field. The owner's planner takes a Mac's capacity from it (Mac B
    /// of the pair this was written on: 107.5 GB by default).
    public let wiredLimitBytes: Int?
    /// The model-free device index (`darkbloom-cluster-plan device --index`),
    /// when the profile was taken with it. With no speed measured for a model,
    /// the ratio of two Macs' indices is what relates their speeds; without it
    /// the planner can only assume equal Macs and split by memory. Nil when not
    /// asked for; omitted from the encoding then.
    public var speedIndex: ClusterDeviceIndex? = nil

    public init(chip: String, performanceCores: Int, efficiencyCores: Int, gpuCores: Int?,
                osVersion: String, osBuild: String, physicalMemoryBytes: Int,
                gpuRecommendedWorkingSetBytes: Int, gpuMaximumBufferBytes: Int, allocatorLimitBytes: Int,
                memory: ClusterDeviceMemory, power: ClusterDevicePower, wiredLimitBytes: Int? = nil) throws {
        schema = Self.schemaName
        self.chip = chip; self.performanceCores = performanceCores; self.efficiencyCores = efficiencyCores
        self.gpuCores = gpuCores; self.osVersion = osVersion; self.osBuild = osBuild
        self.physicalMemoryBytes = physicalMemoryBytes
        self.gpuRecommendedWorkingSetBytes = gpuRecommendedWorkingSetBytes
        self.gpuMaximumBufferBytes = gpuMaximumBufferBytes; self.allocatorLimitBytes = allocatorLimitBytes
        self.memory = memory; self.power = power; self.wiredLimitBytes = wiredLimitBytes
        try validate()
    }

    /// What the GPU keeps resident on this Mac: the wired limit the operator
    /// set, else the system's default, which is what the GPU reports as its
    /// recommended working set. A range whose weights, request state and
    /// attention transient exceed it is ranked after every range that fits.
    public var residentCapacityBytes: Int { wiredLimitBytes ?? gpuRecommendedWorkingSetBytes }

    /// A profile from another Mac is untrusted input: bounded, plain text
    /// labels and counters that cannot contradict each other.
    public func validate() throws {
        func label(_ value: String, _ limit: Int = 96) -> Bool {
            !value.isEmpty && value.utf8.count <= limit
                && value.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value < 127 }
        }
        guard schema == Self.schemaName, label(chip), label(osVersion, 32), label(osBuild, 32),
              (0...1024).contains(performanceCores), (0...1024).contains(efficiencyCores),
              performanceCores + efficiencyCores > 0, gpuCores.map({ (1...4096).contains($0) }) ?? true,
              physicalMemoryBytes > 0, physicalMemoryBytes == memory.physicalMemoryBytes,
              gpuRecommendedWorkingSetBytes >= 0, gpuMaximumBufferBytes >= 0, allocatorLimitBytes >= 0,
              wiredLimitBytes.map({ $0 > 0 && $0 <= physicalMemoryBytes }) ?? true else {
            throw ClusterPlacementError("Device profile is malformed")
        }
        try memory.validate()
        try power.validate()
        if let speedIndex {
            try speedIndex.validate()
            guard speedIndex.chip == chip, speedIndex.osBuild == osBuild else {
                throw ClusterPlacementError("Device profile carries another Mac's speed index")
            }
        }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> ClusterDeviceProfile {
        guard (2...maximumEncodedBytes).contains(data.count) else {
            throw ClusterPlacementError("Device profile is empty or larger than \(maximumEncodedBytes) bytes")
        }
        let value = try JSONDecoder().decode(ClusterDeviceProfile.self, from: data)
        try value.validate()
        return value
    }

    /// The answer for one range: what the load and request gates would need
    /// to admit (`needBytes`), and what the allocator would need to hold.
    public func fit(needBytes: Int, weightsBytes: Int, largestTensorBytes: Int) -> ClusterPlacementFit {
        // The allocator's limit and the GPU's buffer limit are hardware bounds:
        // no amount of freed memory moves them.
        if largestTensorBytes > gpuMaximumBufferBytes {
            return .never(shortBytes: largestTensorBytes - gpuMaximumBufferBytes)
        }
        let allocator = allocatorBytes(weightsBytes: weightsBytes, largestTensorBytes: largestTensorBytes)
        if allocator > allocatorLimitBytes { return .never(shortBytes: allocator - allocatorLimitBytes) }
        return memory.fit(needBytes)
    }

    /// What the memory gate can admit on this Mac at rest: every application
    /// closed and no other model loaded. The gate counts every free page and
    /// every file-backed page (58d7371a), so that is physical memory less
    /// what macOS itself wires (`systemWiredBytes`); the gate's own floor and
    /// loading headroom, inside every need, are the desktop's margin. Only
    /// physical memory enters it: what is wired, cached or running now does
    /// not move it. It never exceeds the allocator's limit either: MLX's
    /// default (at most 95 % of memory) is above it on every Mac, so that
    /// binds only where the limit is lowered, as a bench cap lowers it
    /// (`cappedForBench`), and memory the profile may not give never counts
    /// as fitting. It is the ceiling a split is planned under, not a
    /// promise: the load gate still decides each load on the Mac's own
    /// sample. It assumes the share loads into free pages: a file cache full
    /// of the model's own files is given back page by page while applications
    /// are compressed, and past 512 MiB compressed the gate withdraws all of
    /// it mid-load (`QwenDenseStageLoadPolicy.maximumCompressedSinceFirstSampleBytes`),
    /// so that cache has to be dropped before a load. (Until 2026-11-03
    /// it also kept out the kernel's file-cache minimum, which the gate counts:
    /// 75.6 GiB of a 128 GiB Mac, below what any split of MiMo V2.6 Flash asks
    /// a Mac for and below the GLM ranks a 256 GiB pair serves.)
    public var atRestAdmissibleBytes: Int {
        max(0, min(physicalMemoryBytes - Self.systemWiredBytes(physical: physicalMemoryBytes), allocatorLimitBytes))
    }

    /// What macOS wires on a Mac at rest, by its memory alone: a sixteenth of
    /// physical memory, at least 4 GiB (recorded idle Macs wired 3 % of 256 GiB
    /// and 6 % of 128 GiB).
    static func systemWiredBytes(physical: Int) -> Int { max(4 << 30, physical / 16) }

    /// Whether this Mac's hardware can hold the range at all: the GPU's buffer
    /// limit, the allocator's limit, the whole need (weights, request state,
    /// transients and the gate's headroom) within what its gate admits at rest
    /// (`atRestAdmissibleBytes`), and what the GPU keeps resident
    /// (`gpuResidentBytes`, the planner's `withinGPUWorkingSet` figure; the
    /// whole need when not given) within its limit (`residentCapacityBytes`).
    /// Nothing live (free pages, cached files, other programs) enters it, so
    /// the split chosen from it is the same whatever the Mac is doing when it
    /// is planned, and a Mac at rest can load it.
    public func hardwareFits(needBytes: Int, weightsBytes: Int, largestTensorBytes: Int, gpuResidentBytes: Int? = nil) -> Bool {
        let need = max(memory.minimumAdmissibleBytes, needBytes)
        return largestTensorBytes <= gpuMaximumBufferBytes
            && allocatorBytes(weightsBytes: weightsBytes, largestTensorBytes: largestTensorBytes) <= allocatorLimitBytes
            && need <= atRestAdmissibleBytes && (gpuResidentBytes ?? need) <= residentCapacityBytes
    }

    /// What the allocator would need to hold for a range: its weights, its
    /// largest tensor and this Mac's allocator headroom.
    private func allocatorBytes(weightsBytes: Int, largestTensorBytes: Int) -> Int {
        weightsBytes.clusterSaturatingAdd(largestTensorBytes).clusterSaturatingAdd(memory.allocatorHeadroomBytes)
    }
}

/// The host memory gate's own decision on one sample, reduced to the numbers
/// a planner can carry. Every field is copied from the gate's decision record
/// or is one of the gate's constants as the gate reported it; nothing here is
/// computed by a second formula. `admits` is the gate's comparison.
public struct ClusterDeviceMemory: Codable, Equatable, Sendable {
    /// The gate rule that produced these numbers.
    public let gatePolicy: String
    public let sampledUTC: String
    /// False when the gate would not judge the sample at all (critical
    /// pressure, swap in use under pressure, counters that contradict each
    /// other). Nothing is admitted on such a sample.
    public let judged: Bool
    public let unjudgedReason: String?
    public let physicalMemoryBytes: Int
    public let actualFreeBytes: Int
    /// File cache the gate counts for a decision taken now.
    public let countedFileCacheBytes: Int
    /// Free plus counted: what a decision taken now is compared with.
    public let admissibleNowBytes: Int
    public let fileBackedBytes: Int
    /// The kernel's own file-cache minimum on this sample. It gives cache up
    /// freely down to this and then turns to compressing applications, so
    /// cache below it is not memory a model can be given.
    public let fileCacheReserveBytes: Int
    /// File cache above that minimum: what the kernel would give up before
    /// it touches an application. The gate counts part of it.
    public let fileCacheAboveReserveBytes: Int
    public let anonymousBytes: Int
    public let wiredBytes: Int
    public let compressorBytes: Int
    /// Active plus inactive plus free, as the gate sums them.
    public let pageableBytes: Int
    public let pressureLevel: Int
    public let swapUsedBytes: Int
    /// The gate's constants, as reported by the gate on that Mac.
    public let minimumAdmissibleBytes: Int
    public let minimumTrulyFreeBytes: Int
    public let loadingHeadroomBytes: Int
    public let allocatorHeadroomBytes: Int
    public let loadScratchBytes: Int
    /// The allocator rounds each tensor up to at most this much more.
    public let pageSizeBytes: Int

    public init(gatePolicy: String, sampledUTC: String, judged: Bool, unjudgedReason: String?,
                physicalMemoryBytes: Int, actualFreeBytes: Int, countedFileCacheBytes: Int,
                admissibleNowBytes: Int, fileBackedBytes: Int, fileCacheReserveBytes: Int,
                fileCacheAboveReserveBytes: Int, anonymousBytes: Int, wiredBytes: Int,
                compressorBytes: Int, pageableBytes: Int, pressureLevel: Int, swapUsedBytes: Int,
                minimumAdmissibleBytes: Int, minimumTrulyFreeBytes: Int, loadingHeadroomBytes: Int,
                allocatorHeadroomBytes: Int, loadScratchBytes: Int, pageSizeBytes: Int) {
        self.gatePolicy = gatePolicy; self.sampledUTC = sampledUTC; self.judged = judged
        self.unjudgedReason = unjudgedReason; self.physicalMemoryBytes = physicalMemoryBytes
        self.actualFreeBytes = actualFreeBytes; self.countedFileCacheBytes = countedFileCacheBytes
        self.admissibleNowBytes = admissibleNowBytes; self.fileBackedBytes = fileBackedBytes
        self.fileCacheReserveBytes = fileCacheReserveBytes; self.fileCacheAboveReserveBytes = fileCacheAboveReserveBytes
        self.anonymousBytes = anonymousBytes; self.wiredBytes = wiredBytes
        self.compressorBytes = compressorBytes; self.pageableBytes = pageableBytes
        self.pressureLevel = pressureLevel; self.swapUsedBytes = swapUsedBytes
        self.minimumAdmissibleBytes = minimumAdmissibleBytes; self.minimumTrulyFreeBytes = minimumTrulyFreeBytes
        self.loadingHeadroomBytes = loadingHeadroomBytes; self.allocatorHeadroomBytes = allocatorHeadroomBytes
        self.loadScratchBytes = loadScratchBytes; self.pageSizeBytes = pageSizeBytes
    }

    func validate() throws {
        let counters = [physicalMemoryBytes, actualFreeBytes, countedFileCacheBytes, admissibleNowBytes,
            fileBackedBytes, fileCacheReserveBytes, fileCacheAboveReserveBytes, anonymousBytes, wiredBytes,
            compressorBytes, pageableBytes, swapUsedBytes,
            minimumAdmissibleBytes, minimumTrulyFreeBytes, loadingHeadroomBytes, allocatorHeadroomBytes,
            loadScratchBytes, pressureLevel]
        // A peer's figures are summed only with the overflow reported.
        let admissibleSum = actualFreeBytes.addingReportingOverflow(countedFileCacheBytes)
        guard (1...1_048_576).contains(pageSizeBytes), !gatePolicy.isEmpty, gatePolicy.utf8.count <= 96, sampledUTC.utf8.count <= 64,
              (unjudgedReason?.utf8.count ?? 0) <= 512, counters.allSatisfy({ $0 >= 0 }),
              physicalMemoryBytes > 0, actualFreeBytes <= physicalMemoryBytes,
              pageableBytes <= physicalMemoryBytes, fileBackedBytes <= physicalMemoryBytes,
              anonymousBytes <= physicalMemoryBytes, wiredBytes <= physicalMemoryBytes,
              compressorBytes <= physicalMemoryBytes,
              // The load gate counts all file cache (58d7371a), so the counted part is
              // bounded by the file-backed total, not by the part above the kernel's reserve.
              fileCacheAboveReserveBytes <= fileBackedBytes, countedFileCacheBytes <= fileBackedBytes,
              !admissibleSum.overflow, admissibleNowBytes == admissibleSum.partialValue,
              judged == (unjudgedReason == nil) else {
            throw ClusterPlacementError("Device memory record contradicts itself")
        }
    }

    /// The gate's decision for a requirement, by the gate's own comparisons:
    /// a judged sample, the truly-free floor, the requirement after the floor
    /// against physical memory and against admissible memory.
    public func admits(_ requiredBytes: Int) -> Bool { admits(requiredBytes, having: admissibleNowBytes) }

    /// The same decision once the gate counts no file cache, as it does above normal pressure and, mid-load, once
    /// the load has compressed or swapped out past its limits (`QwenDenseStageLoadPolicy.decide`): free pages alone.
    /// No sample foresees that withdrawal, so a plan made again after the gate refused a share asks this of each
    /// rank first (`ClusterPlacementPolicy.freePagesFirst`). It is this sample's answer: the gate still decides each
    /// load, and free pages can fall while it runs.
    public func admitsOnFreePages(_ requiredBytes: Int) -> Bool { admits(requiredBytes, having: actualFreeBytes) }

    private func admits(_ requiredBytes: Int, having admissible: Int) -> Bool {
        guard judged, requiredBytes >= 0 else { return false }
        let required = max(minimumAdmissibleBytes, requiredBytes)
        return actualFreeBytes >= minimumTrulyFreeBytes && required <= physicalMemoryBytes && admissible >= required
    }

    /// Free pages plus the file cache above the kernel's minimum: what this
    /// Mac can give a model without an application losing memory. The gate
    /// admits on part of it; the rest is the gate's margin, not memory in use.
    public var kernelWouldGiveBytes: Int { actualFreeBytes.clusterSaturatingAdd(fileCacheAboveReserveBytes) }

    /// What this Mac could give with every application closed: everything
    /// pageable except the file cache the kernel keeps for itself. Closing an
    /// application turns its memory into free pages; it does not shrink the
    /// kernel's cache minimum.
    public var withApplicationsClosedBytes: Int { max(0, pageableBytes - min(fileBackedBytes, fileCacheReserveBytes)) }

    /// What a restart could give: everything that is not wired. Closing
    /// applications does not reach this; the kernel's cache minimum stands
    /// between (it shrinks only as memory is wired).
    public var afterRestartBytes: Int { min(physicalMemoryBytes, pageableBytes.clusterSaturatingAdd(compressorBytes)) }

    /// More memory is wired than macOS keeps wired on a Mac at rest (a
    /// quarter of physical memory, several times what the system itself
    /// wires): a running program holds it, a loaded model or another model
    /// server. The answers below count no wired memory as freeable, which is
    /// right for the system's own share; this share comes back when that
    /// program stops, so the plan's words say so instead of "whatever is
    /// freed".
    public var wiredLooksHeldByAProgram: Bool { wiredBytes > physicalMemoryBytes / 4 }

    /// Which answer a requirement gets on this Mac.
    public func fit(_ requiredBytes: Int) -> ClusterPlacementFit {
        if admits(requiredBytes) { return .now }
        let required = max(minimumAdmissibleBytes, requiredBytes)
        if required > physicalMemoryBytes { return .never(shortBytes: required - physicalMemoryBytes) }
        // A sample the gate would not judge says nothing about what is free.
        guard judged else { return .afterApplicationsRelease(bytes: required) }
        // Above normal pressure the gate counts no file cache and lets the kernel drop none for a load
        // (`QwenDenseStageLoadWatch`), so cache the kernel would give is no room: applications have to give memory
        // back first. The gate's other withdrawal, past 512 MiB compressed since a load's first sample, no sample
        // foresees: at normal pressure it refused the 128 GB member's 49.08 GiB share on 2026-11-03, after the part
        // start had read the model into the file cache. Dropping that cache before a load is its remedy.
        let gateCountsCache = countedFileCacheBytes > 0 || fileBackedBytes == 0
        if gateCountsCache, required <= kernelWouldGiveBytes { return .gateCountsLess(bytes: max(0, required - admissibleNowBytes)) }
        if required <= withApplicationsClosedBytes {
            return .afterApplicationsRelease(bytes: required - (gateCountsCache ? kernelWouldGiveBytes : admissibleNowBytes))
        }
        if required <= afterRestartBytes { return .afterRestart(bytes: required - withApplicationsClosedBytes) }
        return .never(shortBytes: required - afterRestartBytes)
    }
}

/// The three things the request gate refuses on besides memory.
public struct ClusterDevicePower: Codable, Equatable, Sendable {
    public let onExternalPower: Bool
    public let lowPowerMode: Bool
    /// `nominal`, `fair`, `serious` or `critical`.
    public let thermalState: String

    public init(onExternalPower: Bool, lowPowerMode: Bool, thermalState: String) {
        self.onExternalPower = onExternalPower; self.lowPowerMode = lowPowerMode; self.thermalState = thermalState
    }

    func validate() throws {
        guard ["nominal", "fair", "serious", "critical"].contains(thermalState) else {
            throw ClusterPlacementError("Device power record names an unknown thermal state")
        }
    }

    /// Mirrors `QwenResidentResourceEnvironment.require`: external power,
    /// normal power mode, thermal state nominal or fair.
    public var admitsExecution: Bool {
        onExternalPower && !lowPowerMode && (thermalState == "nominal" || thermalState == "fair")
    }
}

/// One device's answer to one requirement, best first. The remedies differ,
/// so the answers are kept apart: free pages and countable cache are there
/// now; cache above the kernel's minimum is there but only partly counted by
/// the gate; applications can be closed; the kernel's own cache minimum goes
/// only with a restart.
public enum ClusterPlacementFit: Codable, Equatable, Sendable {
    /// The gate would admit it on the sample in the profile.
    case now
    /// The kernel would give this Mac's file cache above its minimum to the
    /// load without touching an application, and that would be enough; the
    /// gate counts less of that cache than there is, so it refuses, by this
    /// many bytes. The gate's rule refuses here, not the Mac's memory.
    case gateCountsLess(bytes: Int)
    /// Applications would have to release this much first.
    case afterApplicationsRelease(bytes: Int)
    /// Even with every application closed it is this much short, because the
    /// kernel keeps a minimum of file cache: a share of the memory that is not
    /// wired (10/27 on both Macs measured), recomputed as memory is wired, not
    /// lowered by closing applications or by waiting. A restart empties the cache.
    case afterRestart(bytes: Int)
    /// Not on this Mac: short by this much of what is not wired, or beyond
    /// the allocator's or the GPU's own limit.
    case never(shortBytes: Int)

    /// 0 best. A candidate's tier is its worst device's.
    public var tier: Int {
        switch self {
        case .now: return 0
        case .gateCountsLess: return 1
        case .afterApplicationsRelease: return 2
        case .afterRestart: return 3
        case .never: return 4
        }
    }
    public var possible: Bool { tier < 4 }
}

extension Int {
    /// The sum, held at `Int.max` (or `Int.min`) instead of trapping: a peer's
    /// memory figures are untrusted, so a plan sums them only through here
    /// (`validate` refuses a record whose own sum overflows).
    fileprivate func clusterSaturatingAdd(_ other: Int) -> Int {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? (other > 0 ? .max : .min) : sum
    }
}

public struct ClusterPlacementError: Error, CustomStringConvertible, Equatable, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}
