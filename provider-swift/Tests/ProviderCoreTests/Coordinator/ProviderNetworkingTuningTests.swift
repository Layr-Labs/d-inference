import Foundation
import Network
import Testing

@testable import ProviderCore

@Suite("Coordinator networking tuning")
struct ProviderNetworkingTuningTests {
    @Test func theSwitchDefaultsOnWithOffWordRollback() {
        #expect(ProviderNetworkingTuning.environmentKey == "DARKBLOOM_PROVIDER_NET_TUNING")
        let key = ProviderNetworkingTuning.environmentKey
        #expect(ProviderNetworkingTuning.isEnabled(environment: [:]))
        for value in ["1", "  1\n", "true", "on", "yes", "", "   "] {
            #expect(ProviderNetworkingTuning.isEnabled(environment: [key: value]), "\(value)")
        }
        for value in ["0", " 0 ", "false", "no", "off", " OFF "] {
            #expect(!ProviderNetworkingTuning.isEnabled(environment: [key: value]), "\(value)")
        }
    }

    @Test func theSwitchIsForwardedAtItsExactValue() {
        let key = ProviderNetworkingTuning.environmentKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for value in ["1", "0", "off", "on", "unexpected", " 1 "] {
            let forwarded = LaunchAgent.passthroughEnvironment(
                from: [key: value], injected: [], qwen4ResidencyProjected: false)[key]
            #expect(forwarded == value, "\(value)")
        }
    }

    @Test func tunedConnectionOptionsChangeOnlyFastOpenAndTLS() throws {
        let ws = try #require(URL(string: "ws://127.0.0.1:9/ws/provider"))
        let parent = CoordinatorClient.connectionParameters(for: ws, tuningEnabled: false)
        let tuned = CoordinatorClient.connectionParameters(for: ws, tuningEnabled: true)
        let parentTCP = try #require(parent.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        let tunedTCP = try #require(tuned.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        #expect(parentTCP.noDelay)
        #expect(!parentTCP.enableFastOpen)
        #expect(tunedTCP.noDelay)
        #expect(tunedTCP.enableFastOpen)
        #expect(parentTCP.enableKeepalive)
        #expect(tunedTCP.enableKeepalive)
        #expect(parentTCP.keepaliveIdle == CoordinatorTCPKeepAlive.idleSeconds)
        #expect(tunedTCP.keepaliveIdle == CoordinatorTCPKeepAlive.idleSeconds)
        #expect(parentTCP.keepaliveInterval == CoordinatorTCPKeepAlive.intervalSeconds)
        #expect(tunedTCP.keepaliveInterval == CoordinatorTCPKeepAlive.intervalSeconds)
        #expect(parentTCP.keepaliveCount == CoordinatorTCPKeepAlive.count)
        #expect(tunedTCP.keepaliveCount == CoordinatorTCPKeepAlive.count)
        #expect(parent.defaultProtocolStack.applicationProtocols.first is NWProtocolWebSocket.Options)
        #expect(tuned.defaultProtocolStack.applicationProtocols.first is NWProtocolWebSocket.Options)
        #expect(
            parent.defaultProtocolStack.applicationProtocols.count
                == tuned.defaultProtocolStack.applicationProtocols.count)
        let wsOptions = CoordinatorClient.makeWebSocketOptions()
        #expect(wsOptions.autoReplyPing)
        #expect(wsOptions.maximumMessageSize == CoordinatorClient.maxInboundMessageBytes)

        let wss = try #require(URL(string: "wss://api.darkbloom.dev/v1/providers/ws"))
        let parentTLS = CoordinatorClient.connectionParameters(
            for: wss, report: .init(), tuningEnabled: false)
        let tunedTLS = CoordinatorClient.connectionParameters(
            for: wss, report: .init(), tuningEnabled: true)
        let parentTLSTCP = try #require(
            parentTLS.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        let tunedTLSTCP = try #require(
            tunedTLS.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        #expect(parentTLSTCP.noDelay)
        #expect(!parentTLSTCP.enableFastOpen)
        #expect(tunedTLSTCP.noDelay)
        #expect(tunedTLSTCP.enableFastOpen)
    }

    @Test func tunedBacklogMatchesParentAcrossRandomizedSequences() {
        var mismatch: String?
        let origin = ContinuousClock.now
        var seed: UInt64 = 0xC0FF_EE00_2026_1254
        func next() -> UInt64 {
            seed &+= 0x9E37_79B9_7F4A_7C15
            var z = seed
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        for trial in 0..<6 where mismatch == nil {
            let limits = CoordinatorInboundBacklog(
                maxBytes: [16, 128, 2_048][trial % 3],
                maxFrames: [3, 17, 257][trial % 3],
                maxAge: .milliseconds([50, 500, 2_000][trial % 3]))
            let parent = CoordinatorFrameBacklog(limits: limits, tuned: false)
            let tuned = CoordinatorFrameBacklog(limits: limits, tuned: true)
            var now = origin
            for step in 0..<3_000 where mismatch == nil {
                now = now.advanced(by: .milliseconds(Int64(next() % 7)))
                if next() % 3 == 0 {
                    parent.finishOldest()
                    tuned.finishOldest()
                } else {
                    let size = Int(next() % 37)
                    let parentAdded = parent.add(size: size, receivedAt: now)
                    let tunedAdded = tuned.add(size: size, receivedAt: now)
                    if parentAdded != tunedAdded {
                        mismatch = "trial \(trial) step \(step): add \(parentAdded) != \(tunedAdded)"
                    }
                }
                let parentExcess = parent.excess(now: now)
                let tunedExcess = tuned.excess(now: now)
                if parentExcess != tunedExcess {
                    mismatch = "trial \(trial) step \(step): excess \(String(describing: parentExcess)) != \(String(describing: tunedExcess))"
                }
            }
        }
        #expect(mismatch == nil, "\(mismatch ?? "")")
    }

    @Test func tunedBacklogKeepsTheSameLimitsAfterRingWrapAround() {
        let start = ContinuousClock.now
        let limits = CoordinatorInboundBacklog(maxBytes: 100, maxFrames: 2, maxAge: .seconds(1))
        let tuned = CoordinatorFrameBacklog(limits: limits, tuned: true)
        #expect(tuned.add(size: 60, receivedAt: start))
        #expect(!tuned.add(size: 60, receivedAt: start))
        tuned.finishOldest()
        tuned.finishOldest()
        #expect(tuned.excess(now: start) == .bytes(120))

        let frames = CoordinatorFrameBacklog(
            limits: CoordinatorInboundBacklog(maxBytes: 1_000, maxFrames: 2, maxAge: .seconds(10)), tuned: true)
        #expect(frames.add(size: 1, receivedAt: start))
        #expect(frames.add(size: 1, receivedAt: start))
        #expect(!frames.add(size: 1, receivedAt: start))
        #expect(frames.excess(now: start) == .frames(3))

        let age = CoordinatorFrameBacklog(
            limits: CoordinatorInboundBacklog(maxBytes: 1_000, maxFrames: 100, maxAge: .seconds(1)), tuned: true)
        #expect(age.add(size: 1, receivedAt: start))
        #expect(age.add(size: 1, receivedAt: start + .milliseconds(800)))
        #expect(age.excess(now: start + .seconds(1)) == nil)
        #expect(age.excess(now: start + .milliseconds(1_100)) == .age(.milliseconds(1_100)))
        age.finishOldest()
        #expect(age.excess(now: start + .milliseconds(1_100)) == nil)
        age.finishOldest()
        #expect(age.excess(now: start + .seconds(60)) == nil)
    }

    @Test func pingPacerKeepsIdleCadenceAndSuppressesPingsDuringTraffic() {
        let liveness = CoordinatorLinkLiveness(
            pingInterval: .seconds(2), deadAfter: .seconds(6),
            suspensionGap: .seconds(30), firstFrameGrace: .seconds(30))
        let start = ContinuousClock.now
        func at(_ seconds: Double) -> ContinuousClock.Instant {
            start.advanced(by: .microseconds(Int64((seconds * 1_000_000).rounded())))
        }
        let pacer = CoordinatorPingPacer(liveness: liveness)

        var lastInbound = at(0)
        var idlePings: [Double] = []
        for tick in 1...10 {
            let now = Double(tick) * 2
            if pacer.shouldSendPing(now: at(now), lastInbound: lastInbound) {
                idlePings.append(now)
                // The coordinator's pong returns 1 ms later.
                lastInbound = at(now + 0.001)
            }
        }
        #expect(idlePings == [2, 4, 6, 8, 10, 12, 14, 16, 18, 20])

        var busyPings = 0
        var watch = CoordinatorLinkWatch(liveness: liveness, start: start)
        for tick in 1...30 {
            let now = Double(tick) * 2
            let message = at(now - 0.25)
            if pacer.shouldSendPing(now: at(now), lastInbound: message) { busyPings += 1 }
            #expect(watch.check(now: at(now), lastInbound: message) == .alive)
        }
        #expect(busyPings == 0)

        // After the traffic stops, pings resume and the dead-link verdict is on
        // the same tick as the parent (which pings every tick).
        var tunedSentAt: [Double] = []
        var tunedLastInbound = at(29.75)
        var parentWatch = CoordinatorLinkWatch(liveness: liveness, start: start)
        var tunedWatch = CoordinatorLinkWatch(liveness: liveness, start: start)
        var parentDeadAt: Double?
        var tunedDeadAt: Double?
        for tick in 15...25 {
            let now = Double(tick) * 2
            if pacer.shouldSendPing(now: at(now), lastInbound: tunedLastInbound) {
                tunedSentAt.append(now)
            }
            if tunedWatch.check(now: at(now), lastInbound: tunedLastInbound) == .dead {
                tunedDeadAt = now
            }
            if parentWatch.check(now: at(now), lastInbound: tunedLastInbound) == .dead {
                parentDeadAt = now
            }
        }
        #expect(parentDeadAt != nil)
        #expect(tunedDeadAt == parentDeadAt)
        #expect(!tunedSentAt.isEmpty)
    }
}

@Suite("Coordinator networking tuning benchmark", .serialized)
struct ProviderNetworkingTuningBenchmarkTests {
    @Test func backlogRemoveOldestAndBusyLinkPings() {
        let origin = ContinuousClock.now
        let limits = CoordinatorInboundBacklog(maxBytes: 1 << 30, maxFrames: 8_192, maxAge: .seconds(3_600))
        let depth = 4_096
        let churn = 8_000

        func runBacklog(tuned: Bool) -> (Duration, CoordinatorBacklogExcess?) {
            let backlog = CoordinatorFrameBacklog(limits: limits, tuned: tuned)
            for _ in 0..<depth { _ = backlog.add(size: 16, receivedAt: origin) }
            let start = ContinuousClock.now
            for _ in 0..<churn {
                _ = backlog.add(size: 16, receivedAt: origin)
                backlog.finishOldest()
            }
            let elapsed = ContinuousClock.now - start
            return (elapsed, backlog.excess(now: origin))
        }

        _ = runBacklog(tuned: false)
        _ = runBacklog(tuned: true)
        let (parent, parentExcess) = runBacklog(tuned: false)
        let (tuned, tunedExcess) = runBacklog(tuned: true)
        func seconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }
        let parentSeconds = max(seconds(parent), 0.000001)
        let tunedSeconds = max(seconds(tuned), 0.000001)
        print(String(
            format: "[provider-net-tuning] backlog_depth=%d churn=%d parent_ms=%.3f tuned_ms=%.3f speedup=%.2fx",
            depth, churn, parentSeconds * 1_000, tunedSeconds * 1_000, parentSeconds / tunedSeconds))
        #expect(parentExcess == nil)
        #expect(tunedExcess == nil)

        let liveness = CoordinatorLinkLiveness()
        let pacer = CoordinatorPingPacer(liveness: liveness)
        let start = ContinuousClock.now
        func at(_ seconds: Double) -> ContinuousClock.Instant {
            start.advanced(by: .microseconds(Int64((seconds * 1_000_000).rounded())))
        }
        var parentPings = 0
        var tunedPings = 0
        for tick in 1...1_800 {
            let now = at(Double(tick) * 2)
            let lastInbound = at(Double(tick) * 2 - 0.05)
            parentPings += 1
            if pacer.shouldSendPing(now: now, lastInbound: lastInbound) { tunedPings += 1 }
        }
        print(String(
            format: "[provider-net-tuning] busy_stream_1h parent_pings=%d tuned_pings=%d saved=%.1f%%",
            parentPings, tunedPings, 100.0 * Double(parentPings - tunedPings) / Double(parentPings)))
        #expect(tunedPings == 0)
        #expect(parentPings == 1_800)
    }
}
