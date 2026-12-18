// Copyright © 2026 Eigen Labs.
//
// A prompt whose image placeholder runs do not pair with its images is the
// request's own fault: `EngineV2VisionPrefill.prepare` refuses it as a 400,
// never as a retriable construction refusal. Driven over the tiny synthetic
// Gemma 4 wrapper of `GemmaMediaPrepStreamTests`, whose processor (like the
// real one) does not count placeholders.

import Foundation
import MLX
@testable import MLXLMCommon
import MLXLMServer
import MLXVLM
import Testing

@testable import ProviderCore

/// One 32 x 32 image's pixels and a prompt with `runs` image placeholder runs
/// of four soft tokens: more than one when message text carries its own image
/// placeholder, none when nothing placed the image.
private struct PlaceholderRunsProcessor: UserInputProcessor {
    let placeholder: Int
    let runs: Int

    func prepare(input: UserInput) async throws -> LMInput {
        let side = 32
        let pixels = MLXArray(
            (0 ..< 3 * side * side).map { Float(($0 * 37) % 101) / 101 }, [1, 3, side, side])
        var tokens = [5]
        for _ in 0 ..< runs { tokens += Array(repeating: placeholder, count: 4) + [7] }
        tokens.append(6)
        let text = LMInput.Text(tokens: MLXArray(tokens.map { Int32($0) }).reshaped(1, tokens.count))
        return LMInput(text: text, image: .init(pixels: pixels, frames: [THW(1, side, side)]))
    }
}

@Suite("Media placeholder pairing", .serialized)
struct MediaPlaceholderPairingTests {
    init() {
        // The tiny tower evaluates MLX arrays on the GPU.
        _ = LiveInferenceFixtures.ensureMetallibColocated()
    }

    /// One user message with one image, prepared through the serving entry point.
    private func prepare(runs: Int) async throws -> EngineV2VisionPrefill.PreparedSubmission {
        let wrapper = try gemmaMediaPrepStreamWrapper()
        eval(wrapper)
        let container = ModelContainer(
            context: ModelContext(
                configuration: ModelConfiguration(id: "tiny/gemma-placeholders"),
                model: wrapper,
                processor: PlaceholderRunsProcessor(placeholder: wrapper.imagePlaceholderTokenId, runs: runs),
                tokenizer: StubBridgeTokenizer()))
        let imagePart: [String: Any] = [
            "type": "image_url", "image_url": ["url": gemmaMediaPrepStreamPNGDataURI],
        ]
        let message: [String: Any] = [
            "role": "user", "content": [["type": "text", "text": "describe"], imagePart] as [Any],
        ]
        let body = try JSONSerialization.data(withJSONObject: [
            "model": "tiny/gemma-placeholders", "max_tokens": 4, "messages": [message],
        ] as [String: Any])
        let request = try ProviderLoop.decodeOpenAIRequest(body, modelType: "gemma4")
        return try await EngineV2VisionPrefill.prepare(
            container: container, request: request, environment: [:])
    }

    private struct PreparedUnexpectedly: Error {}

    /// The refusal `prepare` throws for `runs` placeholder runs, on the wire.
    private func refusal(runs: Int) async throws -> (EngineV2VisionPrefillError, InferenceFailure) {
        do {
            _ = try await prepare(runs: runs)
        } catch let error as EngineV2VisionPrefillError {
            let fault = try #require(EngineV2VisionPrefill.clientFault(for: error), "\(error)")
            return (error, ProviderLoop.sanitizedInferenceFailure(from: fault, phase: .streamStart))
        }
        throw PreparedUnexpectedly()
    }

    @Test("an extra image placeholder in message text is a 400 client error")
    func extraPlaceholderIsAClientError() async throws {
        let (error, failure) = try await refusal(runs: 2)
        guard case .imagePlaceholderMismatch(let images, let runs) = error else {
            Issue.record("expected imagePlaceholderMismatch, got \(error)")
            return
        }
        #expect(images == 1 && runs == 2)
        #expect(failure.statusCode == 400)
        #expect(failure.code == .invalidMedia)
        #expect(failure.errorReason == .clientError)
    }

    @Test("an image without its placeholder is the same client error")
    func missingPlaceholderIsAClientError() async throws {
        let (error, failure) = try await refusal(runs: 0)
        guard case .imagePlaceholderMismatch(1, 0) = error else {
            Issue.record("expected imagePlaceholderMismatch(1, 0), got \(error)")
            return
        }
        #expect(failure.statusCode == 400 && failure.code == .invalidMedia)
    }

    @Test("one placeholder run per image prepares")
    func pairedPlaceholderPrepares() async throws {
        let submission = try await prepare(runs: 1)
        #expect(submission.spans.count == 1)
    }

    /// The processor's own pairing check (Qwen's) is the same 400, and the
    /// span carver's disagreements stay the retriable construction refusal.
    @Test("placeholder errors map to a 400; carving disagreements keep the 503")
    func placeholderErrorsMapToAClientError() throws {
        let processor = try #require(EngineV2VisionPrefill.clientFault(
            for: VLMError.mediaPlaceholderMismatch("Qwen video placeholders overlap")))
        #expect(processor == EngineV2VisionPrefill.placeholderMismatchRejection)
        #expect(ProviderLoop.mapInferenceErrorToStatus(processor) == 400)
        let carving = EngineV2VisionPrefillError.unexpectedTrailingPlaceholders(kind: .image, count: 4)
        #expect(EngineV2VisionPrefill.clientFault(for: carving) == nil)
        let refusal = EngineV2VisionPrefill.constructionRefusal(for: carving, mediaKind: .image)
        let failure = ProviderLoop.sanitizedInferenceFailure(from: refusal, phase: .streamStart)
        #expect(failure.statusCode == 503 && failure.errorReason == .mediaPreparationRefused)
    }
}
