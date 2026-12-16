import Foundation
import Testing
@testable import ProviderCore

@Suite("InferencePowerAssertionTests")
struct InferencePowerAssertionTests {
    @Test("default assertion creates once across overlapping acquires and releases at zero")
    func defaultAssertionRefCountsSystemIPC() {
        var created = 0
        var released: [UInt32] = []
        let assertion = InferencePowerAssertion(
            reason: "unit test",
            createAssertion: { _ in
                created += 1
                return UInt32(created)
            },
            destroyAssertion: { released.append($0) }
        )

        assertion.acquire()
        assertion.acquire()
        #expect(created == 1)
        #expect(assertion.activeRetainCount == 2)
        #expect(assertion.ensureAcquired())

        assertion.release()
        #expect(released.isEmpty)
        #expect(assertion.activeRetainCount == 1)

        assertion.release()
        #expect(released == [1])
        #expect(assertion.activeRetainCount == 0)
        #expect(!assertion.ensureAcquired())
    }

    @Test("process-activity-covered hot path skips IOPMAssertion IPC while keeping retain count balanced")
    func processActivityCoveredHotPathSkipsSystemIPC() {
        var created = 0
        var released = 0
        let assertion = InferencePowerAssertion(
            reason: "hot path test",
            createAssertion: { _ in
                created += 1
                return 42
            },
            destroyAssertion: { _ in released += 1 }
        )

        // Idle -> active -> idle via hot-path retain skips synchronous Mach IPC.
        assertion.acquireCoveredByProcessActivity()
        assertion.acquireCoveredByProcessActivity()
        #expect(created == 0)
        #expect(assertion.activeRetainCount == 2)

        assertion.release()
        assertion.release()
        #expect(released == 0)
        #expect(assertion.activeRetainCount == 0)

        // Instance initialized as coveredByProcessActivity also skips IPC on acquire/ensureAcquired.
        let covered = InferencePowerAssertion(
            reason: "covered instance",
            coveredByProcessActivity: true,
            createAssertion: { _ in
                created += 1
                return 99
            },
            destroyAssertion: { _ in released += 1 }
        )
        covered.acquire()
        #expect(created == 0)
        #expect(covered.ensureAcquired())
        #expect(created == 0)
        covered.releaseAll()
        #expect(released == 0)
        #expect(covered.activeRetainCount == 0)
    }
}
