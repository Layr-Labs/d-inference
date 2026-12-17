import Foundation
import MLX
import Testing

@testable import MLXLMCommon
@testable import ProviderCore

@Suite("Segmented production grants: configuration and synthetic envelopes", .serialized)
struct SegmentedProductionGrantTests {
    private let gib: UInt64 = 1 << 30

    @Test func retentionUsesSelectedSegmentAndAdmittedGrant() throws {
        let kind = CBv2LayerKind(attention: .full, headDim: 64, kvHeads: 2, queryHeads: 4)
        let backend = try EngineV2Factory.makeSegmentedPagedBackend(
            admittedGrantBytes: 2 << 30, modelType: "qwen4_moe", layerKinds: [kind], layerDTypes: [.float16],
            schedulerConfig: .init(), maxContextLength: 32_768, maxBufferLength: 1 << 30, environment: [:])
        let config = backend.pool.config
        let target = try #require(config.segmentSizeBytes)
        #expect(config.retainedFreeSegmentBytes == PagedKVPoolConfig.retentionAllowance(
            admittedGrantBytes: 2 << 30, segmentBytes: target, modelType: "qwen4_moe"))
        #expect(config.retainedFreeSegmentBytes <= 512 << 20)
        #expect(backend.pool.bytesMaterialized == 0)
    }

    @Test func smallA3BGrantKeepsSmallSegmentsAndProviderRetention() throws {
        let kind = CBv2LayerKind(attention: .full, headDim: 64, kvHeads: 2, queryHeads: 4)
        for retained in [true, false] {
            let backend = try EngineV2Factory.makeSegmentedPagedBackend(
                admittedGrantBytes: 256 << 20, modelType: "qwen4_moe_text",
                layerKinds: [kind], layerDTypes: [.float16],
                schedulerConfig: .init(soloPrefillStripeTokens: 4096), maxContextLength: 32_768,
                maxBufferLength: 256 << 20,
                environment: [EngineV2Factory.segmentRetentionEnvironmentKey: retained ? "1" : "0"])
            let config = backend.pool.config
            #expect(config.segmentSizeBytes == 64 << 20)
            #expect(config.maxPrefillChunk == 4096)
            #expect(config.retainedFreeSegmentBytes == (retained ? 32 << 20 : 0))
            #expect(config.hostZeroedSegments == retained)
            #expect(backend.pool.bytesMaterialized == 0)
        }
    }

    @Test func qwenB1NoLongerFailsTheEagerPoolMinimumAndStartsWithoutPages() throws {
        for fleet in try SegmentedFleetGeometry.all().prefix(2) {
            // Before: useful-context cap 32768 * 20480 = 640 MiB was below
            // the provider's 1 GiB eager-pool minimum even with a 12 GiB grant.
            #expect(32_768 * fleet.resliceSlot.fp16KVBytesPerToken == 640 << 20)
            let backend = try EngineV2Factory.makeSegmentedPagedBackend(
                admittedGrantBytes: 12 << 30, layerKinds: fleet.kinds, layerDTypes: fleet.dtypes,
                schedulerConfig: .init(maxConcurrentRequests: 1, soloPrefillStripeTokens: fleet.maximumPrefillChunk),
                maxContextLength: fleet.context,
                maxBufferLength: 256 << 20)
            let storage = try #require(backend.pool.segmentStorageSnapshot)
            #expect(storage.grantBytes == 12 << 30)
            #expect(storage.committedBytes == 0 && storage.segmentCount == 0 && storage.addressPages == 0)
            let policy = try #require(Memory.allocationFootprintPolicy())
            let admission = AdmissionV2(layerKinds: fleet.kinds, bytesCapacity: backend.bytesCapacity,
                config: try fleet.admissionConfig(policy: policy), residency: backend.kvResidency)
            try admission.reserve(id: .init(1), additionalTokens: 32_768)
            #expect(admission.bytesReserved > 640 << 20) // normal recurrent + MTP state is included
            admission.releaseAll(id: .init(1))
        }
    }

    @Test func smallGrantAndLargeGrantUseSegmentBoundsRatherThanWholeGrantBuffers() throws {
        let all = try SegmentedFleetGeometry.all()
        let fleet = try #require(all.last)
        for grant in [256 << 20, 24 << 30] {
            let backend = try EngineV2Factory.makeSegmentedPagedBackend(
                admittedGrantBytes: grant, layerKinds: fleet.kinds, layerDTypes: fleet.dtypes,
                schedulerConfig: .init(maxConcurrentRequests: 4, soloPrefillStripeTokens: fleet.maximumPrefillChunk),
                maxContextLength: fleet.context,
                maxBufferLength: 128 << 20)
            #expect(backend.bytesCapacity == grant)
            #expect(backend.pool.bytesMaterialized == 0)
            let admission = AdmissionV2(layerKinds: fleet.kinds, bytesCapacity: grant,
                config: .init(watermarkFraction: 0, layerElementBytes: fleet.dtypes.map(\.size)),
                residency: backend.kvResidency)
            try admission.reserve(id: .init(1), additionalTokens: 17)
            #expect(admission.bytesReserved < grant)
            admission.releaseAll(id: .init(1))
        }
        // A real per-segment buffer limit still refuses even with ample grant.
        #expect(throws: CBv2KVError.self) {
            try EngineV2Factory.makeSegmentedPagedBackend(
                admittedGrantBytes: 24 << 30, layerKinds: fleet.kinds, layerDTypes: fleet.dtypes,
                schedulerConfig: .init(), maxContextLength: fleet.context, maxBufferLength: 1)
        }
    }

    @Test func exactFleetRowsUseNativeDtypesWindowRingsAndNormalQwenMTP() throws {
        let policy = try #require(Memory.allocationFootprintPolicy())
        for fleet in try SegmentedFleetGeometry.all() {
            let config = try fleet.admissionConfig(policy: policy)
            let residency = CBv2PagedKVResidency(config: fleet.poolConfig(grant: 32 << 30))
            let admission = AdmissionV2(layerKinds: fleet.kinds, bytesCapacity: 32 << 30,
                config: config, residency: residency)
            let tokens = 32_768
            let target = try fleet.kinds.enumerated().reduce(0) { total, pair in
                let (index, kind) = pair
                let rows = try #require(residency.residentRows(layer: kind, tokens: tokens))
                return total + rows * 2 * kind.kvHeads * kind.headDim * fleet.dtypes[index].size
            }
            let auxiliary: Int
            if let projection = config.auxiliaryAllocationProjection {
                let projected = projection.bytes(forTokens: tokens)
                auxiliary = try #require(projected)
            } else {
                auxiliary = 0
            }
            #expect(admission.allocatedBytes(forTokens: tokens) == target + config.fixedBytesPerRequest + auxiliary)
            if fleet.id == "gpt-oss-20b" {
                // bf16 rows on every layer: the native rate is the fp16 rate.
                #expect(admission.fullKVBytesPerToken == 24_576)
                #expect(admission.fullKVBytesPerToken == fleet.resliceSlot.fp16KVBytesPerToken)
            }
            if fleet.id == "gemma-4-26b" {
                let window = try #require(fleet.kinds.first)
                let ring = try #require(residency.residentRows(layer: window, tokens: tokens))
                #expect(ring > 1024 && ring < tokens)
                #expect(config.auxiliaryBytesPerToken == 0 && config.fixedBytesPerRequest == 0)
            }
            if let qwen = fleet.qwen {
                let logicalGeneration = try qwen.cbv2RecurrentStateSpec().fixedBytesPerRequest()
                #expect(config.fixedBytesPerRequest >= logicalGeneration * 4)
                #expect(auxiliary > tokens * config.auxiliaryBytesPerToken)
            }
        }
    }

    @Test func fleetB1B2B4Across36_64_128GiBPreservesExactProcessAndSlotBoundaries() throws {
        let policy = try #require(Memory.allocationFootprintPolicy())
        for fleet in try SegmentedFleetGeometry.all() {
            for physicalGiB in [36, 64, 128] {
                let physical = UInt64(physicalGiB) * gib
                // Deliberately synthetic resident weight and OS observations.
                // This tests policy composition, never model fit on a machine.
                let weights = 18 * gib
                let activation = UnifiedMemoryCap.activationFloorBytes(forModelIDs: [fleet.id])
                let cap = min(UnifiedMemoryCap.hardCapBytes(physicalBytes: physical, capFraction: 0.90), physical - 4 * gib)
                let budget = UnifiedMemoryCap.kvBudgetBytes(physicalBytes: physical,
                    residentWeightBytes: weights, activationReserveBytes: activation,
                    configReserveBytes: 4 * gib, capFraction: 0.90)
                let grants = EngineV2KVSizing.resliceGrants(existing: [], newcomer: fleet.resliceSlot,
                    fleetKVBudgetBytes: budget)
                let grant = try #require(grants[fleet.id])
                #expect(UInt64(grant) == cap - weights - activation)
                for batch in [1, 2, 4] {
                    let process = ProcessMemoryLedger(policy: .init(epoch: 0, capBytes: cap, reserveBytes: activation),
                        readUsage: { .init(activeBytes: weights, cacheBytes: 0, systemAvailableBytes: physical - weights) })
                    let owner = EngineProcessMemoryOwner(ledger: process)
                    let admission = AdmissionV2(layerKinds: fleet.kinds, bytesCapacity: grant,
                        config: try fleet.admissionConfig(policy: policy),
                        residency: CBv2PagedKVResidency(config: fleet.poolConfig(grant: grant)), processMemoryOwner: owner)
                    let row = admission.allocatedBytes(forTokens: 4096)
                    #expect(row > 0 && row < Int.max / batch)
                    let exact = row * batch
                    admission.updateBytesCapacity(min(exact - 1, grant))
                    let acceptedRows = min(batch - 1, grant / row)
                    for i in 0..<acceptedRows {
                        try admission.reserve(id: .init(UInt64(i + 1)), additionalTokens: 4096)
                    }
                    #expect(throws: CBv2KVError.self) {
                        try admission.reserve(id: .init(UInt64(acceptedRows + 1)), additionalTokens: 4096)
                    }
                    admission.updateBytesCapacity(min(exact, grant))
                    if exact <= grant {
                        try admission.reserve(id: .init(UInt64(batch)), additionalTokens: 4096)
                        #expect(admission.bytesReserved == exact)
                        #expect(process.snapshot().chargedBytes == UInt64(exact))
                        #expect(process.snapshot().materializedBytes == 0) // no synthetic M credit
                        let competitor = EngineProcessMemoryOwner(ledger: process)
                        try competitor.replaceCharge(budget - UInt64(exact))
                        #expect(process.snapshot().remainingBytes == 0)
                        admission.updateBytesCapacity(grant)
                        #expect(throws: CBv2KVError.self) { try admission.reserve(id: .init(99), additionalTokens: 1) }
                        try competitor.replaceCharge(0)
                        competitor.retire()
                    }
                    for i in 1...batch { admission.releaseAll(id: .init(UInt64(i))) }
                    admission.closeProcessMemoryOwner()
                    #expect(process.snapshot().chargedBytes == 0)
                }
            }
        }
    }
}

extension SegmentedProductionGrantTests {
    @Test func coResidentFairSharesKeepOperatorActivationAndServiceabilityPolicy() throws {
        let fleet = try SegmentedFleetGeometry.all()
        for physicalGiB in [36, 64, 128] {
            let physical = UInt64(physicalGiB) * gib
            for newcomer in fleet.dropFirst() {
                let first = fleet[0]
                let activation = UnifiedMemoryCap.activationFloorBytes(forModelIDs: [first.id, newcomer.id])
                #expect(activation == 11 * gib / 2)
                func budget(weights: UInt64, operatorReserve: UInt64 = 4 << 30) -> UInt64 {
                    UnifiedMemoryCap.kvBudgetBytes(physicalBytes: physical, residentWeightBytes: weights,
                        activationReserveBytes: activation, configReserveBytes: operatorReserve, capFraction: 0.90)
                }
                let alone = EngineV2KVSizing.resliceGrants(existing: [], newcomer: first.resliceSlot,
                    fleetKVBudgetBytes: budget(weights: 12 * gib))
                let together = EngineV2KVSizing.resliceGrants(existing: [first.resliceSlot],
                    newcomer: newcomer.resliceSlot, fleetKVBudgetBytes: budget(weights: 20 * gib))
                let firstShare = try #require(together[first.id])
                let secondShare = try #require(together[newcomer.id])
                #expect(UInt64(firstShare + secondShare) <= budget(weights: 20 * gib))
                #expect(firstShare < (alone[first.id] ?? 0))
                #expect(EngineV2KVSizing.resliceMeetsServiceabilityFloor(together))
                #expect(budget(weights: 20 * gib, operatorReserve: physical / 2) < budget(weights: 20 * gib))
                // The existing floor still refuses a load when every slot
                // cannot retain useful KV, even though segmented init is empty.
                let exhausted = EngineV2KVSizing.resliceGrants(existing: [first.resliceSlot],
                    newcomer: newcomer.resliceSlot,
                    fleetKVBudgetBytes: UnifiedMemoryCap.minimumLoadKVBytes)
                #expect(!EngineV2KVSizing.resliceMeetsServiceabilityFloor(exhausted))
                #expect(!UnifiedMemoryCap.loadIsServeable(
                    measuredLiveKVHeadroomBytes: UnifiedMemoryCap.minimumLoadKVBytes - 1))
                #expect(UnifiedMemoryCap.loadIsServeable(
                    measuredLiveKVHeadroomBytes: UnifiedMemoryCap.minimumLoadKVBytes))
                let restored = EngineV2KVSizing.resliceGrants(existing: [first.resliceSlot], newcomer: nil,
                    fleetKVBudgetBytes: budget(weights: 12 * gib))
                #expect(restored == alone)
            }
        }
        #expect(UnifiedMemoryCap.activationFloorBytes(forModelIDs: ["gpt-oss-20b"]) == 7 * gib / 2)
    }

    @Test func shrinkKeepsNativePhysicalChargeAndRejectsGrowthUntilRetirement() throws {
        let policy = try #require(Memory.allocationFootprintPolicy())
        for fleet in try SegmentedFleetGeometry.all() {
            let process = ProcessMemoryLedger(policy: .init(epoch: 0, capBytes: 32 << 30, reserveBytes: 0),
                readUsage: { .init(activeBytes: 0, cacheBytes: 0, systemAvailableBytes: .max) })
            let owner = EngineProcessMemoryOwner(ledger: process)
            let admission = AdmissionV2(layerKinds: fleet.kinds, bytesCapacity: 16 << 30,
                config: try fleet.admissionConfig(policy: policy),
                residency: CBv2PagedKVResidency(config: fleet.poolConfig(grant: 16 << 30)), processMemoryOwner: owner)
            let floor = admission.bindBackendPhysicalFloor(initialBytes: 0)
            defer { floor.close() }
            try admission.reserve(id: .init(1), additionalTokens: 4096)
            // This is a synthetic native ownership obligation, not a claim
            // that MLX allocated these bytes: M deliberately stays zero.
            let physical = admission.bytesReserved * 2
            try floor.resize(to: physical)
            let held = admission.bytesReserved
            admission.updateBytesCapacity(held / 2)
            #expect(admission.bytesReserved == held)
            #expect(process.snapshot().chargedBytes == UInt64(held))
            #expect(process.snapshot().materializedBytes == 0)
            #expect(throws: CBv2KVError.self) { try admission.reserveTransient(bytes: 1) }
            #expect(throws: CBv2KVError.self) { try floor.resize(to: physical + 1) }
            admission.releaseAll(id: .init(1))
            #expect(admission.bytesReserved == physical)
            floor.release(to: 0)
            #expect(process.snapshot().chargedBytes == 0)
            admission.updateBytesCapacity(16 << 30)
            try admission.reserve(id: .init(2), additionalTokens: 4096)
            admission.releaseAll(id: .init(2))
            admission.closeProcessMemoryOwner()
            #expect(process.snapshot().ownerCount == 0)
        }
    }

    @Test func borrowedStorageAndInvalidGeometryKeepNativeSafetyChecks() throws {
        let owner = CBv2LayerKind(attention: .full, headDim: 64, kvHeads: 2, queryHeads: 4)
        let borrower = CBv2LayerKind(attention: .full, sharesKVWithLayer: 0,
                                    headDim: 64, kvHeads: 2, queryHeads: 4)
        let config = PagedKVPoolConfig(capacityBytes: 1 << 30, maxBufferLength: 128 << 20,
                                      segmentSizeBytes: 64 << 20, layerDTypes: [.bfloat16, .bfloat16])
        let admission = AdmissionV2(layerKinds: [owner, borrower], bytesCapacity: 1 << 30,
            config: .init(watermarkFraction: 0), residency: CBv2PagedKVResidency(config: config))
        #expect(admission.allocatedBytes(forTokens: 17) == 32 * 2 * 2 * 64 * 2)
        let backend = try EngineV2Factory.makeSegmentedPagedBackend(
            admittedGrantBytes: 1 << 30, layerKinds: [owner, borrower], layerDTypes: [.bfloat16, .bfloat16],
            schedulerConfig: .init(), maxContextLength: 131_072, maxBufferLength: 128 << 20)
        #expect(backend.pool.bytesMaterialized == 0)
        #expect(throws: CBv2KVError.self) {
            try EngineV2Factory.makeSegmentedPagedBackend(
                admittedGrantBytes: 1 << 30, layerKinds: [owner, borrower], layerDTypes: [.bfloat16, .float32],
                schedulerConfig: .init(), maxContextLength: 131_072, maxBufferLength: 128 << 20)
        }
        let overflow = CBv2PagedKVResidency(config: config)
        #expect(overflow.residentRows(layer: owner, tokens: Int.max) == nil)
        let badWindow = CBv2LayerKind(attention: .slidingWindow(Int.max), headDim: 64, kvHeads: 2, queryHeads: 4)
        #expect(overflow.residentRows(layer: badWindow, tokens: 1) == nil)
    }
}

extension SegmentedProductionGrantTests {
    @Test func abundantSlotGrantCannotBypassLiveOSAndActivationHeadroom() throws {
        let policy = try #require(Memory.allocationFootprintPolicy())
        for fleet in try SegmentedFleetGeometry.all() {
            let config = try fleet.admissionConfig(policy: policy)
            let residency = CBv2PagedKVResidency(config: fleet.poolConfig(grant: 12 << 30))
            let quote = AdmissionV2(layerKinds: fleet.kinds, bytesCapacity: 12 << 30,
                                    config: config, residency: residency)
            let row = quote.allocatedBytes(forTokens: 4096)
            let activation = UnifiedMemoryCap.activationFloorBytes(forModelIDs: [fleet.id])
            let available = activation + UInt64(row) - 1
            let process = ProcessMemoryLedger(policy: .init(epoch: 0, capBytes: 64 << 30, reserveBytes: activation),
                readUsage: { .init(activeBytes: 18 << 30, cacheBytes: 0, systemAvailableBytes: available) })
            let owner = EngineProcessMemoryOwner(ledger: process)
            let admission = AdmissionV2(layerKinds: fleet.kinds, bytesCapacity: 12 << 30,
                config: config, residency: residency, processMemoryOwner: owner)
            #expect(throws: CBv2KVError.self) { try admission.reserve(id: .init(1), additionalTokens: 4096) }
            #expect(admission.bytesReserved == 0 && process.snapshot().chargedBytes == 0)
            admission.closeProcessMemoryOwner()
        }
    }

    @Test func segmentTailPolicyDefaultsOnWithOffWordRollback() {
        let key = PagedKVBackend.segmentTailEnvironmentKey
        #expect(key == "DARKBLOOM_QWEN4_PAGED_SEGMENT_TAIL")
        func policy(
            _ model: String? = "qwen4_moe_text", length: Int = 131_072,
            gpu: String = "Apple M5 Ultra", grant: Int = 1 << 30,
            segment: Int = 512 << 20, environment: [String: String]
        ) -> PagedKVSegmentTailPolicy {
            PagedKVBackend.segmentTailPolicy(
                modelType: model, maxLength: length, grant: grant,
                segmentSizeBytes: segment, gpu: gpu, environment: environment)
        }
        #expect(policy(environment: [:]) == .boundedQuantum)
        #expect(policy(environment: [key: "1"]) == .boundedQuantum)
        for value in ["0", "false", "no", "off", " OFF ", "\t0\n"] {
            #expect(policy(environment: [key: value]) == .powerOfTwo, "value \(value)")
        }
        #expect(policy("qwen4_moe", environment: [:]) == .boundedQuantum)
        for model in [nil, "gemma4", "qwen3_5", "qwen4_exp", "qwen4_exp_text", "glm5"] {
            #expect(policy(model, environment: [key: "1"]) == .powerOfTwo, "\(model ?? "nil")")
        }
        #expect(policy(gpu: "Apple M4", environment: [key: "1"]) == .powerOfTwo)
        #expect(policy(length: 32_767, environment: [key: "1"]) == .powerOfTwo)
        #expect(policy(length: 32_768, environment: [:]) == .boundedQuantum)
        #expect(policy(grant: (512 << 20) - 1, environment: [key: "1"]) == .powerOfTwo)
        #expect(policy(segment: 64 << 20, environment: [key: "1"]) == .powerOfTwo)
    }

    @Test func retainedSegmentedConstructorCarriesTailPolicyAndLaunchAgentForwardsExactValue() throws {
        let kind = CBv2LayerKind(attention: .full, headDim: 64, kvHeads: 2, queryHeads: 4)
        for (policy, segment) in [
            (PagedKVSegmentTailPolicy.powerOfTwo, 64 << 20),
            (.boundedQuantum, 512 << 20),
        ] {
            let backend = try EngineV2Factory.makeRetainedSegmentedPagedBackend(
                admittedGrantBytes: 1 << 30, layerKinds: [kind], layerDTypes: [.float16],
                chunk: 4096, length: 131_072, maxBufferLength: 1 << 30,
                quantization: nil, nativeLayerIndices: [], residentPrefixCache: nil,
                segmentBytes: segment, segmentTailPolicy: policy,
                environment: [EngineV2Factory.segmentHostZerosEnvironmentKey: "0"])
            #expect(backend.pool.config.segmentSizeBytes == segment)
            #expect(backend.pool.config.segmentTailPolicy == policy)
            #expect(backend.pool.bytesMaterialized == 0)
        }
        let key = PagedKVBackend.segmentTailEnvironmentKey
        for value in ["1", "0", "true"] {
            #expect(
                LaunchAgent.passthroughEnvironment(from: [key: value], injected: [])[key] == value)
        }
        #expect(LaunchAgent.passthroughEnvironment(from: [:], injected: [])[key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: [key: ""], injected: [])[key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"], injected: [key])[key] == nil)
    }

    @Test func realSegmentedFactoryRetentionCarriesResolvedTailPolicy() throws {
        let kind = CBv2LayerKind(attention: .full, headDim: 64, kvHeads: 2, queryHeads: 4)
        let tailKey = PagedKVBackend.segmentTailEnvironmentKey
        let retentionKey = EngineV2Factory.segmentRetentionEnvironmentKey
        func backend(
            device: String, environment: [String: String], modelType: String? = "qwen4_moe_text"
        ) throws -> PagedKVBackend {
            try EngineV2Factory.makeSegmentedPagedBackend(
                admittedGrantBytes: 1 << 30, modelType: modelType,
                layerKinds: [kind], layerDTypes: [.float16],
                schedulerConfig: .init(soloPrefillStripeTokens: 4096), maxContextLength: 131_072,
                maxBufferLength: 1 << 30, environment: environment, deviceName: device)
        }
        let expectedRetained512 = PagedKVPoolConfig.retentionAllowance(
            admittedGrantBytes: 1 << 30, segmentBytes: 512 << 20, modelType: "qwen4_moe_text")
        let bounded = try backend(
            device: "Apple M5 Ultra",
            environment: [retentionKey: "1"])
        #expect(bounded.pool.config.segmentSizeBytes == 512 << 20)
        #expect(bounded.pool.config.segmentTailPolicy == .boundedQuantum)
        #expect(bounded.pool.config.retainedFreeSegmentBytes == expectedRetained512)
        #expect(bounded.pool.config.hostZeroedSegments)
        #expect(bounded.pool.bytesMaterialized == 0)

        let parent = try backend(
            device: "Apple M5 Ultra",
            environment: [tailKey: "0", retentionKey: "1"])
        #expect(parent.pool.config.segmentSizeBytes == 512 << 20)
        #expect(parent.pool.config.segmentTailPolicy == .powerOfTwo)
        #expect(parent.pool.config.retainedFreeSegmentBytes == expectedRetained512)

        let unretained = try backend(
            device: "Apple M5 Ultra",
            environment: [tailKey: "1", retentionKey: "0"])
        #expect(unretained.pool.config.segmentSizeBytes == 512 << 20)
        #expect(unretained.pool.config.segmentTailPolicy == .boundedQuantum)
        #expect(unretained.pool.config.retainedFreeSegmentBytes == 0)

        let unqualified = try backend(
            device: "Apple M3 Ultra",
            environment: [tailKey: "1", retentionKey: "1"])
        #expect(unqualified.pool.config.segmentSizeBytes == 64 << 20)
        #expect(unqualified.pool.config.segmentTailPolicy == .powerOfTwo)
        #expect(unqualified.pool.config.retainedFreeSegmentBytes == 128 << 20)
    }

    @Test func completeCheckpointStorageIdentityBindsTailPolicyAndKeepsParentFingerprintByteIdentical()
        throws
    {
        let dtypes: [DType] = [.float16]
        var config = PagedKVPoolConfig(
            capacityBytes: 1 << 30, maxPrefillChunk: 4096, maxBufferLength: 1 << 30,
            segmentSizeBytes: 512 << 20, layerDTypes: dtypes)
        #expect(config.segmentTailPolicy == .powerOfTwo)
        let parent = try #require(
            CompleteCheckpointStorageIdentity(
                kind: .paged, layerDTypes: dtypes, pagedConfig: config))
        let expectedParentFields: [String: String] = [
            "storage.backend": EngineV2KVBackendKind.paged.rawValue,
            "storage.quantization": "native",
            "storage.dtype.0": EngineV2Factory.pagedPoolDTypeName(dtypes[0]),
            "storage.layerCount": "1",
            "storage.pageSize": String(config.pageSize),
            "storage.nativeOwnerIndices": "",
            "storage.segmentBytes": String(512 << 20),
            "storage.maximumBufferBytes": String(1 << 30),
            "storage.layout": CBv2CompleteCheckpointManifest.pagedLayout,
        ]
        #expect(parent.fingerprintFields == expectedParentFields)
        #expect(parent.fingerprintFields["storage.segmentTailPolicy"] == nil)

        config.segmentTailPolicy = .boundedQuantum
        let bounded = try #require(
            CompleteCheckpointStorageIdentity(
                kind: .paged, layerDTypes: dtypes, pagedConfig: config))
        var expectedBoundedFields = expectedParentFields
        expectedBoundedFields["storage.segmentTailPolicy"] =
            PagedKVSegmentTailPolicy.boundedQuantum.rawValue
        #expect(bounded.fingerprintFields == expectedBoundedFields)

        let mtp = CBv2MTPConfig(
            enabled: false, maxDraftTokens: 3, maxSpeculativeBatch: 2,
            verificationMode: .serialTarget, maxAutomaticRectangularTokens: 0)
        func identity(_ storage: CompleteCheckpointStorageIdentity)
            -> CBv2CompleteCheckpointIdentity?
        {
            PrefixCachePolicy.completeCheckpointIdentity(
                modelAggregateHash: String(repeating: "a", count: 64),
                promptContractID: String(repeating: "b", count: 64),
                binaryHash: String(repeating: "c", count: 64),
                loadedMetallibHash: String(repeating: "d", count: 64),
                osVersion: "macOS test", mtpConfig: mtp, assistantCodecID: nil,
                environment: [:], processEnvironment: [:], storage: storage)
        }
        let parentIdentity = try #require(identity(parent))
        let boundedIdentity = try #require(identity(bounded))
        #expect(parentIdentity.buildID == "88c9623a8221860d9a11b5e211e87973ee1c6b2c9ed404df1271a5ca5661ab58")
        #expect(parentIdentity.numericsFingerprint == "01311c7957a02abb83e35f3b77a3aac0836ba0623dccaa1268eb5839e5da7524")
        #expect(boundedIdentity.buildID == parentIdentity.buildID)
        #expect(boundedIdentity.numericsFingerprint == "b2656b28c97781b8c0224c7f160b5429d3d3605f46bf263f145c834505d6a4de")
        #expect(parentIdentity.numericsFingerprint != boundedIdentity.numericsFingerprint)
    }
}
