#if os(macOS)
import ArgumentParser
import Foundation
import ProviderCore

/// Hosts a foreground serving command and owns its drain signals.
enum ProviderAppKitHost {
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
        Task {
            let command = Darkbloom.parseAsRootOrExit(args) { relay?.stop() }
            do {
                if var asyncCommand = command as? any AsyncParsableCommand {
                    try await runAsyncCommand(&asyncCommand)
                } else {
                    var command = command
                    try command.run()
                }
                relay?.stop()
                withExtendedLifetime(signals) {}
                exit(0)
            } catch {
                relay?.stop()
                Darkbloom.exit(afterRunWithError: error)
            }
        }
        dispatchMain()
    }

    private static func startRelay() -> APNsRelayServer? {
        do {
            let relay = try APNsRelayServer(bridge: .shared)
            guard try APNsRelayHelperLauncher.launch(for: relay) != nil else { return nil }
            return relay
        } catch {
            printError("APNs relay unavailable; provider running un-attested")
            return nil
        }
    }
}
#endif
