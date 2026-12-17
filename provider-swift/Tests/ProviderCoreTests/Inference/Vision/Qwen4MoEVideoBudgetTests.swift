// Copyright © 2026 Eigen Labs.
//
// Qwen4-35B-A3B's clips take the Qwen 3.5-family video caps (32 frames, 4,096
// visual tokens a request), which its SDK processor reads
// (`Qwen4ExpProcessor.videoCaps`), unless `DARKBLOOM_QWEN4_VIDEO_BUDGET=0`.

import Foundation
import MLXLMCommon
import MLXLMServer
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

@Suite("Qwen4-35B-A3B video budget")
struct Qwen4MoEVideoBudgetTests {

    static let ids = [
        Qwen4ModelIdentity.qwen4MoERegistryModelID,
        Qwen4ModelIdentity.qwen4MoEArtifactModelID,
        Qwen4ModelIdentity.qwen4MoEUpstreamModelID,
    ]

    static func request(model: String, videos: Int) throws -> OpenAIChatCompletionRequest {
        let parts: [[String: Any]] = (0 ..< videos).map { _ in
            ["type": "video_url", "video_url": ["url": "data:video/mp4;base64,AAAA"]]
        } + [["type": "text", "text": "describe"]]
        let body: [String: Any] = ["model": model, "messages": [["role": "user", "content": parts]]]
        return try JSONDecoder().decode(
            OpenAIChatCompletionRequest.self, from: JSONSerialization.data(withJSONObject: body))
    }

    @Test("every A3B ID takes the Qwen video caps")
    func everyIDTakesTheCaps() throws {
        for id in Self.ids {
            #expect(MediaIngest.videoBudget(forModel: id, environment: [:]) == MediaIngest.qwenVideoBudget, "\(id)")
            let one = try #require(MediaIngest.videoProcessing(for: Self.request(model: id, videos: 1), environment: [:]))
            #expect(one.maxFrames == 32 && one.maxPixels == 4_096 * MediaIngest.qwenVideoPixelsPerToken)
            let two = try #require(MediaIngest.videoProcessing(for: Self.request(model: id, videos: 2), environment: [:]))
            #expect(two.maxPixels == 2_048 * MediaIngest.qwenVideoPixelsPerToken, "the request's clips share the tokens")
        }
    }

    @Test("the kill switch keeps the checkpoint's sampling; the overrides still apply")
    func killSwitchAndOverrides() throws {
        let off = [MediaIngest.qwen4MoEVideoBudgetEnvironmentKey: "0"]
        for id in Self.ids {
            #expect(MediaIngest.videoBudget(forModel: id, environment: off) == nil)
            #expect(try MediaIngest.videoProcessing(for: Self.request(model: id, videos: 1), environment: off) == nil)
        }
        let tuned = [MediaIngest.qwenVideoFramesEnvironmentKey: "16", MediaIngest.qwenVideoTokensEnvironmentKey: "2048"]
        #expect(MediaIngest.videoBudget(forModel: Qwen4ModelIdentity.qwen4MoEArtifactModelID, environment: tuned)
            == .init(frames: 16, visualTokens: 2_048))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(MediaIngest.qwen4MoEVideoBudgetEnvironmentKey))
    }

    @Test("Flash-Next and unknown models keep their processor's defaults")
    func othersUnchanged() {
        #expect(MediaIngest.videoBudget(forModel: Qwen4ModelIdentity.registryModelID, environment: [:]) == nil)
        #expect(MediaIngest.videoBudget(forModel: "mlx-community/some-other-model", environment: [:]) == nil)
        #expect(MediaIngest.videoBudget(forModel: "EigenLabs/Qwen3.8-27B-4bit-mtp", environment: [:]) == MediaIngest.qwenVideoBudget)
    }
}
