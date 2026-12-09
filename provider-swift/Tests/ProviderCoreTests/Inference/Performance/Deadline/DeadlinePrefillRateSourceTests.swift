// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// `prefill_rate_source`: which rule set the prefill rate passed to the
/// engine's first-token projection. Diagnostic only; admission is unchanged.
@Suite("Deadline prefill rate source")
struct DeadlinePrefillRateSourceTests {
    typealias Rate = IsolatedPrefillAdmissionRate

    private static func check(_ got: (rate: Double?, source: DeadlinePrefillRateSource?),
        _ rate: Double, _ source: DeadlinePrefillRateSource, _ label: String) {
        #expect(got.rate == rate, "\(label)")
        #expect(got.source == source, "\(label)")
    }

    // MARK: resolveWithSource is resolve plus a label

    @Test func resolveWithSourceReturnsExactlyResolvesRate() {
        // Non-finite and non-positive values included: both functions discard
        // them before any comparison, so the values are identical for every input.
        let observed: [Double?] = [nil, .nan, .infinity, -.infinity, -1, 0, 50, 499, 500, 3_000, 9_000]
        let anchors: [Double?] = [nil, .nan, .infinity, -.infinity, 0, 4_000]
        let ages: [Duration?] = [nil, .seconds(10), .seconds(200), .seconds(40 * 60)]
        for o in observed { for a in anchors { for age in ages { for idle in [false, true] { for nominal in [false, true] {
            let plain = Rate.resolve(observed: o, anchor: a, evidenceAge: age, macIdle: idle, nominalPosture: nominal)
            let labelled = Rate.resolveWithSource(
                observed: o, anchor: a, evidenceAge: age, macIdle: idle, nominalPosture: nominal)
            #expect(labelled.rate == plain, "\(String(describing: o)) \(String(describing: a)) \(String(describing: age)) \(idle) \(nominal)")
            #expect((labelled.source == nil) == (labelled.rate == nil))
        } } } } }
    }

    /// REVIEW-018P (08:40Z) asked about a NaN observed rate. In both the old
    /// `resolve` and `resolveWithSource`, non-finite and non-positive rates are
    /// dropped first (`observed.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }`),
    /// so NaN never reaches `max` or a comparison: a non-finite observed rate
    /// resolves exactly as a missing one did before.
    @Test func nonFiniteRatesResolveExactlyAsAMissingOne() {
        for bad in [Double.nan, .infinity, -.infinity, -1, 0] {
            // Busy Mac: no observed rate means no rate (no floor is invented).
            let busy = Rate.resolveWithSource(observed: bad, anchor: 4_000, evidenceAge: .seconds(10),
                macIdle: false, nominalPosture: true)
            #expect(busy.rate == nil && busy.source == nil, "busy \(bad)")
            #expect(Rate.resolve(observed: bad, anchor: 4_000, evidenceAge: .seconds(10),
                macIdle: false, nominalPosture: true) == nil, "busy old \(bad)")
            // Idle, nominal, expired evidence: the anchor, as before.
            Self.check(Rate.resolveWithSource(observed: bad, anchor: 4_000, evidenceAge: .seconds(200),
                macIdle: true, nominalPosture: true), 4_000, .anchorStale, "idle \(bad)")
            #expect(Rate.resolve(observed: bad, anchor: 4_000, evidenceAge: .seconds(200),
                macIdle: true, nominalPosture: true) == 4_000, "idle old \(bad)")
            // A non-finite anchor is no anchor: the observed rate as is.
            Self.check(Rate.resolveWithSource(observed: 100, anchor: bad, evidenceAge: .seconds(10),
                macIdle: false, nominalPosture: true), 100, .isolatedAverage, "anchor \(bad)")
        }
    }

    @Test func eachRuleIsNamed() {
        // No anchor: the observed average as is.
        Self.check(Rate.resolveWithSource(observed: 3_000, anchor: nil, evidenceAge: .seconds(10),
            macIdle: false, nominalPosture: true), 3_000, .isolatedAverage, "case 1")
        // Busy Mac, a sample far below the anchor: lifted to one eighth of it.
        Self.check(Rate.resolveWithSource(observed: 100, anchor: 4_000, evidenceAge: .seconds(10),
            macIdle: false, nominalPosture: true), 500, .anchorFloor, "case 2")
        // Busy Mac, a sample above the floor: as observed.
        Self.check(Rate.resolveWithSource(observed: 600, anchor: 4_000, evidenceAge: .seconds(10),
            macIdle: false, nominalPosture: true), 600, .isolatedAverage, "case 3")
        // Idle at nominal posture, expired evidence: priced at the anchor...
        Self.check(Rate.resolveWithSource(observed: 3_000, anchor: 4_000, evidenceAge: .seconds(200),
            macIdle: true, nominalPosture: true), 4_000, .anchorStale, "case 4")
        Self.check(Rate.resolveWithSource(observed: nil, anchor: 4_000, evidenceAge: .seconds(200),
            macIdle: true, nominalPosture: true), 4_000, .anchorStale, "case 5")
        // ...unless the observed average is higher.
        Self.check(Rate.resolveWithSource(observed: 5_000, anchor: 4_000, evidenceAge: .seconds(200),
            macIdle: true, nominalPosture: true), 5_000, .isolatedAverage, "case 6")
        // Idle, evidence older than 30 minutes: no rate, no label.
        let stale = Rate.resolveWithSource(observed: 3_000, anchor: 4_000, evidenceAge: .seconds(40 * 60),
            macIdle: true, nominalPosture: true)
        #expect(stale.rate == nil && stale.source == nil)
    }

    // MARK: the wire key

    @Test func theKeyEncodesAndFoldsUnknownValues() throws {
        var profile = DeadlineDecisionProfile()
        profile.prefillRateSource = .bucket
        let json = try #require(String(data: JSONEncoder().encode(profile), encoding: .utf8))
        #expect(json.contains(#""prefill_rate_source":"bucket""#))

        let decoded = try JSONDecoder().decode(DeadlineDecisionProfile.self,
            from: Data(#"{"prefill_rate_source": "some_future_rule"}"#.utf8))
        #expect(decoded.prefillRateSource == .other)

        let absent = try JSONDecoder().decode(DeadlineDecisionProfile.self, from: Data("{}".utf8))
        #expect(absent.prefillRateSource == nil)

        for source in DeadlinePrefillRateSource.allCases {
            var p = DeadlineDecisionProfile()
            p.prefillRateSource = source
            let round = try JSONDecoder().decode(DeadlineDecisionProfile.self, from: JSONEncoder().encode(p))
            #expect(round.prefillRateSource == source)
        }
    }

    @Test func wireSaturationKeepsTheSource() {
        var profile = DeadlineDecisionProfile()
        profile.prefillRateSource = .contended
        profile.prefillTps = .infinity
        let saturated = profile.saturatedToWireRanges()
        #expect(saturated.prefillRateSource == .contended)
        #expect(saturated.prefillTps == nil)
    }

    @Test func theBuilderRecordsTheSourceItIsGiven() {
        let deadline = FirstContentDeadline(relativeBudgetMilliseconds: 30_000)
        let admission = CBv2FirstTokenDeadlineAdmission(
            deadline: deadline.instant, conservativePrefillTokensPerSecond: 97,
            conservativeDecodeTokensPerSecond: 80)
        let named = RequestProfileBuilder()
        named.beginDeadlineDecision(deadline: deadline, admission: admission, bypassReason: nil,
            prefillRateSource: .contended)
        #expect(named.wireObject().deadlineDecision?.prefillRateSource == .contended)
        #expect(named.wireObject().deadlineDecision?.prefillTps == 97)

        // Callers that do not pass a source (older paths, tests) record none.
        let unnamed = RequestProfileBuilder()
        unnamed.beginDeadlineDecision(deadline: deadline, admission: admission, bypassReason: nil)
        #expect(unnamed.wireObject().deadlineDecision?.prefillRateSource == nil)
    }
}
