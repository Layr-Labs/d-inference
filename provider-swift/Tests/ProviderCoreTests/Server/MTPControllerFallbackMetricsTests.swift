import MLXLMCommon
import Testing
@testable import ProviderCore

/// `mtp_controller_fallbacks_total{model,reason}` on the local `/metrics`: the
/// SDK's per-reason plan counts (`CBv2MTPMetrics.controllerFallbacks`), so the
/// share of decode steps a non-drafting row kept plain (`ineligible`, e.g. a
/// row inside a held call frame) is measurable in production.
@Suite("/metrics: MTP controller fallbacks by reason")
struct MTPControllerFallbackMetricsTests {
    private func snapshot(
        _ fallbacks: [String: Int], prefoldWindows: Int = 0, plainEmissionsCounted: Bool = false
    ) -> ProviderMTPStatusSnapshot {
        var metrics = CBv2MTPMetrics()
        metrics.active = true
        metrics.rounds = 10
        metrics.draftedTokens = 30
        metrics.acceptedTokens = 20
        metrics.emittedTokens = 30
        metrics.plainEmittedTokens = 7
        metrics.controllerFallbacks = fallbacks
        metrics.prefoldWindows = prefoldWindows
        let status = MTPActivationStatus(
            configured: true, active: true, reason: nil, source: .inline,
            revision: "inline-test", artifactBytes: 1024, assistantBytes: 512)
        return ProviderMTPStatusSnapshot(
            status: status, metrics: metrics, plainEmissionsCounted: plainEmissionsCounted)
    }

    @Test("emitted tokens: verify rounds plus the plain loop, only where the SDK counts the plain loop")
    func emittedTokensRequireAccounting() {
        let counted = MTPPrometheusRenderer.render([
            .init(model: "m", snapshot: snapshot([:], plainEmissionsCounted: true)),
        ])
        #expect(counted.contains(
            "# TYPE mtp_tokens_emitted_total counter\nmtp_tokens_emitted_total{model=\"m\"} 37\n"))
        #expect(counted.contains(
            "# TYPE mtp_tokens_plain_emitted_total counter\nmtp_tokens_plain_emitted_total{model=\"m\"} 7\n"))
        let lines = counted.split(separator: "\n").map(String.init)
        let accepted = lines.firstIndex(of: "# TYPE mtp_tokens_accepted_total counter")
        let emitted = lines.firstIndex(of: "# TYPE mtp_tokens_emitted_total counter")
        #expect(accepted != nil && emitted != nil && emitted! > accepted!)

        // Without the switch the SDK leaves the plain count at zero, so a sum
        // would undercount: neither family is exported.
        let uncounted = MTPPrometheusRenderer.render([.init(model: "m", snapshot: snapshot([:]))])
        #expect(!uncounted.contains("mtp_tokens_emitted_total"))
        #expect(!uncounted.contains("mtp_tokens_plain_emitted_total"))
        #expect(uncounted.contains("mtp_tokens_accepted_total{model=\"m\"} 20"))

        // A cluster pair reports no plain count, even when it is counted locally.
        var totals = DistributedMTPTotals()
        totals.reported = true
        totals.rounds = 3
        let pair = ProviderMTPStatusSnapshot(pair: totals)
        #expect(pair.plainEmittedTokens == nil)
        let mixed = MTPPrometheusRenderer.render([
            .init(model: "local", snapshot: snapshot([:], plainEmissionsCounted: true)),
            .init(model: "pair", snapshot: pair),
        ])
        #expect(mixed.split(separator: "\n").filter { $0.hasPrefix("mtp_tokens_emitted_total{") }
            == ["mtp_tokens_emitted_total{model=\"local\"} 37"])
    }

    @Test("the accounting switch parses as the SDK reads it")
    func accountingSwitchMatchesTheSDK() {
        let key = "DARKBLOOM_CBV2_MTP_ACCOUNTING"
        for raw in ["1", "true", "YES", " on\n"] {
            #expect(ProviderMTPStatusSnapshot.countsPlainEmissions([key: raw]), "\(raw)")
        }
        for raw in ["0", "false", "off", "", "2", "enabled"] {
            #expect(!ProviderMTPStatusSnapshot.countsPlainEmissions([key: raw]), "\(raw)")
        }
        #expect(!ProviderMTPStatusSnapshot.countsPlainEmissions([:]))
    }

    @Test("one counter line per reason, sorted, under one TYPE header, every slot labelled")
    func reasonsAreExported() {
        let text = MTPPrometheusRenderer.render([
            .init(model: "qwen4-a3b", snapshot: snapshot(["ineligible": 7, "cohort_rows": 2, "hysteresis": 40])),
            .init(model: "other\"model", snapshot: snapshot(["ineligible": 1])),
        ])
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.filter { $0 == "# TYPE mtp_controller_fallbacks_total counter" }.count == 1)
        let samples = lines.filter { $0.hasPrefix("mtp_controller_fallbacks_total{") }
        #expect(samples == [
            "mtp_controller_fallbacks_total{model=\"qwen4-a3b\",reason=\"cohort_rows\"} 2",
            "mtp_controller_fallbacks_total{model=\"qwen4-a3b\",reason=\"hysteresis\"} 40",
            "mtp_controller_fallbacks_total{model=\"qwen4-a3b\",reason=\"ineligible\"} 7",
            "mtp_controller_fallbacks_total{model=\"other\\\"model\",reason=\"ineligible\"} 1",
        ])
        // The family sits beside the other MTP counters.
        let header = lines.firstIndex(of: "# TYPE mtp_controller_fallbacks_total counter")
        let accepted = lines.firstIndex(of: "# TYPE mtp_tokens_accepted_total counter")
        #expect(header != nil && accepted != nil && header! > accepted!)
    }

    @Test("prefold windows: their own counter, never a controller reason")
    func prefoldWindowsAreTheirOwnCounter() {
        let text = MTPPrometheusRenderer.render([
            .init(model: "qwen4-a3b", snapshot: snapshot(["marginal_policy": 9], prefoldWindows: 10)),
            .init(model: "qwen3.6", snapshot: snapshot(["marginal_policy": 4])),
        ])
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.filter { $0 == "# TYPE mtp_prefold_windows_total counter" }.count == 1)
        #expect(
            lines.filter { $0.hasPrefix("mtp_prefold_windows_total{") }
                == ["mtp_prefold_windows_total{model=\"qwen4-a3b\"} 10"])
        #expect(!text.contains("reason=\"prefold\""))
        // No folded window on any slot: no family at all.
        let none = MTPPrometheusRenderer.render([.init(model: "m", snapshot: snapshot([:]))])
        #expect(!none.contains("mtp_prefold_windows_total"))
    }

    @Test("no reasons yet: no family, and the other lines are unchanged")
    func emptyReasonsOmitTheFamily() {
        let text = MTPPrometheusRenderer.render([.init(model: "m", snapshot: snapshot([:]))])
        #expect(!text.contains("mtp_controller_fallbacks_total"))
        #expect(text.contains("mtp_rounds_total{model=\"m\"} 10"))
    }
}
