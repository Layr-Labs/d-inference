import Foundation

/// Process-wide handoff from the APNs relay to the serving loop, which owns
/// attestation and the coordinator connection.
public final class APNsBridge: @unchecked Sendable {
    public static let shared = APNsBridge()

    private let lock = NSLock()
    private var deviceToken: String?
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

    /// Awaits the device token, returning nil after `timeoutSeconds`. The timeout
    /// matters: a headless / no-GUI / login-screen box never gets a token, and
    /// must still register (un-attested) rather than hang at startup.
    public func awaitDeviceToken(timeoutSeconds: Double) async -> String? {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let t = currentDeviceToken() { return t }
            try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
        }
        return currentDeviceToken()
    }

    /// Installs the handler the relay invokes for each incoming push, then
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
        bridge: APNsBridge, runDirectoryParent: String = "/tmp", expectedPeerPID: pid_t? = nil
    ) throws {
        try self.init(
            runDirectoryParent: runDirectoryParent, expectedPeerPID: expectedPeerPID,
            deviceToken: bridge.setDeviceToken, remoteNotification: bridge.deliverPush
        )
    }
}
