// Copyright © 2026 Eigen Labs.
//
// Image dimensions a model's processor can never take are the request's own
// fault: 400 `invalid_media`, never the retryable refusal another provider
// would only repeat. The real ingest and Qwen4 processor; no model weights.

@preconcurrency import AVFoundation
import Foundation
import MLXLMCommon
import MLXLMServer
import MLXVLM
import Testing

@testable import ProviderCore

/// Qwen4-35B-A3B's image processor over a tokenizer that knows Qwen's vision
/// markers and gives every other scalar a token of its own.
enum Qwen4MediaDimensionFixture {
    struct MarkerTokenizer: MLXLMCommon.Tokenizer {
        static let markers = [("<|vision_start|>", 1), ("<|image_pad|>", 2), ("<|vision_end|>", 3)]
        let bosToken: String? = nil
        let eosToken: String? = nil
        let unknownToken: String? = nil

        func encode(text: String, addSpecialTokens: Bool) -> [Int] {
            var tokens: [Int] = []
            var rest = Substring(text)
            while let scalar = rest.unicodeScalars.first {
                if let (marker, id) = Self.markers.first(where: { rest.hasPrefix($0.0) }) {
                    tokens.append(id)
                    rest = rest.dropFirst(marker.count)
                } else {
                    tokens.append(100 + Int(scalar.value % 100))
                    rest = rest.dropFirst()
                }
            }
            return tokens
        }
        func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "" }
        func convertTokenToId(_ token: String) -> Int? {
            Self.markers.first { $0.0 == token }?.1
        }
        func convertIdToToken(_ id: Int) -> String? { nil }
        func applyChatTemplate(
            messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
            additionalContext: [String: any Sendable]?
        ) throws -> [Int] {
            encode(text: "<|vision_start|><|image_pad|><|vision_end|>describe", addSpecialTokens: false)
        }
    }

    static func processor() throws -> Qwen4ExpProcessor {
        Qwen4ExpProcessor(
            try JSONDecoder().decode(
                Qwen4ExpProcessorConfiguration.self, from: Qwen4ImageReservationTests.config),
            tokenizer: MarkerTokenizer())
    }

    /// The request's image through the ingest and the processor.
    static func prepare(width: Int, height: Int) async throws -> LMInput {
        let request = try Qwen4ImageReservationTests.request(
            images: [Qwen4ImageReservationTests.png(width: width, height: height)])
        let input = try await MediaIngest.buildUserInput(
            from: request, preserveTemplateFields: true, modelType: "qwen4_moe")
        return try await processor().prepare(input: input)
    }
}

@Suite("Image dimensions a processor cannot take")
struct MediaDimensionRefusalTests {

    @Test("an aspect ratio above 200:1 is a 400 on every route, with no retry or provider fault",
          arguments: [(6432, 32), (32, 6432)])
    func aspectRatioAboveTheLimit(width: Int, height: Int) async throws {
        let error: any Error
        do {
            _ = try await Qwen4MediaDimensionFixture.prepare(width: width, height: height)
            Issue.record("a \(width) x \(height) image was accepted")
            return
        } catch let refusal {
            error = refusal
        }
        for route in MediaFailure.Route.allCases {
            var events: [TelemetryEvent] = []
            let outward = MediaFailure.outward(
                error, route: route, modelId: "qwen4-35b-a3b", mediaKind: .image,
                emitTelemetry: { events.append($0) })
            let decision = ProviderStreamErrorArchitecture.decision(from: outward, phase: .streamStart)
            #expect(decision.failure.code == .invalidMedia, "\(route): \(error)")
            #expect(decision.failure.statusCode == 400)
            #expect(decision.failure.errorReason == .clientError)
            // What a coordinator clamps, cools or strikes a provider on.
            #expect(decision.failure.rejectionReason == nil && decision.failure.terminalCause == nil)
            #expect(decision.classification.retryScope == .never)
            #expect(!decision.classification.allowsCoordinatorFailover)
            #expect(!decision.classification.countsAsProviderFault)
            #expect(events.isEmpty, "no refusal event")
            // The frame of the coordinator's `TestSanitizeProviderErrorKeepsOnlyKnownRefusalReasons`
            // and `TestHandleInferenceErrorClientShapeRejectionIsNotAProviderFailure`.
            let data = try ProviderProtocolCodec.encodeProviderMessage(
                .inferenceError(.init(requestId: "req-refusal", failure: decision.failure)))
            let frame = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(frame["error"] as? String == "Invalid media input.")
            #expect(frame["status_code"] as? Int == 400)
            #expect(frame["failure_code"] as? String == "invalid_media")
            #expect(frame["error_reason"] as? String == "client_error")
            #expect(frame["rejection_reason"] == nil && frame["terminal_cause"] == nil)
        }
    }

    @Test("DARKBLOOM_FINAL_MEDIA_REFUSALS=0 brings 0.11.2's retryable refusal back, and only for what changed")
    func wayBack() async throws {
        func avFoundation(_ code: AVError.Code) -> NSError { NSError(domain: AVFoundationErrorDomain, code: code.rawValue) }
        var changed: [any Error] = [
            Inkling2ImageLimitError(images: 65, limit: 64),
            EngineV2VisionPrefillError.towerBudgetExceeded(.artifact, "GLM aggregate patch limit"),
            EngineV2VisionPrefillError.videoPlaceholderUnavailable,
            EngineV2VisionPrefillError.unsupportedMedia(EngineV2VisionPrefill.qwen4UnsupportedVideoDetail),
            avFoundation(.fileFailedToParse), avFoundation(.outOfMemory), avFoundation(.unknown),
        ]
        do {
            _ = try await Qwen4MediaDimensionFixture.prepare(width: 6432, height: 32)
            Issue.record("a 201:1 image was accepted")
        } catch { changed.append(error) }
        #expect(changed.count == 8)
        for error in changed {
            FinalMediaRefusals.$override.withValue(true) {
                #expect(MediaFailure.disposition(of: error) != .constructionRefusal, "on: \(error)")
            }
            FinalMediaRefusals.$override.withValue(false) {
                #expect(MediaFailure.disposition(of: error) == .constructionRefusal, "off: \(error)")
                #expect(EngineV2VisionPrefill.clientFault(for: error) == nil)
            }
        }
        let same: [any Error] = [
            VLMError.imageProcessingFailure("a geometry"), VLMError.singleImageAllowed, VLMError.videoNotDecodable,
            EngineV2VisionPrefillError.noProcessedMedia, EngineV2VisionPrefillError.unsupportedMedia("a fixed detail"),
            EngineV2VisionPrefillError.towerBudgetExceeded(.device, "GLM tower buffer exceeds Metal limit"),
            VideoReaderFailure(status: AVAssetReader.Status.failed.rawValue, error: avFoundation(.decodeFailed), medium: .video),
        ]
        for error in same {
            let on = FinalMediaRefusals.$override.withValue(true) { MediaFailure.disposition(of: error) }
            let off = FinalMediaRefusals.$override.withValue(false) { MediaFailure.disposition(of: error) }
            #expect(on == off, "\(error)")
        }
        let key = FinalMediaRefusals.environmentKey
        #expect(key == "DARKBLOOM_FINAL_MEDIA_REFUSALS" && FinalMediaRefusals.isEnabled([:]))
        for word in ["0", "false", "no", "off", " OFF "] { #expect(!FinalMediaRefusals.isEnabled([key: word]), "\(word)") }
        for word in ["1", "", "yes"] { #expect(FinalMediaRefusals.isEnabled([key: word]), "\(word)") }
    }

    /// (width, height) and the patch grid the image keeps.
    @Test("the 200:1 limit itself and a square image are prepared",
          arguments: [(6400, 32, [1, 2, 400]), (32, 6400, [1, 400, 2]), (256, 256, [1, 16, 16])])
    func imagesWithinTheLimit(width: Int, height: Int, grid: [Int]) async throws {
        let prepared = try await Qwen4MediaDimensionFixture.prepare(width: width, height: height)
        #expect(prepared.image?.frames?.map { [$0.t, $0.h, $0.w] } == [grid])
    }

    @Test("a Qwen4 build without video settings refuses a video as the request's fault")
    func videoWithoutVideoSettings() throws {
        #expect(try !Qwen4MediaDimensionFixture.processor().takesVideo)
        try EngineV2VisionPrefill.validateQwen4Media(takesVideo: false, videoCount: 0)
        try EngineV2VisionPrefill.validateQwen4Media(takesVideo: true, videoCount: 1)
        do {
            try EngineV2VisionPrefill.validateQwen4Media(takesVideo: false, videoCount: 1)
            Issue.record("a video was accepted")
        } catch {
            #expect(
                EngineV2VisionPrefill.clientFault(for: error)
                    == .multimodalRejected("multimodal_rejected: this Qwen4 build takes images only"))
        }
    }
}
