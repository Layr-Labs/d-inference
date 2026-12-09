import Foundation
import Testing
@testable import ProviderCore

@Suite("A held Mac's release checks")
struct BootSecurityHoldUpdateTests {
    private final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var durations: [Duration] = []

        func next() -> Int { lock.withLock { count += 1; return count } }
        func record(_ duration: Duration) { lock.withLock { durations.append(duration) } }
        var value: Int { lock.withLock { count } }
        var recorded: [Duration] { lock.withLock { durations } }
    }

    private static func release(_ version: String) -> ReleaseInfo {
        ReleaseInfo(version: version, platform: "macos-arm64", url: "https://example.invalid/bundle.tar.gz", bundleHash: "00")
    }

    @Test("only a newer or an installed release restarts a held service")
    func step() {
        #expect(ProviderLoop.bootSecurityHoldUpdateStep(.updateAvailable(current: "0.10.24", latest: Self.release("0.10.25")))
            == .restartForRelease("0.10.25"))
        #expect(ProviderLoop.bootSecurityHoldUpdateStep(.restartRequired(current: "0.10.24", installed: "0.10.25"))
            == .restartForRelease("0.10.25"))
        #expect(ProviderLoop.bootSecurityHoldUpdateStep(.upToDate(currentVersion: "0.10.24")) == .keepHolding)
        #expect(ProviderLoop.bootSecurityHoldUpdateStep(.quarantined(version: "0.10.25", reason: "failed starts"))
            == .keepHolding)
        #expect(ProviderLoop.bootSecurityHoldUpdateStep(.checkFailed(.init(.noAnswer, "no answer"))) == .keepHolding)
    }

    @Test("a held Mac waits, checks, and restarts once a newer release is there")
    func heldMacTakesANewerRelease() async {
        let checks = Tally()
        let restarts = Tally()
        let waits = Tally()
        await ProviderLoop.runBootSecurityHoldUpdateChecks(
            initialDelay: .seconds(300),
            interval: .seconds(1800),
            check: {
                checks.next() == 1
                    ? .upToDate(currentVersion: "0.10.24")
                    : .updateAvailable(current: "0.10.24", latest: Self.release("0.10.25"))
            },
            restart: { _ = restarts.next() },
            sleep: { waits.record($0) })
        #expect(checks.value == 2)
        #expect(restarts.value == 1)
        #expect(waits.recorded == [.seconds(300), .seconds(1800)])
    }

    @Test("a failed restart is retried at the next check")
    func failedRestartIsRetried() async {
        struct RestartFailed: Error {}
        let restarts = Tally()
        await ProviderLoop.runBootSecurityHoldUpdateChecks(
            initialDelay: .zero,
            interval: .zero,
            check: { .updateAvailable(current: "0.10.24", latest: Self.release("0.10.25")) },
            restart: { if restarts.next() == 1 { throw RestartFailed() } },
            sleep: { _ in })
        #expect(restarts.value == 2)
    }
}
