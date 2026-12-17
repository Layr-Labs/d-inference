// Provider admission/backpressure/cancellation control: switch grammar,
// ledger/hysteresis/timeout/cancel semantics, metrics exposition, LaunchAgent
// forwarding, and serve-loop integration without loading a model or the GPU.
import Foundation
import Testing
@testable import ProviderCore

@Suite("Provider admission control")
struct ProviderAdmissionControlTests {
    // MARK: - Fixtures

    private static func controller(
        requestLimit: Int = 4,
        byteLimit: Int = 1_000,
        highRequests: Int = 3,
        lowRequests: Int = 1,
        highBytes: Int = 900,
        lowBytes: Int = 300,
        timeout: Duration = .seconds(10),
        retryAfterMs: Int64 = 1_500
    ) -> ProviderAdmissionController {
        ProviderAdmissionController(configuration: .init(
            requestLimit: requestLimit, byteLimit: byteLimit,
            highWatermarkRequests: highRequests, lowWatermarkRequests: lowRequests,
            highWatermarkBytes: highBytes, lowWatermarkBytes: lowBytes,
            queueTimeout: timeout, retryAfterMs: retryAfterMs))
    }

    // MARK: - Switch and forwarding

    @Test("switch is off by default and accepts only affirmative words")
    func resolverGrammar() {
        #expect(ProviderAdmissionControlPolicy.environmentKey == "DARKBLOOM_PROVIDER_ADMISSION_CONTROL")
        #expect(ProviderAdmissionControlPolicy.isEnabled(environment: [:]) == false)
        for value in ["0", "false", "FALSE ", "off", "no", "", "  ", "maybe", "2", "enabled"] {
            #expect(ProviderAdmissionControlPolicy.isEnabled(environment: [
                ProviderAdmissionControlPolicy.environmentKey: value
            ]) == false)
        }
        for value in ["1", "true", " TRUE ", "on", "yes", "\nOn\t"] {
            #expect(ProviderAdmissionControlPolicy.isEnabled(environment: [
                ProviderAdmissionControlPolicy.environmentKey: value
            ]) == true)
        }
    }

    @Test("launchagent forwards the exact non-empty switch value and drops empty")
    func launchAgentForwardsExactValue() {
        let key = ProviderAdmissionControlPolicy.environmentKey
        #expect(LaunchAgent.passthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"], injected: [])[key] == "1")
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"], injected: [])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [:], injected: [])[key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: [key: ""], injected: [])[key] == nil)
    }

    // MARK: - Ledger, watermarks and metrics

    @Test("watermarks have hysteresis and record wait latency")
    func watermarksHysteresisAndWaitHistogram() throws {
        let ledger = Self.controller(
            highRequests: 3, lowRequests: 0, highBytes: 900, lowBytes: 50)
        let t0 = ContinuousClock.now
        #expect(ledger.arrive(requestId: "a", bytes: 100, now: t0) == .admitted)
        #expect(ledger.arrive(requestId: "b", bytes: 100, now: t0) == .admitted)
        #expect(ledger.arrive(requestId: "c", bytes: 100, now: t0) == .admitted)
        #expect(ledger.snapshot().backpressured == true)
        #expect(ledger.arrive(requestId: "d", bytes: 100, now: t0)
            == .shed(reason: .queueWatermark, retryAfterMs: 1_500))
        #expect(ledger.snapshot().waitingRequests == 3)
        #expect(ledger.snapshot().shedQueueWatermark == 1)

        // Two admissions leave one waiting request: above the low watermark
        // (1) is cleared only once the queue drains to it.
        #expect(ledger.markAdmitted(requestId: "a", now: t0 + .milliseconds(20)))
        #expect(ledger.markAdmitted(requestId: "b", now: t0 + .milliseconds(40)))
        #expect(ledger.snapshot().backpressured == true)
        let afterDrain = ledger.arrive(requestId: "e", bytes: 100, now: t0)
        #expect(afterDrain == .shed(reason: .queueWatermark, retryAfterMs: 1_500))
        #expect(ledger.markAdmitted(requestId: "c", now: t0 + .milliseconds(60)))
        #expect(ledger.snapshot().waitingRequests == 0)
        #expect(ledger.snapshot().backpressured == false)
        #expect(ledger.arrive(requestId: "f", bytes: 100, now: t0) == .admitted)

        let snapshot = ledger.snapshot()
        #expect(snapshot.accepted == 4)
        #expect(snapshot.admitted == 3)
        #expect(snapshot.shedQueueWatermark == 2)
        #expect(snapshot.waitCount == 3)
        #expect(abs(snapshot.waitSumSeconds - 0.12) < 0.001)
        let bounds = ProviderAdmissionPrometheusRenderer.latencyUpperBounds
        let index025 = try #require(bounds.firstIndex(of: 0.025))
        #expect(snapshot.waitBuckets.count == bounds.count + 1)
        #expect(snapshot.waitBuckets[index025] == 1)
        #expect(snapshot.waitBuckets.firstIndex(where: { $0 == 1 }) == index025)
        #expect(snapshot.waitBuckets.last == 3)
        for id in ["a", "b", "c", "f"] { ledger.finish(requestId: id) }
        #expect(ledger.snapshot().waitingRequests == 0)
    }

    @Test("byte watermark triggers backpressure and hysteresis independently of request count")
    func byteWatermarkHysteresis() {
        let ledger = Self.controller(
            requestLimit: 4, byteLimit: 250, highRequests: 4, lowRequests: 2,
            highBytes: 200, lowBytes: 100, retryAfterMs: 321)
        #expect(ledger.arrive(requestId: "big", bytes: 200) == .admitted)
        #expect(ledger.snapshot().backpressured == true)
        #expect(ledger.arrive(requestId: "next", bytes: 1)
            == .shed(reason: .queueWatermark, retryAfterMs: 321))
        #expect(ledger.markAdmitted(requestId: "big"))
        #expect(ledger.snapshot().backpressured == false)
        #expect(ledger.arrive(requestId: "small", bytes: 99) == .admitted)
        ledger.finish(requestId: "small")
        #expect(ledger.snapshot().waitingBytes == 0)
    }

    @Test("queue budget sheds after limits and frees capacity on finish")
    func queueBudgetCaps() {
        let ledger = Self.controller(
            requestLimit: 2, byteLimit: 250, highRequests: 2, lowRequests: 1,
            highBytes: 250, lowBytes: 100, retryAfterMs: 444)
        #expect(ledger.arrive(requestId: "one", bytes: 100) == .admitted)
        #expect(ledger.arrive(requestId: "two", bytes: 100) == .admitted)
        // Two waiting requests hit both high watermarks; the next arrival is
        // refused by backpressure rather than the budget.
        #expect(ledger.arrive(requestId: "three", bytes: 100)
            == .shed(reason: .queueWatermark, retryAfterMs: 444))
        ledger.finish(requestId: "one")
        ledger.finish(requestId: "two")
        #expect(ledger.snapshot().waitingRequests == 0)

        // Directly exceed the byte budget on a fresh ledger whose high byte
        // watermark is the limit.
        let bytesLedger = Self.controller(
            requestLimit: 4, byteLimit: 250, highRequests: 4, lowRequests: 2,
            highBytes: 250, lowBytes: 100, retryAfterMs: 444)
        #expect(bytesLedger.arrive(requestId: "one", bytes: 150) == .admitted)
        #expect(bytesLedger.arrive(requestId: "two", bytes: 150)
            == .shed(reason: .queueBudget, retryAfterMs: 444))
        #expect(bytesLedger.arrive(requestId: "huge", bytes: Int.max)
            == .shed(reason: .queueBudget, retryAfterMs: 444))
        #expect(bytesLedger.snapshot().shedQueueBudget == 2, "byte overrun and Int.max")
        #expect(bytesLedger.snapshot().waitingBytes == 150)
        #expect(bytesLedger.arrive(requestId: "one", bytes: 1)
            == .shed(reason: .queueBudget, retryAfterMs: 444))
        #expect(bytesLedger.snapshot().shedQueueBudget == 3, "duplicate waiting id")
    }

    @Test("handler start is atomic with expiry and never both win concurrently")
    func handlerStartAtomicity() async {
        let ledger = Self.controller()
        #expect(ledger.arrive(requestId: "expired-before-turn", bytes: 10) == .admitted)
        #expect(ledger.expireWaiting(requestId: "expired-before-turn"))
        #expect(ledger.beginHandler(requestId: "expired-before-turn") == .expired)
        #expect(ledger.expireWaiting(requestId: "expired-before-turn") == false)
        ledger.finish(requestId: "expired-before-turn")

        #expect(ledger.arrive(requestId: "started-before-expiry", bytes: 10) == .admitted)
        #expect(ledger.beginHandler(requestId: "started-before-expiry") == .admitted)
        #expect(ledger.expireWaiting(requestId: "started-before-expiry") == false)
        #expect(ledger.snapshot().admitted == 1)
        #expect(ledger.snapshot().shedQueueTimeout == 1)
        ledger.finish(requestId: "started-before-expiry")
        #expect(ledger.beginHandler(requestId: "started-before-expiry") == nil)

        let raced = Self.controller()
        for index in 0..<100 {
            let id = "race-" + String(index)
            #expect(raced.arrive(requestId: id, bytes: 1) == .admitted)
            async let timedOut = Task.detached { raced.expireWaiting(requestId: id) }.value
            async let started = Task.detached { raced.beginHandler(requestId: id) == .admitted }.value
            let (expired, began) = await (timedOut, started)
            #expect(expired != began, "exactly one of expiry or handler start wins")
            raced.finish(requestId: id)
        }
        let snapshot = raced.snapshot()
        #expect(snapshot.admitted + snapshot.shedQueueTimeout == 100)
        #expect(snapshot.waitingRequests == 0)
    }

    @Test("timeout and cancel settle waiting tickets and free capacity")
    func timeoutCancelAndReset() {
        let ledger = Self.controller(
            requestLimit: 4, byteLimit: 1_000, highRequests: 4, lowRequests: 2,
            highBytes: 900, lowBytes: 300, timeout: .milliseconds(50), retryAfterMs: 777)
        #expect(ledger.arrive(requestId: "x", bytes: 400) == .admitted)
        #expect(ledger.arrive(requestId: "y", bytes: 400) == .admitted)
        #expect(ledger.snapshot().waitingBytes == 800)
        #expect(ledger.expireWaiting(requestId: "x"))
        #expect(ledger.state(of: "x") == .expired)
        #expect(ledger.expireWaiting(requestId: "x") == false)
        #expect(ledger.markAdmitted(requestId: "x") == false)
        #expect(ledger.snapshot().waitingRequests == 1)
        #expect(ledger.snapshot().waitingBytes == 400)
        #expect(ledger.snapshot().shedQueueTimeout == 1)

        #expect(ledger.cancelWaiting(requestId: "y"))
        #expect(ledger.state(of: "y") == .cancelledWaiting)
        #expect(ledger.cancelWaiting(requestId: "y") == false)
        #expect(ledger.snapshot().waitingRequests == 0)
        #expect(ledger.snapshot().cancelledWhileWaiting == 1)
        #expect(ledger.arrive(requestId: "z", bytes: 10) == .admitted)
        #expect(ledger.abandonWaiting(requestId: "z", reason: .queueBudget))
        #expect(ledger.state(of: "z") == nil)
        #expect(ledger.snapshot().shedQueueBudget == 1)

        for id in ["a", "b", "c"] {
            #expect(ledger.arrive(requestId: id, bytes: 10) == .admitted)
        }
        #expect(ledger.cancelAllWaiting() == 3)
        #expect(ledger.snapshot().waitingRequests == 0)
        #expect(ledger.snapshot().waitingBytes == 0)
        #expect(ledger.snapshot().cancelledWhileWaiting == 4)
        #expect(ledger.arrive(requestId: "a", bytes: 10)
            == .shed(reason: .queueBudget, retryAfterMs: 777))
        #expect(ledger.snapshot().shedQueueBudget == 2)
        ledger.finish(requestId: "a")
        #expect(ledger.arrive(requestId: "a", bytes: 10) == .admitted)
        ledger.finish(requestId: "a")
        ledger.finish(requestId: "b")
        ledger.finish(requestId: "c")
        ledger.finish(requestId: "x")
        ledger.finish(requestId: "y")
        #expect(ledger.state(of: "x") == nil)
        #expect(ledger.snapshot().waitingRequests == 0)
    }

    @Test("prometheus metrics use closed labels and valid histogram buckets")
    func metricsRenderer() {
        #expect(ProviderAdmissionPrometheusRenderer.render(nil) == "")
        let ledger = Self.controller()
        let t0 = ContinuousClock.now
        #expect(ledger.arrive(requestId: "a", bytes: 10, now: t0) == .admitted)
        #expect(ledger.markAdmitted(requestId: "a", now: t0 + .milliseconds(2)))
        let body = ProviderAdmissionPrometheusRenderer.render(ledger.snapshot())
        #expect(body.contains("# TYPE provider_admission_waiting_requests gauge\n"))
        #expect(body.contains("provider_admission_admitted_total 1\n"))
        #expect(body.contains("provider_admission_refused_total{reason=\"queue_watermark\"} 0\n"))
        #expect(body.contains("provider_admission_refused_total{reason=\"queue_budget\"} 0\n"))
        #expect(body.contains("provider_admission_refused_total{reason=\"queue_timeout\"} 0\n"))
        #expect(body.contains("provider_admission_admission_wait_seconds_bucket{le=\"0.005\"} 1\n"))
        #expect(body.contains("provider_admission_admission_wait_seconds_bucket{le=\"+Inf\"} 1\n"))
        #expect(body.contains("provider_admission_admission_wait_seconds_count 1\n"))
        #expect(!body.contains("model="))
        #expect(!body.contains("provider_id"))
        var buckets: [UInt64] = []
        for line in body.split(separator: "\n") where line.hasPrefix("provider_admission_admission_wait_seconds_bucket") {
            if let value = UInt64(line.split(separator: " ").last ?? "") { buckets.append(value) }
        }
        #expect(buckets.count == ProviderAdmissionPrometheusRenderer.latencyUpperBounds.count + 1)
        #expect(zip(buckets, buckets.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(buckets.last == 1)
    }

    // MARK: - Serve loop integration

    private static let coldModel = "admission-control-cold-fixture"

    private static func chatBody(model: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "model": model, "messages": [["role": "user", "content": "fixture"]],
            "max_tokens": 1, "stream": true, "reasoning_parser": "none",
        ])
    }

    private static func until(
        timeout: Duration = .seconds(10), _ condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await condition())
    }

    @Test("serve loop sheds on the watermark with retry_after_ms and releases the reservation")
    func serveLoopWatermarkShed() async throws {
        let fixture = try await ServeLoopFixture.make(models: [ModelLoadingFixtures.model(Self.coldModel)])
        await fixture.loop.setColdLoadReleasesWorkFIFOForTesting(false)
        await fixture.loop.configureAdmissionControlForTesting(.init(
            requestLimit: 4, byteLimit: 1 << 30,
            highWatermarkRequests: 1, lowWatermarkRequests: 0,
            highWatermarkBytes: 1 << 30, lowWatermarkBytes: 1 << 29,
            queueTimeout: .seconds(30), retryAfterMs: 1_234))
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        await fixture.loop.modelLoadingMarkLoading(Self.coldModel)

        try await fixture.pushChatRequest(requestId: "cold", body: Self.chatBody(model: Self.coldModel))
        try await Self.until { await fixture.loop.modelLoadingLoadingWaiterCount(Self.coldModel) == 1 }
        try await fixture.pushChatRequest(requestId: "queued")
        try await Self.until { await fixture.loop.admissionControlStateForTesting("queued") == .waiting }

        let reservation = UUID().uuidString.lowercased()
        let providerKey = await fixture.loop.keyPair.publicKeyBase64
        try await fixture.mock.pushInferenceRequest(
            requestId: "over", providerPublicKeyBase64: providerKey,
            chatRequestJSON: Self.chatBody(model: ServeLoopFixture.modelId), serviceReservationID: reservation)

        let refused = try await fixture.mock.waitForSnapshot(timeout: .seconds(15)) {
            ServeLoopFixture.terminalCount($0, requestId: "over") == 1
                && $0.serviceReservationReleases.filter { $0 == reservation }.count == 1
        }
        let snapshot = try #require(refused)
        let error = try #require(snapshot.inferenceErrors.first { $0.requestId == "over" })
        #expect(error.failureCode == .capacity)
        #expect(error.statusCode == 429)
        #expect(error.errorReason == .queueFull)
        #expect(error.retryAfterMs == 1_234)
        #expect(ServeLoopFixture.terminalCount(snapshot, requestId: "over") == 1)
        #expect(snapshot.serviceReservationReleases.filter { $0 == reservation }.count == 1)
        #expect(await fixture.loop.admissionControlStateForTesting("over") == nil)
        #expect(await fixture.loop.admissionControlStateForTesting("queued") == .waiting)
        let metrics = try #require(await fixture.loop.admissionMetricsSampleForLocal())
        #expect(metrics.shedQueueWatermark == 1)
        #expect(metrics.waitingRequests == 1)
        #expect(metrics.backpressured == true)

        await fixture.loop.modelLoadingResumeLoadingWaiters(Self.coldModel, failure: "scripted")
        try await fixture.awaitSubmissions(1)
        fixture.completeSubmission(0)
        let served = try await fixture.mock.waitForSnapshot(timeout: .seconds(15)) {
            ServeLoopFixture.terminalCount($0, requestId: "queued") == 1
                && ServeLoopFixture.terminalCount($0, requestId: "cold") == 1
        }
        let servedSnapshot = try #require(served)
        #expect(servedSnapshot.inferenceComplete.filter { $0.requestId == "queued" }.count == 1)
        #expect(servedSnapshot.serviceReservationReleases.filter { $0 == reservation }.count == 1)
        #expect(ServeLoopFixture.terminalCount(servedSnapshot, requestId: "over") == 1)
        try await Self.until { await fixture.loop.admissionMetricsSampleForLocal()?.waitingRequests == 0 }
        #expect(await fixture.stop(task))
    }

    @Test("serve loop queue timeout refuses a waiting request and skips its handler")
    func serveLoopQueueTimeout() async throws {
        let fixture = try await ServeLoopFixture.make(models: [ModelLoadingFixtures.model(Self.coldModel)])
        await fixture.loop.setColdLoadReleasesWorkFIFOForTesting(false)
        await fixture.loop.configureAdmissionControlForTesting(.init(
            requestLimit: 4, byteLimit: 1 << 30,
            highWatermarkRequests: 4, lowWatermarkRequests: 2,
            highWatermarkBytes: 1 << 30, lowWatermarkBytes: 1 << 29,
            queueTimeout: .seconds(2), retryAfterMs: 777))
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        await fixture.loop.modelLoadingMarkLoading(Self.coldModel)

        try await fixture.pushChatRequest(requestId: "cold", body: Self.chatBody(model: Self.coldModel))
        try await Self.until { await fixture.loop.modelLoadingLoadingWaiterCount(Self.coldModel) == 1 }

        let reservation = UUID().uuidString.lowercased()
        let providerKey = await fixture.loop.keyPair.publicKeyBase64
        try await fixture.mock.pushInferenceRequest(
            requestId: "late", providerPublicKeyBase64: providerKey,
            chatRequestJSON: Self.chatBody(model: ServeLoopFixture.modelId), serviceReservationID: reservation)
        try await Self.until { await fixture.loop.admissionControlStateForTesting("late") == .waiting }

        let refused = try await fixture.mock.waitForSnapshot(timeout: .seconds(15)) {
            ServeLoopFixture.terminalCount($0, requestId: "late") == 1
                && $0.serviceReservationReleases.filter { $0 == reservation }.count == 1
        }
        let snapshot = try #require(refused)
        let error = try #require(snapshot.inferenceErrors.first { $0.requestId == "late" })
        #expect(error.statusCode == 429)
        #expect(error.errorReason == .queueFull)
        #expect(error.retryAfterMs == 777)
        #expect(ServeLoopFixture.terminalCount(snapshot, requestId: "late") == 1)
        #expect(snapshot.inferenceErrors.filter { $0.requestId == "late" }.count == 1)
        #expect(snapshot.inferenceComplete.filter { $0.requestId == "late" }.isEmpty)
        #expect(snapshot.serviceReservationReleases.filter { $0 == reservation }.count == 1)
        #expect(await fixture.loop.admissionControlStateForTesting("late") == .expired)
        let metrics = try #require(await fixture.loop.admissionMetricsSampleForLocal())
        #expect(metrics.shedQueueTimeout == 1)
        #expect(metrics.waitingRequests == 0)

        await fixture.loop.modelLoadingResumeLoadingWaiters(Self.coldModel, failure: "scripted")
        let coldTerminal = try await fixture.mock.waitForSnapshot(timeout: .seconds(15)) {
            ServeLoopFixture.terminalCount($0, requestId: "cold") == 1
        }
        let coldSnapshot = try #require(coldTerminal)
        #expect(coldSnapshot.serviceReservationReleases.filter { $0 == reservation }.count == 1)
        #expect(ServeLoopFixture.terminalCount(coldSnapshot, requestId: "late") == 1)
        try await Self.until { await fixture.loop.queuedCoordinatorBytesForTesting() == 0 }
        #expect(fixture.engine.continuations.isEmpty, "expired request skipped model loading/submission")
        let accepted = fixture.mock.snapshot()
        #expect(!accepted.inferenceAccepted.contains { $0.requestId == "late" })
        #expect(await fixture.stop(task))
    }

    @Test("serve loop cancel while waiting frees capacity and skips the handler")
    func serveLoopCancelWhileWaiting() async throws {
        let fixture = try await ServeLoopFixture.make(models: [ModelLoadingFixtures.model(Self.coldModel)])
        await fixture.loop.setColdLoadReleasesWorkFIFOForTesting(false)
        await fixture.loop.configureAdmissionControlForTesting(.init(
            requestLimit: 4, byteLimit: 1 << 30,
            highWatermarkRequests: 4, lowWatermarkRequests: 2,
            highWatermarkBytes: 1 << 30, lowWatermarkBytes: 1 << 29,
            queueTimeout: .seconds(30), retryAfterMs: 1_500))
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        await fixture.loop.modelLoadingMarkLoading(Self.coldModel)

        try await fixture.pushChatRequest(requestId: "cold", body: Self.chatBody(model: Self.coldModel))
        try await Self.until { await fixture.loop.modelLoadingLoadingWaiterCount(Self.coldModel) == 1 }

        let reservation = UUID().uuidString.lowercased()
        let providerKey = await fixture.loop.keyPair.publicKeyBase64
        try await fixture.mock.pushInferenceRequest(
            requestId: "queued", providerPublicKeyBase64: providerKey,
            chatRequestJSON: Self.chatBody(model: ServeLoopFixture.modelId), serviceReservationID: reservation)
        try await Self.until { await fixture.loop.admissionControlStateForTesting("queued") == .waiting }
        #expect(await fixture.loop.admissionMetricsSampleForLocal()?.waitingRequests == 1)

        try await fixture.mock.pushCancel(requestId: "queued")
        try await Self.until { await fixture.loop.admissionControlStateForTesting("queued") == .cancelledWaiting }
        let afterCancel = try #require(await fixture.loop.admissionMetricsSampleForLocal())
        #expect(afterCancel.waitingRequests == 0)
        #expect(afterCancel.cancelledWhileWaiting == 1)

        await fixture.loop.modelLoadingResumeLoadingWaiters(Self.coldModel, failure: "scripted")
        let settled = try await fixture.mock.waitForSnapshot(timeout: .seconds(15)) {
            ServeLoopFixture.terminalCount($0, requestId: "cold") == 1
                && $0.serviceReservationReleases.filter { $0 == reservation }.count == 1
        }
        let settledSnapshot = try #require(settled)
        #expect(ServeLoopFixture.terminalCount(settledSnapshot, requestId: "queued") == 0)
        #expect(settledSnapshot.serviceReservationReleases.filter { $0 == reservation }.count == 1)
        try await Self.until { await fixture.loop.queuedCoordinatorBytesForTesting() == 0 }
        #expect(fixture.engine.continuations.isEmpty, "cancelled request skipped model loading/submission")
        let afterSettle = fixture.mock.snapshot()
        #expect(!afterSettle.inferenceAccepted.contains { $0.requestId == "queued" })
        #expect(await fixture.stop(task))
    }
}
