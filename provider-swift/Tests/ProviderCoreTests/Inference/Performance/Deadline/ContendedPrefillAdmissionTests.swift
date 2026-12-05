import Foundation
import MLXLMCommon
import Testing
@testable import ProviderCore

/// F27 (a), `ContendedPrefillAdmission`: before an ordinary engine has any
/// isolated prefill rate, a request arriving while the Mac is busy is priced
/// at the fresh contended prefill rate instead of admitted unprojected.
/// Synthetic observations and a scripted engine; no model or GPU.
@Suite("Contended prefill admission before isolated evidence", .serialized)
struct ContendedPrefillAdmissionTests {
    private func makeBridge(contended: Bool = true, fixes: Bool = true) -> EngineV2Bridge {
        EngineV2Bridge(engine: PrefillScriptEngine(), modelId: "qwen4-a3b-contended",
            tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [],
            prefillDeadlineMode: .enforce, calibrationPosturePermitsWork: { true },
            admissionFixes: fixes, contendedPrefillAdmission: contended)
    }

    private func observation(_ phase: String, tps: Double, at: ContinuousClock.Instant,
        contended: Bool) -> EngineRateObservation {
        EngineRateObservation(phase: phase, tps: tps, prompt: 512, context: 512, cache: "cold",
            overlap: .init(contended: contended, peakRequests: contended ? 4 : 1), at: at,
            postureEpoch: nil, aggregate: true)
    }

    private func admittedRate(_ bridge: EngineV2Bridge) async -> Double?? {
        await bridge.firstTokenDeadlineAdmission(deadline: .init(relativeBudgetMilliseconds: 10_000),
            isMultimodal: false, requestID: "incoming", promptTokens: 1_000)
            .map { $0.conservativePrefillTokensPerSecond }
    }

    @Test("the switch is on by default, only an explicit off value disables it, and it is forwarded")
    func switchParsingAndForwarding() {
        let key = ContendedPrefillAdmission.environmentKey
        #expect(key == "DARKBLOOM_CONTENDED_PREFILL_ADMISSION")
        #expect(ContendedPrefillAdmission.resolve(environment: [:]))
        #expect(ContendedPrefillAdmission.resolve(environment: [key: "1"]))
        for off in ["0", "false", " OFF ", "no\n"] {
            #expect(!ContendedPrefillAdmission.resolve(environment: [key: off]), "\(off.debugDescription)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }

    @Test("the rate: the contended one only on a busy Mac, and only a usable one")
    func ratePolicy() {
        #expect(ContendedPrefillAdmission.rate(contended: 300, macIdle: false) == 300)
        #expect(ContendedPrefillAdmission.rate(contended: 300, macIdle: true) == nil, "idle: measure alone")
        #expect(ContendedPrefillAdmission.rate(contended: nil, macIdle: false) == nil)
        for bad in [0, -1, Double.nan, .infinity] {
            #expect(ContendedPrefillAdmission.rate(contended: bad, macIdle: false) == nil, "\(bad)")
        }
    }

    /// The F27 window: contended samples only (a burst from load on), a busy
    /// Mac. The request is projected at the contended rate; switched off, it
    /// is admitted unprojected as before.
    @Test("a busy Mac without isolated evidence projects at the contended rate")
    func busyMacProjectsAtTheContendedRate() async throws {
        for on in [true, false] {
            let bridge = makeBridge(contended: on)
            await bridge.applyRateObservation(observation("contended_prefill", tps: 400, at: .now, contended: true),
                requestID: "burst-1", calibration: false)
            await bridge.markBusyForContendedTest("burst-2")
            let rate = await admittedRate(bridge)
            if on {
                #expect(rate == .some(.some(400)), "projected at the contended rate")
            } else {
                #expect(rate == nil, "switched off: admitted unprojected")
            }
            await bridge.shutdown()
        }
    }

    @Test("an idle Mac, or no fresh contended sample, still admits unprojected")
    func idleOrStaleStaysUnprojected() async throws {
        let idle = makeBridge()
        await idle.applyRateObservation(observation("contended_prefill", tps: 400, at: .now, contended: true),
            requestID: "earlier", calibration: false)
        #expect(await admittedRate(idle) == nil, "idle: the request prefills alone and measures")
        await idle.shutdown()

        let stale = makeBridge()
        await stale.applyRateObservation(observation("contended_prefill", tps: 400,
            at: .now - EnginePerformanceMeasurements.freshness - .seconds(10), contended: true),
            requestID: "long-ago", calibration: false)
        await stale.markBusyForContendedTest("busy")
        #expect(await admittedRate(stale) == nil, "a stale contended rate is not evidence")
        await stale.shutdown()

        let none = makeBridge()
        await none.markBusyForContendedTest("busy")
        #expect(await admittedRate(none) == nil, "no sample at all")
        await none.shutdown()
    }

    /// Isolated evidence keeps deciding: the contended rate never replaces it,
    /// and the legacy estimator path (fixes off) is unchanged.
    @Test("isolated evidence and the legacy estimator path are unchanged")
    func isolatedEvidenceIsUnchanged() async throws {
        let bridge = makeBridge()
        await bridge.applyRateObservation(observation("isolated_prefill", tps: 2_000, at: .now, contended: false),
            requestID: "alone", calibration: false)
        await bridge.applyRateObservation(observation("contended_prefill", tps: 400, at: .now, contended: true),
            requestID: "burst", calibration: false)
        await bridge.markBusyForContendedTest("busy")
        let rate = try #require(await admittedRate(bridge)) ?? 0
        #expect(rate > 400, "the isolated estimate prices it, not the contended rate: \(rate)")
        await bridge.shutdown()

        let legacy = makeBridge(fixes: false)
        await legacy.applyRateObservation(observation("contended_prefill", tps: 400, at: .now, contended: true),
            requestID: "burst", calibration: false)
        await legacy.markBusyForContendedTest("busy")
        #expect(await admittedRate(legacy) == nil, "fixes off: the earlier path")
        await legacy.shutdown()
    }
}

private extension EngineV2Bridge {
    /// Another request is about to submit: the Mac is not idle.
    func markBusyForContendedTest(_ id: String) { pendingSubmissionIDs.insert(id) }
}
