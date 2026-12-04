// Copyright © 2026 Eigen Labs.
//
// GLM-5.3-Flash media routing and reservation: a scripted in-process engine,
// a real `ModelContainer` over stub model/processor/tokenizer and an injected
// preparer. No model weights. The native builder itself is exercised by
// `GLM5NextManagedLoadTests` on synthetic GLM weights.

@preconcurrency import AVFoundation
import CryptoKit
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXLMServer
import MLXNN
import MLXVLM
import Testing

@testable import ProviderCore

private let pngDataURI =
    "data:image/png;base64,"
    + "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAAAXNSR0IArs4c6QAAAERl"
    + "WElmTU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAA6ABAAMAAAABAAEAAKACAAQAAAAB"
    + "AAAAAaADAAQAAAABAAAAAQAAAAD5Ip3+AAAADElEQVQIHWP4z8AAAAMBAQBb2/lEAAAA"
    + "AElFTkSuQmCC"

// A real, round-trip-verified 64x64 H.264 mp4 (3 solid-gray frames) — same
// fixture as MediaIngestTests.
private let tinyMP4DataURI =
    "data:video/mp4;base64,"
    + "AAAAHGZ0eXBtcDQyAAAAAWlzb21tcDQxbXA0MgAAAAFtZGF0AAAAAAAAAK4AAAA7BgUyR1ZK3FxMQz+U78URPNFDqAEAAAMAAQMAAAMAAQIAAeYACwAAAwAA"
    + "AwAAAwAUDAOJJAEN/////4AAAAAxJbggH4AuSqwRNmYXSACJwyG5akafRwrPDoFqVCtjHBP+QvRWhyAAGk1PzfAEsEedgAAAABEh4QhfAoAvQrFXFN4ACQ7CtgA"
    + "AABEBqIGK/1jQw/VufW+ACvdnuAAAAvFtb292AAAAbG12aGQAAAAA5lOws+ZTsLMAAAJYAAACWAABAAABAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAA"
    + "AAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAACfXRyYWsAAABcdGtoZAAAAAHmU7Cz5lOwswAAAAEAAAAAAAACWAAAAAAAAAAA"
    + "AAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAQAAAAEAAAAAAACRlZHRzAAAAHGVsc3QAAAAAAAAAAQAAAlgAAADIAAEAAAAAAfV"
    + "tZGlhAAAAIG1kaGQAAAAA5lOws+ZTsLMAAAJYAAACWFXEAAAAAAAxaGRscgAAAAAAAAAAdmlkZQAAAAAAAAAAAAAAAENvcmUgTWVkaWEgVmlkZW8AAAABnG1pbm"
    + "YAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAVxzdGJsAAAAoXN0c2QAAAAAAAAAAQAAAJFhdmMxAAAAAA"
    + "AAAAEAAAAAAAAAAAAAAAAAAAAAAEAAQABIAAAASAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAGP//AAAAJ2F2Y0MBZAAL/+EADCdkAA"
    + "usVlDDeBBhFAEABCjuPLD9+PgAAAAACmZpZWwBAAAAAApjaHJtAAAAAAAYc3R0cwAAAAAAAAABAAAAAwAAAMgAAAAoY3R0cwAAAAAAAAADAAAAAQAAAMgAAAABAA"
    + "ABkAAAAAEAAAAAAAAAFHN0c3MAAAAAAAAAAQAAAAEAAAAPc2R0cAAAAAAgEBgAAAAcc3RzYwAAAAAAAAABAAAAAQAAAAMAAAABAAAAIHN0c3oAAAAAAAAAAAAAAA"
    + "MAAAB0AAAAFQAAABUAAAAUc3RjbwAAAAAAAAABAAAALA=="

private final class GLMScriptedEngine: CBv2Engine, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [CBv2Request] = []
    var submitted: [CBv2Request] { lock.withLock { recorded } }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        lock.withLock { recorded.append(request) }
        let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
        continuation.yield(.delta(text: "red", tokens: [5], logprobs: nil))
        continuation.yield(
            .finished(
                reason: .stop,
                usage: CBv2Usage(promptTokens: request.promptTokens.count, completionTokens: 1)))
        continuation.finish()
        return stream
    }
    func cancel(_ id: CBv2RequestID) {}
    func capacity() -> CBv2CapacitySnapshot {
        CBv2CapacitySnapshot(
            activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0,
            kvBytesCapacity: 0, activeTokens: 0)
    }
    func shutdown() async {}
}

/// Replays fixed chunks, one engine token each.
private final class GLMReasoningScriptedEngine: CBv2Engine, @unchecked Sendable {
    let chunks: [String]
    init(chunks: [String]) { self.chunks = chunks }
    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        AsyncStream { continuation in
            for chunk in chunks { continuation.yield(.delta(text: chunk, tokens: [5], logprobs: nil)) }
            continuation.yield(.finished(reason: .stop,
                usage: CBv2Usage(promptTokens: request.promptTokens.count, completionTokens: chunks.count)))
            continuation.finish()
        }
    }
    func cancel(_ id: CBv2RequestID) {}
    func capacity() -> CBv2CapacitySnapshot {
        CBv2CapacitySnapshot(activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0, kvBytesCapacity: 0,
            activeTokens: 0)
    }
    func shutdown() async {}
}

/// Decodes GLM's assistant and think markers, so the prompt-tail probe sees
/// the media prompt's open `<think>`.
private struct GLMThinkMarkerTokenizer: MLXLMCommon.Tokenizer {
    private static let markers = ["<|assistant|>": 154828, "<think>": 154841, "</think>": 154842]
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { Array(repeating: 0, count: text.count) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        tokenIds.map { id in Self.markers.first { $0.value == id }?.key ?? "t" }.joined()
    }
    func convertTokenToId(_ token: String) -> Int? { Self.markers[token] ?? (token == "</s>" ? 2 : nil) }
    func convertIdToToken(_ id: Int) -> String? { Self.markers.first { $0.value == id }?.key }
    var bosToken: String? { nil }
    var eosToken: String? { "</s>" }
    var unknownToken: String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { [1, 154828, 154841] }
}

private struct GLMStubTokenizer: MLXLMCommon.Tokenizer {
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { Array(repeating: 0, count: text.count) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { tokenIds.map { "t\($0)" }.joined() }
    func convertTokenToId(_ token: String) -> Int? { ["</s>": 2][token] }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }
    var eosToken: String? { "</s>" }
    var unknownToken: String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { [1, 2, 3] }
}

private final class GLMStubModel: Module, LanguageModel {
    func prepare(_ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters) throws
        -> PrepareResult {
        .tokens(input.text)
    }
    func newCache(parameters: GenerateParameters?) -> [KVCache] { [] }
}

private struct GLMStubProcessor: UserInputProcessor {
    struct Unused: Error {}
    func prepare(input: UserInput) async throws -> LMInput { throw Unused() }
}

/// Media-token identities the GLM processor requires; renders symbolic media
/// parts as the shipped template does and text as one token per scalar.
private struct GLMMediaMarkerTokenizer: MLXLMCommon.Tokenizer {
    private static let specials = [
        "<|image|>": 154854, "<|video|>": 154855,
        "<|begin_of_image|>": 154830, "<|end_of_image|>": 154831,
        "<|begin_of_video|>": 154832, "<|end_of_video|>": 154833,
    ]
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func convertTokenToId(_ token: String) -> Int? { Self.specials[token] }
    func convertIdToToken(_ id: Int) -> String? { Self.specials.first { $0.value == id }?.key }
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { text.unicodeScalars.map { Int($0.value) } }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "" }
    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        messages.flatMap { message -> [Int] in
            guard let parts = message["content"] as? [[String: String]] else {
                return encode(text: message["content"] as? String ?? "", addSpecialTokens: false)
            }
            return parts.flatMap { part -> [Int] in
                switch part["type"] {
                case "image": [154830, 154854, 154831]
                case "video": [154832, 154855, 154833]
                default: encode(text: part["text"] ?? "", addSpecialTokens: false)
                }
            }
        }
    }
}

/// OpenRouter's provider-readiness clips, kept as SDK test resources.
private func openRouterVideo(_ name: String, sha256: String) throws -> Data {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<6 { root.deleteLastPathComponent() }
    let data = try Data(contentsOf: root.appendingPathComponent(
        "libs/mlx-swift-lm/Tests/MLXLMTests/Resources/MiMoOpenRouter/\(name)"))
    #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == sha256)
    return data
}

private final class RequestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [OpenAIChatCompletionRequest] = []
    var requests: [OpenAIChatCompletionRequest] { lock.withLock { values } }
    func record(_ request: OpenAIChatCompletionRequest) { lock.withLock { values.append(request) } }
}

/// Each prepared video's grid rows followed by its placement span lengths.
private final class PreparedCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[Int]] = []
    var values: [[Int]] { lock.withLock { recorded } }
    func record(_ values: [[Int]]) { lock.withLock { recorded = values } }
}

private func stubContainer() -> ModelContainer {
    ModelContainer(
        context: ModelContext(
            configuration: ModelConfiguration(id: "test/glm-stub"), model: GLMStubModel(),
            processor: GLMStubProcessor(), tokenizer: GLMStubTokenizer()))
}

private func router(
    bridge: EngineV2Bridge?, plumbing: EngineV2VisionPlumbing
) -> MultiModelBatchSchedulerEngine {
    MultiModelBatchSchedulerEngine(
        registryProvider: { @Sendable in
            [
                "test/glm-stub": .init(
                    tokenizer: TokenizerHandle(GLMStubTokenizer()), modelType: "glm5_next",
                    container: stubContainer(), isVLM: true, engineV2Bridge: bridge)
            ]
        },
        defaultMaxTokens: 64, engineV2Vision: plumbing)
}

private func imageRequest(_ parts: [OpenAIContentPart]? = nil) -> OpenAIChatCompletionRequest {
    OpenAIChatCompletionRequest(
        model: "test/glm-stub",
        messages: [
            .init(role: .system, content: .text("Answer briefly.")),
            .init(role: .user, content: .parts(parts ?? [.text("Which color?"), .imageURL(pngDataURI)])),
        ],
        temperature: 0, maxTokens: 8)
}

private func preparedSubmission() -> EngineV2VisionPrefill.PreparedSubmission {
    .init(
        promptTokens: [1, 154854, 154854, 2], spans: [.init(tokenOffset: 1, length: 2)],
        embeddings: [MLXArray.zeros([1, 2, 4])], spanKinds: [.image], attention: .causal,
        positionState: nil, mediaKind: .image)
}

/// The scheduler's telemetry, for the reader-failure reports. Disarms `fault`
/// when a reader pass fails and a second pass follows, so that pass reads every byte.
private final class TelemetryCapture: @unchecked Sendable {
    private let lock = NSLock()
    private let fault: VideoDataRequestFault?
    private var recorded: [TelemetryEvent] = []

    init(disarming fault: VideoDataRequestFault? = nil) { self.fault = fault }

    func record(_ event: TelemetryEvent) {
        lock.withLock { recorded.append(event) }
        if event.fields?["operation"]?.value as? String == "video_reader_failed",
           event.fields?["retrying"]?.value as? Bool == true {
            fault?.disarm()
        }
    }

    private func events(_ operation: String) -> [[String: AnyCodableValue]] {
        lock.withLock { recorded }.compactMap(\.fields).filter {
            $0["operation"]?.value as? String == operation
        }
    }

    /// Each failed reader pass: whether a second pass followed, and the reader's codes.
    var readerFailures: [(retrying: Bool, error: String)] {
        events("video_reader_failed").map {
            ($0["retrying"]?.value as? Bool ?? false, $0["reader_error"]?.value as? String ?? "")
        }
    }

    var refusalErrors: [String] {
        events("engine_v2_vision_refusal").map { $0["error"]?.value as? String ?? "" }
    }
}

/// Grid rows and placement span lengths of the MP4 readiness clip, and of
/// any movie with its geometry and timing.
private let readinessMP4Prepared = [[5, 52, 92], Array(repeating: 52 * 92 / 4, count: 5)]

/// The MP4 readiness clip, whose H.264 frames the isolated decoder serves.
private func readinessMP4() throws -> Data {
    try openRouterVideo(
        "input-video-url.mp4", sha256: "dc11648bd3546cd0a37ecc1077ccc426d42c409fe4822ece0354eb250804431e")
}

/// A Motion JPEG movie written here with the readiness clip's geometry and
/// timing (1280 × 720, 121 frames at 24 fps). The isolated decoder does not
/// take JPEG, so AVFoundation's reader decodes it, and its failed passes are
/// the ones these tests inject. The writer keeps `moov` after `mdat`.
private func readerDecodedMovie() async throws -> Data {
    let (width, height) = (1_280, 720)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("glm-reader-\(UUID().uuidString).mov")
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.jpeg, AVVideoWidthKey: width, AVVideoHeightKey: height,
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
    ])
    writer.add(input)
    #expect(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    for index in 0 ..< 121 {
        while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, try #require(adaptor.pixelBufferPool), &buffer)
        let pixels = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        let base = try #require(CVPixelBufferGetBaseAddress(pixels))
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        for row in 0 ..< height { memset(base + row * stride, Int32((row + 2 * index) % 256), width * 4) }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(index), timescale: 24)))
    }
    input.markAsFinished()
    await writer.finishWriting()
    #expect(writer.status == .completed)
    let data = try Data(contentsOf: url)
    let order = QuickTimeBoxes.children(of: data[...]).map(\.type)
    #expect((order.firstIndex(of: "mdat") ?? .max) < (order.firstIndex(of: "moov") ?? -1), "\(order)")
    return data
}

/// `movie` through the scheduler with GLM's request normalization and
/// processor, its in-memory asset created under `fault`.
private func scheduledVideo(_ movie: Data, under fault: VideoDataRequestFault, telemetry: TelemetryCapture)
    async throws -> (submitted: Int, prepared: [[Int]], failure: InferenceFailure?)
{
    let engine = GLMScriptedEngine()
    let bridge = EngineV2Bridge(
        engine: engine, modelId: "test/glm-stub", tokenizer: TokenizerHandle(GLMStubTokenizer()),
        eosTokenIds: [2], kvBytesPerToken: 0)
    let prepared = PreparedCapture()
    let plumbing = EngineV2VisionPlumbing(
        prepare: { _, request, controls in
            let input = try await EngineV2VisionPrefill.glm5NextUserInput(request: request, controls: controls)
            let processor = try GLM5NextProcessor(configuration: .init(), tokenizer: GLMMediaMarkerTokenizer())
            do {
                let output = try await processor.prepareDetailed(input: input)
                prepared.record(
                    (output.input.video?.frames ?? []).map { [$0.t, $0.h, $0.w] }
                        + [output.placements.map(\.tokenRange.count)])
            } catch let error as GLM5NextVisionError {
                throw EngineV2VisionPrefill.glm5NextInputError(error)
            }
            return preparedSubmission()
        }, emitTelemetry: { telemetry.record($0) })
    let request = imageRequest([
        .text("What's in this video?"), .videoURL("data:video/quicktime;base64," + movie.base64EncodedString()),
    ])
    let failure = await VideoDataRequestFault.$current.withValue(fault) { () async -> InferenceFailure? in
        do {
            for try await _ in try await router(bridge: bridge, plumbing: plumbing)
                .streamChatCompletion(request: request) {}
            return nil
        } catch {
            return ProviderLoop.sanitizedInferenceFailure(from: error, phase: .streamStart)
        }
    }
    return (engine.submitted.count, prepared.values, failure)
}

/// The movie keeps `moov` after `mdat`, so its middle byte is sample data
/// that only a full reader pass requests. AVFoundation requests a failed range
/// again, so a reader pass fails only while the fault stays armed.
private func midMovieFault(_ movie: Data, error: any Error & Sendable) -> VideoDataRequestFault {
    VideoDataRequestFault(offset: movie.count / 2, error: error)
}

@Suite("GLM5Next media routing")
struct GLM5NextMediaRoutingTests {
    @Test func imageReachesTheEngineAsCausalPositionFreeSpansFromTheOriginalRequest() async throws {
        let engine = GLMScriptedEngine()
        let bridge = EngineV2Bridge(
            engine: engine, modelId: "test/glm-stub", tokenizer: TokenizerHandle(GLMStubTokenizer()),
            eosTokenIds: [2], kvBytesPerToken: 0)
        #expect(await bridge.servesGLM5NextMedia)
        let capture = RequestCapture()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, request, _ in
                capture.record(request)
                return preparedSubmission()
            }, emitTelemetry: { _ in })
        let original = imageRequest()
        var content = ""
        for try await event in try await router(bridge: bridge, plumbing: plumbing)
            .streamChatCompletion(request: original)
        {
            if case .content(let text) = event { content += text }
        }
        #expect(content == "red")
        // GLM normalizes the caller's request itself, exactly as its text path
        // does; the generic VLM template fixes never pre-normalize it.
        #expect(capture.requests.map(\.messages) == [original.messages])
        let submitted = try #require(engine.submitted.first)
        #expect(submitted.promptTokens == [1, 154854, 154854, 2])
        #expect(submitted.multimodal?.attention == .causal)
        #expect(submitted.multimodal?.positionState == nil && submitted.positionState == nil)
        #expect(submitted.multimodal?.spans == [.init(tokenOffset: 1, length: 2)])
    }

    @Test func slotWithoutAMediaCapableEngineRefusesBeforePreparation() async throws {
        let capture = RequestCapture()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, request, _ in
                capture.record(request)
                return preparedSubmission()
            }, emitTelemetry: { _ in })
        await #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try await router(bridge: nil, plumbing: plumbing)
                .streamChatCompletion(request: imageRequest())
        }
        #expect(capture.requests.isEmpty)
    }

    /// Only the GLM text path withholds and validates a forced call, so media
    /// with one is refused before any media work.
    @Test(arguments: ["required", "named"])
    func forcedToolChoiceWithMediaIsRefusedBeforePreparation(mode: String) async throws {
        let engine = GLMScriptedEngine()
        let bridge = EngineV2Bridge(
            engine: engine, modelId: "test/glm-stub", tokenizer: TokenizerHandle(GLMStubTokenizer()),
            eosTokenIds: [2], kvBytesPerToken: 0)
        let capture = RequestCapture()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, request, _ in
                capture.record(request)
                return preparedSubmission()
            }, emitTelemetry: { _ in })
        var request = imageRequest()
        request.tools = [OpenAITool(function: .init(name: "ping", parameters: .object([
            "type": .string("object"), "properties": .object([:]),
        ])))]
        request.toolChoice = mode == "required" ? .mode(.required) : .function(name: "ping")
        await #expect(throws: MultiModelBatchSchedulerEngineError.invalidToolPayload(
            "GLM5: required/named tool_choice is not supported with image or video input",
            refusal: .unsupportedForcedToolChoice)) {
            _ = try await router(bridge: bridge, plumbing: plumbing).streamChatCompletion(request: request)
        }
        #expect(capture.requests.isEmpty && engine.submitted.isEmpty)
    }

    private static let colorSchema = OpenAIResponseFormat.jsonSchema(.init(name: "color", schema: .object([
        "type": .string("object"),
        "properties": .object(["color": .object(["type": .string("string")])]),
        "required": .array([.string("color")]),
    ])))

    /// One Mac's media JSON request through the scheduler: the image prompt
    /// ends in an open `<think>`, and the engine replays `chunks`.
    private func serveMediaJSON(_ format: OpenAIResponseFormat, chunks: [String])
        async -> (content: String, reasoning: String, prepared: Int, usage: EngineV2RequestUsageSignal, error: Error?)
    {
        let tokenizer = TokenizerHandle(GLMThinkMarkerTokenizer())
        let bridge = EngineV2Bridge(engine: GLMReasoningScriptedEngine(chunks: chunks), modelId: "test/glm-stub",
            tokenizer: tokenizer, eosTokenIds: [2], kvBytesPerToken: 0)
        let capture = RequestCapture()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, request, _ in
                capture.record(request)
                return .init(promptTokens: [1, 154854, 154854, 154828, 154841], spans: [.init(tokenOffset: 1, length: 2)],
                    embeddings: [MLXArray.zeros([1, 2, 4])], spanKinds: [.image], attention: .causal,
                    positionState: nil, mediaKind: .image)
            }, emitTelemetry: { _ in })
        let usage = EngineV2RequestUsageSignal()
        let scheduler = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                ["test/glm-stub": .init(tokenizer: tokenizer, modelType: "glm5_next",
                    container: stubContainer(), isVLM: true, engineV2Bridge: bridge)]
            },
            defaultMaxTokens: 64, engineV2Vision: plumbing, engineV2Usage: usage)
        var request = imageRequest()
        request.responseFormat = format
        var content = "", reasoning = ""
        do {
            for try await event in try await scheduler.streamChatCompletion(request: request) {
                switch event {
                case .content(let text): content += text
                case .parsed(let parsed):
                    content += parsed.content
                    reasoning += parsed.reasoningContent ?? ""
                default: break
                }
            }
            return (content, reasoning, capture.requests.count, usage, nil)
        } catch {
            return (content, reasoning, capture.requests.count, usage, error)
        }
    }

    /// One Mac's media path withholds and validates a JSON answer as its text
    /// path does: reasoning streams on its typed channel, and the answer leaves
    /// once, after generation ends, without the reasoning or markers.
    @Test(arguments: ["json_object", "json_schema"])
    func jsonResponseFormatWithMediaIsWithheldUntilValid(format: String) async throws {
        let served = await serveMediaJSON(format == "json_object" ? .jsonObject() : Self.colorSchema,
            chunks: ["Look ", "</think>", #"{"color":"#, #""red"}"#])
        #expect(served.error == nil, "\(String(describing: served.error))")
        #expect(served.content == #"{"color":"red"}"#)
        #expect(served.reasoning == "Look ")
        #expect(served.prepared == 1)
        // The withheld answer ends the pre-content interval as on the text path.
        #expect(served.usage.firstWithheldOutputAt != nil)
    }

    /// An answer that is not the JSON asked for is a typed 422 with no content.
    @Test(arguments: [
        ("json_object", "GLM content is not a JSON object"),
        ("json_schema", "GLM content does not satisfy the json_schema"),
    ])
    func invalidJSONAnswerWithMediaIsATyped422WithNoContent(format: String, message: String) async throws {
        let served = await serveMediaJSON(format == "json_object" ? .jsonObject() : Self.colorSchema,
            chunks: ["Look ", "</think>", "red"])
        #expect(served.content.isEmpty)
        let error = try #require(served.error as? MLXOpenAIServiceError)
        guard case .invalidResponseFormatOutput(let actual) = error else {
            Issue.record("unexpected \(error)"); return
        }
        #expect(actual == message)
        #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 422)
    }

    /// Hidden reasoning is honored on the media path too: the reasoning after
    /// the prompt's open `<think>` is withheld from every event and recorded
    /// as generated reasoning for billing.
    @Test func hiddenReasoningWithMediaIsWithheldButCounted() async throws {
        let engine = GLMReasoningScriptedEngine(chunks: ["Look ", "closely.", "</think>", "red"])
        let tokenizer = TokenizerHandle(GLMThinkMarkerTokenizer())
        let bridge = EngineV2Bridge(
            engine: engine, modelId: "test/glm-stub", tokenizer: tokenizer, eosTokenIds: [2], kvBytesPerToken: 0)
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in
                .init(promptTokens: [1, 154854, 154854, 154828, 154841], spans: [.init(tokenOffset: 1, length: 2)],
                    embeddings: [MLXArray.zeros([1, 2, 4])], spanKinds: [.image], attention: .causal,
                    positionState: nil, mediaKind: .image)
            }, emitTelemetry: { _ in })
        for (control, withheld) in [(#"{"reasoning":{"exclude":true}}"#, true), (#"{}"#, false)] {
            let usage = EngineV2RequestUsageSignal()
            let scheduler = MultiModelBatchSchedulerEngine(
                registryProvider: { @Sendable in
                    ["test/glm-stub": .init(tokenizer: tokenizer, modelType: "glm5_next",
                        container: stubContainer(), isVLM: true, engineV2Bridge: bridge)]
                },
                defaultMaxTokens: 64,
                templateControls: ProviderLoop.extractChatTemplateControls(from: Data(control.utf8)),
                engineV2Vision: plumbing, engineV2Usage: usage)
            var content = "", reasoning = ""
            for try await event in try await scheduler.streamChatCompletion(request: imageRequest()) {
                switch event {
                case .content(let text): content += text
                case .parsed(let parsed):
                    content += parsed.content
                    reasoning += parsed.reasoningContent ?? ""
                default: break
                }
            }
            if withheld {
                #expect(content == "red" && reasoning.isEmpty, "\(control): \(content)")
                #expect(usage.withheldReasoning == "Look closely.", "\(control)")
            } else {
                // Visible reasoning reaches the service's own think parser.
                #expect(content.contains("closely") && content.hasSuffix("red"), "\(control): \(content)")
                #expect(!usage.hasWithheldReasoning, "\(control)")
            }
        }
    }

    @Test func videoIsDecodedAndHandedToTheProcessorRatherThanRefused() async throws {
        // A decodable clip passes bounded ingest; only the stub's processor
        // identity stops it, after decode and before any tower work.
        let refusal = await #expect(throws: EngineV2VisionPrefillError.self) {
            _ = try await EngineV2VisionPrefill.prepareGLM5NextMedia(
                container: stubContainer(),
                request: imageRequest([.text("What moves?"), .videoURL(tinyMP4DataURI)]),
                templateControls: .init())
        }
        guard case .unsupportedVLM? = refusal else {
            Issue.record("video stopped before the processor: \(String(describing: refusal))")
            return
        }
        // A malformed clip keeps the deterministic ingest fault (HTTP 400).
        await #expect(throws: MediaIngest.MediaError.self) {
            _ = try await EngineV2VisionPrefill.prepareGLM5NextMedia(
                container: stubContainer(),
                request: imageRequest([.text("x"), .videoURL("data:video/mp4;base64,AAAA")]),
                templateControls: .init())
        }
    }

    /// OpenRouter's two readiness videos through the scheduler with GLM's actual
    /// request normalization, shared ingest and processor at the published
    /// budgets: `input-video-base64.mov` (QuickTime, variable frame rate), once
    /// refused as `invalid_media`, and `input-video-url.mp4` (MP4, constant
    /// 24 fps), whose video reader once failed in CI (Layr-Labs/d-inference#1847).
    @Test func openRouterReadinessVideosReachTheEngineInsteadOfInvalidMedia() async throws {
        let mov = try openRouterVideo(
            "input-video-base64.mov",
            sha256: "0a53a3aa1da409c54b57b6955139525f77c421893aaa172ebc1f86ba3a7323f4")
        let mp4 = try openRouterVideo(
            "input-video-url.mp4",
            sha256: "dc11648bd3546cd0a37ecc1077ccc426d42c409fe4822ece0354eb250804431e")
        // The URL test arrives as the coordinator's sniffed data:video/mp4 URI.
        for (label, data, grid) in [
            ("video/quicktime", mov, [11, 40, 108]),
            ("video/mp4", mp4, [5, 52, 92]),
        ] {
            let engine = GLMScriptedEngine()
            let bridge = EngineV2Bridge(
                engine: engine, modelId: "test/glm-stub", tokenizer: TokenizerHandle(GLMStubTokenizer()),
                eosTokenIds: [2], kvBytesPerToken: 0)
            let prepared = PreparedCapture()
            let plumbing = EngineV2VisionPlumbing(
                prepare: { _, request, controls in
                    let input = try await EngineV2VisionPrefill.glm5NextUserInput(
                        request: request, controls: controls)
                    let processor = try GLM5NextProcessor(
                        configuration: .init(), tokenizer: GLMMediaMarkerTokenizer())
                    do {
                        let output = try await processor.prepareDetailed(input: input)
                        prepared.record(
                            (output.input.video?.frames ?? []).map { [$0.t, $0.h, $0.w] }
                                + [output.placements.map(\.tokenRange.count)])
                    } catch let error as GLM5NextVisionError {
                        throw EngineV2VisionPrefill.glm5NextInputError(error)
                    }
                    return preparedSubmission()
                }, emitTelemetry: { _ in })
            let request = imageRequest([
                .text("What's in this video?"),
                .videoURL("data:\(label);base64," + data.base64EncodedString()),
            ])
            do {
                for try await _ in try await router(bridge: bridge, plumbing: plumbing)
                    .streamChatCompletion(request: request) {}
            } catch {
                let failure = ProviderLoop.sanitizedInferenceFailure(from: error, phase: .streamStart)
                Issue.record("\(label) refused as \(failure.code.rawValue): \(error)")
                continue
            }
            #expect(engine.submitted.count == 1, "\(label)")
            let spans = Array(repeating: grid[1] * grid[2] / 4, count: grid[0])
            #expect(prepared.values == [grid, spans], "\(label)")
        }
    }

    /// Data requests fail partway through a movie AVFoundation decodes until
    /// the first reader pass fails: a second pass decodes the same frames, and
    /// the provider reports the first pass with the reader's codes.
    @Test func aReaderPassThatFailsPartwayThroughTheMovieIsDecodedAgain() async throws {
        let movie = try await readerDecodedMovie()
        let clean = try await scheduledVideo(
            movie, under: VideoDataRequestFault(offset: 0, error: CancellationError(), armed: false),
            telemetry: TelemetryCapture())
        #expect(clean.failure == nil && clean.prepared == readinessMP4Prepared, "\(clean)")
        let fault = midMovieFault(movie, error: MemoryBackedVideoAssetError.invalidRange)
        let telemetry = TelemetryCapture(disarming: fault)
        let run = try await scheduledVideo(movie, under: fault, telemetry: telemetry)
        #expect(run.failure == nil, "\(String(describing: run.failure))")
        #expect(run.submitted == 1)
        #expect(run.prepared == clean.prepared)
        #expect(fault.injected >= 1)
        let failures = telemetry.readerFailures
        #expect(failures.map { $0.retrying } == [true])
        #expect(failures.allSatisfy { $0.error.hasPrefix("video reader status 3: ") && !$0.error.hasSuffix("no error") },
                "\(failures)")
    }

    /// A resource that ends partway (the loader refuses every range past it) is
    /// the media's fault on both passes: the deterministic `invalid_media` 400.
    @Test func aVideoTruncatedForBothPassesStaysInvalidMedia() async throws {
        let movie = try await readerDecodedMovie()
        let fault = midMovieFault(movie, error: MemoryBackedVideoAssetError.invalidRange)
        let telemetry = TelemetryCapture()
        let run = try await scheduledVideo(movie, under: fault, telemetry: telemetry)
        #expect(run.submitted == 0)
        #expect(run.failure?.code == .invalidMedia && run.failure?.statusCode == 400,
                "\(String(describing: run.failure))")
        #expect(telemetry.readerFailures.map { $0.retrying } == [true, false])
        #expect(telemetry.refusalErrors.isEmpty)
    }

    /// An unavailable decoder on both passes is the machine's fault: a
    /// retryable 503 with error reason `media_memory_unavailable`, which the
    /// coordinator sends to another provider without a capacity strike.
    @Test func aTransientDecoderFaultOnBothPassesIsARetryableRefusal() async throws {
        let decoderUnavailable = NSError(
            domain: AVFoundationErrorDomain, code: AVError.Code.decoderTemporarilyUnavailable.rawValue)
        let movie = try await readerDecodedMovie()
        let fault = midMovieFault(movie, error: decoderUnavailable)
        let telemetry = TelemetryCapture()
        let run = try await scheduledVideo(movie, under: fault, telemetry: telemetry)
        #expect(run.submitted == 0)
        #expect(run.failure?.code == .capacity && run.failure?.statusCode == 503
                    && run.failure?.errorReason == .mediaMemoryUnavailable,
                "\(String(describing: run.failure)); \(telemetry.readerFailures)")
        #expect(telemetry.readerFailures.map { $0.retrying } == [true, false])
        #expect(telemetry.refusalErrors.count == 1
                && telemetry.refusalErrors.allSatisfy { $0.contains("AVFoundationErrorDomain -11839") },
                "\(telemetry.refusalErrors)")
    }

    /// A read of the isolated decoder's proxy movie that fails partway through
    /// a frame, which AVFoundation would hand the model half filled, refuses
    /// the request as the media's fault before anything reaches the engine.
    @Test func aFailedReadOfTheProxyMovieIsInvalidMedia() async throws {
        let mp4 = try readinessMP4()
        let proxy = try #require(try await IsolatedVideoProxy.make(mp4))
        let frames = proxy.byteCount - proxy.frameBytes * proxy.frameCount
        let fault = VideoDataRequestFault(
            offset: frames + proxy.frameBytes * (proxy.frameCount / 2) + proxy.frameBytes / 2,
            error: MemoryBackedVideoAssetError.invalidRange)
        let telemetry = TelemetryCapture()
        let run = try await scheduledVideo(mp4, under: fault, telemetry: telemetry)
        #expect(fault.injected >= 1)
        #expect(run.submitted == 0)
        #expect(run.failure?.code == .invalidMedia && run.failure?.statusCode == 400,
                "\(String(describing: run.failure))")
    }

    @Test func processorRefusalsAreDeterministicClientFaults() {
        for error in [
            GLM5NextVisionError.invalidInput("media count does not match rendered prompt"),
            .budgetExceeded("prepared pixels"), .unsupported("nonlocal or invalid image URL"),
        ] {
            guard case .unsupportedMedia(let detail)? =
                EngineV2VisionPrefill.glm5NextInputError(error) as? EngineV2VisionPrefillError
            else {
                Issue.record("processor refusal \(error) is not a client fault")
                continue
            }
            #expect(detail.hasPrefix("GLM media input: "))
        }
        // Weight faults are provider faults and keep the retriable refusal.
        #expect(
            EngineV2VisionPrefill.glm5NextInputError(.weightsNotLoaded) as? GLM5NextVisionError
                == .weightsNotLoaded)
    }

    private func visionConfiguration() throws -> GLM5NextVisionConfiguration {
        try JSONDecoder().decode(
            GLM5NextVisionConfiguration.self,
            from: Data(
                #"""
                {"model_type":"glm5_next_vision","depth":24,"hidden_size":1024,"intermediate_size":4096,
                 "num_heads":16,"out_hidden_size":4096,"patch_size":14,"projection_intermediate_size":10240,
                 "spatial_merge_size":2,"temporal_patch_size":2,"in_channels":3,"attention_bias":true,
                 "attention_dropout":0.0,"rms_norm_eps":1e-5,"swiglu_limit":10.0,"hidden_act":"silu",
                 "image_size":448,"initializer_range":0.02}
                """#.utf8))
    }

    @Test func reservationChargesTowerWorkingSetAndFullImageTokenCaps() throws {
        let vision = try visionConfiguration()
        let processor = try GLM5NextProcessorConfiguration()
        let twoImages = imageRequest([.text("compare"), .imageURL(pngDataURI), .imageURL(pngDataURI)])
        let reservation = GLM5NextVisionBudget.reservation(
            request: twoImages, vision: vision, processor: processor,
            defaultMaxTokens: 64, contextLength: 1_000_000)
        let base = MediaIngest.projectedKVTokens(twoImages, defaultMaxTokens: 64, contextLength: 1_000_000)
        #expect(reservation.kvTokens == base + 2 * (8002 - MediaIngest.visionTokensPerImage))
        let working = GLM5NextVisionBudget.towerWorkingSetBytes(configuration: vision)
        #expect(reservation.bytes == UInt64(processor.maximumPreparedBytes) + working)
        // A full 8000-token frame: every buffer the per-frame Metal check
        // prices is covered, and the tiled scores never become a frame square.
        let patches = UInt64(GLM5NextVisionBudget.maximumFramePatches)
        #expect(working >= patches * 3 * 1024 * 4 + patches * 2 * 4096 * 4 + 16 * 128 * patches * 4)
        #expect(working < 16 * patches * patches * 4)
        #expect(
            GLM5NextVisionBudget.towerWorkingSetBytes(configuration: vision, patches: 1024)
                < working)
        // Clamped to the context window plus output.
        let clamped = GLM5NextVisionBudget.reservation(
            request: twoImages, vision: vision, processor: processor,
            defaultMaxTokens: 64, contextLength: 4096)
        #expect(clamped.kvTokens == 4096 + 8)
    }

    @Test func videoReservationChargesTheVideoTokenCeilingAndDecodedFrames() throws {
        let vision = try visionConfiguration()
        let processor = try GLM5NextProcessorConfiguration()
        // 28,532 prepared features, then 602 pairs of begin/end tokens and
        // "601.0 seconds", then the video's begin/end tokens.
        let ceiling = GLM5NextVisionBudget.videoTokenCeiling(processor: processor, maxDurationSeconds: 600)
        #expect(ceiling == 28_532 + 602 * (2 + 13) + 2)
        #expect(ceiling > MediaIngest.visionTokensPerVideo)
        #expect(GLM5NextVisionBudget.videoTokenCeiling(processor: processor, maxDurationSeconds: 1e300) > ceiling)
        let video = imageRequest([.text("What moves?"), .videoURL(tinyMP4DataURI)])
        let reservation = GLM5NextVisionBudget.reservation(
            request: video, vision: vision, processor: processor,
            defaultMaxTokens: 64, contextLength: 1_000_000)
        let base = MediaIngest.projectedKVTokens(video, defaultMaxTokens: 64, contextLength: 1_000_000)
        #expect(
            reservation.kvTokens == base + GLM5NextVisionBudget.videoTokenCeiling(processor: processor)
                - MediaIngest.visionTokensPerVideo)
        #expect(
            reservation.bytes == UInt64(processor.maximumPreparedBytes)
                + UInt64(processor.maximumDecodedBytes)
                + GLM5NextVisionBudget.towerWorkingSetBytes(configuration: vision))
        let clamped = GLM5NextVisionBudget.reservation(
            request: video, vision: vision, processor: processor,
            defaultMaxTokens: 64, contextLength: 4096)
        #expect(clamped.kvTokens == 4096 + 8)
    }
}
