/// `downloadAndVerify` against an archive server answered in-process (`ArchiveStubProtocol`), with a 100-byte cap in
/// place of the real 4 GiB (`UpdateArchiveLimit`): a HEAD that declares more is refused before any download, and a
/// download that sends more stops, its file deleted, before anything is hashed. An archive that can't be read to hash
/// is deleted too.

import CryptoKit
import Foundation
import Testing
@testable import ProviderCore

@Suite("Release archive size cap, wired", .serialized, .timeLimit(.minutes(1)))
struct SelfUpdaterArchiveCapTests {
    private static let cap: Int64 = 100

    private func release(on host: String, hashing body: Data) -> ReleaseInfo {
        let hash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        return ReleaseInfo(version: "99.0.0", platform: "macos-arm64",
                           url: "https://\(host)/darkbloom-99.0.0.tar.gz", bundleHash: hash)
    }

    private func updater() -> SelfUpdater {
        SelfUpdater(coordinatorBaseURL: "https://coordinator.invalid", urlSession: ArchiveStubProtocol.session())
    }

    /// The updater's downloads now in this process's temporary directory (`UpdateArchiveLimit.download`).
    private static func downloads() -> Set<String> {
        let directory = FileManager.default.temporaryDirectory.path
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return Set(names.filter { $0.hasPrefix("darkbloom-update-") && $0.hasSuffix(".download") })
    }

    @Test("a HEAD that declares more than the cap is refused before any download")
    func declaredOverTheCapIsNeverDownloaded() async {
        let body = Data(repeating: 0x1F, count: 1_000)
        let host = ArchiveStubProtocol.host(serving: .init(headLength: body.count, body: body))

        let result = await updater().downloadAndVerify(release: release(on: host, hashing: body),
                                                       maximumBytes: Self.cap)

        guard case .failure(.downloadFailed(let reason)) = result else {
            Issue.record("expected the HEAD to refuse the archive, got \(result)")
            return
        }
        #expect(reason.contains("larger than 100 bytes"), "\(reason)")
        #expect(ArchiveStubProtocol.methods(to: host) == ["HEAD"])
    }

    @Test("with no length declared, an archive of the cap verifies and one byte more stops before the hash")
    func undeclaredDownloadStopsAtTheCap() async throws {
        let atTheCap = Data((0..<Int(Self.cap)).map { UInt8($0 % 251) })
        let whole = ArchiveStubProtocol.host(serving: .init(headLength: nil, body: atTheCap))
        guard case .success(let file) = await updater().downloadAndVerify(
            release: release(on: whole, hashing: atTheCap), maximumBytes: Self.cap)
        else {
            Issue.record("expected an archive of the cap to verify")
            return
        }
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try Data(contentsOf: file) == atTheCap)

        // The release's hash is the archive's: had it been hashed whole, it would have verified.
        let over = atTheCap + Data([0x1F])
        let host = ArchiveStubProtocol.host(serving: .init(headLength: nil, body: over))
        let before = Self.downloads()

        let result = await updater().downloadAndVerify(release: release(on: host, hashing: over),
                                                       maximumBytes: Self.cap)

        guard case .failure(.downloadFailed(let reason)) = result else {
            Issue.record("expected the download to stop at the cap, got \(result)")
            return
        }
        #expect(reason.contains("larger than 100 bytes; its download was stopped"), "\(reason)")
        #expect(ArchiveStubProtocol.methods(to: host) == ["HEAD", "GET"])
        #expect(Self.downloads() == before, "the stopped download's file is deleted")
    }

    @Test("an archive that can't be read to hash is deleted")
    func unreadableArchiveIsDeleted() async throws {
        let body = Data(repeating: 0x2A, count: 50)
        let host = ArchiveStubProtocol.host(serving: .init(headLength: body.count, body: body))
        var hashed: (file: URL, existed: Bool)?

        let result = await updater().downloadAndVerify(
            release: release(on: host, hashing: body), maximumBytes: Self.cap,
            hashArchive: { file in
                hashed = (file, FileManager.default.fileExists(atPath: file.path))
                throw CocoaError(.fileReadUnknown)
            })

        guard case .failure(.downloadFailed) = result else {
            Issue.record("expected the failed read to fail the download, got \(result)")
            return
        }
        let (file, existed) = try #require(hashed)
        #expect(existed, "the hash read the downloaded archive")
        #expect(!FileManager.default.fileExists(atPath: file.path), "the unread archive is deleted")
    }
}

/// Answers each archive host in-process: a HEAD with the archive's `headLength` as its `Content-Length` (none when
/// nil), and a GET with the archive's bytes, 10 at a time, declaring no length. Keeps each request's method.
final class ArchiveStubProtocol: URLProtocol, @unchecked Sendable {
    struct Archive: Sendable {
        var headLength: Int?
        var body: Data
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var archives: [String: Archive] = [:]
    nonisolated(unsafe) private static var seen: [String: [String]] = [:]

    /// A new host serving `archive`.
    static func host(serving archive: Archive) -> String {
        let host = "archive-\(UUID().uuidString.lowercased()).invalid"
        lock.withLock { archives[host] = archive }
        return host
    }

    static func methods(to host: String) -> [String] {
        lock.withLock { seen[host] ?? [] }
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArchiveStubProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasPrefix("archive-") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = self.request
        let method = request.httpMethod ?? "GET"
        guard let url = request.url, let host = url.host,
              let archive = Self.lock.withLock({ () -> Archive? in
                  Self.seen[host, default: []].append(method)
                  return Self.archives[host]
              })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        var headers = ["Content-Type": "application/gzip"]
        if method == "HEAD", let length = archive.headLength { headers["Content-Length"] = "\(length)" }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if method != "HEAD" {
            var offset = 0
            while offset < archive.body.count {
                let end = min(offset + 10, archive.body.count)
                client?.urlProtocol(self, didLoad: archive.body.subdata(in: offset..<end))
                offset = end
            }
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
