import Foundation

/// Process-wide handoff from the APNs producer to the serving loop, which owns
/// attestation and the coordinator connection. The producer is the CLI's AppKit
/// host, whose app delegate owns the APNs callbacks on the main thread, or the
/// optional relay. A singleton because AppKit constructs the delegate (no DI
/// seam) and there is exactly one provider loop per process.
public final class APNsBridge: @unchecked Sendable {
    public static let shared = APNsBridge()

    private let lock = NSLock()
    private var deviceToken: String?
    private var relayAvailable: Bool?
    private var recordTokenPresence: (@Sendable (Bool) -> Void)?
    private var pushHandler: (@Sendable ([String: Any]) -> Void)?
    /// Pushes that arrived before the handler was installed. A code-identity
    /// challenge can land in the window between `registerForRemoteNotifications`
    /// and `ProviderLoop` calling `setPushHandler` (and the coordinator pushes
    /// only once per connection, with no provider-side retry), so dropping one
    /// would strand the provider un-attested until the next reconnect. Buffer
    /// them (bounded) and flush when the handler arrives.
    private var pendingPushes: [[String: Any]] = []
    private let maxPendingPushes = 16

    init() {}

    /// Publishes the hexadecimal device token returned by APNs.
    public func setDeviceToken(_ hex: String) {
        lock.lock()
        deviceToken = hex
        recordTokenPresence?(true)
        lock.unlock()
    }

    /// Keep the diagnostic file current even after the startup waiter expires.
    /// Serialize installation and callbacks so a stale initial false cannot win.
    func trackDeviceToken(_ recordPresence: @escaping @Sendable (Bool) -> Void) {
        lock.withLock {
            recordTokenPresence = recordPresence
            recordPresence(deviceToken != nil)
        }
    }

    /// The current device token, if APNs has returned one.
    public func currentDeviceToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return deviceToken
    }

    /// Tracks whether an APNs producer (the AppKit host's own registration or
    /// the relay) is currently running. Setting `false` ends any in-flight
    /// `awaitDeviceToken` wait promptly.
    public func setRelayAvailable(_ available: Bool) {
        lock.withLock { relayAvailable = available }
    }

    /// True once the host or relay explicitly reported that no producer is running.
    public var isRelayUnavailable: Bool {
        lock.withLock { relayAvailable == false }
    }

    /// Awaits the device token, returning nil after `timeoutSeconds`, when the
    /// task is cancelled, or when the producer reports itself unavailable. The
    /// timeout matters: a headless / no-GUI / login-screen box never gets a
    /// token, and must still register (un-attested) rather than hang at startup.
    public func awaitDeviceToken(timeoutSeconds: Double) async -> String? {
        await awaitDeviceToken(
            timeoutSeconds: timeoutSeconds,
            now: Date.init,
            sleep: { nanoseconds in try await Task.sleep(nanoseconds: nanoseconds) }
        )
    }

    internal func awaitDeviceToken(
        timeoutSeconds: Double,
        pollIntervalNanoseconds: UInt64 = 100_000_000,
        now: @Sendable () -> Date,
        sleep: @Sendable (UInt64) async throws -> Void
    ) async -> String? {
        if Task.isCancelled { return nil }
        if let t = currentDeviceToken() { return t }
        guard timeoutSeconds > 0, !isRelayUnavailable else { return nil }
        let deadline = now().addingTimeInterval(timeoutSeconds)
        while now() < deadline {
            if Task.isCancelled { return nil }
            if let t = currentDeviceToken() { return t }
            if isRelayUnavailable { return nil }
            do {
                try await sleep(pollIntervalNanoseconds)
            } catch {
                return nil
            }
        }
        return Task.isCancelled ? nil : currentDeviceToken()
    }

    /// Installs the handler the producer invokes for each incoming push, then
    /// flushes any pushes that arrived before it was installed.
    public func setPushHandler(_ handler: @escaping @Sendable ([String: Any]) -> Void) {
        lock.lock()
        pushHandler = handler
        let buffered = pendingPushes
        pendingPushes.removeAll()
        lock.unlock()
        // Deliver buffered pushes outside the lock (the handler may re-enter).
        for userInfo in buffered { handler(userInfo) }
    }

    /// Delivers an incoming APNs dictionary to the serving loop.
    public func deliverPush(_ userInfo: [String: Any]) {
        lock.lock()
        if let h = pushHandler {
            lock.unlock()
            h(userInfo)
        } else {
            // No handler yet — buffer (bounded, newest-wins) so the push isn't lost.
            pendingPushes.append(userInfo)
            if pendingPushes.count > maxPendingPushes { pendingPushes.removeFirst() }
            lock.unlock()
        }
    }
}

extension APNsRelayServer {
    public convenience init(
        bridge: APNsBridge,
        runDirectoryParent: String = "/tmp",
        expectedPeerPID: pid_t? = nil,
        onUnavailable: (@Sendable () -> Void)? = nil
    ) throws {
        try self.init(
            runDirectoryParent: runDirectoryParent, expectedPeerPID: expectedPeerPID,
            deviceToken: bridge.setDeviceToken, remoteNotification: bridge.deliverPush,
            onUnavailable: {
                bridge.setRelayAvailable(false)
                onUnavailable?()
            }
        )
    }
}
