import Foundation
import MLX
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

@Suite("Complete checkpoint queued-byte cap", .serialized)
struct CompleteCheckpointQueuedByteCapTests {
    private final class DonationCompletions: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [[Int]] = []

        func record(_ positions: [Int]) { lock.withLock { values.append(positions) } }

        var calls: [[Int]] { lock.withLock { values } }
    }

    private static func donorBytes(
        _ f: SSDHybridCheckpointTestFixture, position: Int, scope: String = "tenant-a", host: Bool
    ) throws -> Int {
        let manifest = try f.manifest(position: position, scope: scope)
        let envelope = try SSDHybridCheckpointEnvelope(
            manifest: manifest, lookupKeys: SSDLookupKeys(kek: f.key),
            maximumPlaintextBytes: 64 << 20)
        // Independent oracle: sum the logical tensor byte counts from the
        // manifest instead of asking the production envelope for its charge.
        let tensorBytes = manifest.tensors.reduce(0) { $0 + $1.byteCount }
        return tensorBytes + envelope.manifestBytes.count + (host ? SSDHybridCheckpointStore.ioScratchBytes : 0)
    }

    private static func outcomeCount(
        _ recorder: PrefixCacheDonationTelemetry, _ outcome: PrefixCacheDonationOutcome
    ) -> UInt64 {
        recorder.snapshot().first { $0.outcome == outcome }?.count ?? 0
    }

    @Test("queued-byte cap parser is default off and takes positive whole MiB only")
    func flagParser() {
        let key = SSDPrefixCachePolicy.completeWriteQueueMaxMBFlag
        #expect(key == "DARKBLOOM_PREFIX_CACHE_SSD_COMPLETE_WRITE_QUEUE_MAX_MB")
        #expect(SSDPrefixCachePolicy.completeWriteQueueMaxBytes(environment: [:]) == nil)
        for value in ["", " ", "0", " 0 ", "+0", "+5", "007", " 007 ", "-1", "-200", "abc", "1.5", "1MB"] {
            #expect(SSDPrefixCachePolicy.completeWriteQueueMaxBytes(environment: [key: value]) == nil, "\(value)")
        }
        #expect(SSDPrefixCachePolicy.completeWriteQueueMaxBytes(environment: [key: "1"]) == 1_048_576)
        #expect(SSDPrefixCachePolicy.completeWriteQueueMaxBytes(environment: [key: "2"]) == 2_097_152)
        #expect(SSDPrefixCachePolicy.completeWriteQueueMaxBytes(environment: [key: " 3\t"]) == 3 * 1_048_576)
        #expect(SSDPrefixCachePolicy.completeWriteQueueMaxBytes(environment: [key: "999999999999999999999999"]) == nil)
        #expect(SSDPrefixCachePolicy.completeWriteQueueMaxBytes(environment: [key: "\(Int.max)"]) == nil)
        let maxMB = Int.max / 1_048_576
        #expect(SSDPrefixCachePolicy.completeWriteQueueMaxBytes(environment: [key: "\(maxMB)"]) == maxMB * 1_048_576)
        #expect(SSDPrefixCachePolicy.completeWriteQueueMaxBytes(environment: [key: "\(maxMB + 1)"]) == nil)
    }

    @Test("queue refusal metric family is absent while the cap is off and latched once configured")
    func metricsEmissionOffParity() {
        let metrics = SSDWriteAdmissionMetrics()
        let parentText = metrics.prometheusMetrics
        #expect(parentText.contains("darkbloom_ssd_write_budget_admissions_total"))
        #expect(!parentText.contains("darkbloom_ssd_complete_write_queue_refusals_total"))
        // Recording a refusal latches configuration too (e.g. a direct caller).
        let direct = SSDWriteAdmissionMetrics()
        direct.recordCompleteWriteQueueRefusal(.jobs)
        #expect(direct.prometheusMetrics.contains(
            "darkbloom_ssd_complete_write_queue_refusals_total{limit=\"jobs\"} 1"))
        #expect(direct.prometheusMetrics.contains(
            "darkbloom_ssd_complete_write_queue_refusals_total{limit=\"bytes\"} 0"))
        // Explicit configuration emits both zero families before any refusal.
        metrics.markCompleteWriteQueueConfigured()
        let enabled = metrics.prometheusMetrics
        #expect(enabled.contains("darkbloom_ssd_complete_write_queue_refusals_total{limit=\"jobs\"} 0"))
        #expect(enabled.contains("darkbloom_ssd_complete_write_queue_refusals_total{limit=\"bytes\"} 0"))
        metrics.recordCompleteWriteQueueRefusal(.bytes, count: 2)
        let recorded = metrics.prometheusMetrics
        #expect(recorded.contains("darkbloom_ssd_complete_write_queue_refusals_total{limit=\"jobs\"} 0"))
        #expect(recorded.contains("darkbloom_ssd_complete_write_queue_refusals_total{limit=\"bytes\"} 2"))
        // Reset returns to exact parent output (family omitted).
        metrics.reset()
        #expect(metrics.completeWriteQueueRefusalSnapshot().isEmpty)
        #expect(!metrics.prometheusMetrics.contains("darkbloom_ssd_complete_write_queue_refusals_total"))
    }

    @Test("queued-byte cap off keeps the parent count gate and leaves queue stats at zero")
    func offParity() async throws {
        let f = try SSDHybridCheckpointTestFixture(tokenCount: 3_073)
        defer { f.remove() }
        let outcomes = PrefixCacheDonationTelemetry()
        let store = try f.makeStore(donationRecorder: outcomes)
        defer { store.close() }
        let publishing = SSDCheckpointCoordinationTestSupport.Barrier()
        defer { publishing.release() }
        store.afterPublishBeforeIndexForTesting = { try? publishing.block() }
        let completions = DonationCompletions()
        store.donate(try f.source(position: 256), requestID: .init(1), tokens: f.tokens, cacheSalt: "tenant-a") {
            completions.record($0)
        }
        try await SSDCheckpointCoordinationTestSupport.waitUntil { publishing.isEntered }
        let queuedPositions = [512, 768, 1_024, 1_280, 1_536]
        for (index, position) in queuedPositions.enumerated() {
            store.donate(try f.source(position: position), requestID: .init(UInt64(index + 2)), tokens: f.tokens, cacheSalt: "tenant-a") {
                completions.record($0)
            }
        }
        try await SSDCheckpointCoordinationTestSupport.waitUntil { store.lock.withLock { store.writing.count } == 6 }
        #expect(completions.calls.isEmpty)
        let refused = try f.source(position: 1_792)
        let refusedCompletions = DonationCompletions()
        store.donate(refused, requestID: .init(9), tokens: f.tokens, cacheSalt: "tenant-a") {
            refusedCompletions.record($0)
        }
        #expect(refusedCompletions.calls == [[]])
        #expect(Self.outcomeCount(outcomes, .writeQueueFull) == 1)
        #expect(throws: CBv2CompleteCheckpointError.closed) {
            try refused.readSegment(tensorIndex: 0, byteOffset: 0, maximumBytes: 8)
        }
        #expect(store.config.completeWriteQueueMaxBytes == nil)
        #expect(store.stats().writeQueueBytesInUse == 0)
        #expect(store.stats().peakWriteQueueBytes == 0)
        #expect(store.stats().writeQueueByteRefusals == 0)
        #expect(store.stats().writeQueueCountRefusals == 0)
        publishing.release()
        try await SSDCheckpointCoordinationTestSupport.waitUntil { completions.calls.count == 6 }
        #expect(Set(completions.calls.compactMap(\.first))
            == Set([256, 512, 768, 1_024, 1_280, 1_536]))
        await store.waitForWritesForTesting()
        #expect(store.stats().filesWritten == 6)
        await store.closeAndWait()
    }

    @Test("byte cap refuses synchronously with writeQueueFull, refunds host bytes and releases once drained")
    func byteCapAccountingAndRefusal() async throws {
        let f = try SSDHybridCheckpointTestFixture(sharedPaged: true, tokenCount: 3_073)
        defer { f.remove() }
        let outcomes = PrefixCacheDonationTelemetry()
        let firstBytes = try Self.donorBytes(f, position: 256, host: true)
        let secondBytes = try Self.donorBytes(f, position: 512, host: true)
        let cap = firstBytes + secondBytes
        let store = try f.makeStore(
            donationRecorder: outcomes, completeWriteQueueMaxBytes: cap)
        defer { store.close() }
        let publishing = SSDCheckpointCoordinationTestSupport.Barrier()
        defer { publishing.release() }
        store.afterPublishBeforeIndexForTesting = { try? publishing.block() }
        let metricsBefore = SSDWriteAdmissionMetrics.shared.completeWriteQueueRefusalSnapshot()
        let first = DonationCompletions()
        store.donate(try f.source(position: 256), requestID: .init(1), tokens: f.tokens, cacheSalt: "tenant-a") {
            first.record($0)
        }
        try await SSDCheckpointCoordinationTestSupport.waitUntil { publishing.isEntered }
        #expect(first.calls.isEmpty)
        #expect(store.stats().writeQueueBytesInUse == firstBytes)
        #expect(store.stats().peakWriteQueueBytes == firstBytes)
        #expect(store.stats().writeHostBytesInUse == SSDHybridCheckpointStore.ioScratchBytes)
        let second = DonationCompletions()
        store.donate(try f.source(position: 512), requestID: .init(2), tokens: f.tokens, cacheSalt: "tenant-a") {
            second.record($0)
        }
        #expect(second.calls.isEmpty)
        #expect(store.stats().writeQueueBytesInUse == cap)
        #expect(store.stats().peakWriteQueueBytes == cap)
        #expect(store.stats().writeHostBytesInUse == 2 * SSDHybridCheckpointStore.ioScratchBytes)
        let refused = try f.source(position: 768)
        let refusedCompletion = DonationCompletions()
        store.donate(refused, requestID: .init(3), tokens: f.tokens, cacheSalt: "tenant-a") {
            refusedCompletion.record($0)
        }
        // Synchronous refusal: completion runs before `donate` returns.
        #expect(refusedCompletion.calls == [[]])
        #expect(Self.outcomeCount(outcomes, .writeQueueFull) == 1)
        #expect(throws: CBv2CompleteCheckpointError.closed) {
            try refused.readSegment(tensorIndex: 0, byteOffset: 0, maximumBytes: 8)
        }
        #expect(store.stats().writeQueueBytesInUse == cap)
        #expect(store.stats().writeQueueByteRefusals == 1)
        #expect(store.stats().writeQueueCountRefusals == 0)
        #expect(store.stats().writeHostBytesInUse == 2 * SSDHybridCheckpointStore.ioScratchBytes)
        let metricsAfter = SSDWriteAdmissionMetrics.shared.completeWriteQueueRefusalSnapshot()
        #expect((metricsAfter[.bytes] ?? 0) >= (metricsBefore[.bytes] ?? 0) + 1)
        let prometheus = SSDWriteAdmissionMetrics.shared.prometheusMetrics
        #expect(prometheus.contains("darkbloom_ssd_complete_write_queue_refusals_total{limit=\"bytes\"} "))
        #expect(prometheus.contains("darkbloom_ssd_complete_write_queue_refusals_total{limit=\"jobs\"} "))
        publishing.release()
        try await SSDCheckpointCoordinationTestSupport.waitUntil { first.calls.count == 1 && second.calls.count == 1 }
        #expect(first.calls == [[256]])
        #expect(second.calls == [[512]])
        await store.waitForWritesForTesting()
        #expect(store.stats().writeQueueBytesInUse == 0)
        #expect(store.stats().peakWriteQueueBytes == cap)
        #expect(store.stats().writeHostBytesInUse == 0)
        #expect(store.stats().filesWritten == 2)
        #expect(store.stats().writeQueueByteRefusals == 1)
        // The refused donation's state was closed and refunded; a fresh capture
        // for the same checkpoint donates after the drain.
        let retried = DonationCompletions()
        store.donate(try f.source(position: 768), requestID: .init(4), tokens: f.tokens, cacheSalt: "tenant-a") {
            retried.record($0)
        }
        try await SSDCheckpointCoordinationTestSupport.waitUntil { retried.calls.count == 1 }
        #expect(retried.calls == [[768]])
        #expect(store.stats().writeQueueBytesInUse == 0)
        await store.closeAndWait()
        #expect(store.stats().writeHostBytesInUse == 0)
        #expect(f.budget.processLedger.snapshot().chargedBytes == 0)
    }

    @Test("a single job larger than the cap is refused even with an empty queue")
    func oversizeSingleJob() async throws {
        let f = try SSDHybridCheckpointTestFixture(tokenCount: 1_025)
        defer { f.remove() }
        let outcomes = PrefixCacheDonationTelemetry()
        let jobBytes = try Self.donorBytes(f, position: 256, host: false)
        let store = try f.makeStore(
            donationRecorder: outcomes, completeWriteQueueMaxBytes: jobBytes - 1)
        defer { store.close() }
        let source = try f.source(position: 256)
        let completions = DonationCompletions()
        store.donate(source, requestID: .init(1), tokens: f.tokens, cacheSalt: "tenant-a") {
            completions.record($0)
        }
        #expect(completions.calls == [[]])
        #expect(Self.outcomeCount(outcomes, .writeQueueFull) == 1)
        #expect(throws: CBv2CompleteCheckpointError.closed) {
            try source.readSegment(tensorIndex: 0, byteOffset: 0, maximumBytes: 8)
        }
        #expect(store.stats().writeQueueBytesInUse == 0)
        #expect(store.stats().peakWriteQueueBytes == 0)
        #expect(store.stats().writeQueueByteRefusals == 1)
        #expect(store.stats().writeQueueCountRefusals == 0)
        #expect(store.stats().filesWritten == 0)
        #expect(store.stats().entries == 0)
        #expect(!FileManager.default.fileExists(atPath: f.file(store).path))
        await store.closeAndWait()
    }

    @Test("duplicate tags do not double-charge and the job count cap still binds at six")
    func duplicateAndCountCap() async throws {
        let f = try SSDHybridCheckpointTestFixture(tokenCount: 3_073)
        defer { f.remove() }
        let outcomes = PrefixCacheDonationTelemetry()
        let baseBytes = try Self.donorBytes(f, position: 256, host: false)
        let positions = [256, 512, 768, 1_024, 1_280, 1_536]
        let expectedTotal = try positions.reduce(0) { total, position in
            total + (try Self.donorBytes(f, position: position, host: false))
        }
        let store = try f.makeStore(
            donationRecorder: outcomes, completeWriteQueueMaxBytes: expectedTotal)
        defer { store.close() }
        let publishing = SSDCheckpointCoordinationTestSupport.Barrier()
        defer { publishing.release() }
        store.afterPublishBeforeIndexForTesting = { try? publishing.block() }
        let admitted = DonationCompletions()
        store.donate(try f.source(position: 256), requestID: .init(1), tokens: f.tokens, cacheSalt: "tenant-a") {
            admitted.record($0)
        }
        try await SSDCheckpointCoordinationTestSupport.waitUntil { publishing.isEntered }
        let duplicate = DonationCompletions()
        store.donate(try f.source(position: 256), requestID: .init(7), tokens: f.tokens, cacheSalt: "tenant-a") {
            duplicate.record($0)
        }
        #expect(duplicate.calls == [[]])
        #expect(Self.outcomeCount(outcomes, .alreadyQueued) == 1)
        #expect(store.stats().writeQueueBytesInUse == baseBytes)
        #expect(store.stats().writeQueueByteRefusals == 0)
        for (index, position) in positions.dropFirst().enumerated() {
            store.donate(try f.source(position: position), requestID: .init(UInt64(index + 2)), tokens: f.tokens, cacheSalt: "tenant-a") {
                admitted.record($0)
            }
        }
        try await SSDCheckpointCoordinationTestSupport.waitUntil { store.lock.withLock { store.writing.count } == 6 }
        #expect(admitted.calls.isEmpty)
        #expect(store.stats().writeQueueBytesInUse == expectedTotal)
        #expect(store.stats().peakWriteQueueBytes == expectedTotal)
        let metricsBefore = SSDWriteAdmissionMetrics.shared.completeWriteQueueRefusalSnapshot()
        let countRefused = DonationCompletions()
        store.donate(try f.source(position: 1_792), requestID: .init(8), tokens: f.tokens, cacheSalt: "tenant-a") {
            countRefused.record($0)
        }
        #expect(countRefused.calls == [[]])
        #expect(Self.outcomeCount(outcomes, .writeQueueFull) == 1)
        #expect(store.stats().writeQueueCountRefusals == 1)
        #expect(store.stats().writeQueueByteRefusals == 0)
        #expect(store.stats().writeQueueBytesInUse == expectedTotal)
        let metricsAfter = SSDWriteAdmissionMetrics.shared.completeWriteQueueRefusalSnapshot()
        #expect((metricsAfter[.jobs] ?? 0) >= (metricsBefore[.jobs] ?? 0) + 1)
        #expect(SSDWriteAdmissionMetrics.shared.prometheusMetrics.contains(
            "darkbloom_ssd_complete_write_queue_refusals_total{limit=\"jobs\"} "))
        publishing.release()
        try await SSDCheckpointCoordinationTestSupport.waitUntil { admitted.calls.count == 6 }
        #expect(Set(admitted.calls.compactMap(\.first)) == Set(positions))
        await store.waitForWritesForTesting()
        #expect(store.stats().writeQueueBytesInUse == 0)
        #expect(store.stats().peakWriteQueueBytes == expectedTotal)
        await store.closeAndWait()
    }

    @Test("a submit failure settles the admitted job and releases its queued bytes")
    func submitFailureReleasesBytes() async throws {
        let f = try SSDHybridCheckpointTestFixture(tokenCount: 1_025)
        defer { f.remove() }
        let outcomes = PrefixCacheDonationTelemetry()
        let jobBytes = try Self.donorBytes(f, position: 256, host: false)
        let store = try f.makeStore(
            donationRecorder: outcomes, completeWriteQueueMaxBytes: jobBytes * 4)
        defer { store.close() }
        store.pipeline.shutdown()
        let source = try f.source(position: 256)
        let completions = DonationCompletions()
        store.donate(source, requestID: .init(1), tokens: f.tokens, cacheSalt: "tenant-a") {
            completions.record($0)
        }
        #expect(completions.calls == [[]])
        #expect(Self.outcomeCount(outcomes, .writeQueueFull) == 1)
        #expect(store.lock.withLock { store.writing.isEmpty })
        #expect(store.stats().writeQueueBytesInUse == 0)
        #expect(store.stats().peakWriteQueueBytes == jobBytes)
        #expect(throws: CBv2CompleteCheckpointError.closed) {
            try source.readSegment(tensorIndex: 0, byteOffset: 0, maximumBytes: 8)
        }
        await store.closeAndWait()
    }

    @Test("close with a blocked write and queued jobs settles each once and releases all queued bytes")
    func closeReleasesQueuedBytes() async throws {
        let f = try SSDHybridCheckpointTestFixture(tokenCount: 3_073)
        defer { f.remove() }
        let outcomes = PrefixCacheDonationTelemetry()
        let positions = [256, 512, 768]
        let expectedTotal = try positions.reduce(0) { total, position in
            total + (try Self.donorBytes(f, position: position, host: false))
        }
        let store = try f.makeStore(
            donationRecorder: outcomes, completeWriteQueueMaxBytes: expectedTotal)
        let publishing = SSDCheckpointCoordinationTestSupport.Barrier()
        defer { publishing.release() }
        store.afterPublishBeforeIndexForTesting = { try? publishing.block() }
        let completions = DonationCompletions()
        for (index, position) in positions.enumerated() {
            store.donate(try f.source(position: position), requestID: .init(UInt64(index + 1)), tokens: f.tokens, cacheSalt: "tenant-a") {
                completions.record($0)
            }
        }
        try await SSDCheckpointCoordinationTestSupport.waitUntil {
            publishing.isEntered && store.lock.withLock { store.writing.count } == 3
        }
        #expect(store.stats().writeQueueBytesInUse == expectedTotal)
        store.close()
        #expect(store.isClosed)
        publishing.release()
        try await SSDCheckpointCoordinationTestSupport.waitUntil { completions.calls.count == 3 }
        #expect(completions.calls == [[], [], []])
        #expect(Self.outcomeCount(outcomes, .cacheClosed) == 3)
        #expect(outcomes.snapshot().reduce(UInt64(0)) { $0 + $1.count } == 3)
        await store.closeAndWait()
        #expect(store.stats().writeQueueBytesInUse == 0)
        #expect(store.stats().peakWriteQueueBytes == expectedTotal)
        #expect(store.stats().writeHostBytesInUse == 0)
        #expect(store.lock.withLock { store.writing.isEmpty })
    }

    @Test("a delta job is charged its full donor state, not the delta payload")
    func deltaChargesFullDonorState() async throws {
        let f = try SSDHybridCheckpointTestFixture(paged: true, tokenCount: 1_025)
        defer { f.remove() }
        let outcomes = PrefixCacheDonationTelemetry()
        let fullBytes = try Self.donorBytes(f, position: 512, host: false)
        let parentManifest = try f.manifest(position: 256)
        let childManifest = try f.manifest(position: 512)
        let deltaEnvelope = try SSDHybridCheckpointEnvelope(
            manifest: childManifest, lookupKeys: SSDLookupKeys(kek: f.key),
            maximumPlaintextBytes: 64 << 20,
            parent: .init(tag16: Data(count: 16), manifest: parentManifest, commitment: "test-parent"))
        #expect(deltaEnvelope.delta != nil)
        #expect(deltaEnvelope.plaintextBytes < fullBytes)
        let store = try f.makeStore(
            donationRecorder: outcomes, incrementalCheckpoints: true,
            completeWriteQueueMaxBytes: fullBytes)
        defer { store.close() }
        try await SSDCheckpointDeltaTests.turn(f, store, id: 1, restores: nil, donates: 256)
        let publishing = SSDCheckpointCoordinationTestSupport.Barrier()
        defer { publishing.release() }
        store.afterPublishBeforeIndexForTesting = { try? publishing.block() }
        let request: CBv2RequestID = .init(2)
        let staged = await store.stage(
            requestID: request, request: f.request(),
            reserveReadScratch: f.reserveReadScratch, makeImportPlan: f.plan)
        #expect(staged.staged)
        try #require(store.takeStaged(
            requestID: request, tokens: f.tokens, cacheSalt: "tenant-a",
            maximumSequenceLength: f.tokens.count + 8)).close()
        let completions = DonationCompletions()
        store.donate(
            try SSDCheckpointDeltaTests.source(f, 512), requestID: request,
            tokens: f.tokens, cacheSalt: "tenant-a") { completions.record($0) }
        try await SSDCheckpointCoordinationTestSupport.waitUntil { publishing.isEntered }
        #expect(completions.calls.isEmpty)
        #expect(store.stats().writeQueueBytesInUse == fullBytes)
        #expect(store.stats().peakWriteQueueBytes == fullBytes)
        publishing.release()
        try await SSDCheckpointCoordinationTestSupport.waitUntil { completions.calls.count == 1 }
        #expect(completions.calls == [[512]])
        store.completeStaging(requestID: request)
        await store.waitForWritesForTesting()
        #expect(store.stats().deltaFilesWritten == 1)
        #expect(store.stats().writeQueueBytesInUse == 0)
        #expect(store.stats().peakWriteQueueBytes == fullBytes)
        await store.closeAndWait()
    }

    @Test("queued-byte cap forwards its exact value to the provider job only")
    func launchAgentForwardsQueuedByteCap() {
        let key = SSDPrefixCachePolicy.completeWriteQueueMaxMBFlag
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        for value: String? in [nil, "", "0", "1", "2", " 4 ", "-1", "garbage"] {
            var foreground = ["UNRELATED_SECRET": "excluded"]
            foreground[key] = value
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: foreground)
            let launchd = plist["EnvironmentVariables"] as? [String: String] ?? [:]
            #expect(launchd["UNRELATED_SECRET"] == nil)
            if let value, !value.isEmpty {
                #expect(launchd[key] == value)
            } else {
                #expect(launchd[key] == nil)
            }
            #expect(SSDPrefixCachePolicy.completeWriteQueueMaxBytes(environment: launchd)
                == SSDPrefixCachePolicy.completeWriteQueueMaxBytes(environment: foreground))
        }
        let optIn = LaunchAgent.passthroughEnvironment(from: [key: "4"])
        #expect(optIn == [key: "4"])
        #expect(SSDPrefixCachePolicy.completeWriteQueueMaxBytes(environment: optIn) == 4 * 1_048_576)
        #expect(SSDPrefixCachePolicy.completeWriteQueueMaxBytes(
            environment: LaunchAgent.passthroughEnvironment(from: [:])) == nil)
    }
}
