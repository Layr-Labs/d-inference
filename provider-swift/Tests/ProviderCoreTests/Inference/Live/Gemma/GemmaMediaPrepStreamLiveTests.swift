// Copyright © 2026 Eigen Labs.
//
// Live (weight-gated) identity check for Gemma 4 media preparation on its own
// GPU stream (`DARKBLOOM_GEMMA_MEDIA_PREP_STREAM`). On a production
// checkpoint, the serving entry point (`EngineV2VisionPrefill.prepare`) must
// return the same prompt, spans and embedding bytes on its own stream as on
// the process default stream, first use of the tower included. It also prints
// each preparation's wall time, for the record.
//
// Gated by DARKBLOOM_LIVE_MLX_TESTS + DARKBLOOM_LIVE_MLX_GEMMA. Without a cached
// checkpoint it records a "skipping" issue, so a run that compared nothing
// never reads as a pass. Run it alone (--filter): it loads a 26B checkpoint.

import Foundation
import MLX
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

// 16x16 solid-color PNGs (as in GemmaVLMVisionEngineV2LiveTests). The Gemma 4
// processor resizes every image to its soft-token budget, so the tower runs at
// its production shape whatever the input size.
private let gemmaStreamLiveRedPNGDataURI =
    "data:image/png;base64,"
    + "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAFklEQVR42mO4IyJCEmIY"
    + "1TCqYfhqAAACcQQQFd0BdQAAAABJRU5ErkJggg=="
private let gemmaStreamLiveBluePNGDataURI =
    "data:image/png;base64,"
    + "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAFklEQVR42mMQ0bhDEmIY"
    + "1TCqYfhqAAAUJBgQCtUO5gAAAABJRU5ErkJggg=="

@Suite("Gemma 4 media preparation stream (live)", .serialized)
struct GemmaMediaPrepStreamLiveTests {

    /// The production catalog build first (`gemma-4-26b-qat-4bit`), then the
    /// 8-bit one.
    private static let preferredModelIDs = [
        "mlx-community/gemma-4-26B-A4B-it-qat-4bit",
        LiveInferenceFixtures.gemmaModelID,
    ]

    private func loadFirstCachedContainer() async throws -> (String, ModelContainer) {
        guard LiveInferenceFixtures.ensureMetallibColocated() != nil else {
            throw LiveFixtureSkip.missingMetallib
        }
        for modelID in Self.preferredModelIDs {
            if case .found(let directory) = LiveInferenceFixtures.locate(modelID) {
                LiveInferenceFixtures.applyMemoryBudget(maxBytes: 64 * 1024 * 1024 * 1024)
                // The provider's own loader (as `LiveInferenceFixtures.loadBridge`),
                // so a deferred vision tower loads on first use, as in serving.
                let container = try await ModelContainerLoading.loadContainer(from: directory)
                return (modelID, container)
            }
        }
        throw LiveFixtureSkip.modelNotInCache(Self.preferredModelIDs[0])
    }

    private static func request(image: String) -> OpenAIChatCompletionRequest {
        OpenAIChatCompletionRequest(
            model: "gemma-media-prep-stream-live",
            messages: [
                OpenAIChatMessage(
                    role: .user,
                    content: .parts([.text("Describe this image."), .imageURL(image)]))
            ],
            temperature: 0,
            maxTokens: 16)
    }

    private static func bytes(_ array: MLXArray) -> Data {
        array.asData(access: .copy).data
    }

    @Test(
        "own-stream and default-stream preparation return identical bytes, first use included",
        .enabled(if: LiveInferenceFixtures.gemmaTestsEnabled)
    )
    func ownStreamIsByteIdenticalOnTheCheckpoint() async throws {
        let modelID: String
        let container: ModelContainer
        do {
            (modelID, container) = try await loadFirstCachedContainer()
        } catch let skip as LiveFixtureSkip {
            Issue.record("skipping: \(skip)")
            return
        }
        defer { MLX.Memory.clearCache() }
        let key = EngineV2VisionPrefill.gemmaMediaPrepStreamEnvironmentKey
        let clock = ContinuousClock()

        for image in [gemmaStreamLiveRedPNGDataURI, gemmaStreamLiveBluePNGDataURI] {
            let request = Self.request(image: image)
            // Own stream first, so the tower's first use runs on its own stream.
            var times: [String] = []
            var prepared: [EngineV2VisionPrefill.PreparedSubmission] = []
            for environment in [[key: "1"], [:], [key: "1"]] as [[String: String]] {
                let start = clock.now
                let submission = try await EngineV2VisionPrefill.prepare(
                    container: container, request: request, environment: environment)
                times.append("\(environment.isEmpty ? "default" : "own"): \(clock.now - start)")
                prepared.append(submission)
            }
            print("[gemma-media-prep-stream-live] \(modelID) \(times.joined(separator: ", "))")

            let shared = prepared[1]
            #expect(shared.embeddings.count == 1)
            for own in [prepared[0], prepared[2]] {
                #expect(own.promptTokens == shared.promptTokens)
                #expect(own.spans == shared.spans)
                #expect(own.embeddings.count == shared.embeddings.count)
                for (a, b) in zip(own.embeddings, shared.embeddings) {
                    #expect(a.shape == b.shape && a.dtype == b.dtype)
                    #expect(Self.bytes(a) == Self.bytes(b))
                }
            }
        }
    }
}
