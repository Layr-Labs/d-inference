// Copyright © 2026 Eigen Labs.
//
// A native Qwen4 media request reserves each image's own visual tokens (the
// processor's exact resize) instead of a flat 1,024 (`Qwen4ImageReservation`).

import CoreGraphics
import Foundation
import ImageIO
import MLXLMCommon
import MLXLMServer
import Testing
import UniformTypeIdentifiers

@testable import MLXVLM
@testable import ProviderCore

@Suite("Qwen4 image KV reservation")
struct Qwen4ImageReservationTests {

    /// Qwen4-35B-A3B's published `preprocessor_config.json`.
    static let config = Data(#"""
        {"size":{"shortest_edge":65536,"longest_edge":16777216},
         "patch_size":16,"temporal_patch_size":2,"merge_size":2,
         "image_mean":[0.5,0.5,0.5],"image_std":[0.5,0.5,0.5],
         "processor_class":"Qwen4VLProcessor","image_processor_type":"Qwen2VLImageProcessorFast"}
        """#.utf8)

    struct NoTokenizer: MLXLMCommon.Tokenizer {
        let bosToken: String? = nil
        let eosToken: String? = nil
        let unknownToken: String? = nil
        func encode(text: String, addSpecialTokens: Bool) -> [Int] { [] }
        func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "" }
        func convertTokenToId(_ token: String) -> Int? { nil }
        func convertIdToToken(_ id: Int) -> String? { nil }
        func applyChatTemplate(
            messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
            additionalContext: [String: any Sendable]?
        ) throws -> [Int] { [] }
    }

    static func png(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return out as Data
    }

    static func request(images: [Data], text: String = "describe") throws -> OpenAIChatCompletionRequest {
        let parts: [[String: Any]] = images.map {
            ["type": "image_url", "image_url": ["url": "data:image/png;base64," + $0.base64EncodedString()]]
        } + [["type": "text", "text": text]]
        let body: [String: Any] = ["model": "qwen4-35b-a3b", "max_tokens": 100, "messages": [["role": "user", "content": parts]]]
        return try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: JSONSerialization.data(withJSONObject: body))
    }

    @Test("each image is charged its own visual tokens plus two delimiters")
    func pricesEachImage() throws {
        let processor = Qwen4ExpProcessor(
            try JSONDecoder().decode(Qwen4ExpProcessorConfiguration.self, from: Self.config), tokenizer: NoTokenizer())
        let request = try Self.request(images: [Self.png(width: 3000, height: 2000), Self.png(width: 64, height: 64)])
        let sizes = try #require(Qwen4ImageReservation.imageSizes(request))
        #expect(sizes.map(\.width) == [3000, 64] && sizes.map(\.height) == [2000, 64])
        let tokens = try #require(Qwen4ImageReservation.imageTokens(sizes: sizes) { height, width in
            try processor.imageVisualTokens(height: height, width: width)
        })
        #expect(tokens == (5_828 + 2) + (64 + 2))
        let flat = MediaIngest.projectedKVTokens(request, defaultMaxTokens: 512, contextLength: 1_048_576)
        let priced = MediaIngest.projectedKVTokens(
            request, defaultMaxTokens: 512, contextLength: 1_048_576, imageTokens: tokens)
        #expect(flat - priced == 2 * MediaIngest.visionTokensPerImage - tokens, "only the image charge changes")
        // The context still bounds the prompt part.
        #expect(MediaIngest.projectedKVTokens(request, defaultMaxTokens: 512, contextLength: 1_000, imageTokens: tokens)
            == 1_000 + 100)
    }

    @Test("an unreadable or remote image keeps the flat charge; the switch turns pricing off")
    func fallbacks() throws {
        let remote = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(#"""
            {"model":"qwen4-35b-a3b","messages":[{"role":"user","content":[
              {"type":"image_url","image_url":{"url":"https://example.com/a.png"}}]}]}
            """#.utf8))
        #expect(Qwen4ImageReservation.imageSizes(remote) == nil)
        let garbage = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(#"""
            {"model":"qwen4-35b-a3b","messages":[{"role":"user","content":[
              {"type":"image_url","image_url":{"url":"data:image/png;base64,AAAA"}}]}]}
            """#.utf8))
        #expect(Qwen4ImageReservation.imageSizes(garbage) == nil)
        #expect(Qwen4ImageReservation.imageTokens(sizes: [(width: 10, height: 10)]) { _, _ in
            throw VLMError.imageProcessingFailure("no") } == nil)
        let key = Qwen4ImageReservation.environmentKey
        #expect(Qwen4ImageReservation.enabled(environment: [:]))
        #expect(!Qwen4ImageReservation.enabled(environment: [key: "0"]))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }
}
