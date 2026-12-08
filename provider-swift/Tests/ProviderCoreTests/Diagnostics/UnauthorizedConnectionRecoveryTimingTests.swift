import Foundation
import Testing
@testable import ProviderCore

@Suite struct UnauthorizedConnectionRecoveryTimingTests {
    private typealias Recovery = UnauthorizedConnectionRecovery
    private let standard = UnauthorizedConnectionRecovery.Timing.standard
    private let legacy = UnauthorizedConnectionRecovery.Timing.legacy

    @Test func theFirstReRegistrationComesAfterTheCoordinatorsTenMinuteRetry() {
        #expect(standard.unauthorizedThreshold == 11 * 60)
        #expect(standard.unauthorizedThreshold > 10 * 60)
        #expect(standard.thresholdJitter == 10 * 60)
        let since = 1_000.0
        #expect(!Recovery.shouldReconnect(unauthorizedSince: since, lastReconnectAt: nil, attempts: 0,
                                          busy: false, jitter: 0, now: since + 10 * 60, timing: standard))
        #expect(Recovery.shouldReconnect(unauthorizedSince: since, lastReconnectAt: nil, attempts: 0,
                                         busy: false, jitter: 0, now: since + 11 * 60, timing: standard))
        // The largest per-process jitter (just under 10 minutes) still re-registers by 21 minutes.
        #expect(Recovery.shouldReconnect(unauthorizedSince: since, lastReconnectAt: nil, attempts: 0,
                                         busy: false, jitter: 10 * 60 - 1, now: since + 21 * 60, timing: standard))
    }

    @Test func laterReRegistrationsAreAtLeastAnHourApart() {
        for attempts in 1...12 {
            #expect(Recovery.retryInterval(afterAttempts: attempts, timing: standard) == 3600)
        }
    }

    /// A Mac whose cause never clears, polled every second for 24 hours as the
    /// supervisor sees it: never more than one re-registration in any hour.
    @Test func aPersistentRefusalReRegistersAtMostOncePerHour() {
        var since: Double? = 0
        var last: Double?
        var attempts = 0
        var times: [Double] = []
        for now in stride(from: 0.0, through: 24 * 3600, by: 1) {
            if since == nil { since = now }  // the refusal persists after each reconnect
            if Recovery.shouldReconnect(unauthorizedSince: since, lastReconnectAt: last, attempts: attempts,
                                        busy: false, jitter: 10 * 60 - 1, now: now, timing: standard) {
                times.append(now)
                last = now
                attempts += 1
                since = nil
            }
        }
        #expect(times.first.map { $0 <= 21 * 60 } == true)
        for (a, b) in zip(times, times.dropFirst()) { #expect(b - a >= 3600) }
        for start in stride(from: 0.0, through: 23 * 3600, by: 60) {
            #expect(times.filter { $0 >= start && $0 < start + 3600 }.count <= 1)
        }
        #expect(times.count <= 25)
    }

    @Test func aBusyMacNeverReRegisters() {
        #expect(!Recovery.shouldReconnect(unauthorizedSince: 0, lastReconnectAt: nil, attempts: 0,
                                          busy: true, jitter: 0, now: 6 * 3600, timing: standard))
    }

    @Test func legacyRestoresTheEarlierTiming() {
        #expect(legacy.unauthorizedThreshold == 15 * 60)
        #expect(legacy.thresholdJitter == 15 * 60)
        #expect(Recovery.retryInterval(afterAttempts: 1, timing: legacy) == 30 * 60)
        #expect(Recovery.retryInterval(afterAttempts: 4, timing: legacy) == 4 * 3600)
        #expect(Recovery.retryInterval(afterAttempts: 9, timing: legacy) == 4 * 3600)
        for word in ["legacy", "LEGACY", " off ", "0", "false", "no"] {
            #expect(Recovery.timing(environment: [Recovery.environmentKey: word]) == legacy)
        }
        for value in ["", "on", "1", "standard", "anything"] {
            #expect(Recovery.timing(environment: [Recovery.environmentKey: value]) == standard)
        }
        #expect(Recovery.timing(environment: [:]) == standard)
    }

    @Test func theRollbackWordReachesTheInstalledService() {
        #expect(LaunchAgent.passthroughEnvKeys.contains(Recovery.environmentKey))
    }
}
