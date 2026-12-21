import Foundation
import os
import Testing

@testable import ProviderCore
@testable import darkbloom

/// A start the AppKit host runs registers for APNs in its own process, as 0.10.28 does
/// (`InProcessAPNsRegistration`): its loops treat APNs as available without a relay, wait for the device token,
/// answer code-identity pushes and reconnect for a late token, and no code in the CLI launches the
/// `darkbloom-apns-relay` helper. Nothing here starts AppKit, registers with APNs or uses `APNsBridge.shared`.
@Suite("APNs registration in the hosted serving process")
struct ProviderAppKitHostAPNsTests {
    private static let start = Date(timeIntervalSince1970: 1_700_000_000)

    @Test("the hosted process is its own APNs producer: registers once, after marking APNs available")
    func inProcessRegistrationIsTheProducer() {
        let bridge = APNsBridge()
        let registration = InProcessAPNsRegistration(bridge: bridge)
        #expect(!registration.isActive, "a process the host does not run has no APNs producer")

        var registrations = 0
        registration.begin {
            registrations += 1
            // Marked before registering, so a token APNs returns at once finds a producer.
            #expect(registration.isActive)
            #expect(!bridge.isRelayUnavailable)
        }
        #expect(registrations == 1)
        #expect(registration.isActive)
        #expect(!bridge.isRelayUnavailable)

        registration.deliverDeviceToken(Data([0xca, 0xfe, 0x01, 0x23]))
        #expect(bridge.currentDeviceToken() == "cafe0123")
        let received = OSAllocatedUnfairLock<String?>(initialState: nil)
        bridge.setPushHandler { userInfo in
            let challenge = userInfo["code_challenge"] as? String
            received.withLock { $0 = challenge }
        }
        registration.deliverPush(["code_challenge": "encrypted"])
        #expect(received.withLock { $0 } == "encrypted")
    }

    @Test("a hosted loop waits for the token without a relay, as 0.10.28's does")
    func hostedLoopWaitsForTheToken() async throws {
        let bridge = APNsBridge()
        let registration = InProcessAPNsRegistration(bridge: bridge)
        registration.begin {}
        let loop = try makeProviderLoop(apnsAvailable: registration.isActive)
        #expect(await loop.serveHasAPNsRelay)
        await loop.setAPNsBridgeForTesting(bridge, relayAvailable: true)

        let clock = OSAllocatedUnfairLock(initialState: Self.start)
        let polls = OSAllocatedUnfairLock(initialState: 0)
        let token = await loop.startupAPNsDeviceToken(
            usesHostServices: true,
            now: { clock.withLock { $0 } },
            sleep: { _ in
                let poll = polls.withLock { count -> Int in
                    count += 1
                    return count
                }
                clock.withLock { $0 = $0.addingTimeInterval(1) }
                if poll == 3 { registration.deliverDeviceToken(Data([0xbe, 0xef])) }
            }
        )
        #expect(token == "beef")
        #expect(polls.withLock { $0 } == 3)
    }

    @Test("a hosted loop registered without a token reconnects when the token arrives late")
    func hostedLoopWatchesForALateToken() async throws {
        let bridge = APNsBridge()
        let registration = InProcessAPNsRegistration(bridge: bridge)
        registration.begin {}
        let loop = try makeProviderLoop(apnsAvailable: registration.isActive)
        #expect(await loop.serveHasAPNsRelay)
        await loop.setAPNsBridgeForTesting(bridge, relayAvailable: true)

        // No token within the startup wait: the loop registers un-attested after the full wait.
        let clock = OSAllocatedUnfairLock(initialState: Self.start)
        let startupPolls = OSAllocatedUnfairLock(initialState: 0)
        let startup = await loop.startupAPNsDeviceToken(
            usesHostServices: true,
            now: { clock.withLock { $0 } },
            sleep: { _ in
                startupPolls.withLock { $0 += 1 }
                clock.withLock { $0 = $0.addingTimeInterval(1) }
            }
        )
        #expect(startup == nil)
        #expect(startupPolls.withLock { $0 } == Int(ProviderLoop.apnsStartupTokenWaitSeconds))

        let (delivered, continuation) = AsyncStream<String>.makeStream()
        let latePolls = OSAllocatedUnfairLock(initialState: 0)
        await loop.startLateAPNsTokenWatcher(
            usesHostServices: true,
            currentToken: nil,
            now: { clock.withLock { $0 } },
            sleep: { _ in
                let poll = latePolls.withLock { count -> Int in
                    count += 1
                    return count
                }
                clock.withLock { $0 = $0.addingTimeInterval(1) }
                if poll == 5 { registration.deliverDeviceToken(Data([0x0a, 0x7e])) }
            },
            onLateToken: { token in
                continuation.yield(token)
                continuation.finish()
            }
        )
        #expect(await loop.hasLateAPNsTokenWatcherForTesting())
        let late = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                for await token in delivered { return token }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        #expect(late == "0a7e")
        await loop.cancelLateAPNsTokenWatcher()
    }

    @Test("a loop in a process the host does not run skips the APNs waits")
    func unhostedLoopSkipsTheWaits() async throws {
        let bridge = APNsBridge()
        let registration = InProcessAPNsRegistration(bridge: bridge)
        let loop = try makeProviderLoop(apnsAvailable: registration.isActive)
        #expect(await !loop.serveHasAPNsRelay)
        await loop.setAPNsBridgeForTesting(bridge, relayAvailable: false)
        let sleeps = OSAllocatedUnfairLock(initialState: 0)
        let token = await loop.startupAPNsDeviceToken(
            usesHostServices: true, now: { Self.start }, sleep: { _ in sleeps.withLock { $0 += 1 } })
        #expect(token == nil)
        await loop.startLateAPNsTokenWatcher(
            usesHostServices: true, currentToken: nil, now: { Self.start }, sleep: { _ in sleeps.withLock { $0 += 1 } })
        #expect(await !loop.hasLateAPNsTokenWatcherForTesting())
        #expect(sleeps.withLock { $0 } == 0)
    }

    /// The hosted modes, `--local` ones included, all register in process: the host's registration does not depend on
    /// the arguments, as in 0.10.28.
    @Test("every start the AppKit host runs, --local included, is a hosted serve")
    func everyHostedStartRegisters() {
        let never: () -> Bool = { false }
        for arguments in [["start", "--foreground"], ["start", "--foreground", "--local"], ["start", "--local", "--here"],
                          ["start", "--local", "--distributed"], ["start", "--foreground", "--cluster-member"]] {
            #expect(ProviderAppKitHost.shouldHost(arguments, startedByAService: never), "\(arguments)")
        }
        #expect(ProviderAppKitHost.shouldHost(["start", "--local", "--model", "m"], startedByAService: { true }))
        let host = Self.code(of: "provider-swift/Sources/darkbloom/ProviderAppKitHost.swift")
        let registering = host.filter { $0.contains("registerForRemoteNotifications()") }
        #expect(registering == ["InProcessAPNsRegistration.shared.begin { NSApplication.shared.registerForRemoteNotifications() }"])
        #expect(!host.contains { $0.contains("\"--local\"") && !$0.contains("args.contains(\"--local\")") },
                "no mode-specific APNs branch in the host")
    }

    /// The relay helper is launched only through `APNsRelayHelperLauncher` or an `APNsRelayServer`; the CLI uses
    /// neither, so no start launches it beside the in-process registration. Remote notifications only: nothing asks
    /// for user-notification authorization (an alert push would be stored in the Notification Center database).
    @Test("no code in the CLI launches the APNs relay or asks for notification authorization")
    func cliNeverLaunchesTheRelay() throws {
        let root = Self.repositoryRoot.appendingPathComponent("provider-swift/Sources/darkbloom")
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        let files = enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        #expect(files.contains { $0.lastPathComponent == "ProviderAppKitHost.swift" })
        for file in files {
            for line in Self.code(at: file) {
                for refused in ["APNsRelayHelperLauncher", "APNsRelayServer", "APNsRelayClient", "UNUserNotificationCenter",
                                "import UserNotifications", "requestAuthorization"] {
                    #expect(!line.contains(refused), "\(file.lastPathComponent): \(line)")
                }
            }
        }
    }

    /// The AppKit host starts only after the start-up hardening, the pre-dyld re-exec with its scrubbed environment,
    /// Core Image's diagnostics and the serving environment scrub.
    @Test("the AppKit host starts after the pre-dyld re-exec and the environment scrubs")
    func hostStartsAfterStartupHardening() throws {
        let main = Self.code(of: "provider-swift/Sources/darkbloom/main.swift")
        let host = try #require(main.firstIndex(of: "ProviderAppKitHost.runHosted(commandArgs)"))
        for earlier in ["ProcessStartupHardening.applyAtLaunch()", "PreDyldTrampoline.reexecIfNeeded(",
                        "CoreImageDiagnostics.disableAtLaunch()", "StartupHardeningGate.scrubServingEnvironmentAtLaunch(",
                        "SDKFeatureDefaults.apply()"] {
            let index = try #require(main.firstIndex { $0.contains(earlier) }, "main.swift has no \(earlier)")
            #expect(index < host, "\(earlier) runs before the AppKit host")
        }
    }

    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // DarkbloomCLITests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // provider-swift
            .deletingLastPathComponent()
    }

    /// A source file's code lines, trimmed, without blank and comment lines.
    private static func code(at file: URL) -> [String] {
        let source = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return source.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("//") }
    }

    private static func code(of path: String) -> [String] {
        code(at: repositoryRoot.appendingPathComponent(path))
    }

    private func makeProviderLoop(apnsAvailable: Bool) throws -> ProviderLoop {
        try ProviderLoop(
            config: ProviderLoopConfig(
                coordinatorURL: "ws://127.0.0.1:0/unused",
                hardware: HardwareInfo(
                    machineModel: "Mac16,5",
                    chipName: "Apple M4 Max",
                    chipFamily: .m4,
                    chipTier: .max,
                    memoryGb: 128,
                    memoryAvailableGb: 124,
                    cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
                    gpuCores: 40,
                    memoryBandwidthGbs: 546
                ),
                models: [],
                config: ProviderConfig(provider: ProviderSettings(name: "apns-in-process-test")),
                apnsRelayAvailable: apnsAvailable
            ),
            attestationSigner: nil
        )
    }
}
