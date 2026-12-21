import Testing
@testable import ProviderCore

/// The launchd question is answered once per process, so the shipping-profile
/// decision at start and the start path's model selection cannot disagree.
@Suite("launchd job decided once")
struct LaunchJobDecisionTests {
    @Test func theFirstAnswerIsKeptForLaterReaders() {
        let decision = OnceDecision()
        var asked = 0
        let first = decision.value { asked += 1; return true }
        let second = decision.value { asked += 1; return false }
        #expect(first && second)
        #expect(asked == 1)
    }

    @Test func aNegativeFirstAnswerIsKeptToo() {
        let decision = OnceDecision()
        let first = decision.value { false }
        let second = decision.value { true }
        #expect(!first && !second)
    }
}
