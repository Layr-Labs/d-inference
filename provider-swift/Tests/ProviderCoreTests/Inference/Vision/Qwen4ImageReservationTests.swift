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

    @Test("the per-image token cap is off unless set, and accepts only 256 to 16,384 tokens")
    func perImageTokenCapSetting() {
        let key = MediaIngest.qwen4ImageMaxTokensKey
        #expect(key == "DARKBLOOM_QWEN4_IMAGE_TOKENS")
        #expect(MediaIngest.defaultQwen4ImageMaxTokens == nil)
        #expect(MediaIngest.qwen4ImageMaxTokens(environment: [:]) == nil)
        for off in ["", " ", "0", "off", "OFF", "false", "no"] {
            #expect(MediaIngest.qwen4ImageMaxTokens(environment: [key: off]) == nil, "\(off)")
        }
        for rejected in ["1", "255", "16385", "-1", "2k", "true"] {
            #expect(MediaIngest.qwen4ImageMaxTokens(environment: [key: rejected]) == nil, "\(rejected)")
        }
        #expect(MediaIngest.qwen4ImageMaxTokens(environment: [key: " 2048 "]) == 2_048)
        #expect(MediaIngest.qwen4ImageMaxTokens(environment: [key: "256"]) == 256)
        #expect(MediaIngest.qwen4ImageMaxTokens(environment: [key: "16384"]) == 16_384)
        // A value the cap does not accept warns once, echoing it only when numeric.
        for quiet in [[:], [key: ""], [key: "0"], [key: "off"], [key: "2048"]] as [[String: String]] {
            #expect(MediaIngest.qwen4ImageMaxTokensRejection(environment: quiet) == nil, "\(quiet)")
        }
        let tooSmall = MediaIngest.qwen4ImageMaxTokensRejection(environment: [key: "100"])
        #expect(tooSmall?.contains("DARKBLOOM_QWEN4_IMAGE_TOKENS=100 is not accepted") == true)
        #expect(MediaIngest.qwen4ImageMaxTokensRejection(environment: [key: "-5"])?.contains("=-5 ") == true)
        for hidden in ["2k", "true", "1234567890123", "12 34", "+-4"] {
            let warning = MediaIngest.qwen4ImageMaxTokensRejection(environment: [key: hidden])
            #expect(warning?.contains("=non-numeric is not accepted") == true, "\(hidden)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        let forwarded = LaunchAgent.passthroughEnvironment(from: [key: "2048"], injected: [], qwen4ResidencyProjected: false)
        #expect(forwarded[key] == "2048", "an operator's cap reaches the service")
    }

    @Test("with the cap, a large image is priced and sized at most the cap; a small one keeps its size")
    func perImageTokenCapPricing() throws {
        let processor = Qwen4ExpProcessor(
            try JSONDecoder().decode(Qwen4ExpProcessorConfiguration.self, from: Self.config), tokenizer: NoTokenizer())
        let request = try Self.request(images: [Self.png(width: 3000, height: 2000), Self.png(width: 64, height: 64)])
        #expect(Qwen4ImageReservation.pixelTarget(request, modelType: "qwen4_moe", maxTokens: nil) == nil,
            "off: the checkpoint's own size")
        let target = try #require(Qwen4ImageReservation.pixelTarget(request, modelType: "qwen4_moe", maxTokens: 2_048))
        #expect(target == 2_048 * MediaIngest.qwen4PixelsPerVisualToken)
        let processing = UserInput.Processing(maxPixels: target)
        let large = try processor.imageVisualTokens(height: 2000, width: 3000, processing: processing)
        #expect(large <= 2_048 && large > 1_024, "5,828 uncapped")
        #expect(try processor.imageVisualTokens(height: 64, width: 64, processing: processing) == 64)
        let sizes = try #require(Qwen4ImageReservation.imageSizes(request))
        let charged = try #require(Qwen4ImageReservation.imageTokens(sizes: sizes) { height, width in
            try processor.imageVisualTokens(height: height, width: width, processing: processing)
        })
        #expect(charged == (large + 2) + (64 + 2), "the KV charge prices the capped size")
        // Flash-Next (qwen4_exp, also a Qwen4ExpProcessor and priced here) is
        // built at full size, so it is charged exactly the uncapped charge.
        for flashNext in ["qwen4_exp", "qwen4_exp_text"] {
            let uncapped = Qwen4ImageReservation.pixelTarget(request, modelType: flashNext, maxTokens: 2_048)
            #expect(uncapped == nil, "\(flashNext)")
            let charge = try #require(Qwen4ImageReservation.imageTokens(sizes: sizes) { height, width in
                try processor.imageVisualTokens(
                    height: height, width: width, processing: uncapped.map { UserInput.Processing(maxPixels: $0) })
            })
            #expect(charge == (5_828 + 2) + (64 + 2), "\(flashNext)")
        }
        // A budget's smaller share stays; a larger one is narrowed to the cap.
        #expect(MediaIngest.qwen4PixelTarget(1_000_000, maxTokens: 2_048) == 1_000_000)
        #expect(MediaIngest.qwen4PixelTarget(5_000_000, maxTokens: 2_048) == 2_097_152)
        #expect(MediaIngest.qwen4PixelTarget(5_000_000, maxTokens: nil) == 5_000_000)
    }

    /// The SDK sizes a Qwen4 clip's frames from the same `processing.maxPixels`
    /// (`Qwen4ExpProcessor.videoCaps`), so a request with a video keeps today's
    /// sizes: the cap never reaches its clips.
    @Test("a request with a video part takes no cap")
    func perImageTokenCapSkipsVideoRequests() throws {
        let withVideo = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(#"""
            {"model":"qwen4-35b-a3b","messages":[{"role":"user","content":[
              {"type":"image_url","image_url":{"url":"https://example.com/a.png"}},
              {"type":"video_url","video_url":{"url":"https://example.com/a.mp4"}}]}]}
            """#.utf8))
        #expect(MediaIngest.hasVideo(withVideo))
        #expect(MediaIngest.qwen4ImageCap(for: withVideo, modelType: "qwen4_moe", maxTokens: 2_048) == nil)
        #expect(Qwen4ImageReservation.pixelTarget(withVideo, modelType: "qwen4_moe", maxTokens: 2_048) == nil)
        let imagesOnly = try Self.request(images: [Self.png(width: 64, height: 64)])
        #expect(MediaIngest.qwen4ImageCap(for: imagesOnly, modelType: "qwen4_moe", maxTokens: 2_048) == 2_048)
        #expect(MediaIngest.qwen4ImageCap(for: imagesOnly, modelType: "qwen4_moe_text", maxTokens: 2_048) == 2_048)
        #expect(MediaIngest.qwen4ImageCap(for: imagesOnly, modelType: "qwen4_exp", maxTokens: 2_048) == nil)
        #expect(MediaIngest.qwen4ImageCap(for: imagesOnly, modelType: "qwen4_moe", maxTokens: nil) == nil)
    }

    /// RED without the change: the built input carried no `maxPixels` for a
    /// Qwen4 request, so the processor kept each image at the checkpoint's size.
    @Test("the input build applies the cap to Qwen4 requests only")
    func perImageTokenCapInputBuild() async throws {
        let request = try Self.request(images: [Self.png(width: 3000, height: 2000)])
        let capped = try await MediaIngest.buildUserInput(from: request, modelType: "qwen4_moe", qwen4ImageMaxTokens: 2_048)
        #expect(capped.processing.maxPixels == 2_097_152)
        let text = try await MediaIngest.buildUserInput(from: request, modelType: "qwen4_moe_text", qwen4ImageMaxTokens: 2_048)
        #expect(text.processing.maxPixels == 2_097_152)
        let off = try await MediaIngest.buildUserInput(from: request, modelType: "qwen4_moe", qwen4ImageMaxTokens: nil)
        #expect(off.processing.maxPixels == nil, "off: unchanged")
        for other in [nil, "gemma4", "qwen3_5_moe", "qwen4_exp"] as [String?] {
            let input = try await MediaIngest.buildUserInput(from: request, modelType: other, qwen4ImageMaxTokens: 2_048)
            #expect(input.processing.maxPixels == nil, "\(other ?? "nil")")
        }
    }
}
