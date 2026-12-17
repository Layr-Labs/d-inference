import Foundation

/// URLSessions for the coordinator's HTTP API: device login and logout, the
/// model catalog, the release check, reports, waitlists and the desktop's
/// account reads. A server-trust challenge from the build's coordinator host
/// goes to the pin (`CoordinatorServerPin.handle`); any other host, such as
/// the release archive's or a model CDN's, is evaluated by the system as usual.
public enum CoordinatorURLSession {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var current = make(.default)

    /// In place of `URLSession.shared`: the default configuration.
    public static var shared: URLSession { lock.withLock { current } }

    public static func make(_ configuration: URLSessionConfiguration) -> URLSession {
        URLSession(configuration: configuration, delegate: CoordinatorTrustDelegate(), delegateQueue: nil)
    }

    /// Tests only: `shared` answers through `protocolClasses` (a stub
    /// coordinator). `URLProtocol.registerClass` reaches only `URLSession.shared`.
    public static func answerSharedForTesting(with protocolClasses: [AnyClass]) {
        let configuration = URLSessionConfiguration.default
        configuration.protocolClasses = protocolClasses + (configuration.protocolClasses ?? [])
        lock.withLock { current = make(configuration) }
    }
}

/// A session delegate that answers server-trust challenges with the
/// coordinator pin. A session-level challenge reaches the session delegate
/// even when a task has its own delegate, so per-task delegates (redirect
/// policy, metrics, streaming) keep working beside it. Subclass it to add
/// session-wide callbacks.
class CoordinatorTrustDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (disposition, credential) = CoordinatorServerPin.handle(challenge)
        completionHandler(disposition, credential)
    }
}
