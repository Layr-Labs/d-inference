#if os(macOS)
import AppKit
import ArgumentParser
import Foundation
import ProviderCore

/// Hosts the long-running provider serve modes under an NSApplication(.accessory)
/// run loop so the process can registerForRemoteNotifications() and receive APNs
/// code-identity challenges (v0.6.0), as 0.10.28 does. Proven pattern:
/// apns-r2-probe/coexist.swift. The process is its own APNs producer
/// (`InProcessAPNsRegistration`); the optional `darkbloom-apns-relay` helper is
/// never launched.
enum ProviderAppKitHost {
    /// The serve modes that run long and need APNs: `start --foreground` (the
    /// launchd-spawned daemon) and `start --local` that serves in this process:
    /// in a terminal (`--here`), as a cluster session (`--distributed`), or as a
    /// service's child (`Start.startedByAService`). A bare `start`, or `start --local`
    /// setting Only me's background service up, installs the launchd agent and
    /// exits — it must NOT host AppKit, which would also hold Ctrl-C for a drain.
    static func shouldHost(_ args: [String], startedByAService: () -> Bool = Start.startedByAService) -> Bool {
        guard args.first == "start" else { return false }
        if args.contains("--foreground") { return true }
        guard args.contains("--local") else { return false }
        return args.contains("--here") || args.contains("--distributed") || startedByAService()
    }

    /// Strong reference that keeps the app delegate alive for the lifetime of the
    /// (never-returning) host. `NSApplication.delegate` is a WEAK reference, so
    /// without an independent strong ref ARC may release the delegate right after
    /// assignment — especially under `-O` — which means
    /// `applicationDidFinishLaunching` never fires and the process does nothing
    /// (no push registration, no serve). This is the only owner.
    @MainActor private static var retainedDelegate: ProviderAppDelegate?

    /// Takes over the main thread with the AppKit event loop (does not return).
    @MainActor
    static func runHosted(_ args: [String]) -> Never {
        let app = NSApplication.shared
        let delegate = ProviderAppDelegate(args: args)
        Self.retainedDelegate = delegate // strong ref; NSApplication.delegate is weak
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
        exit(0) // app.run() does not return; defensive.
    }
}

/// This process as the APNs producer of every serving loop it starts. The
/// AppKit host registers for remote notifications itself, as 0.10.28 does, so
/// each loop treats APNs as available (`ProviderLoopConfig.apnsRelayAvailable`):
/// it waits for the device token before registering, answers code-identity
/// pushes and reconnects when a late token arrives. Nothing in this target
/// launches the `darkbloom-apns-relay` helper; a relay that exited would mark
/// the shared bridge unavailable and end this process's token wait.
final class InProcessAPNsRegistration: @unchecked Sendable {
    static let shared = InProcessAPNsRegistration()

    private let lock = NSLock()
    private var registering = false
    private let bridge: APNsBridge

    init(bridge: APNsBridge = .shared) {
        self.bridge = bridge
    }

    /// Whether this process registers for APNs itself (`begin` ran).
    var isActive: Bool {
        lock.withLock { registering }
    }

    /// Marks this process as its loops' APNs producer, then registers
    /// (`register`). Runs before the serve command, so its first registration
    /// waits for the token.
    func begin(register: () -> Void) {
        lock.withLock { registering = true }
        bridge.setRelayAvailable(true)
        register()
    }

    /// The device token APNs returned for this process.
    func deliverDeviceToken(_ token: Data) {
        bridge.setDeviceToken(token.hexString)
    }

    /// An incoming push, handed to the serving loop unparsed.
    func deliverPush(_ userInfo: [String: Any]) {
        bridge.deliverPush(userInfo)
    }
}

/// AppKit delegate for the hosted serve process. Owns the APNs callbacks (on the
/// main thread) and bridges them to the ProviderLoop via APNsBridge. Launches the
/// actual serve command in a child Task so app.run() keeps the main thread.
@MainActor
final class ProviderAppDelegate: NSObject, NSApplicationDelegate {
    private let args: [String]
    private var serveTask: Task<Never, Never>?
    private var terminationSignals: ProviderSignalHandler?

    init(args: [String]) {
        self.args = args
        super.init()
    }

    func applicationDidFinishLaunching(_: Notification) {
        // INVARIANT: register for REMOTE notifications only — never request
        // UNUserNotificationCenter (user-notification) authorization. The
        // attestation push carries the encrypted `code_challenge`; with
        // user-notification auth, an alert-mode push (APNS_MODE=alert) would be
        // presented and PERSISTED to the root-readable Notification Center DB,
        // reintroducing a payload-harvest surface that is otherwise closed
        // (apsd redacts the payload as <private> and keeps no cleartext copy —
        // verified on macOS 26.4, see docs/design/apns-code-attestation.md).
        InProcessAPNsRegistration.shared.begin { NSApplication.shared.registerForRemoteNotifications() }
        terminationSignals = ProviderSignalHandler { _ = await ProviderTermination.shared.request() }
        let args = self.args
        serveTask = Task { await Self.serve(args) }
    }

    /// Parses and runs the serve command off the main actor, as `main` runs
    /// every other command (`runAsyncCommand`), then ends the process.
    private nonisolated static func serve(_ args: [String]) async -> Never {
        var command = Darkbloom.parseAsRootOrExit(args)
        do {
            if var asyncCommand = command as? any AsyncParsableCommand {
                try await runAsyncCommand(&asyncCommand)
            } else {
                try command.run()
            }
            exit(0)
        } catch {
            Darkbloom.exit(afterRunWithError: error)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            let drained = await ProviderTermination.shared.request()
            sender.reply(toApplicationShouldTerminate: drained)
        }
        return .terminateLater
    }

    func application(_: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        InProcessAPNsRegistration.shared.deliverDeviceToken(deviceToken)
    }

    func application(_: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        printError("APNs registration failed: \(error.localizedDescription) — provider running un-attested")
    }

    func application(_: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        InProcessAPNsRegistration.shared.deliverPush(userInfo)
    }
}
#endif
