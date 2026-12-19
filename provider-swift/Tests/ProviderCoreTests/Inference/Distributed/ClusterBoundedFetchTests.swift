import Foundation
import Testing
@testable import ProviderCore

/// The catalog manifest fetch (`ClusterProductModelStore.fetchManifest` through `ClusterBoundedFetch`) against hosts
/// answered in-process (`BoundedFetchStubProtocol`): a body is bounded as it arrives, a declared length over the bound
/// is refused, and a request still running at its time limit is cancelled.
@Suite("Cluster bounded manifest fetch", .serialized, .timeLimit(.minutes(1)))
struct ClusterBoundedFetchTests {
    private static let bound = 1_000

    private static func body(_ host: String, seconds: Double = 10, maximumBytes: Int = bound) -> Data? {
        ClusterBoundedFetch.body(of: URLRequest(url: BoundedFetchStubProtocol.url(host)), session: BoundedFetchStubProtocol.session(),
                                 maximumBytes: maximumBytes, seconds: seconds)
    }

    @Test func aBodyWithinTheBoundIsReturned() {
        let body = Data((0..<Self.bound).map { UInt8($0 % 251) })
        #expect(Self.body(BoundedFetchStubProtocol.host(.body(body, declaredLength: body.count))) == body)
        #expect(Self.body(BoundedFetchStubProtocol.host(.body(body, declaredLength: nil))) == body)
    }

    @Test func anAnswerOtherThanOKGivesNothing() {
        let host = BoundedFetchStubProtocol.host(.body(Data("{}".utf8), declaredLength: 2, status: 404))
        #expect(Self.body(host) == nil)
    }

    @Test func aDeclaredLengthOverTheBoundIsCancelled() {
        // The body itself is small: only the declared length is over the bound.
        let host = BoundedFetchStubProtocol.host(.body(Data("{}".utf8), declaredLength: Self.bound + 1))
        #expect(Self.body(host) == nil)
        #expect(BoundedFetchStubProtocol.stopped(host), "the request was cancelled")
    }

    @Test func aBodyThatNeverEndsIsCancelledOnceItPassesTheBound() {
        let host = BoundedFetchStubProtocol.host(.endless(chunk: 100))
        let started = Date()
        #expect(Self.body(host, seconds: 30) == nil)
        #expect(Date().timeIntervalSince(started) < 10, "stopped at the bound, not at the time limit")
        #expect(BoundedFetchStubProtocol.stopped(host), "the request was cancelled")
        #expect(BoundedFetchStubProtocol.sentBytes(host) < 100 * Self.bound, "the server was not read to its time limit")
    }

    @Test func aRequestStillRunningAtItsLimitIsCancelled() {
        let host = BoundedFetchStubProtocol.host(.silent)
        let started = Date()
        #expect(Self.body(host, seconds: 0.5) == nil)
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(BoundedFetchStubProtocol.stopped(host), "the request was cancelled at the limit")
    }

    @Test func theManifestFetchKeepsItsBound() throws {
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while root.lastPathComponent != "provider-swift", root.path != "/" { root.deleteLastPathComponent() }
        let manifest = try Data(contentsOf: root.deletingLastPathComponent()
            .appendingPathComponent("libs/darkbloom-cluster-worker/Tests/CapabilityChecks/Fixtures/registered-gpt-oss-20b.manifest.json"))
        let artifact = try ClusterCatalogArtifact.parse(manifest: manifest)
        func fetch(_ host: String) -> ClusterProductModelStore.CatalogAnswer {
            ClusterProductModelStore.fetchManifest(BoundedFetchStubProtocol.url(host), artifact: artifact, seconds: 10, deadline: nil,
                                                   session: BoundedFetchStubProtocol.session())
        }
        #expect(fetch(BoundedFetchStubProtocol.host(.body(manifest, declaredLength: nil))) == .manifest(manifest))
        let endless = BoundedFetchStubProtocol.host(.endless(chunk: 64 << 10))
        #expect(fetch(endless) == .unavailable)
        #expect(BoundedFetchStubProtocol.stopped(endless))
        #expect(BoundedFetchStubProtocol.sentBytes(endless) < 4 * ClusterCatalogArtifact.maximumManifestBytes)
    }
}

/// Answers each host in-process: a whole body (with or without a `Content-Length`), a body that never ends (one chunk a
/// millisecond until the request is stopped), or nothing at all. Keeps the bytes sent and whether the request was
/// stopped.
final class BoundedFetchStubProtocol: URLProtocol, @unchecked Sendable {
    enum Answer: Sendable {
        case body(Data, declaredLength: Int?, status: Int = 200)
        case endless(chunk: Int)
        case silent
    }

    private final class Host: @unchecked Sendable {
        let answer: Answer
        var sent = 0
        var stopped = false
        init(_ answer: Answer) { self.answer = answer }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var hosts: [String: Host] = [:]

    static func host(_ answer: Answer) -> String {
        let name = "bounded-fetch-\(UUID().uuidString.lowercased()).invalid"
        lock.withLock { hosts[name] = Host(answer) }
        return name
    }

    static func url(_ host: String) -> URL { URL(string: "https://\(host)/manifest.json")! }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BoundedFetchStubProtocol.self]
        return URLSession(configuration: configuration)
    }

    static func sentBytes(_ host: String) -> Int { lock.withLock { hosts[host]?.sent ?? 0 } }

    /// Whether the request to `host` was stopped, waiting up to `seconds` for the session to stop it.
    static func stopped(_ host: String, within seconds: Double = 5) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if lock.withLock({ hosts[host]?.stopped ?? false }) { return true }
            usleep(10_000)
        } while Date() < deadline
        return false
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasPrefix("bounded-fetch-") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var name: String? { request.url?.host }

    override func startLoading() {
        guard let url = request.url, let name, let host = Self.lock.withLock({ Self.hosts[name] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        switch host.answer {
        case .silent:
            return
        case .body(let body, let declaredLength, let status):
            var headers = ["Content-Type": "application/json"]
            if let declaredLength { headers["Content-Length"] = "\(declaredLength)" }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            Self.lock.withLock { host.sent += body.count }
            client?.urlProtocolDidFinishLoading(self)
        case .endless(let chunk):
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            DispatchQueue.global().async {
                // Bounded so a request nobody stops cannot run past the suite.
                for _ in 0..<20_000 {
                    guard !Self.lock.withLock({ host.stopped }) else { return }
                    self.client?.urlProtocol(self, didLoad: Data(repeating: 0x20, count: chunk))
                    Self.lock.withLock { host.sent += chunk }
                    usleep(1_000)
                }
            }
        }
    }

    override func stopLoading() {
        guard let name else { return }
        Self.lock.withLock { Self.hosts[name]?.stopped = true }
    }
}
