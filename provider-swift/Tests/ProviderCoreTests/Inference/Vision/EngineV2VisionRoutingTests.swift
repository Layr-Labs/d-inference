// Copyright © 2026 Eigen Labs.
//
// Media-through-engine_v2 unit tests (v0.7.5 vision + video/fail-
// loud) — live-isolated style: a scripted in-process `CBv2Engine`, a real
// `ModelContainer` over stub model/processor/tokenizer, and an injected
// `EngineV2VisionPlumbing` preparer. No model weights, no network.
//
//   * Span carving: per-image and per-video-frame spans out of synthetic
//     tokenized prompts (1 image, 2 images, adjacent images,
//     image-at-start, video-only, mixed interleave, cross-kind adjacency)
//     + every mismatch rejection, including the video frame-count/
//     span-count assertion in both directions.
//   * Routing: image AND video requests on a v2-bridged VLM slot reach
//     the engine as a `CBv2Request` with the prepared prompt tokens, the
//     carved spans, and an embeddings closure returning the precomputed
//     arrays; text requests on the same slot stay `multimodal == nil`;
//     construction failure REFUSES loudly (`engine_v2_vision_refusal`
//     ERROR + `.mediaPreparationRefused` → 503, never a legacy fallback);
//     `MediaError` out of construction keeps its deterministic 4xx;
//     non-bridged slots fail LOUD (no legacy path remains).
//   * Error mapping: submit-time `CBv2MultimodalError` → the canonical
//     `multimodal_rejected:` message → `.multimodalRejected` → HTTP 400.

import Foundation
import MLX
import MLXLMCommon
import MLXLMServer
import MLXNN
import MLXVLM
import Testing

@testable import ProviderCore

// A real, round-trip-verified 1x1 PNG (red pixel) — same fixture as
// MediaIngestTests.
private let tinyPNGDataURI =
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

// MARK: - Scripted engine / stubs

private final class VisionScriptedEngine: CBv2Engine, @unchecked Sendable {
    enum Script {
        case throwOnSubmit(any Error)
        case stream([CBv2Event])
        case manual
    }

    private let lock = NSLock()
    private let script: Script
    private var _submitted: [CBv2Request] = []
    private var _manualContinuation: AsyncStream<CBv2Event>.Continuation?

    init(script: Script) { self.script = script }

    var submitted: [CBv2Request] { lock.withLock { _submitted } }
    var manualContinuation: AsyncStream<CBv2Event>.Continuation? {
        lock.withLock { _manualContinuation }
    }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        lock.withLock { _submitted.append(request) }
        switch script {
        case .throwOnSubmit(let error):
            throw error
        case .stream(let events):
            let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
            for event in events { continuation.yield(event) }
            continuation.finish()
            return stream
        case .manual:
            let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
            lock.withLock { _manualContinuation = continuation }
            return stream
        }
    }

    func cancel(_ id: CBv2RequestID) {}
    func capacity() -> CBv2CapacitySnapshot {
        CBv2CapacitySnapshot(
            activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0,
            kvBytesCapacity: 0, activeTokens: 0)
    }
    func shutdown() async {}
}

private struct VisionStubTokenizer: MLXLMCommon.Tokenizer {
    var promptTail: String? = nil
    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        Array(repeating: 0, count: text.count)
    }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        promptTail ?? tokenIds.map { "t\($0)" }.joined()
    }
    func convertTokenToId(_ token: String) -> Int? { ["</s>": 2][token] }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }
    var eosToken: String? { "</s>" }
    var unknownToken: String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        [1, 2, 3, 4, 5]
    }
}

/// Never forward-passed; exists so a real `ModelContainer` can be built.
private final class VisionStubLanguageModel: Module, LanguageModel {
    func prepare(_ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters) throws
        -> PrepareResult {
        .tokens(input.text)
    }
    func newCache(parameters: GenerateParameters?) -> [KVCache] { [] }
}

/// The legacy VLM path calls `ctx.processor.prepare` — this stub throws a
/// recognizable error, which doubles as the "the legacy path was taken"
/// signal in the fallback tests.
private struct VisionStubProcessorError: Error {}
private struct VisionStubProcessor: UserInputProcessor {
    func prepare(input: UserInput) async throws -> LMInput {
        throw VisionStubProcessorError()
    }
}

private func makeStubContainer() -> ModelContainer {
    ModelContainer(
        context: ModelContext(
            configuration: ModelConfiguration(id: "test/vlm-stub"),
            model: VisionStubLanguageModel(),
            processor: VisionStubProcessor(),
            tokenizer: VisionStubTokenizer()
        ))
}

private final class VisionTelemetrySink: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [TelemetryEvent] = []
    var events: [TelemetryEvent] { lock.withLock { _events } }
    func callback() -> @Sendable (TelemetryEvent) -> Void {
        { [weak self] event in
            guard let self else { return }
            self.lock.withLock { self._events.append(event) }
        }
    }
}

private final class PrepareCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.withLock { _count } }
    func increment() { lock.withLock { _count += 1 } }
}

private final class VisionRequestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var _messages: [OpenAIChatMessage]?
    var messages: [OpenAIChatMessage]? { lock.withLock { _messages } }

    func record(_ request: OpenAIChatCompletionRequest) {
        lock.withLock { _messages = request.messages }
    }
}

/// Models a vision eval/readback that cannot return merely because its caller
/// was cancelled. The test explicitly releases the held work afterward.
private actor HeldVisionPreparation {
    private var entered = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var completion: CheckedContinuation<Void, Never>?

    func wait() async {
        entered = true
        entryWaiter?.resume()
        entryWaiter = nil
        await withCheckedContinuation { completion = $0 }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { entryWaiter = $0 }
    }

    func release() {
        completion?.resume()
        completion = nil
    }
}

// MARK: - Harness

/// One synthetic prepared submission: prompt `[7, 7, P, P, P, 8]` with a
/// single 3-token image span at offset 2 and one matching embedding.
private func makePreparedSubmission(
    mediaKind: EngineV2MediaKind = .image
) -> (
    submission: EngineV2VisionPrefill.PreparedSubmission, embedding: MLXArray
) {
    let embedding = MLXArray(Array(0 ..< 12).map(Float.init)).reshaped([3, 4])
    let submission = EngineV2VisionPrefill.PreparedSubmission(
        promptTokens: [7, 7, 990, 990, 990, 8],
        spans: [CBv2ImageSpan(tokenOffset: 2, length: 3)],
        embeddings: [embedding],
        attention: .bidirectionalSpans,
        positionState: nil,
        mediaKind: mediaKind
    )
    return (submission, embedding)
}

private func makeBridge(
    engine: VisionScriptedEngine, fixedRequestBytes: Int = 0,
    kvBudget: GlobalKVCacheBudget? = nil, telemetry: VisionTelemetrySink? = nil,
    performanceProfile: ServingPerformanceProfile? = nil,
    deadlineProfile: DeadlinePerformanceProfile? = nil
) -> EngineV2Bridge {
    EngineV2Bridge(
        engine: engine,
        modelId: "test/vlm-stub",
        tokenizer: TokenizerHandle(VisionStubTokenizer()),
        eosTokenIds: [2],
        performanceProfile: performanceProfile,
        deadlineProfile: deadlineProfile,
        kvBytesPerToken: 0,
        fixedRequestBytes: fixedRequestBytes,
        kvBudget: kvBudget,
        emitTelemetry: telemetry?.callback()
    )
}

/// Build the routing engine over one VLM slot entry. `visionGate` is the
/// per-slot media memory gate; nil (the default for most routing tests)
/// degrades to "always proceed" — reservation tests pass a gate over a
/// real `GlobalKVCacheBudget`.
private func makeRoutingEngine(
    container: ModelContainer?,
    bridge: EngineV2Bridge?,
    plumbing: EngineV2VisionPlumbing?,
    modelType: String = "gemma4",
    tokenizer: VisionStubTokenizer = .init(),
    visionGate: VisionMemoryGate? = nil,
    templateControls: ChatTemplateControls = .init()
) -> MultiModelBatchSchedulerEngine {
    MultiModelBatchSchedulerEngine(
        registryProvider: { @Sendable in
            [
                "test/vlm-stub": .init(
                    tokenizer: TokenizerHandle(tokenizer),
                    modelType: modelType,
                    container: container,
                    isVLM: true,
                    engineV2Bridge: bridge,
                    visionGate: visionGate)
            ]
        },
        defaultMaxTokens: 64,
        templateControls: templateControls,
        engineV2Vision: plumbing
    )
}

private func imageRequest(parts: [OpenAIContentPart]? = nil) -> OpenAIChatCompletionRequest {
    OpenAIChatCompletionRequest(
        model: "test/vlm-stub",
        messages: [
            OpenAIChatMessage(
                role: .user,
                content: .parts(
                    parts ?? [.text("what is this?"), .imageURL(tinyPNGDataURI)]))
        ],
        temperature: 0,
        maxTokens: 8
    )
}

private func collectContent(
    _ stream: AsyncThrowingStream<MLXServerGenerationEvent, Error>
) async throws -> String {
    var content = ""
    for try await event in stream {
        if case .content(let text) = event { content += text }
    }
    return content
}

/// One media memory gate over a real 64 GiB `GlobalKVCacheBudget`, for the
/// tests that assert reserve/release accounting on the media path (the
/// budget-less routing tests pass no gate at all).
private func makeBudgetedVisionGate() -> (gate: VisionMemoryGate, budget: GlobalKVCacheBudget) {
    let budget = GlobalKVCacheBudget(capFraction: 0.9, activationReserveBytes: 0) {
        GlobalKVCacheBudget.MemorySnapshot(
            total: 64 * 1024 * 1024 * 1024, active: 0, cache: 0, systemAvailable: .max)
    }
    let gate = VisionMemoryGate(
        kvBudget: budget, fp16KVBytesPerToken: 1024, contextLength: 4096)
    return (gate, budget)
}

// MARK: - Span carving

@Suite("EngineV2VisionPrefill span carving")
struct EngineV2VisionSpanCarvingTests {
    let p = 990  // image placeholder id
    let v = 991  // video placeholder id

    /// Image-only convenience over the generalized two-kind carve.
    private func carveImages(tokens: [Int], spanLengths: [Int]) throws -> [CBv2ImageSpan] {
        try EngineV2VisionPrefill.carveSpans(
            tokens: tokens, imagePlaceholderId: p, imageSpanLengths: spanLengths,
            videoPlaceholderId: nil, videoSpanLengths: []
        ).map(\.span)
    }

    @Test("single image mid-prompt")
    func singleImage() throws {
        let tokens = [1, 5, 6, p, p, p, p, 9]
        let spans = try carveImages(tokens: tokens, spanLengths: [4])
        #expect(spans == [CBv2ImageSpan(tokenOffset: 3, length: 4)])
    }

    @Test("two images separated by text/delimiters")
    func twoImages() throws {
        let tokens = [1, p, p, 42, 43, p, p, 9]
        let spans = try carveImages(tokens: tokens, spanLengths: [2, 2])
        #expect(spans == [
            CBv2ImageSpan(tokenOffset: 1, length: 2),
            CBv2ImageSpan(tokenOffset: 5, length: 2),
        ])
    }

    @Test("adjacent images carve one run into back-to-back spans")
    func adjacentImages() throws {
        // One contiguous 5-token run = a 2-token image + a 3-token image;
        // the engine coalesces the two spans back into one bidirectional
        // block (the wrapper's contiguous-run semantics).
        let tokens = [1, p, p, p, p, p, 9]
        let spans = try carveImages(tokens: tokens, spanLengths: [2, 3])
        #expect(spans == [
            CBv2ImageSpan(tokenOffset: 1, length: 2),
            CBv2ImageSpan(tokenOffset: 3, length: 3),
        ])
    }

    @Test("image at prompt start")
    func imageAtStart() throws {
        let tokens = [p, p, p, 4, 5]
        let spans = try carveImages(tokens: tokens, spanLengths: [3])
        #expect(spans == [CBv2ImageSpan(tokenOffset: 0, length: 3)])
    }

    @Test("missing placeholder run throws")
    func missingRun() {
        #expect(throws: EngineV2VisionPrefillError.self) {
            try carveImages(tokens: [1, 2, 3], spanLengths: [2])
        }
    }

    @Test("run shorter than the image's soft-token count throws")
    func runTooShort() {
        #expect(throws: EngineV2VisionPrefillError.self) {
            try carveImages(tokens: [1, p, p, 4], spanLengths: [3])
        }
    }

    @Test("leftover placeholders after pairing throw")
    func trailingPlaceholders() {
        #expect(throws: EngineV2VisionPrefillError.self) {
            try carveImages(tokens: [1, p, p, 4, p, 9], spanLengths: [2])
        }
    }

    @Test("non-positive feature length throws")
    func invalidLength() {
        #expect(throws: EngineV2VisionPrefillError.self) {
            try carveImages(tokens: [p], spanLengths: [0])
        }
    }

    // MARK: video + mixed (v0.7.5)

    @Test("video-only: one span per frame block, timestamps/text between")
    func videoOnlyPerFrame() throws {
        // Two frame blocks (3 soft tokens each), separated by the timestamp
        // text tokens the processor emits between per-frame blocks — the
        // engine never coalesces across frames because of them.
        let tokens = [1, 60, v, v, v, 61, 60, v, v, v, 61, 9]
        let carved = try EngineV2VisionPrefill.carveSpans(
            tokens: tokens, imagePlaceholderId: nil, imageSpanLengths: [],
            videoPlaceholderId: v, videoSpanLengths: [3, 3])
        #expect(carved == [
            EngineV2VisionPrefill.CarvedSpan(
                kind: .video, span: CBv2ImageSpan(tokenOffset: 2, length: 3)),
            EngineV2VisionPrefill.CarvedSpan(
                kind: .video, span: CBv2ImageSpan(tokenOffset: 7, length: 3)),
        ])
    }

    @Test("mixed image+video preserves prompt-order interleave")
    func mixedInterleave() throws {
        // image, frame, frame, image — spans must come out ascending with
        // per-kind features consumed in prompt order.
        let tokens = [1, p, p, 5, v, v, v, 6, v, v, v, 7, p, p, p, 9]
        let carved = try EngineV2VisionPrefill.carveSpans(
            tokens: tokens, imagePlaceholderId: p, imageSpanLengths: [2, 3],
            videoPlaceholderId: v, videoSpanLengths: [3, 3])
        #expect(carved == [
            EngineV2VisionPrefill.CarvedSpan(
                kind: .image, span: CBv2ImageSpan(tokenOffset: 1, length: 2)),
            EngineV2VisionPrefill.CarvedSpan(
                kind: .video, span: CBv2ImageSpan(tokenOffset: 4, length: 3)),
            EngineV2VisionPrefill.CarvedSpan(
                kind: .video, span: CBv2ImageSpan(tokenOffset: 8, length: 3)),
            EngineV2VisionPrefill.CarvedSpan(
                kind: .image, span: CBv2ImageSpan(tokenOffset: 12, length: 3)),
        ])
    }

    @Test("cross-kind adjacency: image run directly followed by a frame run")
    func crossKindAdjacency() throws {
        let tokens = [p, p, v, v, v, 9]
        let carved = try EngineV2VisionPrefill.carveSpans(
            tokens: tokens, imagePlaceholderId: p, imageSpanLengths: [2],
            videoPlaceholderId: v, videoSpanLengths: [3])
        #expect(carved == [
            EngineV2VisionPrefill.CarvedSpan(
                kind: .image, span: CBv2ImageSpan(tokenOffset: 0, length: 2)),
            EngineV2VisionPrefill.CarvedSpan(
                kind: .video, span: CBv2ImageSpan(tokenOffset: 2, length: 3)),
        ])
    }

    @Test("fewer video runs than frames throws (frame-count assertion)")
    func fewerRunsThanFrames() {
        // Tower returned 2 frames, prompt has only 1 frame block.
        do {
            _ = try EngineV2VisionPrefill.carveSpans(
                tokens: [1, v, v, v, 9], imagePlaceholderId: nil, imageSpanLengths: [],
                videoPlaceholderId: v, videoSpanLengths: [3, 3])
            Issue.record("expected placeholderRunMissing throw")
        } catch let error as EngineV2VisionPrefillError {
            guard case .placeholderRunMissing(let kind, let index) = error else {
                Issue.record("expected .placeholderRunMissing, got \(error)")
                return
            }
            #expect(kind == .video)
            #expect(index == 1)
        } catch {
            Issue.record("expected EngineV2VisionPrefillError, got \(error)")
        }
    }

    @Test("more video runs than frames throws (frame-count assertion)")
    func moreRunsThanFrames() {
        // Tower returned 1 frame, prompt has 2 frame blocks.
        do {
            _ = try EngineV2VisionPrefill.carveSpans(
                tokens: [1, v, v, v, 5, v, v, v, 9], imagePlaceholderId: nil,
                imageSpanLengths: [],
                videoPlaceholderId: v, videoSpanLengths: [3])
            Issue.record("expected unexpectedTrailingPlaceholders throw")
        } catch let error as EngineV2VisionPrefillError {
            guard case .unexpectedTrailingPlaceholders(let kind, let count) = error else {
                Issue.record("expected .unexpectedTrailingPlaceholders, got \(error)")
                return
            }
            #expect(kind == .video)
            #expect(count == 3)
        } catch {
            Issue.record("expected EngineV2VisionPrefillError, got \(error)")
        }
    }

    @Test("video frame run shorter than its soft-token count throws")
    func videoRunTooShort() {
        #expect(throws: EngineV2VisionPrefillError.self) {
            _ = try EngineV2VisionPrefill.carveSpans(
                tokens: [1, v, v, 5], imagePlaceholderId: nil, imageSpanLengths: [],
                videoPlaceholderId: v, videoSpanLengths: [3])
        }
    }

    @Test("image and video sharing one placeholder id throws")
    func conflictingIds() {
        #expect(throws: EngineV2VisionPrefillError.self) {
            _ = try EngineV2VisionPrefill.carveSpans(
                tokens: [p, p], imagePlaceholderId: p, imageSpanLengths: [2],
                videoPlaceholderId: p, videoSpanLengths: [2])
        }
    }

    @Test("Qwen video: one contiguous video_pad run splits into adjacent frame spans")
    func qwenContiguousVideoRun() throws {
        // Qwen emits ONE run of T × spatial `video_pad` tokens. Two frames of
        // 3 spatial tokens each is 6 adjacent pads — not Gemma's per-frame
        // blocks with timestamps between them.
        let tokens = [1, v, v, v, v, v, v, 9]
        let carved = try EngineV2VisionPrefill.carveSpans(
            tokens: tokens, imagePlaceholderId: nil, imageSpanLengths: [],
            videoPlaceholderId: v, videoSpanLengths: [3, 3])
        #expect(carved == [
            EngineV2VisionPrefill.CarvedSpan(
                kind: .video, span: CBv2ImageSpan(tokenOffset: 1, length: 3)),
            EngineV2VisionPrefill.CarvedSpan(
                kind: .video, span: CBv2ImageSpan(tokenOffset: 4, length: 3)),
        ])
    }

    @Test("Qwen video: timestamped frame-pair blocks carve one span each")
    func qwenTimestampedVideoBlocks() throws {
        // `<0.5 seconds>` start pads end `<2.5 seconds>` start pads end: each
        // frame pair is its own run of 3 spatial tokens.
        let tokens = [1, 30, 31, 57, v, v, v, 58, 30, 32, 57, v, v, v, 58, 9]
        let carved = try EngineV2VisionPrefill.carveSpans(
            tokens: tokens, imagePlaceholderId: nil, imageSpanLengths: [],
            videoPlaceholderId: v, videoSpanLengths: [3, 3])
        #expect(carved.map(\.span) == [
            CBv2ImageSpan(tokenOffset: 4, length: 3),
            CBv2ImageSpan(tokenOffset: 11, length: 3),
        ])
    }

    @Test("a disabled kind's id is an ordinary token (mirrors the processor)")
    func disabledKindIgnored() throws {
        // No video features ⇒ the video id is not watched: a stray 991 in
        // the prompt stays an ordinary token, exactly as the wrapper would
        // embed it (the processor only expands placeholders it produced
        // pixels for).
        let tokens = [1, p, p, 4, v, 9]
        let carved = try EngineV2VisionPrefill.carveSpans(
            tokens: tokens, imagePlaceholderId: p, imageSpanLengths: [2],
            videoPlaceholderId: nil, videoSpanLengths: [])
        #expect(carved.map(\.span) == [CBv2ImageSpan(tokenOffset: 1, length: 2)])
    }

    @Test("Qwen3-VL media guard refuses video with unsupported-media")
    func qwen3VLVideoRefusal() {
        let input = LMInput(
            text: .init(tokens: MLXArray([Int32(1), 2])),
            video: .init(
                pixels: MLXArray([Float(1)]).reshaped([1, 1]),
                frames: [THW(1, 1, 1)]))
        do {
            try EngineV2VisionPrefill.validateQwen3VLMedia(input)
            Issue.record("expected unsupportedMedia")
        } catch let error as EngineV2VisionPrefillError {
            guard case .unsupportedMedia(let detail) = error else {
                Issue.record("expected unsupportedMedia, got \(error)")
                return
            }
            #expect(detail == "Qwen3-VL video media is not production-proven")
        } catch {
            Issue.record("expected EngineV2VisionPrefillError, got \(error)")
        }
    }

}

// MARK: - Media-kind classification

@Suite("MediaIngest.hasVideo + EngineV2VisionPrefill.mediaKind")
struct MediaKindClassificationTests {
    @Test("media processor receives the request's reasoning template switch")
    func reasoningTemplateContext() async throws {
        for enabled in [false, true] {
            var request = imageRequest()
            request.reasoning = OpenAIReasoningConfig(enabled: enabled)
            let input = try await MediaIngest.buildUserInput(from: request)
            #expect(input.additionalContext?["enable_thinking"] as? Bool == enabled)
        }
    }

    @Test("media requests default thinking off unless the client asks")
    func mediaDefaultsThinkingOff() async throws {
        let request = imageRequest()
        let input = try await MediaIngest.buildUserInput(from: request)
        #expect(input.additionalContext?["enable_thinking"] as? Bool == false)

        let text = MultiModelBatchSchedulerEngine.templateAdditionalContext(
            for: OpenAIChatCompletionRequest(
                model: "qwen3.5-35b-a3b",
                messages: [.init(role: .user, content: .text("hi"))]),
            controls: .init())
        #expect(text?["enable_thinking"] == nil)
    }

    @Test("media processor preserves out-of-band reasoning effort")
    func reasoningEffortTemplateContext() async throws {
        let request = imageRequest()
        let input = try await MediaIngest.buildUserInput(
            from: request, templateControls: .init(reasoningEffort: "high"))
        #expect(input.additionalContext?["reasoning_effort"] as? String == "high")
    }

    @Test("image-only request has no video and classifies as .image")
    func imageOnly() {
        #expect(!MediaIngest.hasVideo(imageRequest()))
        #expect(EngineV2VisionPrefill.mediaKind(of: imageRequest()) == .image)
    }

    @Test("video part is detected; video/mixed classify correctly")
    func videoDetected() {
        let video = imageRequest(parts: [.videoURL("data:video/mp4;base64,AAAA")])
        #expect(MediaIngest.hasVideo(video))
        #expect(EngineV2VisionPrefill.mediaKind(of: video) == .video)
        let mixed = imageRequest(parts: [
            .imageURL(tinyPNGDataURI), .videoURL("data:video/mp4;base64,AAAA"),
        ])
        #expect(MediaIngest.hasVideo(mixed))
        #expect(EngineV2VisionPrefill.mediaKind(of: mixed) == .mixed)
    }

    @Test("mediaKind counts media in every role it is placed in (mirrors buildUserInput)",
          .enabled(if: MediaIngest.everyRoleEnabled, "DARKBLOOM_MEDIA_ON_EVERY_ROLE is off"))
    func nonUserRolesCounted() {
        // An assistant message's video is kept by buildUserInput and placed by
        // the template (`MediaIngest.everyRoleEnabled`, on by default), so the
        // kind reflects it, keeping refusal tags consistent with the success
        // path's lmInput-derived kind.
        let request = OpenAIChatCompletionRequest(
            model: "test/vlm-stub",
            messages: [
                OpenAIChatMessage(
                    role: .assistant,
                    content: .parts([.videoURL("data:video/mp4;base64,AAAA")])),
                OpenAIChatMessage(
                    role: .user,
                    content: .parts([.text("what is this?"), .imageURL(tinyPNGDataURI)])),
            ],
            temperature: 0,
            maxTokens: 8
        )
        #expect(EngineV2VisionPrefill.mediaKind(of: request) == .mixed)
    }
}

// MARK: - Bridge multimodal passthrough

@Suite("EngineV2Bridge multimodal submit")
struct EngineV2BridgeMultimodalTests {

    init() {
        // MLXArray comparisons below force evaluation — the metallib must be
        // colocated with the test runner (CI copies it into the bundle; the
        // fixture self-heals locally from .build/debug).
        _ = LiveInferenceFixtures.ensureMetallibColocated()
    }

    @Test("multimodal input rides CBv2Request verbatim; INFO telemetry tagged multimodal")
    func multimodalPassthrough() async throws {
        let engine = VisionScriptedEngine(
            script: .stream([
                .delta(text: "Red", tokens: [10], logprobs: nil),
                .finished(reason: .stop, usage: CBv2Usage(promptTokens: 6, completionTokens: 1)),
            ]))
        let telemetry = VisionTelemetrySink()
        let bridge = makeBridge(engine: engine, telemetry: telemetry)
        let (prepared, embedding) = makePreparedSubmission()

        let request = ChatCompletionRequest(
            model: "test/vlm-stub",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0, max_tokens: 8)
        let stream = await bridge.submitTokenized(
            promptTokens: prepared.promptTokens,
            request: request,
            requestId: "req-vision-1",
            multimodal: prepared.multimodalInput(),
            mediaKind: .video
        )
        var text = ""
        for await event in stream {
            if case .chunk(let chunk) = event { text += chunk }
        }
        #expect(text == "Red")

        let submitted = try #require(engine.submitted.first)
        #expect(submitted.promptTokens == prepared.promptTokens)
        let multimodal = try #require(submitted.multimodal)
        #expect(multimodal.spans == prepared.spans)
        #expect(multimodal.deepstackEmbeddings == nil)
        let arrays = try multimodal.embeddings()
        #expect(arrays.count == 1)
        #expect(arrays[0].shape == embedding.shape)
        #expect(arrays[0].asArray(Float.self) == embedding.asArray(Float.self))

        // Engagement telemetry: INFO, engine_v2_vision, multimodal=true,
        // media_kind riding the caller-supplied tag.
        let visionEvents = telemetry.events.filter {
            $0.fields?["operation"]?.description == "engine_v2_vision"
        }
        #expect(visionEvents.count == 1)
        #expect(visionEvents.first?.fields?["multimodal"]?.description == "true")
        #expect(visionEvents.first?.fields?["media_kind"]?.description == "video")
        #expect(visionEvents.first?.fields?["backend"]?.description == "engine_v2")
        #expect(visionEvents.first?.requestId == "req-vision-1")
    }

    @Test("Qwen final embedding, every DeepStack level, and positions ride into CBv2Request")
    func qwenPositionAndDeepstackPassthrough() async throws {
        let engine = VisionScriptedEngine(
            script: .stream([
                .finished(
                    reason: .stop,
                    usage: CBv2Usage(promptTokens: 5, completionTokens: 0))
            ]))
        let bridge = makeBridge(engine: engine)
        let positions = CBv2PositionState(
            promptPositionIds: MLXArray([
                Int32(0), 1, 2, 3, 4,
                0, 5, 6, 7, 8,
                0, 9, 10, 11, 12,
            ]).reshaped([3, 1, 5]),
            decodeDeltas: [-2])
        let final = [Float(9), 10].map {
            MLXArray(Array(repeating: $0, count: 4)).reshaped([1, 1, 4])
        }
        let deepstack = (0 ..< 3).map { level in
            (0 ..< 2).map { span in
                MLXArray(Array(
                    repeating: Float(level * 10 + span + 1), count: 4
                )).reshaped([1, 1, 4])
            }
        }
        let prepared = EngineV2VisionPrefill.PreparedSubmission(
            promptTokens: [1, 990, 2, 990, 3],
            spans: [
                CBv2ImageSpan(tokenOffset: 1, length: 1),
                CBv2ImageSpan(tokenOffset: 3, length: 1),
            ],
            embeddings: final,
            deepstackEmbeddings: deepstack,
            attention: .causal,
            positionState: positions,
            mediaKind: .image)
        let stream = await bridge.submitTokenized(
            promptTokens: prepared.promptTokens,
            request: ChatCompletionRequest(
                model: "test/vlm-stub",
                messages: [ChatMessage(role: "user", content: "x")],
                max_tokens: 1),
            requestId: "qwen-position-deepstack-passthrough",
            multimodal: prepared.multimodalInput(),
            mediaKind: .image)
        for await _ in stream {}

        let submitted = try #require(engine.submitted.first)
        let multimodal = try #require(submitted.multimodal)
        let submittedPositions = try #require(submitted.positionState)
        let submittedFinal = try multimodal.embeddings()
        let deepstackProvider = try #require(multimodal.deepstackEmbeddings)
        let submittedDeepstack = try deepstackProvider()
        #expect(multimodal.attention == .causal)
        #expect(submittedPositions.decodeDeltas == [-2])
        #expect(submittedPositions.promptLength == 5)
        #expect(submittedFinal.count == 2)
        for span in final.indices {
            #expect(
                submittedFinal[span].asArray(Float.self)
                    == final[span].asArray(Float.self))
        }
        #expect(submittedDeepstack.count == 3)
        for level in deepstack.indices {
            #expect(submittedDeepstack[level].count == 2)
            for span in deepstack[level].indices {
                #expect(
                    submittedDeepstack[level][span].asArray(Float.self)
                        == deepstack[level][span].asArray(Float.self))
            }
        }
    }

    @Test("text submit keeps multimodal nil and emits no vision telemetry")
    func textSubmitUnchanged() async throws {
        let engine = VisionScriptedEngine(
            script: .stream([
                .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 0))
            ]))
        let telemetry = VisionTelemetrySink()
        let bridge = makeBridge(engine: engine, telemetry: telemetry)
        let request = ChatCompletionRequest(
            model: "test/vlm-stub",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0, max_tokens: 8)
        let stream = await bridge.submitTokenized(
            promptTokens: [1, 2, 3], request: request, requestId: "req-text-1")
        for await _ in stream {}
        let submitted = try #require(engine.submitted.first)
        #expect(submitted.multimodal == nil)
        #expect(
            telemetry.events.allSatisfy {
                $0.fields?["operation"]?.description != "engine_v2_vision"
            })
    }
}

@Suite("Qwen35 CBv2 fixed request accounting")
struct Qwen35CBv2FixedRequestAccountingTests {
    @Test("fixed recurrent bytes reserve exactly and release at terminal")
    func exactReservationAndRelease() async {
        let engine = VisionScriptedEngine(script: .manual)
        let budget = GlobalKVCacheBudget(
            capFraction: 0.9, activationReserveBytes: 0,
            memorySnapshot: {
                .init(
                    total: 64 * 1024 * 1024 * 1024,
                    active: 0, cache: 0, systemAvailable: .max)
            })
        let bridge = makeBridge(
            engine: engine,
            fixedRequestBytes: 193_167_360,
            kvBudget: budget)
        let stream = await bridge.submitTokenized(
            promptTokens: [1],
            request: ChatCompletionRequest(
                model: "test/vlm-stub",
                messages: [ChatMessage(role: "user", content: "x")],
                max_tokens: 1),
            requestId: "qwen-fixed-accounting")
        #expect(await budget.outstandingReservedBytes() == 193_167_360)
        let consumer = Task {
            for await _ in stream {}
        }
        engine.manualContinuation?.yield(
            .finished(
                reason: .stop,
                usage: CBv2Usage(promptTokens: 1, completionTokens: 0)))
        engine.manualContinuation?.finish()
        _ = await consumer.value
        #expect(await budget.outstandingReservedBytes() == 0)
        #expect(engine.submitted.count == 1)
    }
}

// MARK: - Routing through streamChatCompletion

@Suite("MultiModelBatchSchedulerEngine vision-v2 routing")
struct EngineV2VisionRoutingTests {

    @Test("vision preparation remains unqualified through cancellation or lease handoff", arguments: [false, true])
    func unboundedVisionPreparationAndHandoff(cancelDuringPrepare: Bool) async throws {
        let (gate, budget) = makeBudgetedVisionGate()
        let engine = VisionScriptedEngine(script: .manual)
        let fixtureProfile = ServingPerformanceProfile(
            id: "vision-text-fixture", modelId: "test/vlm-stub", artifactSha256: String(repeating: "a", count: 64),
            providerVersion: "test", runtimeRevision: ServingPerformanceProfiles.runtimeRevision,
            kvBackend: "contiguous", chipName: "test", gpuCores: 1, memoryGb: 64,
            contextTokensMax: 4096, maxConcurrency: 1, wholeMacConcurrency: 4,
            mixedPrefillTokenCap: nil, qualificationReportSha256: String(repeating: "b", count: 64),
            batchCurve: [.init(width: 1, decodeP10Tps: 40, aggregateDecodeTps: 40,
                prefillTps: 800, firstContentP95Ms: 1000)])
        var deadlineProfile = deadlineCalibrationProfileFixture()
        deadlineProfile.modelId = fixtureProfile.modelId
        let bridge = makeBridge(engine: engine, kvBudget: budget, performanceProfile: fixtureProfile,
            deadlineProfile: deadlineProfile)
        let service = budget.serviceBudget
        #expect(service.acquire(ownerID: "text", concurrency: 4,
            work: .init(modelID: "text", profileID: "text-profile", promptTokens: 128, maxOutputTokens: 32)))
        defer { service.release(ownerID: "text") }
        let captured = try #require(service.calibrationSnapshot(ownerID: "text", modelID: "text", profileID: "text-profile"))
        let hold = HeldVisionPreparation()
        let (prepared, _) = makePreparedSubmission()
        let router = makeRoutingEngine(container: makeStubContainer(), bridge: bridge,
            plumbing: .init(prepare: { _, _, _ in await hold.wait(); return prepared }, emitTelemetry: { _ in }),
            visionGate: gate)
        let preparation = Task { try await router.streamChatCompletion(request: imageRequest()) }
        await hold.waitUntilEntered()
        #expect(!captured.evidenceGuard.isValid)
        #expect(service.usedFraction == 0.25) // Preparation is noncharging.
        #expect(service.calibrationSnapshot(ownerID: "text", modelID: "text", profileID: "text-profile") == nil)
        if cancelDuringPrepare { preparation.cancel() }
        #expect(!service.deadlineWork(modelID: "text", epoch: "fixture").known)
        await hold.release()
        if cancelDuringPrepare {
            do { _ = try await preparation.value; Issue.record("expected cancellation") }
            catch is CancellationError {} catch { Issue.record("unexpected error: \(error)") }
            #expect(engine.submitted.isEmpty)
        } else {
            let stream = try await preparation.value
            // Preparation ended, but the reviewed text profile must not make
            // this actual multimodal lease a calibrated competitor.
            #expect(!service.deadlineWork(modelID: "test/vlm-stub", epoch: "fixture").known)
            #expect(service.calibrationSnapshot(ownerID: "text", modelID: "text", profileID: "text-profile") == nil)
            engine.manualContinuation?.yield(.finished(reason: .stop,
                usage: .init(promptTokens: 6, completionTokens: 0)))
            engine.manualContinuation?.finish()
            _ = try await collectContent(stream)
        }
        await bridge.shutdown()
        #expect(service.usedFraction == 0.25)
        #expect(service.calibrationSnapshot(ownerID: "text", modelID: "text", profileID: "text-profile") != nil)
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    @Test("thinking-disabled text, image, and video stream before engine completion",
          arguments: ["text", "image", "video"], [ReasoningParserFormat.qwen3, .deepseekR1, .none])
    func nonThinkingContentBeforeCompletion(kind: String, parser: ReasoningParserFormat) async throws {
        let engine = VisionScriptedEngine(script: .manual)
        let (prepared, _) = makePreparedSubmission(mediaKind: kind == "video" ? .video : .image)
        let router = makeRoutingEngine(
            container: makeStubContainer(), bridge: makeBridge(engine: engine),
            plumbing: EngineV2VisionPlumbing(
                prepare: { _, _, _ in prepared }, emitTelemetry: { _ in }),
            modelType: "qwen3_5",
            tokenizer: VisionStubTokenizer(promptTail: "<|im_start|>assistant\n<think>\n\n</think>\n\n"))
        var request = imageRequest()
        if kind == "text" {
            request.messages = [.init(role: .user, content: .text("Describe the scene."))]
        } else if kind == "video" {
            request.messages = [.init(role: .user, content: .parts([.videoURL(tinyMP4DataURI)]))]
        }
        request.stream = true
        request.reasoningParser = parser
        let service = MLXOpenAIService(engine: router)
        let frames = try await service.streamChatCompletionFrames(request: request)
        let producer = try #require(engine.manualContinuation)
        defer { producer.finish() }
        producer.yield(.delta(text: "A person walks.", tokens: [10], logprobs: nil))

        // Deliberately keep the producer open: buffering until finish must
        // fail this assertion even if the eventual collected answer is right.
        let streamed = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                for try await frame in frames {
                    if frame.contains("A person walks.") {
                        #expect(!frame.contains("reasoning_content"))
                        #expect(!frame.contains("<think>"))
                        #expect(!frame.contains("</think>"))
                        return true
                    }
                }
                return false
            }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                return false
            }
            defer { group.cancelAll() }
            return try await group.next() ?? false
        }
        #expect(streamed)
        #expect(engine.submitted.count == 1)
        #expect((engine.submitted.first?.multimodal != nil) == (kind != "text"))
    }

    init() {
        // Some assertions evaluate MLXArrays (embedding comparisons) — see
        // EngineV2BridgeMultimodalTests.init.
        _ = LiveInferenceFixtures.ensureMetallibColocated()
    }

    @Test("image request on a bridged slot submits through the engine with spans + embeddings")
    func imageRequestRoutesThroughV2() async throws {
        let engine = VisionScriptedEngine(
            script: .stream([
                .delta(text: "It is red.", tokens: [10, 11], logprobs: nil),
                .finished(reason: .stop, usage: CBv2Usage(promptTokens: 6, completionTokens: 2)),
            ]))
        let bridge = makeBridge(engine: engine)
        let (prepared, _) = makePreparedSubmission()
        let counter = PrepareCallCounter()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in
                counter.increment()
                return prepared
            },
            emitTelemetry: { _ in }
        )
        let router = makeRoutingEngine(
            container: makeStubContainer(),
            bridge: bridge, plumbing: plumbing)

        let content = try await collectContent(
            try await router.streamChatCompletion(request: imageRequest()))
        #expect(content == "It is red.")
        #expect(counter.count == 1)

        let submitted = try #require(engine.submitted.first)
        #expect(submitted.promptTokens == prepared.promptTokens)
        #expect(try #require(submitted.multimodal).spans == prepared.spans)
    }

    @Test("Qwen media path normalizes late system turns before vision preparation")
    func qwenMediaNormalizesLateSystemTurn() async throws {
        let engine = VisionScriptedEngine(
            script: .stream([
                .delta(text: "ok", tokens: [10], logprobs: nil),
                .finished(reason: .stop, usage: CBv2Usage(promptTokens: 6, completionTokens: 1)),
            ]))
        let bridge = makeBridge(engine: engine)
        let (prepared, _) = makePreparedSubmission()
        let capture = VisionRequestCapture()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, request, _ in
                capture.record(request)
                return prepared
            },
            emitTelemetry: { _ in }
        )
        let router = makeRoutingEngine(
            container: makeStubContainer(),
            bridge: bridge,
            plumbing: plumbing,
            modelType: "qwen3_5_moe")
        var request = imageRequest()
        request.messages.append(.init(
            role: .system, content: .text("late vision policy")))

        let content = try await collectContent(
            try await router.streamChatCompletion(request: request))
        #expect(content == "ok")
        let messages = try #require(capture.messages)
        #expect(messages.map(\.role) == [.system, .user])
        #expect(messages[0].content == .text("late vision policy"))
        #expect(messages[1].content.hasMedia)
    }

    @Test("v2 success path releases the vision memory reservation exactly once")
    func visionReservationReleasedOnV2Path() async throws {
        // Real GlobalKVCacheBudget behind the slot's VisionMemoryGate so the
        // media reservation is NOT a no-op (the other routing tests run
        // gate-less): after the v2 stream completes, no reservation may
        // remain outstanding — a leak here would shrink admission headroom
        // one image request at a time. (The bridge itself runs without a
        // budget, so any outstanding bytes belong to the vision reservation.)
        let (gate, budget) = makeBudgetedVisionGate()
        let engine = VisionScriptedEngine(
            script: .stream([
                .delta(text: "ok", tokens: [10], logprobs: nil),
                .finished(reason: .stop, usage: CBv2Usage(promptTokens: 6, completionTokens: 1)),
            ]))
        let bridge = makeBridge(engine: engine)
        let (prepared, _) = makePreparedSubmission()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in prepared },
            emitTelemetry: { _ in }
        )
        let router = makeRoutingEngine(
            container: makeStubContainer(),
            bridge: bridge, plumbing: plumbing, visionGate: gate)

        let content = try await collectContent(
            try await router.streamChatCompletion(request: imageRequest()))
        #expect(content == "ok")
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    @Test("near-headroom vision request is NOT double-charged across the submit handoff")
    func visionHandoffDoesNotDoubleCharge() async throws {
        // The vision reservation (media decode + full KV span) and the
        // bridge's shared-budget reservation charge the SAME
        // `GlobalKVCacheBudget`. The handoff must release the vision
        // reservation BEFORE `submitTokenized` re-reserves the span — a
        // budget that fits EITHER reservation alone but not both at once
        // must still serve the request. (Pre-fix, the temporary
        // double-charge rejected it with `token_budget_exhausted`.)
        let request = imageRequest()  // maxTokens = 8
        let (prepared, _) = makePreparedSubmission()

        // Reproduce the router's own gate arithmetic exactly (same
        // MediaIngest projections, same defaultMaxTokens: 64 as
        // makeRoutingEngine) so the sizing below is deterministic. Rates
        // are scaled so each reservation lands around 8 GiB — far above
        // the cap's fixed 2 GiB OS floor, so `hardCapBytes` stays
        // fraction/floor-exact at this scale.
        let gib: UInt64 = 1_073_741_824
        let gateContext = 4096
        let kvTokens = MediaIngest.projectedKVTokens(
            request, defaultMaxTokens: 64, contextLength: gateContext)
        let gateRate = Int(8 * gib / UInt64(max(1, kvTokens)))
        let gateReservation = MediaIngest.projectedDecodeBytes(request)
            + UInt64(gateRate * kvTokens)
        let worstCaseTokens = prepared.promptTokens.count + (request.maxTokens ?? 64)
        let bridgeRate = max(1, Int(gateReservation) / worstCaseTokens)
        let bridgeReservation = UInt64(bridgeRate * worstCaseTokens)

        // Cap between max(single) and the sum: each ~8 GiB reservation
        // fits alone under the ~12 GiB cap; holding both at once (~16 GiB)
        // would exceed it. `hardCapBytes = min(0.9·total, total − 2 GiB)`,
        // so total = cap + 2 GiB yields exactly `cap` (0.9·total ≥ cap
        // at this scale).
        let cap = gateReservation + bridgeReservation / 2
        let total = cap + UnifiedMemoryCap.minimumReserveBytes
        let budget = GlobalKVCacheBudget(capFraction: 0.9, activationReserveBytes: 0) {
            GlobalKVCacheBudget.MemorySnapshot(
                total: total, active: 0, cache: 0, systemAvailable: .max)
        }
        let gate = VisionMemoryGate(
            kvBudget: budget, fp16KVBytesPerToken: gateRate,
            contextLength: gateContext)

        let engine = VisionScriptedEngine(
            script: .stream([
                .delta(text: "fits", tokens: [10], logprobs: nil),
                .finished(reason: .stop, usage: CBv2Usage(promptTokens: 6, completionTokens: 1)),
            ]))
        let bridge = EngineV2Bridge(
            engine: engine,
            modelId: "test/vlm-stub",
            tokenizer: TokenizerHandle(VisionStubTokenizer()),
            eosTokenIds: [2],
            kvBytesPerToken: bridgeRate,
            kvBudget: budget
        )
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in prepared },
            emitTelemetry: { _ in }
        )
        let router = makeRoutingEngine(
            container: makeStubContainer(),
            bridge: bridge, plumbing: plumbing, visionGate: gate)

        let content = try await collectContent(
            try await router.streamChatCompletion(request: request))
        #expect(content == "fits")

        // Both reservations must fully drain by stream end (the bridge
        // releases its span on the terminal event; the vision reservation
        // was released at the handoff).
        var outstanding = await budget.outstandingReservedBytes()
        let deadline = ContinuousClock.now + .seconds(5)
        while outstanding != 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            outstanding = await budget.outstandingReservedBytes()
        }
        #expect(outstanding == 0)
    }

    @Test("a second Qwen4 image is reserved for and prepared after the first token of the one before it",
          .enabled(if: ImagePromptsInTurn.isEnabled()))
    func qwen4ImagePromptsTakeTurns() async throws {
        let scripted = VisionScriptedEngine(script: .manual)
        let (gate, budget) = makeBudgetedVisionGate()
        let prepares = PrepareCallCounter()
        let engine = makeRoutingEngine(
            container: makeStubContainer(), bridge: makeBridge(engine: scripted),
            plumbing: EngineV2VisionPlumbing(
                prepare: { _, _, _ in
                    prepares.increment()
                    return makePreparedSubmission().submission
                }, emitTelemetry: { _ in }),
            modelType: "qwen4_moe", visionGate: gate)
        let first = try await engine.streamChatCompletion(request: imageRequest())
        let writer = try #require(scripted.manualContinuation)
        #expect(prepares.count == 1)

        let second = Task { try await engine.streamChatCompletion(request: imageRequest()) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(prepares.count == 1)
        #expect(await budget.outstandingReservedBytes() == 0)
        writer.yield(.delta(text: "red", tokens: [5], logprobs: nil))
        let next = try await second.value
        #expect(prepares.count == 2)
        #expect(scripted.submitted.count == 2)

        for continuation in [writer, try #require(scripted.manualContinuation)] {
            continuation.yield(.finished(reason: .stop, usage: CBv2Usage(promptTokens: 6, completionTokens: 1)))
            continuation.finish()
        }
        #expect(try await collectContent(first) == "red")
        _ = try await collectContent(next)
    }

    @Test("typed client errors from preparation keep their 400, not a retryable 503")
    func typedClientErrorKeepsItsMapping() async throws {
        let engine = VisionScriptedEngine(script: .stream([]))
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in throw MultiModelBatchSchedulerEngineError.unsupportedReasoningEffort(.reasoningEffort) },
            emitTelemetry: VisionTelemetrySink().callback())
        let router = makeRoutingEngine(
            container: makeStubContainer(), bridge: makeBridge(engine: engine), plumbing: plumbing)
        await #expect(throws: MultiModelBatchSchedulerEngineError.unsupportedReasoningEffort(.reasoningEffort)) {
            _ = try await collectContent(try await router.streamChatCompletion(request: imageRequest()))
        }
        #expect(engine.submitted.isEmpty)
    }

    @Test("construction failure REFUSES loudly: ERROR telemetry + 503, no legacy fallback",
          arguments: [false, true])
    func constructionFailureRefusesLoudly(typedVisionFailure: Bool) async throws {
        struct PrepFailure: Error {}
        // Real budget behind the slot's gate so the vision reservation is
        // NOT a no-op: the refusal path must release it (a leak would shrink
        // admission headroom one refused request at a time).
        let (gate, budget) = makeBudgetedVisionGate()
        let engine = VisionScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine, kvBudget: budget)
        let telemetry = VisionTelemetrySink()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in
                #expect(!budget.serviceBudget.deadlineWork(modelID: "test/vlm-stub", epoch: "fixture").known)
                #expect(budget.serviceBudget.usedFraction == 0)
                if typedVisionFailure { throw EngineV2VisionPrefillError.towerFault(stage: "test") }
                throw PrepFailure()
            },
            emitTelemetry: telemetry.callback()
        )
        let router = makeRoutingEngine(
            container: makeStubContainer(),
            bridge: bridge, plumbing: plumbing, visionGate: gate)

        // The stub container's processor would throw VisionStubProcessorError
        // if any fallback ever consulted it — seeing `.mediaPreparationRefused`
        // instead is the proof the request was REFUSED, never re-served.
        do {
            _ = try await collectContent(
                try await router.streamChatCompletion(request: imageRequest()))
            Issue.record("expected mediaPreparationRefused throw")
        } catch let error as MultiModelBatchSchedulerEngineError {
            guard case .mediaPreparationRefused(let message) = error else {
                Issue.record("expected .mediaPreparationRefused, got \(error)")
                return
            }
            #expect(message.contains("media=image"))
            // Retriable 503 → the coordinator's pre-content failover
            // reroutes to another provider.
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 503)
        } catch {
            Issue.record("expected MultiModelBatchSchedulerEngineError, got \(error)")
        }
        #expect(engine.submitted.isEmpty, "the engine must never see a failed construction")
        #expect(await budget.outstandingReservedBytes() == 0)
        #expect(budget.serviceBudget.deadlineWork(modelID: "test/vlm-stub", epoch: "fixture").known)

        let refusals = telemetry.events.filter {
            $0.fields?["operation"]?.description == "engine_v2_vision_refusal"
        }
        #expect(refusals.count == 1)
        #expect(refusals.first?.severity == .error)
        #expect(refusals.first?.fields?["multimodal"]?.description == "true")
        #expect(refusals.first?.fields?["media_kind"]?.description == "image")
        #expect(
            refusals.first?.fields?["error_class"]?.description.contains(
                typedVisionFailure ? "EngineV2VisionPrefillError" : "PrepFailure") == true)
        // No fallback WARN exists anymore.
        #expect(
            telemetry.events.allSatisfy {
                $0.fields?["operation"]?.description != "engine_v2_vision_fallback"
            })
    }

    @Test("bridge capacity refusal stays a pre-stream 503, not a construction refusal")
    func bridgeCapacityRefusalIsNotAConstructionRefusal() async throws {
        let (gate, budget) = makeBudgetedVisionGate()
        let engine = VisionScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine, kvBudget: budget)
        let telemetry = VisionTelemetrySink()
        let refusal = EngineV2Bridge.glm5NextSlotRefusal(neverFits: false, reservedTokens: 61_440)
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in throw refusal },
            emitTelemetry: telemetry.callback())
        let router = makeRoutingEngine(
            container: makeStubContainer(), bridge: bridge, plumbing: plumbing, visionGate: gate)

        do {
            _ = try await router.streamChatCompletion(request: imageRequest())
            Issue.record("expected tokenBudgetExhausted throw")
        } catch let error as MultiModelBatchSchedulerEngineError {
            #expect(error == refusal)
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 503)
        }
        #expect(engine.submitted.isEmpty)
        #expect(await budget.outstandingReservedBytes() == 0)
        #expect(
            telemetry.events.allSatisfy {
                $0.fields?["operation"]?.description != "engine_v2_vision_refusal"
            })
    }

    /// A media request this Mac can't hold now is refused before any decode
    /// as `media_memory_unavailable`: the coordinator re-routes it without a
    /// capacity strike, since it does not disprove this Mac's text capacity.
    @Test("a vision request the media memory gate can't hold is media_memory_unavailable")
    func mediaGateRefusalIsMediaMemoryUnavailable() async throws {
        let budget = GlobalKVCacheBudget(capFraction: 0.9, activationReserveBytes: 0) {
            GlobalKVCacheBudget.MemorySnapshot(
                total: UnifiedMemoryCap.minimumReserveBytes + 64 * 1024 * 1024,
                active: 0, cache: 0, systemAvailable: .max)
        }
        // About 1 GiB of KV for one image's 1,024 tokens, against a 64 MiB cap.
        let gate = VisionMemoryGate(kvBudget: budget, fp16KVBytesPerToken: 1 << 20, contextLength: 4096)
        let engine = VisionScriptedEngine(script: .stream([]))
        let prepareCalls = PrepareCallCounter()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in
                prepareCalls.increment()
                throw MediaIngest.MediaError.imageDecodeFailed
            },
            emitTelemetry: { _ in })
        let router = makeRoutingEngine(
            container: makeStubContainer(), bridge: makeBridge(engine: engine, kvBudget: budget),
            plumbing: plumbing, visionGate: gate)

        do {
            _ = try await router.streamChatCompletion(request: imageRequest())
            Issue.record("expected mediaMemoryUnavailable throw")
        } catch let error as MultiModelBatchSchedulerEngineError {
            #expect(error == .mediaMemoryUnavailable)
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 503)
        }
        #expect(prepareCalls.count == 0)
        #expect(engine.submitted.isEmpty)
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    /// The owner's media request on the local API is refused by the media
    /// memory gate at once as well: the owner's memory wait (`OwnerMemoryWait`,
    /// with no bound here) covers the engine's memory, not this gate. Today's
    /// behaviour, named here so that it is a decision rather than an accident.
    /// The time limit ends a request that waited instead: nothing here would
    /// ever free the memory it waited for.
    @Test("the owner's vision request the media memory gate can't hold is refused at once too",
          .timeLimit(.minutes(1)))
    func mediaGateRefusesTheOwnersRequestAtOnce() async throws {
        let budget = GlobalKVCacheBudget(capFraction: 0.9, activationReserveBytes: 0) {
            GlobalKVCacheBudget.MemorySnapshot(
                total: UnifiedMemoryCap.minimumReserveBytes + 64 * 1024 * 1024,
                active: 0, cache: 0, systemAvailable: .max)
        }
        let gate = VisionMemoryGate(kvBudget: budget, fp16KVBytesPerToken: 1 << 20, contextLength: 4096)
        let engine = VisionScriptedEngine(script: .stream([]))
        let prepareCalls = PrepareCallCounter()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in
                prepareCalls.increment()
                throw MediaIngest.MediaError.imageDecodeFailed
            },
            emitTelemetry: { _ in })
        var router = makeRoutingEngine(
            container: makeStubContainer(), bridge: makeBridge(engine: engine, kvBudget: budget),
            plumbing: plumbing, visionGate: gate)
        router.ownerMemoryWait = OwnerMemoryWait()

        do {
            _ = try await router.streamChatCompletion(request: imageRequest())
            Issue.record("expected mediaMemoryUnavailable throw")
        } catch let error as MultiModelBatchSchedulerEngineError {
            #expect(error == .mediaMemoryUnavailable)
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 503)
        }
        #expect(prepareCalls.count == 0)
        #expect(engine.submitted.isEmpty)
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    /// The production preparer applies the request model's image cap: the
    /// 9B's 65th image is refused (`media_too_large`) before the processor or
    /// the tower runs (the 9B takes 64 under its image budget).
    @Test("the production preparer applies Qwen3.5-9B's image cap")
    func qwen35NineBPreparerTakesItsOwnImageCap() async throws {
        let engine = VisionScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine)
        let container = makeStubContainer()
        let router = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                ["Qwen3.5-9B": .init(
                    tokenizer: TokenizerHandle(VisionStubTokenizer()), modelType: "qwen3_5",
                    container: container, isVLM: true, engineV2Bridge: bridge)]
            },
            defaultMaxTokens: 64)
        var request = imageRequest(
            parts: [.text("Describe each page.")] + Array(repeating: .imageURL(tinyPNGDataURI), count: 65))
        request.model = "Qwen3.5-9B"
        do {
            _ = try await router.streamChatCompletion(request: request)
            Issue.record("expected the 65th image to be refused")
        } catch let MediaIngest.MediaError.mediaTooLarge(detail) {
            #expect(detail == "request has 65 images; cap is 64")
        }
        #expect(engine.submitted.isEmpty)
    }

    @Test("MediaError out of construction keeps its deterministic 4xx (not a refusal)")
    func mediaErrorFromConstructionKeeps4xx() async throws {
        let engine = VisionScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine)
        let telemetry = VisionTelemetrySink()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in
                throw MediaIngest.MediaError.mediaTooLarge("test-cap")
            },
            emitTelemetry: telemetry.callback()
        )
        let router = makeRoutingEngine(
            container: makeStubContainer(),
            bridge: bridge, plumbing: plumbing)

        do {
            _ = try await collectContent(
                try await router.streamChatCompletion(request: imageRequest()))
            Issue.record("expected MediaError throw")
        } catch let error as MediaIngest.MediaError {
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 400)
        } catch {
            Issue.record("expected MediaError, got \(error)")
        }
        #expect(engine.submitted.isEmpty)
        // A client input fault is not a v2 refusal — no ERROR event.
        #expect(
            telemetry.events.allSatisfy {
                $0.fields?["operation"]?.description != "engine_v2_vision_refusal"
            })
    }

    @Test("noProcessedMedia (media on non-user roles only) maps to 400, not a refusal")
    func noProcessedMediaMapsTo400() async throws {
        // Without this mapping the shape would 503 → the coordinator's
        // failover would burn retries on a request that fails identically
        // on every provider (buildUserInput drops non-user media
        // everywhere).
        let engine = VisionScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine)
        let telemetry = VisionTelemetrySink()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in throw EngineV2VisionPrefillError.noProcessedMedia },
            emitTelemetry: telemetry.callback()
        )
        let router = makeRoutingEngine(
            container: makeStubContainer(),
            bridge: bridge, plumbing: plumbing)

        do {
            _ = try await collectContent(
                try await router.streamChatCompletion(request: imageRequest()))
            Issue.record("expected multimodalRejected throw")
        } catch let error as MultiModelBatchSchedulerEngineError {
            guard case .multimodalRejected(let message) = error else {
                Issue.record("expected .multimodalRejected, got \(error)")
                return
            }
            #expect(message.hasPrefix("multimodal_rejected:"))
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 400)
        } catch {
            Issue.record("expected MultiModelBatchSchedulerEngineError, got \(error)")
        }
        #expect(engine.submitted.isEmpty)
        // A deterministic client shape is not a v2 refusal — no ERROR event.
        #expect(
            telemetry.events.allSatisfy {
                $0.fields?["operation"]?.description != "engine_v2_vision_refusal"
            })
    }

    @Test("injected unsupportedMedia maps to deterministic 400 without refusal telemetry")
    func unsupportedVideoMapsTo400() async throws {
        let engine = VisionScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine)
        let telemetry = VisionTelemetrySink()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in
                throw EngineV2VisionPrefillError.unsupportedMedia(
                    "Qwen3-VL video media is not production-proven")
            },
            emitTelemetry: telemetry.callback())
        let router = makeRoutingEngine(
            container: makeStubContainer(), bridge: bridge, plumbing: plumbing)

        do {
            _ = try await collectContent(
                try await router.streamChatCompletion(request: imageRequest()))
            Issue.record("expected multimodalRejected throw")
        } catch let error as MultiModelBatchSchedulerEngineError {
            guard case .multimodalRejected(let message) = error else {
                Issue.record("expected .multimodalRejected, got \(error)")
                return
            }
            #expect(message.contains("video media is not production-proven"))
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 400)
        }
        #expect(engine.submitted.isEmpty)
        #expect(
            telemetry.events.allSatisfy {
                $0.fields?["operation"]?.description != "engine_v2_vision_refusal"
            })
    }

    @Test("the processor refusing the media itself is the deterministic 400, not a refusal",
          arguments: [
            VLMError.imageProcessingFailure("Height: 16 must be larger than factor: 32"),
            .noVideoTrackFound, .videoNotDecodable, .singleImageAllowed,
          ])
    func processorMediaFaultMapsTo400(fault: VLMError) async throws {
        let (gate, budget) = makeBudgetedVisionGate()
        let engine = VisionScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine, kvBudget: budget)
        let telemetry = VisionTelemetrySink()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in throw fault }, emitTelemetry: telemetry.callback())
        let router = makeRoutingEngine(
            container: makeStubContainer(), bridge: bridge, plumbing: plumbing, visionGate: gate)

        do {
            _ = try await collectContent(
                try await router.streamChatCompletion(request: imageRequest()))
            Issue.record("expected multimodalRejected throw")
        } catch let error as MultiModelBatchSchedulerEngineError {
            guard case .multimodalRejected(let message) = error else {
                Issue.record("expected .multimodalRejected, got \(error)")
                return
            }
            #expect(message.hasPrefix("multimodal_rejected:"))
            // Processor text carries the media's dimensions; the answer does not.
            #expect(!message.contains("16"))
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 400)
        }
        #expect(engine.submitted.isEmpty)
        #expect(await budget.outstandingReservedBytes() == 0)
        #expect(
            telemetry.events.allSatisfy {
                $0.fields?["operation"]?.description != "engine_v2_vision_refusal"
            })
    }

    /// The real ingest and the real Qwen4 processor, over the image sizes a
    /// request can send: an aspect ratio above 200:1 is the request's 400 every
    /// time, and the slot then serves an image at the limit.
    @Test("an image above the aspect limit is a 400 every time and leaves the slot serving",
          arguments: [(6432, 32), (32, 6432)])
    func imageAboveTheAspectLimitLeavesTheSlotServing(width: Int, height: Int) async throws {
        let (gate, budget) = makeBudgetedVisionGate()
        let engine = VisionScriptedEngine(script: .stream([
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 6, completionTokens: 0))
        ]))
        let telemetry = VisionTelemetrySink()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, request, controls in
                let input = try await MediaIngest.buildUserInput(
                    from: request, templateControls: controls, preserveTemplateFields: true,
                    modelType: "qwen4_moe")
                _ = try await Qwen4MediaDimensionFixture.processor().prepare(input: input)
                return makePreparedSubmission().submission
            },
            emitTelemetry: telemetry.callback())
        let router = makeRoutingEngine(
            container: makeStubContainer(), bridge: makeBridge(engine: engine, kvBudget: budget),
            plumbing: plumbing, visionGate: gate)
        func image(_ width: Int, _ height: Int) throws -> OpenAIChatCompletionRequest {
            let png = try Qwen4ImageReservationTests.png(width: width, height: height)
            return imageRequest(parts: [
                .text("what is this?"), .imageURL("data:image/png;base64," + png.base64EncodedString()),
            ])
        }

        let refused = try image(width, height)
        for _ in 0 ..< 15 {
            do {
                _ = try await collectContent(try await router.streamChatCompletion(request: refused))
                Issue.record("a \(width) x \(height) image was accepted")
            } catch {
                let failure = ProviderLoop.sanitizedInferenceFailure(from: error, phase: .streamStart)
                #expect(failure.code == .invalidMedia && failure.statusCode == 400, "\(error)")
            }
        }
        #expect(engine.submitted.isEmpty)
        #expect(await budget.outstandingReservedBytes() == 0)
        #expect(
            telemetry.events.allSatisfy {
                $0.fields?["operation"]?.description != "engine_v2_vision_refusal"
            })

        let limit = try width > height ? image(6400, 32) : image(32, 6400)
        _ = try await collectContent(try await router.streamChatCompletion(request: limit))
        #expect(engine.submitted.count == 1)
    }

    @Test("a processor configuration fault stays a retriable construction refusal")
    func processorConfigurationFaultStaysARefusal() async throws {
        let engine = VisionScriptedEngine(script: .stream([]))
        let telemetry = VisionTelemetrySink()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in
                throw VLMError.processing("Invalid Qwen media processor geometry or normalization")
            },
            emitTelemetry: telemetry.callback())
        let router = makeRoutingEngine(
            container: makeStubContainer(), bridge: makeBridge(engine: engine), plumbing: plumbing)

        do {
            _ = try await collectContent(
                try await router.streamChatCompletion(request: imageRequest()))
            Issue.record("expected mediaPreparationRefused throw")
        } catch let error as MultiModelBatchSchedulerEngineError {
            guard case .mediaPreparationRefused = error else {
                Issue.record("expected .mediaPreparationRefused, got \(error)")
                return
            }
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 503)
        }
        #expect(engine.submitted.isEmpty)
        let refusals = telemetry.events.filter {
            $0.fields?["operation"]?.description == "engine_v2_vision_refusal"
        }
        #expect(refusals.count == 1)
        #expect(refusals.first?.fields?["error_class"]?.description.contains("VLMError") == true)
    }

    @Test("clientFault answers exactly the media faults of the closed processor vocabulary")
    func clientFaultClassifiesEveryProcessorError() {
        let mediaFaults: [VLMError] = [
            .imageProcessingFailure("x"), .noVideoTrackFound, .videoNotDecodable, .imageRequired,
            .singleImageAllowed, .singleVideoAllowed, .singleMediaTypeAllowed,
            .mediaPlaceholderMismatch("x"),
        ]
        for fault in mediaFaults {
            #expect(EngineV2VisionPrefill.clientFault(for: fault) != nil, "\(fault)")
        }
        let constructionFailures: [any Error] = [
            VLMError.processing("x"), VLMError.maskRequired,
            EngineV2VisionPrefillError.towerBudgetExceeded(.device, "x"),
            EngineV2VisionPrefillError.towerBudgetExceeded(.operatorLimit, "x"),
            EngineV2VisionPrefillError.towerFault(stage: "x"),
            EngineV2VisionPrefillError.invalidVisionGrid(mediaIndex: 0),
            EngineV2VisionPrefillError.unexpectedTrailingPlaceholders(kind: .image, count: 1),
            EngineV2VisionPrefillError.placeholderRunTooShort(kind: .image, mediaIndex: 0, expected: 4),
        ]
        for error in constructionFailures {
            #expect(EngineV2VisionPrefill.clientFault(for: error) == nil, "\(error)")
        }
        #expect(
            EngineV2VisionPrefill.clientFault(for: EngineV2VisionPrefillError.noProcessedMedia)
                != nil)
        #expect(
            EngineV2VisionPrefill.clientFault(for: EngineV2VisionPrefillError.unsupportedMedia("x"))
                == .multimodalRejected("multimodal_rejected: x"))
    }

    @Test("vision plumbing receives out-of-band reasoning effort")
    func visionPlumbingReceivesReasoningEffort() async throws {
        let engine = VisionScriptedEngine(script: .stream([
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 6, completionTokens: 0))
        ]))
        let bridge = makeBridge(engine: engine)
        let (prepared, _) = makePreparedSubmission()
        final class EffortBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String?
            func set(_ newValue: String?) { lock.withLock { value = newValue } }
            func get() -> String? { lock.withLock { value } }
        }
        let effort = EffortBox()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, templateControls in
                effort.set(templateControls.reasoningEffort)
                return prepared
            }, emitTelemetry: { _ in })
        let router = makeRoutingEngine(
            container: makeStubContainer(), bridge: bridge, plumbing: plumbing,
            templateControls: .init(reasoningEffort: "medium"))

        _ = try await collectContent(
            try await router.streamChatCompletion(request: imageRequest()))
        #expect(effort.get() == "medium")
    }

    @Test("refusal on a video request tags media_kind video")
    func refusalTagsVideoKind() async throws {
        struct PrepFailure: Error {}
        let engine = VisionScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine)
        let telemetry = VisionTelemetrySink()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in throw PrepFailure() },
            emitTelemetry: telemetry.callback()
        )
        let router = makeRoutingEngine(
            container: makeStubContainer(),
            bridge: bridge, plumbing: plumbing)

        let request = imageRequest(parts: [
            .text("what happens in this clip?"), .videoURL(tinyMP4DataURI),
        ])
        do {
            _ = try await collectContent(
                try await router.streamChatCompletion(request: request))
            Issue.record("expected mediaPreparationRefused throw")
        } catch let error as MultiModelBatchSchedulerEngineError {
            guard case .mediaPreparationRefused(let message) = error else {
                Issue.record("expected .mediaPreparationRefused, got \(error)")
                return
            }
            #expect(message.contains("media=video"))
        } catch {
            Issue.record("expected MultiModelBatchSchedulerEngineError, got \(error)")
        }
        let refusals = telemetry.events.filter {
            $0.fields?["operation"]?.description == "engine_v2_vision_refusal"
        }
        #expect(refusals.count == 1)
        #expect(refusals.first?.fields?["media_kind"]?.description == "video")
    }

    @Test("non-bridged slot fails LOUD on media (no legacy wrapper path left)")
    func nonBridgedSlotFailsLoud() async throws {
        // ONE ENGINE (v0.7.5): the legacy VLM wrapper stream is deleted.
        // Every production slot carries a v2 bridge, so a media request on a
        // bridge-less slot is a wiring bug — a hard internal error (500-
        // shaped generationFailed), never a silent legacy serve. The
        // preparer must not be consulted on the way to the backstop.
        let counter = PrepareCallCounter()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in
                counter.increment()
                throw VisionStubProcessorError()
            },
            emitTelemetry: { _ in }
        )
        let router = makeRoutingEngine(
            container: makeStubContainer(),
            bridge: nil, plumbing: plumbing)
        do {
            _ = try await collectContent(
                try await router.streamChatCompletion(request: imageRequest()))
            Issue.record("expected generationFailed throw")
        } catch let error as MultiModelBatchSchedulerEngineError {
            guard case .generationFailed(let message) = error else {
                Issue.record("expected .generationFailed, got \(error)")
                return
            }
            #expect(message.contains("no serving engine for media"))
        }
        #expect(counter.count == 0)
    }

    @Test("video request on a bridged slot routes through v2 with media_kind tagged")
    func videoRoutesThroughV2() async throws {
        let engine = VisionScriptedEngine(
            script: .stream([
                .delta(text: "A gray clip.", tokens: [10, 11], logprobs: nil),
                .finished(reason: .stop, usage: CBv2Usage(promptTokens: 6, completionTokens: 2)),
            ]))
        let telemetry = VisionTelemetrySink()
        let bridge = makeBridge(engine: engine, telemetry: telemetry)
        let (prepared, _) = makePreparedSubmission(mediaKind: .video)
        let counter = PrepareCallCounter()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in
                counter.increment()
                return prepared
            },
            emitTelemetry: { _ in }
        )
        let router = makeRoutingEngine(
            container: makeStubContainer(),
            bridge: bridge, plumbing: plumbing)

        // A pre-release draft gated video to legacy here; v0.7.5 routes it
        // through the engine.
        let request = imageRequest(parts: [
            .text("what happens in this clip?"), .videoURL(tinyMP4DataURI),
        ])
        let content = try await collectContent(
            try await router.streamChatCompletion(request: request))
        #expect(content == "A gray clip.")
        #expect(counter.count == 1)

        let submitted = try #require(engine.submitted.first)
        #expect(submitted.promptTokens == prepared.promptTokens)
        #expect(try #require(submitted.multimodal).spans == prepared.spans)

        // The routing site threads the prepared submission's media kind
        // into the bridge's engagement INFO.
        let visionEvents = telemetry.events.filter {
            $0.fields?["operation"]?.description == "engine_v2_vision"
        }
        #expect(visionEvents.count == 1)
        #expect(visionEvents.first?.fields?["media_kind"]?.description == "video")
    }

    @Test("MediaError from the single v2 preparer remains a pre-stream 4xx")
    func garbageVideoRejectedByPreparer() async throws {
        let engine = VisionScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine)
        let counter = PrepareCallCounter()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, request, _ in
                counter.increment()
                _ = try await MediaIngest.buildUserInput(from: request)
                throw VisionStubProcessorError()
            },
            emitTelemetry: { _ in }
        )
        let router = makeRoutingEngine(
            container: makeStubContainer(),
            bridge: bridge, plumbing: plumbing)
        // The production preparer owns decode and model preparation in one
        // pass. Its MediaError must escape this async-throws call before a
        // stream is returned, and the engine must stay untouched.
        let request = imageRequest(parts: [
            .imageURL(tinyPNGDataURI), .videoURL("data:video/mp4;base64,AAAA"),
        ])
        do {
            _ = try await collectContent(
                try await router.streamChatCompletion(request: request))
            Issue.record("expected MediaError throw")
        } catch let error as MediaIngest.MediaError {
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 400)
        } catch {
            Issue.record("expected MediaError, got \(error)")
        }
        #expect(counter.count == 1)
        #expect(engine.submitted.isEmpty)
    }

    @Test("text request on a bridged VLM slot stays on the text path (multimodal nil)")
    func textRequestUnaffected() async throws {
        let engine = VisionScriptedEngine(
            script: .stream([
                .delta(text: "hello", tokens: [10], logprobs: nil),
                .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
            ]))
        let bridge = makeBridge(engine: engine)
        let counter = PrepareCallCounter()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in
                counter.increment()
                throw VisionStubProcessorError()
            },
            emitTelemetry: { _ in }
        )
        let router = makeRoutingEngine(
            container: makeStubContainer(),
            bridge: bridge, plumbing: plumbing)
        let request = OpenAIChatCompletionRequest(
            model: "test/vlm-stub",
            messages: [OpenAIChatMessage(role: .user, content: .text("hi"))],
            temperature: 0,
            maxTokens: 8
        )
        let content = try await collectContent(
            try await router.streamChatCompletion(request: request))
        #expect(content == "hello")
        #expect(counter.count == 0)
        let submitted = try #require(engine.submitted.first)
        #expect(submitted.multimodal == nil)
    }

    @Test("cancel during vision construction propagates as cancellation (499), not refusal or 500")
    func cancelDuringVisionConstructionPropagatesCancellation() async throws {
        // The consumer cancelled while the vision features were being built
        // (handleCancellation cancels the request task; the preparer's
        // container/tokenizer work observes it as CancellationError). The
        // routing seam must NOT burn a refusal ERROR or reject the request
        // — it releases and rethrows — and the handler-side mapping must
        // report the canonical cancellation (499), never a 500
        // .inferenceError (which would count as a provider fault and trip
        // the (provider, model) 5xx routing cooldown for a client's own
        // cancel).
        let (gate, budget) = makeBudgetedVisionGate()
        let engine = VisionScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine, kvBudget: budget)
        let telemetry = VisionTelemetrySink()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in
                #expect(!budget.serviceBudget.deadlineWork(modelID: "test/vlm-stub", epoch: "fixture").known)
                #expect(budget.serviceBudget.usedFraction == 0)
                throw CancellationError()
            },
            emitTelemetry: telemetry.callback()
        )
        let releaseCount = PrepareCallCounter()
        let container = makeStubContainer()
        let router = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "test/vlm-stub": .init(
                        tokenizer: TokenizerHandle(VisionStubTokenizer()),
                        modelType: "gemma4",
                        container: container,
                        isVLM: true,
                        engineV2Bridge: bridge,
                        visionGate: gate)
                ]
            },
            releaseModel: { @Sendable _ in releaseCount.increment() },
            defaultMaxTokens: 64,
            engineV2Vision: plumbing
        )

        do {
            _ = try await collectContent(
                try await router.streamChatCompletion(request: imageRequest()))
            Issue.record("expected CancellationError throw")
        } catch is CancellationError {
            // Handler-side contract: the pre-stream catch reports this as
            // the canonical cancellation, and the generic mapper backstops
            // every other call site with 499 — never 500.
            #expect(ProviderLoop.mapInferenceErrorToStatus(CancellationError()) == 499)
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }

        // No refusal ERROR (this was not a v2 failure), engine untouched
        // (never submitted), model reservation released exactly once, and
        // the vision memory reservation fully released.
        #expect(
            telemetry.events.allSatisfy {
                $0.fields?["operation"]?.description != "engine_v2_vision_refusal"
            })
        #expect(engine.submitted.isEmpty)
        #expect(releaseCount.count == 1)
        #expect(await budget.outstandingReservedBytes() == 0)
        #expect(budget.serviceBudget.deadlineWork(modelID: "test/vlm-stub", epoch: "fixture").known)
    }

    @Test("engine-side CBv2MultimodalError surfaces as .multimodalRejected → 400")
    func engineMultimodalRejectionMapsTo400() async throws {
        let engine = VisionScriptedEngine(
            script: .throwOnSubmit(CBv2MultimodalError.invalidSpans("test detail")))
        let bridge = makeBridge(engine: engine)
        let (prepared, _) = makePreparedSubmission()
        let plumbing = EngineV2VisionPlumbing(
            prepare: { _, _, _ in prepared },
            emitTelemetry: { _ in }
        )
        let router = makeRoutingEngine(
            container: makeStubContainer(),
            bridge: bridge, plumbing: plumbing)

        do {
            _ = try await collectContent(
                try await router.streamChatCompletion(request: imageRequest()))
            Issue.record("expected multimodalRejected throw")
        } catch let error as MultiModelBatchSchedulerEngineError {
            guard case .multimodalRejected(let message) = error else {
                Issue.record("expected .multimodalRejected, got \(error)")
                return
            }
            #expect(message.hasPrefix("multimodal_rejected:"))
            #expect(message.contains("test detail"))
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 400)
        }
    }
}

// MARK: - Error-message mapping units

@Suite("CBv2MultimodalError → multimodal_rejected mapping")
struct MultimodalErrorMappingTests {

    @Test("every CBv2MultimodalError case maps to the multimodal_rejected prefix")
    func admissionMessages() {
        let cases: [CBv2MultimodalError] = [
            .unsupportedModel("m"),
            .unsupportedBackend("b"),
            .invalidSpans("s"),
            .spanTooLong(blockTokens: 560, maxBatchedTokensPerStep: 512),
            .embeddingMismatch("e"),
        ]
        for error in cases {
            let message = EngineV2Translation.admissionErrorMessage(for: error)
            #expect(
                message.hasPrefix(EngineV2Translation.multimodalRejectedPrefix),
                Comment(rawValue: "case \(error) mapped to \(message)"))
            // And the round trip: message → typed error → 400.
            let typed = MultiModelBatchSchedulerEngineError.fromSchedulerMessage(message)
            guard case .multimodalRejected = typed else {
                Issue.record("expected .multimodalRejected for \(message), got \(typed)")
                continue
            }
            #expect(ProviderLoop.mapInferenceErrorToStatus(typed) == 400)
        }
    }

    @Test("spanTooLong carries both figures in the message")
    func spanTooLongMessage() {
        let message = EngineV2Translation.admissionErrorMessage(
            for: CBv2MultimodalError.spanTooLong(
                blockTokens: 560, maxBatchedTokensPerStep: 512))
        #expect(message.contains("560"))
        #expect(message.contains("512"))
    }

    @Test("capacity errors are unaffected by the new prefix check")
    func capacityErrorsUnchanged() {
        let message = EngineV2Translation.admissionErrorMessage(
            for: CBv2KVError.capacityExhausted(needed: 100, available: 10))
        let typed = MultiModelBatchSchedulerEngineError.fromSchedulerMessage(message)
        #expect(typed == .tokenBudgetExhausted(message))
    }
}
