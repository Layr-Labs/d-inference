// Copyright © 2026 Eigen Labs.
//
// `DARKBLOOM_QWEN4_IMAGE_PIPELINE` through the serving entry point,
// `EngineV2VisionPrefill.prepare`, over a tiny Qwen4 wrapper and the real
// processor: the engine must get the same bytes as without it.

import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import MLX
@testable import MLXLMCommon
import MLXLMServer
import MLXVLM
import Testing

@testable import ProviderCore

/// One `[53, 56, 54]` block per image; `53` and `54` delimit an image, `56`
/// stands for its soft tokens.
private struct ImageBlockTokenizer: MLXLMCommon.Tokenizer {
    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        [53] + Array(repeating: 56, count: text.components(separatedBy: "<|image_pad|>").count - 1)
            + [54]
    }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "" }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        let images = messages.flatMap { ($0["content"] as? [[String: any Sendable]]) ?? [] }
            .filter { $0["type"] as? String == "image" }.count
        return [5] + (0 ..< images).flatMap { _ in [53, 56, 54] } + [6]
    }
}

private struct PipelineFixture: @unchecked Sendable {
    let wrapper: MLXVLM.Qwen4Exp
    let processor: Qwen4ExpProcessor
    let container: ModelContainer

    init() throws {
        wrapper = try mediaPrepStreamQwen4Wrapper()
        eval(wrapper)
        let settings = #"""
            {"size":{"shortest_edge":4096,"longest_edge":65536},"patch_size":16,
             "temporal_patch_size":1,"merge_size":1,"image_mean":[0.5,0.5,0.5],
             "image_std":[0.5,0.5,0.5],"processor_class":"Qwen3VLProcessor",
             "image_processor_type":"Qwen2VLImageProcessorFast"}
            """#
        processor = Qwen4ExpProcessor(
            try JSONDecoder().decode(Qwen4ExpProcessorConfiguration.self, from: Data(settings.utf8)),
            tokenizer: ImageBlockTokenizer())
        container = ModelContainer(
            context: ModelContext(
                configuration: ModelConfiguration(id: "tiny/qwen4-image-pipeline"),
                model: wrapper, processor: processor, tokenizer: ImageBlockTokenizer()))
    }

    static func jpeg(_ index: Int) throws -> Data {
        let (width, height) = [(640, 480), (300, 500), (256, 256)][index % 3]
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for step in 0 ..< 40 {
            let value = step * 31 + index * 17
            context.setFillColor(
                red: CGFloat(value % 11) / 10, green: CGFloat(value % 7) / 6,
                blue: CGFloat(value % 5) / 4, alpha: 1)
            context.fill(
                CGRect(x: value * 53 % width, y: value * 37 % height, width: 60, height: 50))
        }
        let data = NSMutableData()
        let file = try #require(
            CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(file, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(file))
        return data as Data
    }

    static func request(images: Int) throws -> OpenAIChatCompletionRequest {
        try request(
            urls: try (0 ..< images).map {
                "data:image/jpeg;base64," + (try jpeg($0)).base64EncodedString()
            })
    }

    static func request(urls: [String]) throws -> OpenAIChatCompletionRequest {
        try request(messages: [urls])
    }

    /// One user message with these images for each element.
    static func request(messages: [[String]]) throws -> OpenAIChatCompletionRequest {
        let messages: [[String: Any]] = messages.map { urls in
            let parts: [[String: Any]] = urls.map {
                ["type": "image_url", "image_url": ["url": $0]]
            }
            return ["role": "user", "content": parts + [["type": "text", "text": "describe"]]]
        }
        let object: [String: Any] = [
            "model": "tiny/qwen4-image-pipeline", "max_tokens": 4,
            "messages": messages,
        ]
        return try ProviderLoop.decodeOpenAIRequest(
            try JSONSerialization.data(withJSONObject: object), modelType: "qwen3_5_moe")
    }

    func prepare(images: Int, pipeline: Bool) async throws -> EngineV2VisionPrefill.PreparedSubmission {
        let request = try Self.request(images: images)
        return try await QwenImagePipeline.$override.withValue(pipeline) {
            try await EngineV2VisionPrefill.prepare(container: container, request: request)
        }
    }

    func pieces(_ images: Int) throws -> QwenImagePieces {
        let input = UserInput(
            prompt: "x",
            images: try (0 ..< images).map { .ciImage(try #require(CIImage(data: try Self.jpeg($0)))) })
        return try #require(try processor.prepareInPieces(input: input))
    }

    func features(
        _ images: [QwenPendingImage], limits: VisionTowerBudget.Limits = VisionTowerBudget.liveLimits
    ) throws -> [MLXArray] {
        try MLX.withError { (box: MLX.ErrorBox) in
            try EngineV2VisionPrefill.qwenPipelinedVisionFeatures(
                wrapper: wrapper, images: images, towerLimits: limits, mlxErrors: box)
        }
    }
}

private func bytes(_ submission: EngineV2VisionPrefill.PreparedSubmission) -> [Data] {
    submission.mlxArrays.map { $0.asData(access: .copy).data }
}

@Suite("Qwen4 image pipeline", .serialized)
struct Qwen4ImagePipelineTests {
    init() { _ = LiveInferenceFixtures.ensureMetallibColocated() }

    @Test("the engine gets the same prompt, features and positions, byte for byte", arguments: [1, 2, 7])
    func sameSubmission(images: Int) async throws {
        let fixture = try PipelineFixture()
        // Core Image draws another way until its GPU code is compiled, so wait
        // until today's path repeats itself.
        var today = try await fixture.prepare(images: images, pipeline: false)
        var same = 0
        for _ in 0 ..< 200 where same < 3 {
            let next = try await fixture.prepare(images: images, pipeline: false)
            same = bytes(next) == bytes(today) ? same + 1 : 0
            today = next
            if same == 0 { try await Task.sleep(for: .milliseconds(50)) }
        }
        try #require(same == 3, "Core Image never settled")

        let before = QwenImagePipeline.counts
        let served = CBv2WayCounts.bySize(.imagePipeline)[images] ?? 0
        for _ in 0 ..< 3 {
            let made = try await fixture.prepare(images: images, pipeline: true)
            #expect(made.promptTokens == today.promptTokens && made.spans == today.spans)
            #expect(made.embeddings.map(\.shape) == today.embeddings.map(\.shape))
            #expect(made.embeddings.map(\.dtype) == today.embeddings.map(\.dtype))
            #expect(bytes(made) == bytes(today))
            #expect(made.positionState?.decodeDeltas == today.positionState?.decodeDeltas)
        }
        let after = QwenImagePipeline.counts
        #expect(after.requests - before.requests == 3, "the pipeline was not taken")
        #expect(after.rendered - before.rendered == 3 * images)
        #expect(after.opened - before.opened == (images > 1 ? 3 * images : 0))
        #expect(CBv2WayCounts.bySize(.imagePipeline)[images] == served + 3)
        #expect(today.spans.count == images)
    }

    @Test("only small images are queued behind one another")
    func queuesSmallImagesOnly() {
        let (small, large) = (THW(1, 30, 40), THW(1, 48, 64))
        #expect(EngineV2VisionPrefill.submitsBehind(small, small))
        #expect(EngineV2VisionPrefill.submitsBehind(THW(1, 40, 40), small))
        #expect(!EngineV2VisionPrefill.submitsBehind(THW(1, 40, 42), small))
        #expect(!EngineV2VisionPrefill.submitsBehind(small, large))
        #expect(!EngineV2VisionPrefill.submitsBehind(large, small))
        #expect(!EngineV2VisionPrefill.submitsBehind(large, large))
    }

    @Test("an image over the tower's budget is refused as without the pipeline, and the next request works")
    func refusal() async throws {
        let fixture = try PipelineFixture()
        let small = VisionTowerBudget.Limits(
            maxBufferBytes: 1 << 40, attentionElementBytes: 2, headFactor: 1, operatorMaxPatches: 8)
        #expect(throws: EngineV2VisionPrefillError.self) {
            try fixture.features(try fixture.pieces(3).images, limits: small)
        }
        #expect(try fixture.features(try fixture.pieces(3).images).count == 3)
        #expect(try await fixture.prepare(images: 2, pipeline: true).spans.count == 2)
    }

    @Test("images that can't be read get the same error as without the pipeline", arguments: [0, 1, 4])
    func sameErrors(broken: Int) async throws {
        let fixture = try PipelineFixture()
        let good = "data:image/jpeg;base64," + (try PipelineFixture.jpeg(0)).base64EncodedString()
        for bad in [
            "data:image/jpeg;base64,%%%", "data:image/jpeg;base64,QUJD", "https://example.com/a.jpg",
            "data:image/jpeg;base64", String(good.prefix(400)),
        ] {
            let request = try PipelineFixture.request(
                urls: (0 ..< 5).map { $0 == broken ? bad : good })
            var errors: [String] = []
            for pipeline in [false, true] {
                do {
                    let made = try await QwenImagePipeline.$override.withValue(pipeline) {
                        try await EngineV2VisionPrefill.prepare(
                            container: fixture.container, request: request)
                    }
                    errors.append("prepared \(made.spans.count)")
                } catch { errors.append(String(reflecting: error)) }
            }
            #expect(errors[0] == errors[1], "\(bad.prefix(40))")
        }
    }

    @Test("the limits count over all messages of a request, before anything is decoded beside others")
    func limitsAcrossMessages() async throws {
        // 640 x 480, 300 x 500 and 256 x 256, twice: 1,045,472 pixels in six images.
        let urls = try (0 ..< 3).map {
            "data:image/jpeg;base64," + (try PipelineFixture.jpeg($0)).base64EncodedString()
        }
        let request = try PipelineFixture.request(messages: [urls, urls])
        let whole = 2 * (640 * 480 + 300 * 500 + 256 * 256)
        for (pixels, images, opened) in [
            (whole, 6, 6), (whole - 1, 6, 3), (whole, 5, 3), (whole / 2, 3, 3), (whole / 2 - 1, 6, 0),
            (whole, 2, 0),
        ] {
            var results: [String] = []
            for sideBySide in [false, true] {
                let before = QwenImagePipeline.counts.opened
                do {
                    let input = try await MediaIngest.buildUserInput(
                        from: request, maxRequestImagePixels: pixels, maxImagesPerRequest: images,
                        imagesSideBySide: sideBySide)
                    results.append("\(input.images.count) images")
                } catch { results.append(String(reflecting: error)) }
                #expect(
                    QwenImagePipeline.counts.opened - before == (sideBySide ? opened : 0),
                    "\(pixels) pixels, \(images) images")
            }
            #expect(results[0] == results[1])
            #expect((results[0] == "6 images") == (pixels == whole && images == 6))
        }
    }

    @Test("a cancelled request stops, and the next one works")
    func cancellation() async throws {
        let fixture = try PipelineFixture()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try fixture.features(try fixture.pieces(7).images)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await fixture.prepare(images: 7, pipeline: true).spans.count == 7)
    }

    @Test("DARKBLOOM_QWEN4_IMAGE_PIPELINE is on by the M5 Ultra's Qwen4 profile only and reaches the provider job")
    func environmentSwitch() {
        let key = QwenImagePipeline.environmentKey
        #expect(key == LaunchAgentForwardingRegistry.qwen4ImagePipelineKey)
        #expect(!QwenImagePipeline.enabled)
        for key in [key, LaunchAgentForwardingRegistry.qwenVisionLayoutKey] {
            let setting = SDKFeatureDefaults.shippingSettings[key]
            #expect(setting?.value == "1" && setting?.rollback == "0", "\(key)")
            #expect(SDKFeatureDefaults.m5MaxSettings[key] == nil && SDKFeatureDefaults.fasterIn0113.contains(key))
        }
        // The profile's own value is never written into the job, its way back is.
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"]) == [key: "0"])
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"]).isEmpty)
    }
}
