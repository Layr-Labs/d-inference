import Foundation
import Network
import Security

/// The tuned coordinator-link pings: a tick sends no WebSocket ping when an
/// inbound frame arrived within the last half ping interval (1 s in
/// production). A busy stream already proves the link is alive; an idle link
/// still pings every tick because the previous pong is two intervals old.
/// Liveness checks run every tick either way, so the dead-link bound is
/// unchanged.
struct CoordinatorPingPacer: Sendable {
    let liveness: CoordinatorLinkLiveness

    func shouldSendPing(now: ContinuousClock.Instant, lastInbound: ContinuousClock.Instant) -> Bool {
        now - lastInbound >= liveness.pingInterval / 2
    }
}

/// Transport options applied only when `ProviderNetworkingTuning` is on.
enum CoordinatorNetworkingTuning {
    /// Explicit TLS session resumption and tickets let a reconnecting provider
    /// resume the coordinator's TLS session instead of verifying the full chain
    /// again after a fleet restart or a transient drop.
    static func applyTLSTuning(to options: NWProtocolTLS.Options) {
        sec_protocol_options_set_tls_resumption_enabled(options.securityProtocolOptions, true)
        sec_protocol_options_set_tls_tickets_enabled(options.securityProtocolOptions, true)
    }

    /// TCP Fast Open sends the TLS ClientHello in the SYN when a cached fast-open
    /// cookie is available from an earlier connection, saving a round trip on
    /// reconnect; the kernel falls back to a normal SYN when the server has not
    /// issued a cookie.
    static func applyTCPOptions(_ options: NWProtocolTCP.Options) {
        options.enableFastOpen = true
    }
}
