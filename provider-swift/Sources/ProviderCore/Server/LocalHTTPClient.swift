import HTTPTypes
import Hummingbird
import NIOCore

/// The router's paid hop is available only to a direct local caller.
enum LocalHTTPClient {
    /// True for remote, proxied or relayed requests.
    @TaskLocal static var fromAnotherMachine = false
    @TaskLocal static var paidNetworkFallbackPermitted = false
    /// True while the request arrived over a real socket peer (`channel.remoteAddress != nil`);
    /// false for in-process test channels (`EmbeddedChannel` / `.router`).
    @TaskLocal static var hasNetworkPeer = false

    private static let reverseProxyHeaders: Set<String> = [
        "forwarded", "via", "x-forwarded-for", "x-forwarded-host", "x-forwarded-proto",
        "x-real-ip", "cf-connecting-ip", "true-client-ip", "x-original-forwarded-for", "x-client-ip",
    ]

    static func hasReverseProxyHeaders(_ headers: HTTPFields) -> Bool {
        headers.contains { reverseProxyHeaders.contains($0.name.canonicalName) }
    }

    static func isDirectLocalCaller(_ request: Request, peerIsAnotherMachine: Bool, hasNetworkPeer: Bool) -> Bool {
        !peerIsAnotherMachine && !hasReverseProxyHeaders(request.headers)
            && LocalAuthPolicy.noAuthRefusal(request: request, hasNetworkPeer: hasNetworkPeer) == nil
    }

    /// Whether a connection whose TCP peer is `peer` comes from another machine: any address but loopback, counting an
    /// IPv4 loopback peer that a dual-stack listener sees as `::ffff:127.x.y.z`. A channel without a peer (in process)
    /// or a Unix socket is this Mac's.
    static func isAnotherMachine(peer: SocketAddress?) -> Bool {
        switch peer {
        case .v4(let address)?:
            return UInt32(bigEndian: address.address.sin_addr.s_addr) >> 24 != 127
        case .v6(let address)?:
            return withUnsafeBytes(of: address.address.sin6_addr) { bytes in
                let loopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
                let mappedLoopback = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
                    && bytes[12] == 127
                return !loopback && !mappedLoopback
            }
        case .unixDomainSocket?, nil:
            return false
        }
    }
}
