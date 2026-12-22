// Copyright © 2026 Eigen Labs.
//
// Gemma 4 media preparation on its own GPU stream
// (`EngineV2VisionPrefill.onMediaPrepStream`), opted in with
// `DARKBLOOM_GEMMA_MEDIA_PREP_STREAM` (off by default). These tests drive the
// serving entry point, `EngineV2VisionPrefill.prepare`, over a tiny synthetic
// Gemma 4 wrapper whose processor records the stream it runs on, so the real
// SigLIP tower, projector and span carving run with no model weights.

import Foundation
import MLX
@testable import MLXLMCommon
import MLXLMServer
import MLXNN
import MLXVLM
import Testing

@testable import ProviderCore

// A real, round-trip-verified 1x1 PNG (red pixel), as in MediaIngestTests. The
// recording processor below replaces the processed media, so the image only
// has to decode.
let gemmaMediaPrepStreamPNGDataURI =
    "data:image/png;base64,"
    + "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAAAXNSR0IArs4c6QAAAERl"
    + "WElmTU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAA6ABAAMAAAABAAEAAKACAAQAAAAB"
    + "AAAAAaADAAQAAAABAAAAAQAAAAD5Ip3+AAAADElEQVQIHWP4z8AAAAMBAQBb2/lEAAAA"
    + "AElFTkSuQmCC"

/// A two-layer Gemma 4 wrapper with a one-layer tower: 8-pixel patches,
/// 2 x 2 pooling and four soft tokens per image.
func gemmaMediaPrepStreamWrapper() throws -> MLXVLM.Gemma4 {
    let data = Data(
        """
        {
          "model_type": "gemma4",
          "text_config": {
            "hidden_size": 32,
            "num_hidden_layers": 2,
            "num_attention_heads": 2,
            "num_key_value_heads": 1,
            "head_dim": 8,
            "global_head_dim": 8,
            "intermediate_size": 64,
            "vocab_size": 128,
            "sliding_window": 16,
            "layer_types": ["sliding_attention", "full_attention"],
            "tie_word_embeddings": true,
            "hidden_size_per_layer_input": 0,
            "vocab_size_per_layer_input": 0,
            "num_kv_shared_layers": 0,
            "use_double_wide_mlp": false,
            "enable_moe_block": false,
            "use_bidirectional_attention": "vision"
          },
          "vision_config": {
            "hidden_size": 16,
            "intermediate_size": 32,
            "num_hidden_layers": 1,
            "num_attention_heads": 2,
            "num_key_value_heads": 2,
            "head_dim": 8,
            "patch_size": 8,
            "position_embedding_size": 64,
            "default_output_length": 4,
            "pooling_kernel_size": 2
          }
        }
        """.utf8)
    return MLXVLM.Gemma4(try JSONDecoder().decode(MLXVLM.Gemma4Configuration.self, from: data))
}

/// Returns one 32 x 32 image, or a two-frame 32 x 32 video (16 patches each,
/// pooled to four soft tokens per image or frame), and records whether each
/// call ran on the process default GPU stream.
private final class StreamRecordingGemmaProcessor: UserInputProcessor, @unchecked Sendable {
    private let lock = NSLock()
    private var _onProcessDefaultStream: [Bool] = []
    private let placeholder: Int
    private let video: Bool

    static let side = 32
    static let softTokens = 4
    static let videoFrames = 2

    struct NoVideoPlaceholder: Error {}

    init(wrapper: MLXVLM.Gemma4, video: Bool) throws {
        self.video = video
        if video {
            guard let id = wrapper.videoPlaceholderTokenId else { throw NoVideoPlaceholder() }
            placeholder = id
        } else {
            placeholder = wrapper.imagePlaceholderTokenId
        }
    }

    var onProcessDefaultStream: [Bool] { lock.withLock { _onProcessDefaultStream } }

    /// One placeholder run per image or frame; frames are separated, as the
    /// processor's per-frame blocks are.
    var promptTokens: [Int] {
        let run = Array(repeating: placeholder, count: Self.softTokens)
        return video ? [5] + run + [7] + run + [6] : [5] + run + [6]
    }

    func prepare(input: UserInput) async throws -> LMInput {
        let onDefault = MLXProcessStreams.isOnDefaultGPUStream
        lock.withLock { _onProcessDefaultStream.append(onDefault) }
        let frames = video ? Self.videoFrames : 1
        let count = frames * 3 * Self.side * Self.side
        let pixels = MLXArray(
            (0 ..< count).map { Float(($0 * 37) % 101) / 101 }, [frames, 3, Self.side, Self.side])
        let grids = Array(repeating: THW(1, Self.side, Self.side), count: frames)
        let tokens = promptTokens
        let text = LMInput.Text(tokens: MLXArray(tokens.map { Int32($0) }).reshaped(1, tokens.count))
        if video {
            return LMInput(text: text, video: .init(pixels: pixels, frames: grids))
        }
        return LMInput(text: text, image: .init(pixels: pixels, frames: grids))
    }
}

private struct GemmaMediaPrepStreamFixture {
    let container: ModelContainer
    let processor: StreamRecordingGemmaProcessor
    let request: OpenAIChatCompletionRequest

    init(video: Bool = false) throws {
        let wrapper = try gemmaMediaPrepStreamWrapper()
        // Materialize the toy weights here, so no lazy initializer graph on
        // the default stream enters the first preparation.
        eval(wrapper)
        processor = try StreamRecordingGemmaProcessor(wrapper: wrapper, video: video)
        container = ModelContainer(
            context: ModelContext(
                configuration: ModelConfiguration(id: "tiny/gemma-media-prep-stream"),
                model: wrapper, processor: processor, tokenizer: StubBridgeTokenizer()))
        let imagePart: [String: Any] = [
            "type": "image_url", "image_url": ["url": gemmaMediaPrepStreamPNGDataURI],
        ]
        let message: [String: Any] = [
            "role": "user",
            "content": [["type": "text", "text": "describe"], imagePart] as [Any],
        ]
        let object: [String: Any] = [
            "model": "tiny/gemma-media-prep-stream", "max_tokens": 4, "messages": [message],
        ]
        let body = try JSONSerialization.data(withJSONObject: object)
        request = try ProviderLoop.decodeOpenAIRequest(body, modelType: "gemma4")
    }

    /// The serving call: no override, both switches read from `environment`.
    func prepare(environment: [String: String]) async throws -> EngineV2VisionPrefill.PreparedSubmission {
        try await EngineV2VisionPrefill.prepare(
            container: container, request: request, environment: environment)
    }

    /// The serving call as production makes it: the process environment.
    func prepareWithProcessEnvironment() async throws -> EngineV2VisionPrefill.PreparedSubmission {
        try await EngineV2VisionPrefill.prepare(container: container, request: request)
    }
}

private let gemmaKey = EngineV2VisionPrefill.gemmaMediaPrepStreamEnvironmentKey
private let sharedKey = EngineV2VisionPrefill.mediaPrepStreamEnvironmentKey

private func bytes(_ array: MLXArray) -> Data {
    array.asData(access: .copy).data
}

/// The own-stream submissions match the default-stream one byte for byte, read
/// on the default stream after the own stream was released.
private func expectIdentical(
    _ ownStream: [EngineV2VisionPrefill.PreparedSubmission],
    to shared: EngineV2VisionPrefill.PreparedSubmission
) {
    for submission in ownStream {
        #expect(submission.promptTokens == shared.promptTokens)
        #expect(submission.spans == shared.spans)
        #expect(submission.spanKinds == shared.spanKinds)
        #expect(submission.mediaKind == shared.mediaKind)
        #expect(submission.embeddings.count == shared.embeddings.count)
        for (a, b) in zip(submission.embeddings, shared.embeddings) {
            #expect(a.shape == b.shape && a.dtype == b.dtype)
            #expect(bytes(a * 2) == bytes(b * 2))
            #expect(bytes(a) == bytes(b))
        }
    }
}

@Suite("Gemma 4 media preparation stream", .serialized)
struct GemmaMediaPrepStreamTests {
    init() {
        // The tiny tower evaluates MLX arrays on the GPU.
        _ = LiveInferenceFixtures.ensureMetallibColocated()
    }

    @Test("an opted-in Gemma 4 wrapper prepares media off the process default GPU stream")
    func optedInGemmaPreparesOnItsOwnStream() async throws {
        let fixture = try GemmaMediaPrepStreamFixture()
        let prepared = try await fixture.prepare(environment: [gemmaKey: "1"])

        #expect(fixture.processor.onProcessDefaultStream == [false])
        #expect(prepared.promptTokens == fixture.processor.promptTokens)
        #expect(prepared.spans.count == 1 && prepared.spans.first?.length == 4)
        #expect(prepared.embeddings.count == 1 && prepared.embeddings.first?.shape == [1, 4, 32])
        #expect(prepared.attention == .bidirectionalSpans && prepared.positionState == nil)
        #expect(prepared.mediaKind == .image)
    }

    @Test("with the variable unset, Gemma 4 keeps the process default GPU stream")
    func defaultKeepsTheDefaultStream() async throws {
        try #require(
            ProcessInfo.processInfo.environment[gemmaKey] == nil,
            "the test process must not set the variable")
        let fixture = try GemmaMediaPrepStreamFixture()
        _ = try await fixture.prepareWithProcessEnvironment()

        #expect(fixture.processor.onProcessDefaultStream == [true])
    }

    @Test("the switch reaches prepare: on words opt in; 0, other values and the shared off word do not")
    func environmentSwitchReachesPrepare() async throws {
        let fixture = try GemmaMediaPrepStreamFixture()
        let environments: [[String: String]] = [
            [gemmaKey: "1"], [gemmaKey: " ON "], [gemmaKey: "true"], [gemmaKey: "yes"],
            [gemmaKey: "0"], [gemmaKey: "2"], [gemmaKey: ""], [:],
            [gemmaKey: "1", sharedKey: "0"],
        ]
        for environment in environments {
            _ = try await fixture.prepare(environment: environment)
        }

        #expect(
            fixture.processor.onProcessDefaultStream
                == [false, false, false, false, true, true, true, true, true])
    }

    @Test("image embeddings and spans are byte-identical on either stream")
    func ownStreamIsByteIdentical() async throws {
        let fixture = try GemmaMediaPrepStreamFixture()
        let own = try await fixture.prepare(environment: [gemmaKey: "1"])
        let ownAgain = try await fixture.prepare(environment: [gemmaKey: "1"])
        let shared = try await fixture.prepare(environment: [:])

        #expect(fixture.processor.onProcessDefaultStream == [false, false, true])
        #expect(MLXProcessStreams.isOnDefaultGPUStream)
        #expect(shared.embeddings.count == 1)
        expectIdentical([own, ownAgain], to: shared)
    }

    @Test("video frames take the same stream and keep their bytes")
    func videoFramesOnTheOwnStream() async throws {
        let fixture = try GemmaMediaPrepStreamFixture(video: true)
        let own = try await fixture.prepare(environment: [gemmaKey: "1"])
        let shared = try await fixture.prepare(environment: [:])

        #expect(fixture.processor.onProcessDefaultStream == [false, true])
        #expect(own.mediaKind == .video)
        #expect(own.spans.map(\.length) == [4, 4])
        #expect(own.spanKinds == [.video, .video])
        #expect(own.embeddings.map(\.shape) == [[1, 4, 32], [1, 4, 32]])
        expectIdentical([own], to: shared)
    }

    /// Qwen 3.5-family selection under the opt-in is checked in
    /// `QwenMediaPrepStreamTests.onlyQwen35Wrappers`, beside its fixture.
    @Test("three images evaluated one at a time have the bytes of one run")
    func imageByImageIsByteIdentical() throws {
        let side = StreamRecordingGemmaProcessor.side
        let pixels = MLXArray(
            (0 ..< 3 * 3 * side * side).map { Float(($0 * 37) % 101) / 101 }, [3, 3, side, side])
        let wrapper = try gemmaMediaPrepStreamWrapper()
        eval(wrapper, pixels)
        func features(imageByImage: Bool) throws -> [Data] {
            try MLX.withError { mlxErrors in
                let features = wrapper.perImageVisionFeatures(
                    pixels: pixels, frames: Array(repeating: THW(1, side, side), count: 3))
                try EngineV2VisionPrefill.evaluateGemmaFeatures(
                    features, mlxErrors: mlxErrors, imageByImage: imageByImage)
                return features.map(bytes)
            }
        }
        let (separate, together) = (try features(imageByImage: true), try features(imageByImage: false))
        #expect(separate.count == 3 && Set(separate).count == 3)
        #expect(separate == together)
    }

    @Test("DARKBLOOM_GEMMA_IMAGE_BY_IMAGE is on by default on an M5 Ultra only, and reaches the provider job")
    func imageByImageSwitch() {
        let key = GemmaImageByImage.environmentKey
        #expect(key == "DARKBLOOM_GEMMA_IMAGE_BY_IMAGE")
        #expect(GemmaImageByImage.isEnabled(environment: [:], gpu: "applegpu_g17d")
            == ImagePreparationDefault.onWhereMeasured)
        for gpu in ["applegpu_g17s", "applegpu_g15d", nil] as [String?] {
            #expect(!GemmaImageByImage.isEnabled(environment: [:], gpu: gpu))
            #expect(GemmaImageByImage.isEnabled(environment: [key: "1"], gpu: gpu))
        }
        #expect(!GemmaImageByImage.isEnabled(environment: [key: "0"], gpu: "applegpu_g17d"))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"]) == [key: "0"])
    }

    @Test("Gemma 4 prepares on its own stream only when opted in")
    func gemmaOnlyWhenOptedIn() throws {
        let gemma = try gemmaMediaPrepStreamWrapper()
        #expect(!EngineV2VisionPrefill.preparesOnOwnStream(gemma))
        #expect(!EngineV2VisionPrefill.preparesOnOwnStream(gemma, gemma4OptedIn: false))
        #expect(EngineV2VisionPrefill.preparesOnOwnStream(gemma, gemma4OptedIn: true))
        #expect(!EngineV2VisionPrefill.preparesOnOwnStream(NSObject(), gemma4OptedIn: true))
    }

    @Test("DARKBLOOM_GEMMA_MEDIA_PREP_STREAM is off by default and on only for the on words")
    func environmentSwitch() {
        #expect(gemmaKey == "DARKBLOOM_GEMMA_MEDIA_PREP_STREAM")
        #expect(!EngineV2VisionPrefill.gemmaMediaPrepStreamEnabled(environment: [:]))
        for on in ["1", "on", "true", "yes", " On ", "YES"] {
            #expect(EngineV2VisionPrefill.gemmaMediaPrepStreamEnabled(environment: [gemmaKey: on]), "\(on)")
        }
        for off in ["0", "off", "false", "no", "", "2", "enabled"] {
            #expect(!EngineV2VisionPrefill.gemmaMediaPrepStreamEnabled(environment: [gemmaKey: off]), "\(off)")
        }
    }

    @Test("the switch reaches the launchd provider job, not the watchdog")
    func switchIsForwardedToTheProviderJob() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(gemmaKey))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(gemmaKey))
        let out = LaunchAgent.passthroughEnvironment(from: [gemmaKey: "1", "UNRELATED_SECRET": "excluded"])
        #expect(out == [gemmaKey: "1"])
        #expect(EngineV2VisionPrefill.gemmaMediaPrepStreamEnabled(environment: out))
    }

    /// The mechanism, timed: work queued on the default GPU stream (as a busy
    /// engine's steps are) delays shared-stream media preparation by its whole
    /// length and own-stream preparation by little. GPU timing, so opt-in.
    @Test(
        "opted-in Gemma 4 media preparation does not wait for work queued on the default stream",
        .enabled(
            if: ProcessInfo.processInfo.environment["DARKBLOOM_LIVE_MLX_TESTS"] == "1",
            "set DARKBLOOM_LIVE_MLX_TESTS=1 to time media preparation against a busy default stream")
    )
    func ownStreamDoesNotQueueBehindTheDefaultStream() async throws {
        let fixture = try GemmaMediaPrepStreamFixture()
        _ = try await fixture.prepare(environment: [gemmaKey: "1"])
        _ = try await fixture.prepare(environment: [:])

        let side = 2048
        let matrix = MLXRandom.normal([side, side]) * (1 / Float(side).squareRoot())
        eval(matrix)
        func load(_ count: Int) -> MLXArray {
            var x = matrix
            for _ in 0 ..< count { x = matmul(x, matrix) }
            return x
        }
        let clock = ContinuousClock()
        let calibrationStart = clock.now
        eval(load(32))
        let perStep = (clock.now - calibrationStart) / 32
        let steps = max(64, Int((Duration.seconds(2) / perStep).rounded()))

        for ownStream in [true, false, true, false] {
            let queued = load(steps)
            let loadStart = clock.now
            asyncEval(queued)
            let prepStart = clock.now
            _ = try await fixture.prepare(environment: ownStream ? [gemmaKey: "1"] : [:])
            let prep = clock.now - prepStart
            eval(queued)
            let remaining = clock.now - prepStart
            print(
                "gemma media prep on \(ownStream ? "its own" : "the default") stream: \(prep); "
                    + "default-stream work left at its start: \(remaining) "
                    + "(queued in \(prepStart - loadStart), \(steps) steps)")
            if ownStream {
                #expect(prep < remaining / 4)
            } else {
                #expect(prep > remaining / 2)
            }
        }
    }
}
