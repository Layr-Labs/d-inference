import Foundation
import HummingbirdTesting
import MLXLMServer
import Testing
@testable import ProviderCore

/// The HTTP parser's own limits (swift-nio's defaults: 256 header lines, 2 MiB of headers), over a live socket.
@Suite("Local server header limits")
struct LocalHeaderLimitTests {
    private func makeTestApp(authToken: String?) -> LocalInferenceApplication {
        makeLocalInferenceApplication(
            config: LocalInferenceHTTPConfig(host: "127.0.0.1", port: 0, authToken: authToken),
            defaultMaxTokens: 32,
            acquire: { id in
                throw MultiModelBatchSchedulerEngineError.modelNotLoaded(id)
            },
            tokenizerProvider: { _ in
                throw MultiModelBatchSchedulerEngineError.noModelLoadedForTokenization
            },
            availableModels: { ["fixture-model"] },
            mtpSlots: { [] }
        )
    }

    /// The status line that answers one GET without a key, with `fields` after its Host line.
    private func statusLine(port: UInt16, path: String, fields: [String] = []) async throws -> String {
        let lines = ["GET \(path) HTTP/1.1", "Host: 127.0.0.1:\(port)", "Connection: close"] + fields
        let socket = try await HTTPRawSocket.openLocalhost(
            port: port, request: Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8))
        defer { socket.close() }
        // "\r\n" is one Character.
        return String(try await socket.read(until: "\r\n").prefix { !$0.isNewline })
    }

    @Test("a request with 200 header lines is served")
    func servesManyHeaderLines() async throws {
        try await makeTestApp(authToken: nil).test(.live) { client in
            let port = UInt16(try #require(client.port))
            let served = try await statusLine(
                port: port, path: "/v1/models", fields: (0..<200).map { "X-Fixture-\($0): 1" })
            #expect(served.hasPrefix("HTTP/1.1 200"), "\(served)")
        }
    }

    @Test("a request with more than 256 header lines gets a 400, and the server goes on answering",
          arguments: [nil, "fixture-key"] as [String?])
    func refusesTooManyHeaderLines(authToken: String?) async throws {
        try await makeTestApp(authToken: authToken).test(.live) { client in
            let port = UInt16(try #require(client.port))
            let refused = try await statusLine(
                port: port, path: "/v1/models", fields: (0..<300).map { "X-Fixture-\($0): 1" })
            #expect(refused.hasPrefix("HTTP/1.1 400"), "\(refused)")
            let next = try await statusLine(port: port, path: "/health")
            #expect(next.hasPrefix("HTTP/1.1 200"), "\(next)")
        }
    }

    @Test("a request with more than 2 MiB of headers gets a 400, and the server goes on answering",
          arguments: [nil, "fixture-key"] as [String?])
    func refusesTooLargeHeaders(authToken: String?) async throws {
        try await makeTestApp(authToken: authToken).test(.live) { client in
            let port = UInt16(try #require(client.port))
            // 32 values of 64 KiB are 2 MiB, each below the limit for one field (80 KiB), and the names take them over
            // it. Only the last few hundred bytes are too many, so the server has read the request when it refuses it.
            let value = String(repeating: "a", count: 65_536)
            let refused = try await statusLine(
                port: port, path: "/v1/models", fields: (0..<32).map { "X-Fixture-\($0): \(value)" })
            #expect(refused.hasPrefix("HTTP/1.1 400"), "\(refused)")
            let next = try await statusLine(port: port, path: "/health")
            #expect(next.hasPrefix("HTTP/1.1 200"), "\(next)")
        }
    }
}
