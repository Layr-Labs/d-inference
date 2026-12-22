import Foundation
import Testing

@testable import ProviderCore

#if DEBUG
/// Response-frame padding and the sealed-scope advertisement as the
/// coordinator receives them from `ProviderLoop.run()`.
@Suite("Response padding serving", .serialized)
struct ResponsePaddingServeTests {
    @Test("the registration advertises response padding and the sealed cache scope")
    func registrationAdvertisesBoth() async throws {
        let fixture = try await ServeLoopFixture.make()
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        let frame = try #require(await fixture.mock.snapshot().registerFrames.first)
        let object = try #require(try JSONSerialization.jsonObject(with: frame) as? [String: Any])
        #expect(object["response_padding"] as? Int == ResponseFramePadding.protocolVersion)
        #expect(object["sealed_cache_scope"] as? Int == SealedPrefixCacheMetadata.protocolVersion)
        #expect(await fixture.stop(task))
    }

    /// The chunks open to padded frames only when the request asks with this
    /// version; a request that asks for none, or for another version, gets
    /// the frames as before.
    @Test("chunks are padded only for a request that asks", arguments: [nil, 1, 2] as [Int?])
    func paddedOnlyWhenAsked(responsePadding: Int?) async throws {
        let fixture = try await ServeLoopFixture.make()
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        let consumer = NodeKeyPair.generate()
        let requestId = "padding-\(responsePadding.map(String.init) ?? "none")-\(UUID().uuidString)"
        try await fixture.pushChatRequest(requestId: requestId, consumer: consumer, responsePadding: responsePadding)
        try await fixture.awaitSubmissions(1)
        fixture.completeSubmission(0)
        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            $0.inferenceComplete.contains { $0.requestId == requestId }
        }
        let chunks = try #require(done).inferenceChunks.filter { $0.requestId == requestId }
        #expect(!chunks.isEmpty)
        let padded = responsePadding == ResponseFramePadding.protocolVersion
        for chunk in chunks {
            let opened = [UInt8](try consumer.decryptPayload(#require(chunk.encryptedData)))
            let end = try #require(opened.lastIndex { $0 != 0 })
            if padded {
                #expect(opened[end] == ResponseFramePadding.marker)
                #expect(opened.count == ResponseFramePadding.paddedLength(forFrameOf: end))
                #expect(String(decoding: opened[..<end], as: UTF8.self).hasPrefix("data: "))
            } else {
                #expect(end == opened.count - 1)
                #expect(String(decoding: opened, as: UTF8.self).hasPrefix("data: "))
            }
        }
        #expect(await fixture.stop(task))
    }
}
#endif
