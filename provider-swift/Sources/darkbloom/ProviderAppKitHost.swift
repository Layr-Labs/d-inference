#if os(macOS)
import ArgumentParser
import Foundation
import ProviderCore

/// Hosts a foreground serving command and owns its drain signals.
enum ProviderAppKitHost {
    private static let relayAvailabilityLock = NSLock()
    nonisolated(unsafe) private static var relayRunning = false

    /// Whether the optional APNs relay child was launched and has not exited.
    static var isAPNsRelayAvailable: Bool {
        relayAvailabilityLock.withLock { relayRunning }
    }

    private static func setAPNsRelayAvailable(_ available: Bool) {
        relayAvailabilityLock.withLock { relayRunning = available }
        APNsBridge.shared.setRelayAvailable(available)
    }

    /// Includes launchd's foreground daemon and in-process local serving.
    /// A command that only installs the service keeps the normal CLI lifecycle.
    static func shouldHost(_ args: [String], startedByAService: () -> Bool = Start.startedByAService) -> Bool {
        guard args.first == "start" else { return false }
        if args.contains("--foreground") { return true }
        guard args.contains("--local") else { return false }
        return args.contains("--here") || args.contains("--distributed") || startedByAService()
    }

    static func runHosted(_ args: [String]) -> Never {
        let signals = ProviderSignalHandler { _ = await ProviderTermination.shared.request() }
        let relay = args.contains("--local") ? nil : startRelay()
        if relay == nil { setAPNsRelayAvailable(false) }
        Task {
            let command = Darkbloom.parseAsRootOrExit(args) {
                setAPNsRelayAvailable(false)
                relay?.stop()
            }
            do {
                if var asyncCommand = command as? any AsyncParsableCommand {
                    try await runAsyncCommand(&asyncCommand)
                } else {
                    var command = command
                    try command.run()
                }
                setAPNsRelayAvailable(false)
                relay?.stop()
                withExtendedLifetime(signals) {}
                exit(0)
            } catch {
                setAPNsRelayAvailable(false)
                relay?.stop()
                Darkbloom.exit(afterRunWithError: error)
            }
        }
        dispatchMain()
    }

    private static func startRelay() -> APNsRelayServer? {
        do {
            let relay = try APNsRelayServer(bridge: .shared) {
                setAPNsRelayAvailable(false)
                printError("APNs relay exited; provider running un-attested")
            }
            setAPNsRelayAvailable(true)
            guard try APNsRelayHelperLauncher.launch(for: relay) != nil else {
                setAPNsRelayAvailable(false)
                relay.stop()
                return nil
            }
            return relay
        } catch {
            setAPNsRelayAvailable(false)
            printError("APNs relay unavailable; provider running un-attested")
            return nil
        }
    }
}
#endif
