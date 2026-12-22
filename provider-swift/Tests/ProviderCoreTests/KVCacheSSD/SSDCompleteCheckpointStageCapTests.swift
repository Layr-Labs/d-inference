import Foundation
import Testing
@testable import ProviderCore

@Suite("Complete-checkpoint stage cap by physical memory")
struct SSDCompleteCheckpointStageCapTests {
    private static let gib: UInt64 = 1 << 30

    @Test("below the large-memory threshold the general defaults apply",
          arguments: [UInt64(16), 24, 36, 47])
    func smallMemoryKeepsDefaults(memoryGiB: UInt64) {
        let memory = memoryGiB * Self.gib
        #expect(SSDPrefixCachePolicy.completeCheckpointMaxStageBytes(environment: [:], physicalMemoryBytes: memory)
            == SSDPrefixCachePolicy.defaultMaxStageBytes)
        #expect(SSDPrefixCachePolicy.completeCheckpointMaxStageMillis(environment: [:], physicalMemoryBytes: memory)
            == SSDPrefixCachePolicy.defaultMaxStageMillis)
    }

    @Test("large-memory Macs default to a deeper complete-checkpoint cap",
          arguments: [UInt64(48), 64, 96])
    func largeMemoryRaisesDefaults(memoryGiB: UInt64) {
        let memory = memoryGiB * Self.gib
        #expect(SSDPrefixCachePolicy.completeCheckpointMaxStageBytes(environment: [:], physicalMemoryBytes: memory)
            == SSDPrefixCachePolicy.largeMemoryCompleteCheckpointStageBytes)
        #expect(SSDPrefixCachePolicy.completeCheckpointMaxStageMillis(environment: [:], physicalMemoryBytes: memory)
            == SSDPrefixCachePolicy.largeMemoryCompleteCheckpointStageMillis)
    }

    @Test("128 GiB and larger Macs can opt into 16 GiB under the same time cap",
          arguments: [UInt64(128), 192, 512])
    func elevatedMemoryOptIn(memoryGiB: UInt64) {
        let memory = memoryGiB * Self.gib
        for env in [[:], [SSDPrefixCachePolicy.elevatedStageFlag: "0"]] {
            #expect(SSDPrefixCachePolicy.completeCheckpointMaxStageBytes(environment: env, physicalMemoryBytes: memory)
                == (memoryGiB >= 256 ? 12 << 30 : SSDPrefixCachePolicy.largeMemoryCompleteCheckpointStageBytes))
        }
        #expect(SSDPrefixCachePolicy.completeCheckpointMaxStageBytes(environment: [SSDPrefixCachePolicy.elevatedStageFlag: "1"], physicalMemoryBytes: memory)
            == SSDPrefixCachePolicy.elevatedMemoryCompleteCheckpointStageBytes)
        #expect(SSDPrefixCachePolicy.completeCheckpointMaxStageMillis(environment: [:], physicalMemoryBytes: memory)
            == SSDPrefixCachePolicy.largeMemoryCompleteCheckpointStageMillis)
    }

    @Test("checkpoint-only override, general fallback and 256 GiB boundary")
    func checkpointCapBoundary() {
        let memory: UInt64 = 256 << 30
        let checkpoint = SSDPrefixCachePolicy.checkpointMaxStageMBFlag
        let general = SSDPrefixCachePolicy.maxStageMBFlag
        func cap(_ env: [String: String], _ bytes: UInt64) -> Int {
            SSDPrefixCachePolicy.completeCheckpointMaxStageBytes(environment: env, physicalMemoryBytes: bytes)
        }
        #expect(cap([:], memory - 1) == 7 << 30)
        #expect(cap([:], memory) == 12 << 30)
        #expect(cap([checkpoint: "7168", general: "512"], memory) == 7 << 30)
        #expect(cap([checkpoint: "0", general: "512"], memory) == 512 << 20)
        #expect(SSDPrefixCachePolicy.maxStageBytes(environment: [checkpoint: "7168"]) == 1 << 30)
    }

    @Test("the time cap admits a full-size file at the conservative estimate rate")
    func timeCapAdmitsByteCap() {
        // The store's time check sees the payload plus its 1 MiB file-framing allowance.
        #expect(SSDPrefixCachePolicy.estimatedStageMillis(
            bytes: SSDPrefixCachePolicy.elevatedMemoryCompleteCheckpointStageBytes + (1 << 20))
            <= SSDPrefixCachePolicy.largeMemoryCompleteCheckpointStageMillis)
    }

    @Test("a 400K Qwen4 MTP complete checkpoint fits the 128 GiB and 512 GiB tiers")
    func qwen4CompleteCheckpointFitsElevatedTier() {
        // Target KV 20,480 + QSA sidecar 3,320 + MTP history 16,388 bytes per token.
        let packedBytes = (20_480 + 3_320 + 16_388) * 400_000
        let env = [SSDPrefixCachePolicy.elevatedStageFlag: "1"]
        for memoryGiB: UInt64 in [128, 512] {
            let memory = memoryGiB * Self.gib
            let cap = SSDPrefixCachePolicy.completeCheckpointMaxStageBytes(
                environment: env, physicalMemoryBytes: memory)
            #expect(cap >= packedBytes + (1 << 20))
            #expect(SSDPrefixCachePolicy.estimatedStageMillis(bytes: cap + (1 << 20))
                <= SSDPrefixCachePolicy.completeCheckpointMaxStageMillis(
                    environment: [:], physicalMemoryBytes: memory))
        }
        #expect(SSDPrefixCachePolicy.completeCheckpointMaxStageBytes(
            environment: env, physicalMemoryBytes: 96 * Self.gib) < packedBytes)
    }

    @Test("explicit settings win at every memory size", arguments: [UInt64(36), 128])
    func explicitSettingsWin(memoryGiB: UInt64) {
        let environment = [SSDPrefixCachePolicy.maxStageMBFlag: "512",
                           SSDPrefixCachePolicy.maxStageMillisFlag: "300"]
        let memory = memoryGiB * Self.gib
        #expect(SSDPrefixCachePolicy.completeCheckpointMaxStageBytes(
            environment: environment, physicalMemoryBytes: memory) == 512 * 1_048_576)
        #expect(SSDPrefixCachePolicy.completeCheckpointMaxStageMillis(
            environment: environment, physicalMemoryBytes: memory) == 300)
    }

    @Test("invalid settings fall back to the memory-based default")
    func invalidSettingsFallBack() {
        let environment = [SSDPrefixCachePolicy.maxStageMBFlag: "0",
                           SSDPrefixCachePolicy.maxStageMillisFlag: "-5"]
        #expect(SSDPrefixCachePolicy.completeCheckpointMaxStageBytes(
            environment: environment, physicalMemoryBytes: 128 * Self.gib)
            == SSDPrefixCachePolicy.largeMemoryCompleteCheckpointStageBytes)
        #expect(SSDPrefixCachePolicy.completeCheckpointMaxStageMillis(
            environment: environment, physicalMemoryBytes: 36 * Self.gib)
            == SSDPrefixCachePolicy.defaultMaxStageMillis)
    }
}
