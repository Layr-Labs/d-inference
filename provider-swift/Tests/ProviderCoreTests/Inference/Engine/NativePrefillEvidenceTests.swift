import Foundation
import MLXLMCommon
import Testing
@testable import ProviderCore

/// GLM-5.3-Flash and MiMo V2.6 run native engines (`supportsPrefillRecoveryRetirement`).
/// Production shapes from 11-13 (`earnings/glm-deadline-evidence/prod`): idle GLM M5 Ultras
/// calibrate about 1,420 tok/s on their 512-token cells and prefill prompts above 4K tokens at
/// 1,378-2,031 tok/s, yet a 13-20-token prompt takes 0.1-1.3 s and records 9-140 tok/s. That
/// sample priced the Tau2 first turn (3,772 tokens, 12.6 s left) at 85 tok/s, 44 s, so the
/// idle Macs refused it. A scripted native block engine stands in for the native engines; the
/// real projection engine gives the verdict. No model weights or real throughput are involved.
@Suite("Native prefill evidence (GLM, MiMo)", .serialized)
struct NativePrefillEvidenceTests {
    private static let calibrated = 1_420.0
    private static let tau2Prompt = 3_772
    /// Milliseconds the Macs had left for the Tau2 first turns (TAU2-AUDIT t13, p50).
    private static let tau2RemainingMs: Int64 = 12_619

    private func nativeBridge(model: String = "glm-5.3-flash", nominalPosture: Bool = true) throws
        -> (EngineV2Bridge, GlobalKVCacheBudget) {
        let engine = try CBv2NativeBlockEngine(tokenizer: PrefillStubTokenizer(), kvBytesCapacity: 1 << 20,
            shutdownGraceSeconds: 0, loopConfig: .init(stepTimeout: 60, watchdogInterval: 0.01),
            reservationForRequest: { _ in 1_024 }, makeSession: { request, cancellation in
                RecoverySession(tokens: request.promptTokens.count, cancellation: cancellation,
                    gate: nil, decodeGate: nil)
            })
        let budget = GlobalKVCacheBudget(capFraction: 0.9, activationReserveBytes: 0) {
            .init(total: 8 << 30, active: 0, cache: 0, systemAvailable: 8 << 30)
        }
        let bridge = EngineV2Bridge(engine: engine, modelId: model,
            tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [],
            prefillDeadlineMode: .enforce, kvBytesPerToken: 1, kvBudget: budget,
            calibrationPosturePermitsWork: { nominalPosture })
        return (bridge, budget)
    }

    /// A native MiMo bridge: the scripted engine, owned by a load transaction.
    private func mimoBridge() async throws -> EngineV2Bridge {
        let (bridge, _) = try nativeBridge(model: "mimo-v2.6-flash-mopd")
        await bridge.markNativeMiMoForTest()
        return bridge
    }

    /// An ordinary (non-native) engine, as the other models run.
    private func ordinaryBridge() -> EngineV2Bridge {
        EngineV2Bridge(engine: PrefillScriptEngine(), modelId: "gemma-4-26b-qat-4bit",
            tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [],
            prefillDeadlineMode: .enforce, calibrationPosturePermitsWork: { true })
    }

    private func cold(_ tps: Double, prompt: Int, at: ContinuousClock.Instant) -> EngineRateObservation {
        EngineRateObservation(phase: "isolated_prefill", tps: tps, prompt: prompt, context: prompt,
            cache: "cold", overlap: .init(), at: at, postureEpoch: nil, aggregate: true)
    }

    /// The startup (GLM) or maintenance (MiMo) calibration's measured 512-token cell.
    private func calibrate(_ bridge: EngineV2Bridge, _ tps: Double = calibrated, prompt: Int = 512,
        at: ContinuousClock.Instant) async {
        await bridge.applyRateObservation(cold(tps, prompt: prompt, at: at),
            requestID: "calibration-cell", calibration: true)
    }

    private func serve(_ bridge: EngineV2Bridge, _ tps: Double, prompt: Int, at: ContinuousClock.Instant) async {
        await bridge.applyRateObservation(cold(tps, prompt: prompt, at: at),
            requestID: "served-\(prompt)", calibration: false)
    }

    private func policy(_ bridge: EngineV2Bridge, prompt: Int,
        remainingMs: Int64 = tau2RemainingMs) async throws -> CBv2FirstTokenDeadlineAdmission {
        try #require(await bridge.firstTokenDeadlineAdmission(
            deadline: .init(relativeBudgetMilliseconds: remainingMs), isMultimodal: false,
            requestID: "priced", promptTokens: prompt))
    }

    private func prefillRate(_ bridge: EngineV2Bridge, prompt: Int) async throws -> Double {
        try #require(try await policy(bridge, prompt: prompt).conservativePrefillTokensPerSecond)
    }

    /// The published `isolated_prefill` measurement that routing reads.
    private func publishedIsolatedPrefill(_ bridge: EngineV2Bridge) async throws -> Double {
        let measurements = try #require(await bridge.backendSlotCapacity().performanceMeasurements)
        return try #require(measurements.isolatedPrefill).tokensPerSecond
    }

    private func projectionEngine() -> EngineV2 {
        let model = DeadlineAdmissionFixtureModel()
        return EngineV2(model: model, layerKinds: model.kinds,
            backend: CBv2ContiguousKVBackend(config: .init(bytesCapacity: 1 << 24)),
            cacheProvider: CBv2LayerCacheBank(layerKinds: model.kinds),
            sampler: CBv2GreedySampler(), schedulerConfig: .init(
                maxConcurrentRequests: 1, maxBatchedTokensPerStep: 4_096,
                prefillChunkSize: 4_096, maxConcurrentPartialPrefills: 1,
                maxWaiting: 4, enablePrefixCache: false))
    }

    @Test("a 13-token prompt's sample no longer prices GLM's 3,772-token Tau2 first turn, and the engine admits it")
    func tinyPromptCannotPriceTheTau2FirstTurn() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(600))
        await bridge.updateDecodeTpsEwma(60)
        // 13 tokens in about one second: the request's fixed cost, not a prefill rate.
        await serve(bridge, 13, prompt: 13, at: now - .seconds(5))
        let admission = try await policy(bridge, prompt: Self.tau2Prompt)
        let rate = try #require(admission.conservativePrefillTokensPerSecond)
        #expect(rate >= Self.calibrated)
        // The SDK projection that refused the run: 3,772 tokens at 13 tok/s is 290 s.
        let engine = projectionEngine()
        let result = try await engine.submit(.init(id: .init(7), promptTokens: Array(repeating: 1,
            count: Self.tau2Prompt), maxTokens: 1), firstTokenDeadline: admission)
        guard case .admitted(let events, .bounded(_, let projected), _, let retirement) = result else {
            await engine.shutdown()
            await bridge.shutdown()
            Issue.record("an idle native Mac must admit the Tau2 first turn: \(result)")
            return
        }
        #expect(projected < .seconds(3))
        for await _ in events {}
        await retirement.wait()
        await engine.shutdown()
        await bridge.shutdown()
    }

    @Test("a tiny prompt every minute cannot walk an idle GLM Mac's estimate down (production Mac 7)")
    func tinyPromptsEveryMinuteDoNotDecayTheEstimate() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(1_200))
        // A 60K-token prompt measured 2,000 tok/s fifteen minutes ago.
        await serve(bridge, 2_000, prompt: 60_653, at: now - .seconds(900))
        // Then a 10-token prompt at about 9 tok/s once a minute.
        for minute in (0..<12).reversed() {
            await serve(bridge, 9, prompt: 10, at: now - .seconds(60 * minute + 5))
        }
        // The estimate ignores them.
        #expect(await bridge._testIsolatedPrefillTps() == 2_000)
        #expect(try await prefillRate(bridge, prompt: 23_466) == 2_000)
        #expect(try await prefillRate(bridge, prompt: Self.tau2Prompt) == 2_000)
        await bridge.shutdown()
    }

    @Test("a busy GLM Mac prices from its long-prompt evidence, not from a tiny prompt")
    func busyMacUsesLongPromptEvidence() async throws {
        let (bridge, budget) = try nativeBridge()
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(1_200))
        await serve(bridge, 1_900, prompt: 20_000, at: now - .seconds(600))
        #expect(budget.serviceBudget.acquire(ownerID: "another-model", concurrency: 4))
        await serve(bridge, 13, prompt: 13, at: now - .seconds(5))
        // Busy: no calibrated floor, but the tiny prompt does not count either.
        #expect(try await prefillRate(bridge, prompt: 23_466) == 1_900)
        budget.serviceBudget.release(ownerID: "another-model")
        await bridge.shutdown()
    }

    @Test("the smallest prompt-size bucket cannot undercut a native prompt with a short sample")
    func shortBucketDoesNotTightenNativePrompts() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(1_200))
        // A 540-token prompt took 4.5 s on an idle Mac that had just woken.
        await serve(bridge, 120, prompt: 540, at: now - .seconds(5))
        #expect(try await prefillRate(bridge, prompt: 1_000) == Self.calibrated)
        #expect(try await prefillRate(bridge, prompt: Self.tau2Prompt) == Self.calibrated)
        await bridge.shutdown()
    }

    @Test("MiMo: a tiny prompt between maintenance cells does not drag the 512-token rate down")
    func mimoMaintenanceRateHolds() async throws {
        let bridge = try await mimoBridge()
        #expect(await bridge.nativePrefillEvidenceApplies)
        let now = ContinuousClock.now
        // MiMo's maintenance plan: 512, 4,096 and 512 prompt tokens.
        await calibrate(bridge, 450, at: now - .seconds(100))
        await calibrate(bridge, 600, prompt: 4_096, at: now - .seconds(90))
        await calibrate(bridge, 450, at: now - .seconds(80))
        // An 18-token prompt at 6 tok/s: today 0.3 of it pulls 450 down to 317 tok/s,
        // which refuses a 4,242-token turn with 12.7 s left (13.4 s projected).
        await serve(bridge, 6, prompt: 18, at: now - .seconds(5))
        let rate = try await prefillRate(bridge, prompt: 4_242)
        #expect(rate == 450)
        #expect(Double(4_242) / rate < 12.7)
        await bridge.shutdown()
    }

    @Test("fresh slow evidence from a long prompt still prices an idle native Mac")
    func freshLongPromptEvidenceIsTrusted() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(1_200))
        // Something else slowed this Mac: a 6,000-token prompt ran at 400 tok/s 30 s ago.
        await serve(bridge, 400, prompt: 6_000, at: now - .seconds(30))
        #expect(try await prefillRate(bridge, prompt: Self.tau2Prompt) == 400)
        #expect(try await prefillRate(bridge, prompt: 6_000) == 400)
        await bridge.shutdown()
    }

    @Test("ordinary engines ignore slower sub-calibration cold prompts (<512 tokens) for published prefill and <=1024 bucket admission while keeping real prompts and the off switch")
    func ordinaryEnginesFilterShortColdPrefill() async throws {
        let bridge = ordinaryBridge()
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(600))
        // A 13-token prompt at 13 tok/s stays in its <=1,024 bucket without
        // poisoning published isolated/observed prefill rates, refreshing the
        // expired 120 s aggregate window, or tightening a 1,000-token prompt.
        await serve(bridge, 13, prompt: 13, at: now - .seconds(5))
        #expect(await bridge._testIsolatedPrefillTps() == Self.calibrated)
        #expect(try await publishedIsolatedPrefill(bridge) == Self.calibrated)
        #expect(await bridge.isolatedPrefillEvidenceExpired(at: now))
        #expect(try await prefillRate(bridge, prompt: 1_000) == Self.calibrated)
        // A slower contended sub-calibration cold prompt also does not drag
        // observedPrefillTpsEwma down.
        let contendedShort = EngineRateObservation(phase: "contended_prefill", tps: 20, prompt: 120,
            context: 120, cache: "cold", overlap: .init(contended: true, peakRequests: 2),
            at: now - .seconds(4), postureEpoch: nil, aggregate: true)
        await bridge.applyRateObservation(contendedShort, requestID: "contended-short", calibration: false)
        #expect(await bridge.backendSlotCapacity().observedPrefillTps == Self.calibrated)
        // A slower prompt at or above 512 tokens after expiry restarts the estimate.
        await serve(bridge, 600, prompt: 512, at: now - .seconds(3))
        #expect(await bridge._testIsolatedPrefillTps() == 600)
        await bridge.shutdown()

        // On fresh evidence (< 120 s), a >= 512-token prompt blends normally.
        let freshBridge = ordinaryBridge()
        await calibrate(freshBridge, at: now - .seconds(30))
        await serve(freshBridge, 600, prompt: 512, at: now - .seconds(5))
        #expect(await freshBridge._testIsolatedPrefillTps() == 0.3 * 600 + 0.7 * Self.calibrated)
        await freshBridge.shutdown()

        // Disabling DARKBLOOM_TTFT_SHORT_PREFILL_FILTER restores the prior behavior.
        let legacy = EngineV2Bridge(engine: PrefillScriptEngine(), modelId: "gemma-4-26b-qat-4bit",
            tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [],
            prefillDeadlineMode: .enforce, calibrationPosturePermitsWork: { true },
            shortColdPrefillFilter: false)
        await calibrate(legacy, at: now - .seconds(600))
        await serve(legacy, 13, prompt: 13, at: now - .seconds(5))
        #expect(await legacy._testIsolatedPrefillTps() == 13)
        #expect(try await prefillRate(legacy, prompt: Self.tau2Prompt) == Self.calibrated / 8)
        await legacy.shutdown()
    }

    @Test("the short cold prefill filter switch is on by default and reaches launchd")
    func shortColdPrefillFilterSwitchAndPassthrough() {
        let key = ShortColdPrefillFilter.environmentKey
        #expect(key == "DARKBLOOM_TTFT_SHORT_PREFILL_FILTER")
        #expect(ShortColdPrefillFilter.resolve(environment: [:]))
        for value in ["1", "true", "on", "", "\n"] {
            #expect(ShortColdPrefillFilter.resolve(environment: [key: value]))
        }
        for value in ["0", "false", "OFF", " no ", "0\n"] {
            #expect(!ShortColdPrefillFilter.resolve(environment: [key: value]))
        }
        #expect(ShortColdPrefillFilter.isShortPrompt(511))
        #expect(!ShortColdPrefillFilter.isShortPrompt(512))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }

    @Test("a short prompt faster than the estimate raises it; a slower one is ignored")
    func shortPromptRaisesButNeverLowers() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        await calibrate(bridge, 450, at: now - .seconds(60))
        await serve(bridge, 600, prompt: 3_000, at: now - .seconds(30))
        let raised = 0.3 * 600 + 0.7 * 450
        #expect(await bridge._testIsolatedPrefillTps() == raised)
        await serve(bridge, 100, prompt: 3_000, at: now - .seconds(20))
        #expect(await bridge._testIsolatedPrefillTps() == raised)
        // The published rates, which routing reads, leave the slower sample out;
        // it stays in its prompt-size bucket.
        let capacity = await bridge.backendSlotCapacity()
        #expect(capacity.observedPrefillTps == raised)
        let measurements = try #require(capacity.performanceMeasurements)
        let aggregate = try #require(measurements.isolatedPrefill)
        #expect(aggregate.sampleCount == 2)
        #expect(aggregate.tokensPerSecond == raised)
        let shortCold = measurements.workloadBuckets.filter { (bucket: PerformanceWorkloadBucket) -> Bool in
            bucket.phase == "prefill" && bucket.promptTokenBucket == 4_096 && bucket.cacheState == "cold"
        }
        #expect(shortCold.map(\.observation.sampleCount) == [2])
        await bridge.shutdown()
    }

    @Test("off nominal posture, a native Mac gets no calibrated floor")
    func noFloorOffNominalPosture() async throws {
        let (bridge, _) = try nativeBridge(nominalPosture: false)
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(1_200))
        await serve(bridge, 700, prompt: 8_000, at: now - .seconds(600))
        #expect(try await prefillRate(bridge, prompt: Self.tau2Prompt) == 700)
        await bridge.shutdown()
    }

    @Test("another native block engine (Diffusion Gemma) keeps today's estimator")
    func otherNativeBlockEnginesUnchanged() async throws {
        let (bridge, _) = try nativeBridge(model: "diffusion-gemma-fixture")
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(600))
        await serve(bridge, 13, prompt: 13, at: now - .seconds(5))
        #expect(await !bridge.nativePrefillEvidenceApplies)
        #expect(await bridge._testIsolatedPrefillTps() == 13)
        #expect(try await prefillRate(bridge, prompt: Self.tau2Prompt) == 13)
        await bridge.shutdown()
    }

    @Test("a slow long prompt ten minutes ago does not keep an idle Mac refusing")
    func oldSlowLongPromptGivesWayToTheFloor() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(1_200))
        await serve(bridge, 400, prompt: 6_000, at: now - .seconds(600))
        #expect(await bridge._testIsolatedPrefillTps() == 400)
        #expect(try await prefillRate(bridge, prompt: Self.tau2Prompt) == Self.calibrated)
        await bridge.shutdown()
    }

    @Test("a late long-prompt sample does not age the evidence")
    func lateSampleKeepsTheNewestDate() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(1_200))
        await serve(bridge, 800, prompt: 6_000, at: now - .seconds(10))
        // Completed out of order: measured before the newest sample.
        await serve(bridge, 700, prompt: 8_000, at: now - .seconds(200))
        let blended = 0.3 * 700 + 0.7 * 800
        #expect(await bridge._testIsolatedPrefillTps() == blended)
        // The evidence is still 10 s old, so the calibration floor does not apply.
        #expect(try await prefillRate(bridge, prompt: Self.tau2Prompt) == blended)
        await bridge.shutdown()
    }

    @Test("a fresh 1-4K prompt still tightens a prompt of its size; the smallest bucket never does")
    func comparableBucketStillTightens() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(1_200))
        // Slower than the estimate, so it stays out of it, but it is real
        // evidence for prompts of 1,025-4,096 tokens.
        await serve(bridge, 300, prompt: 3_000, at: now - .seconds(5))
        #expect(await bridge._testIsolatedPrefillTps() == Self.calibrated)
        #expect(try await prefillRate(bridge, prompt: Self.tau2Prompt) == 300)
        await serve(bridge, 120, prompt: 540, at: now - .seconds(4))
        #expect(try await prefillRate(bridge, prompt: 1_000) == Self.calibrated)
        await bridge.shutdown()
    }

    @Test("a calibrated GLM Mac prices a short prompt by projection, not the exclusive recovery")
    func calibratedNativeMacSkipsRecovery() async throws {
        let deadline = FirstContentDeadline(relativeBudgetMilliseconds: 9_326)
        for evidence in [true, false] {
            let engine = try CBv2NativeBlockEngine(tokenizer: PrefillStubTokenizer(), kvBytesCapacity: 1 << 20,
                shutdownGraceSeconds: 0, loopConfig: .init(stepTimeout: 60, watchdogInterval: 0.01),
                reservationForRequest: { _ in 1_024 }, makeSession: { request, cancellation in
                    RecoverySession(tokens: request.promptTokens.count, cancellation: cancellation,
                        gate: nil, decodeGate: nil)
                })
            let bridge = EngineV2Bridge(engine: engine, modelId: "glm-5.3-flash",
                tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [],
                prefillDeadlineMode: .enforce, calibrationPosturePermitsWork: { true },
                nativePrefillEvidence: evidence)
            await calibrate(bridge, at: .now - .seconds(600))
            // Expired evidence: today the 384-token prompt would take the recovery.
            #expect(await bridge.canRecoverPrefillEvidence(promptTokens: 384, maxOutputTokens: 1,
                deadline: deadline, isMultimodal: false) == !evidence)
            if evidence {
                #expect(try await prefillRate(bridge, prompt: 384) == Self.calibrated)
            }
            await bridge.shutdown()
        }
    }

    @Test("a faster short prompt raises the estimate but does not date it: an idle Mac keeps its floor")
    func raisingShortSampleDoesNotDateTheEvidence() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(1_200))
        await serve(bridge, 400, prompt: 6_000, at: now - .seconds(600))
        await serve(bridge, 800, prompt: 3_000, at: now - .seconds(5))
        #expect(await bridge._testIsolatedPrefillTps() == 0.3 * 800 + 0.7 * 400)
        #expect(try await prefillRate(bridge, prompt: 23_466) == Self.calibrated)
        await bridge.shutdown()
    }

    @Test("after an evidence gap faster short prompts blend into the estimate instead of replacing it")
    func fasterShortSamplesBlendAfterAGap() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(1_200))
        await serve(bridge, 2_500, prompt: 3_000, at: now - .seconds(10))
        await serve(bridge, 2_000, prompt: 3_000, at: now - .seconds(5))
        #expect(await bridge._testIsolatedPrefillTps() == 0.3 * 2_000 + 0.7 * (0.3 * 2_500 + 0.7 * 1_420))
        await bridge.shutdown()
    }

    @Test("a long prompt after a gap restarts the published isolated rate with the estimate")
    func longPromptRestartsThePublishedRate() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        await calibrate(bridge, at: now - .seconds(1_200))
        // A faster short prompt after the gap: the estimate blends it in, while the
        // published rate restarts on its own clock and reads above the estimate.
        await serve(bridge, 2_500, prompt: 3_000, at: now - .seconds(60))
        #expect(await bridge._testIsolatedPrefillTps() == 0.3 * 2_500 + 0.7 * 1_420)
        #expect(try await publishedIsolatedPrefill(bridge) == 2_500)
        // The next long prompt restarts both.
        await serve(bridge, 1_950, prompt: 6_000, at: now - .seconds(5))
        #expect(await bridge._testIsolatedPrefillTps() == 1_950)
        #expect(try await publishedIsolatedPrefill(bridge) == 1_950)
        await bridge.shutdown()
    }

    @Test("before its first calibration cell a faster sample after a gap replaces a low estimate on the published clock")
    func uncalibratedNativeMacRestartsOnItsOwnClock() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        // The first prompt was a few tokens; no calibration cell yet.
        await serve(bridge, 9, prompt: 13, at: now - .seconds(600))
        #expect(await bridge._testIsolatedPrefillTps() == 9)
        // A recovery-sized prompt after the gap replaces it instead of nudging it to 126.
        await serve(bridge, 400, prompt: 384, at: now - .seconds(5))
        #expect(await bridge._testIsolatedPrefillTps() == 400)
        await bridge.shutdown()
    }

    @Test("before its first calibration cell a faster short prompt keeps its bucket's slower reading")
    func uncalibratedRestartKeepsTheBucket() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        await serve(bridge, 2_000, prompt: 6_000, at: now - .seconds(600))
        // A slower 3,000-token prompt stays out of the estimate but in its bucket.
        await serve(bridge, 1_000, prompt: 3_000, at: now - .seconds(30))
        // A faster one after the gap restarts the estimate and the published rate,
        // and blends into the bucket on the bucket's own clock.
        await serve(bridge, 2_500, prompt: 3_000, at: now - .seconds(5))
        #expect(await bridge._testIsolatedPrefillTps() == 2_500)
        #expect(try await publishedIsolatedPrefill(bridge) == 2_500)
        #expect(try await prefillRate(bridge, prompt: Self.tau2Prompt) == 0.3 * 2_500 + 0.7 * 1_000)
        await bridge.shutdown()
    }

    @Test("before its first calibration cell a GLM Mac still recovers; a slower short sample backs the recovery off")
    func uncalibratedNativeMacStillRecovers() async throws {
        let (bridge, _) = try nativeBridge()
        let now = ContinuousClock.now
        // A long prompt ten minutes ago and no calibration cell yet.
        await serve(bridge, 2_000, prompt: 6_000, at: now - .seconds(600))
        let deadline = FirstContentDeadline(relativeBudgetMilliseconds: 9_326)
        #expect(await bridge.canRecoverPrefillEvidence(promptTokens: 384, maxOutputTokens: 1,
            deadline: deadline, isMultimodal: false))
        // The recovery's own sample is slower than the estimate: it is not
        // counted, so the recovery retires unmeasured and waits out its backoff.
        #expect(await !bridge.recoverWithSampleForTest(cold(120, prompt: 384, at: .now)))
        #expect(await bridge._testIsolatedPrefillTps() == 2_000)
        await bridge.shutdown()
    }

    @Test("the switch, or the estimator corrections' switch, restores today's estimator")
    func switchesRestoreTodaysEstimator() async throws {
        for (evidence, fixes) in [(false, true), (true, false)] {
            let engine = try CBv2NativeBlockEngine(tokenizer: PrefillStubTokenizer(), kvBytesCapacity: 1 << 20,
                shutdownGraceSeconds: 0, loopConfig: .init(stepTimeout: 60, watchdogInterval: 0.01),
                reservationForRequest: { _ in 1_024 }, makeSession: { request, cancellation in
                    RecoverySession(tokens: request.promptTokens.count, cancellation: cancellation,
                        gate: nil, decodeGate: nil)
                })
            let bridge = EngineV2Bridge(engine: engine, modelId: "glm-5.3-flash",
                tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [],
                prefillDeadlineMode: .enforce, calibrationPosturePermitsWork: { true },
                admissionFixes: fixes, nativePrefillEvidence: evidence)
            let now = ContinuousClock.now
            await calibrate(bridge, at: now - .seconds(600))
            await serve(bridge, 13, prompt: 13, at: now - .seconds(5))
            #expect(await !bridge.nativePrefillEvidenceApplies)
            #expect(await bridge._testIsolatedPrefillTps() == 13)
            #expect(try await prefillRate(bridge, prompt: Self.tau2Prompt) == 13)
            await bridge.shutdown()
        }
    }

    @Test("the switch is on by default, only an explicit off value disables it, and it reaches launchd")
    func switchParsingAndPassthrough() {
        let key = NativePrefillEvidence.environmentKey
        #expect(key == "DARKBLOOM_TTFT_NATIVE_PREFILL_EVIDENCE")
        #expect(NativePrefillEvidence.resolve(environment: [:]))
        for value in ["1", "true", "on", "", "\n"] {
            #expect(NativePrefillEvidence.resolve(environment: [key: value]))
        }
        for value in ["0", "false", "OFF", " no ", "0\n"] {
            #expect(!NativePrefillEvidence.resolve(environment: [key: value]))
        }
        #expect(NativePrefillEvidence.resolve(environment: [DeadlineRefusalProbe.environmentKey: "0"]))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }

    @Test("the native rate policy")
    func nativeRatePolicy() {
        let fresh = Duration.seconds(30), expired = Duration.seconds(300), ancient = Duration.seconds(36_000)
        func rate(_ observed: Double?, _ anchor: Double?, _ age: Duration?, idle: Bool = true,
            nominal: Bool = true) -> Double? {
            NativePrefillEvidence.resolve(observed: observed, anchor: anchor, evidenceAge: age,
                macIdle: idle, nominalPosture: nominal)
        }
        // Idle at nominal posture with old or no counted evidence: never below the
        // anchor, and never skipped, however old.
        #expect(rate(13, 1_420, expired) == 1_420)
        #expect(rate(13, 1_420, ancient) == 1_420)
        #expect(rate(2_000, 1_420, ancient) == 2_000)
        #expect(rate(nil, 1_420, nil) == 1_420)
        #expect(rate(13, 1_420, nil) == 1_420)
        // Fresh counted evidence, a busy Mac or off-nominal posture: one eighth of the anchor at most.
        #expect(rate(400, 1_420, fresh) == 400)
        #expect(rate(13, 1_420, fresh) == 177.5)
        #expect(rate(13, 1_420, expired, idle: false) == 177.5)
        #expect(rate(13, 1_420, ancient, nominal: false) == 177.5)
        // No anchor: the measured rate, or no rate.
        #expect(rate(13, nil, ancient) == 13)
        #expect(rate(nil, nil, nil) == nil)
        #expect(rate(nil, 1_420, fresh, idle: false) == nil)
        // Invalid inputs.
        #expect(rate(.nan, nil, fresh) == nil)
        #expect(rate(400, .infinity, expired) == 400)
        // Samples above the 4,096-token bucket count either way.
        #expect(!NativePrefillEvidence.countsAsRateSample(promptTokens: 4_096))
        #expect(NativePrefillEvidence.countsAsRateSample(promptTokens: 4_097))
        // Only the smallest prompt-size bucket is set aside.
        #expect(!NativePrefillEvidence.bucketTightens(promptTokens: 1_024))
        #expect(NativePrefillEvidence.bucketTightens(promptTokens: 1_025))
    }
}

private extension EngineV2Bridge {
    /// What `attachNativeTransaction` records for a native MiMo load.
    func markNativeMiMoForTest() { nativeTransactionID = UUID() }

    /// One admitted recovery whose only sample is `observation`, booked as the
    /// bridge books it; true when another recovery may start at once.
    func recoverWithSampleForTest(_ observation: EngineRateObservation) -> Bool {
        prefillEvidenceRecovery.acquire("recovery", evidenceGuard: nil)
        prefillEvidenceRecovery.admit("recovery")
        applyRateObservation(observation, requestID: "recovery", calibration: false)
        prefillEvidenceRecovery.retire("recovery")
        return prefillEvidenceRecovery.available()
    }
}
