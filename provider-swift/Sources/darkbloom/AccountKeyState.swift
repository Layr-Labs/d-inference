import ProviderCore

/// The local router's saved account key as `start`, `status`, `local` and `route` describe it: none, one for the
/// configured coordinator, or one `route key` saved for another coordinator, which the local API never sends to this
/// one (`LocalRouterConfig.effectiveRoute`). Never the key.
enum AccountKeyState: Equatable, Sendable {
    case none
    case forThisCoordinator
    case forAnotherCoordinator

    /// Whether the local API can pass requests on with it.
    var usable: Bool { self == .forThisCoordinator }

    /// The Keychain's key, for the coordinator `coordinatorURL` names (the build's own when nil or unusable, as the
    /// local API's upstream, `LocalRouterPolicy.upstreamBaseURL`).
    static func read(coordinatorURL: String?,
                     store: any LocalRouterAccountKeyStore = KeychainLocalRouterAccountKeyStore()) -> AccountKeyState {
        guard let key = try? store.load(), !key.secret.isEmpty else { return .none }
        return key.issued(to: LocalRouterPolicy.upstreamBaseURL(coordinatorURL: coordinatorURL))
            ? .forThisCoordinator : .forAnotherCoordinator
    }

    /// `read`, at most once, on first use: for a command that asks both whether the key is usable and whether it is
    /// another coordinator's.
    static func once(coordinatorURL: String?) -> () -> AccountKeyState {
        let box = Box()
        return {
            if let state = box.state { return state }
            let state = read(coordinatorURL: coordinatorURL)
            box.state = state
            return state
        }
    }

    /// What is said of a key saved for another coordinator: it isn't sent here, and the step that saves one for this
    /// coordinator.
    static var anotherCoordinatorWords: String {
        "the saved account key is for another coordinator, so it isn't sent to this one "
            + "(`\(BuildEnvironment.current.cliName) route key` saves one for it)"
    }

    private final class Box { var state: AccountKeyState? }
}
