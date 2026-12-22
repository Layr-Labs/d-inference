import Foundation
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

/// `DARKBLOOM_PREFIX_CACHE_SSD_COVERED_WRITES` (on for Gemma 4 26B): a prefix
/// other prompts repeat admits the checkpoints inside it, not the deeper ones
/// of the same prompt.
@Suite("Covered checkpoint writes", .serialized)
struct SSDCheckpointCoveredWriteTests {
    private func count(_ recorder: PrefixCacheDonationTelemetry, _ outcome: PrefixCacheDonationOutcome) -> UInt64 {
        recorder.snapshot().first { $0.outcome == outcome }?.count ?? 0
    }

    @Test("the default covers exactly Gemma 4 26B, and an off word restores the earlier gate")
    func scope() {
        for model in ["gemma-4-26b-qat-4bit", "gemma-4-26b-8bit"] {
            #expect(SSDPrefixCachePolicy.coveredWritesOnly(environment: [:], modelId: model))
            for off in ["0", "false", " NO ", "off"] {
                #expect(!SSDPrefixCachePolicy.coveredWritesOnly(
                    environment: [SSDPrefixCachePolicy.coveredWritesFlag: off], modelId: model))
            }
        }
        for model in ["qwen4-35b-a3b", "gpt-oss-20b", "qwen3.6-35b-a3b-vl-mtp-mxfp8", "Qwen3.5-9B"] {
            #expect(!SSDPrefixCachePolicy.coveredWritesOnly(
                environment: [SSDPrefixCachePolicy.coveredWritesFlag: "1"], modelId: model))
        }
    }

    @Test("admission rule: the repeat must reach the checkpoint")
    func rule() {
        typealias D = SSDCheckpointDonationDemand
        func admits(_ demand: D?, _ position: Int, localRepeat: Bool = false) -> Bool {
            SSDCheckpointDemand.admitsWrite(
                demand: demand, localRepeat: localRepeat, minEffectiveTokens: 1_024, coveredPosition: position)
        }
        #expect(admits(D(repeatedPrefixTokens: 3_072), 1_024))
        #expect(admits(D(repeatedPrefixTokens: 3_072), 3_072))
        #expect(!admits(D(repeatedPrefixTokens: 3_072), 4_096))
        #expect(!admits(D(repeatedPrefixTokens: 512), 256), "the store's floor still applies")
        #expect(admits(D(repeatedPrefixTokens: 1_024), 4_096, localRepeat: true))
        #expect(admits(D(repeatedPrefixTokens: 1_024, expectsFollowUp: true), 4_096))
        #expect(admits(nil, 4_096), "without a hint every checkpoint is still written")
    }

    /// Ten one-shot prompts with one common beginning, each offered as the
    /// engine offers it: its own end first, then the common prefix.
    private func oneShotTraffic(covered: Bool) async throws -> (files: Int, bytes: Int, skipped: UInt64, staged: Int) {
        let common = 512, end = 1_024
        let fixture = try SSDHybridCheckpointTestFixture(tokenCount: end + 1)
        defer { fixture.remove() }
        let outcomes = PrefixCacheDonationTelemetry()
        let store = try fixture.makeStore(donationRecorder: outcomes, coveredWritesOnly: covered)
        defer { store.close() }
        let shared = Array(fixture.tokens.prefix(common))
        for index in 0..<10 {
            fixture.tokens = shared + Array(repeating: 40 + index, count: end + 1 - common)
            let receipt = UInt64(100 + index)
            store.registerDonationDemand(.init(repeatedPrefixTokens: index == 0 ? 0 : common), requestID: .init(receipt))
            _ = try await fixture.donate(store, receipt: receipt, position: end)
            if index < 2 { _ = try await fixture.donate(store, receipt: receipt, position: common) }
        }
        var next = fixture.request()
        next.promptTokens = shared + Array(repeating: 77, count: 300)
        let request = next
        let result = await store.stage(requestID: .init(999), request: request,
            reserveReadScratch: fixture.reserveReadScratch) { manifest in
                try fixture.codec.plan(manifest: manifest, request: request)
            }
        store.completeStaging(requestID: .init(999))
        let stats = store.stats()
        await store.closeAndWait()
        return (stats.filesWritten, stats.bytesWritten, count(outcomes, .skippedNovel), result.stagedTokens)
    }

    @Test("one-shot prompts with a common beginning write it once, and the next prompt still restores it")
    func oneShotPromptsWriteOnlyTheCommonPrefix() async throws {
        let before = try await oneShotTraffic(covered: false)
        let after = try await oneShotTraffic(covered: true)
        #expect(before.files == 10, "nine unique ends and the common prefix")
        #expect(after.files == 1)
        #expect(after.bytes * 10 < before.bytes)
        #expect(after.skipped == 11, "ten unique ends and the first sighting of the common prefix")
        #expect(before.staged == 512)
        #expect(after.staged == 512, "reuse is unchanged")
    }

    @Test("a first prompt deeper than 4,096 tokens still writes its end after a common beginning, a shorter one does not")
    func longFirstPromptWritesItsEnd() async throws {
        let limit = SSDPrefixCachePolicy.coveredWritesMaxPosition
        #expect(limit == 4_096)
        let fixture = try SSDHybridCheckpointTestFixture(tokenCount: 5_121)
        defer { fixture.remove() }
        let store = try fixture.makeStore(coveredWritesOnly: true)
        defer { store.close() }
        let common = Array(fixture.tokens.prefix(1_024))
        func donate(_ receipt: UInt64, position: Int, repeated: Int) async throws -> [Int] {
            fixture.tokens = common + Array(repeating: 40 + Int(receipt), count: 5_121 - common.count)
            store.registerDonationDemand(.init(repeatedPrefixTokens: repeated), requestID: .init(receipt))
            return try await fixture.donate(store, receipt: receipt, position: position)
        }
        #expect(try await donate(1, position: limit, repeated: 1_024).isEmpty)
        #expect(try await donate(2, position: 5_120, repeated: 1_024) == [5_120])
        #expect(try await donate(3, position: 5_120, repeated: 0).isEmpty, "without a common beginning nothing changes")
        await store.closeAndWait()
    }

    @Test("a conversation still writes its own end, and an identical prompt its second time")
    func followUpAndRepeatStillWrite() async throws {
        let fixture = try SSDHybridCheckpointTestFixture(tokenCount: 1_025)
        defer { fixture.remove() }
        let store = try fixture.makeStore(coveredWritesOnly: true)
        defer { store.close() }
        store.registerDonationDemand(.init(repeatedPrefixTokens: 256, expectsFollowUp: true), requestID: .init(1))
        #expect(try await fixture.donate(store, receipt: 1, position: 1_024) == [1_024])
        store.registerDonationDemand(.init(repeatedPrefixTokens: 256), requestID: .init(2))
        #expect(try await fixture.donate(store, receipt: 2, position: 768).isEmpty)
        store.registerDonationDemand(.init(repeatedPrefixTokens: 256), requestID: .init(3))
        #expect(try await fixture.donate(store, receipt: 3, position: 768) == [768])
        await store.closeAndWait()
    }
}
