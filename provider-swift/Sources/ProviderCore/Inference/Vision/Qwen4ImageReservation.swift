// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import MLXLMServer
import MLXVLM

/// The media gate's KV charge for a native Qwen4 request's images, from each
/// image's own geometry.
///
/// `MediaIngest.projectedKVTokens` allots a flat `visionTokensPerImage`
/// (1,024) per image. A native Qwen4 checkpoint resizes each image within its
/// own bounds (Qwen4-35B-A3B: up to 16,777,216 px, so up to 16,384 visual
/// tokens; a 3000x2000 image renders 5,828), so the flat allotment can
/// under-reserve a request many times over. Here each inline image's header
/// size goes through the loaded processor's exact resize
/// (`Qwen4ExpProcessor.imageVisualTokens`), plus its two vision delimiters; the
/// rest of the projection (text, videos, output, context clamp) is unchanged.
/// A request with an image whose size can't be read keeps the flat charge.
/// `DARKBLOOM_QWEN4_IMAGE_GEOMETRY_RESERVATION=0` (read once per process)
/// keeps the flat charge for every request.
enum Qwen4ImageReservation {
    static let environmentKey = "DARKBLOOM_QWEN4_IMAGE_GEOMETRY_RESERVATION"
    static let enabledInProcess = enabled(environment: ProcessInfo.processInfo.environment)

    static func enabled(environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// The vision delimiters around each image's tokens.
    static let delimitersPerImage = 2

    /// The request's images in order: their header sizes, or nil when any
    /// image part is not a readable inline image.
    static func imageSizes(_ request: OpenAIChatCompletionRequest) -> [(width: Int, height: Int)]? {
        var sizes: [(width: Int, height: Int)] = []
        for message in request.messages {
            guard case .parts(let parts) = message.content else { continue }
            for case .imageURL(let uri) in parts {
                guard uri.hasPrefix("data:"), let data = try? MediaIngest.dataFromDataURI(uri),
                    let size = MediaIngest.imagePixelSize(data)
                else { return nil }
                sizes.append(size)
            }
        }
        return sizes
    }

    /// The image tokens to charge: every image's visual tokens plus its
    /// delimiters, by `visualTokens`; nil when any size can't be priced.
    static func imageTokens(
        sizes: [(width: Int, height: Int)], visualTokens: (Int, Int) throws -> Int
    ) -> Int? {
        var total = 0
        for size in sizes {
            guard let tokens = try? visualTokens(size.height, size.width) else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(tokens + delimitersPerImage)
            guard !overflow else { return Int.max }
            total = sum
        }
        return total
    }

    /// The pixels each image of `request` on a model of `modelType` may keep,
    /// exactly as the input build sizes it (`MediaIngest.buildUserInput`): the
    /// model's budget share, under the opt-in per-image cap where it applies
    /// (`MediaIngest.qwen4ImageCap`: Qwen4-35B-A3B builds, no video part).
    static func pixelTarget(_ request: OpenAIChatCompletionRequest, modelType: String?, maxTokens: Int?) -> Int? {
        MediaIngest.qwen4PixelTarget(
            MediaIngest.imagePixelTarget(for: request),
            maxTokens: MediaIngest.qwen4ImageCap(for: request, modelType: modelType, maxTokens: maxTokens))
    }

    /// The KV tokens the media gate reserves for `request` on a native Qwen4
    /// model, or `generic` when the switch is off, the request has no images,
    /// the loaded processor is not Qwen4's, or an image can't be priced.
    static func kvTokens(
        container: ModelContainer, request: OpenAIChatCompletionRequest,
        defaultMaxTokens: Int, contextLength: Int, generic: Int, enabled: Bool = enabledInProcess,
        qwen4ImageMaxTokens: Int? = MediaIngest.qwen4ImageMaxTokensInProcess
    ) async -> Int {
        guard enabled, let sizes = imageSizes(request), !sizes.isEmpty else { return generic }
        let priced: Int? = await container.perform { context in
            guard let processor = context.processor as? Qwen4ExpProcessor else { return nil }
            // The loaded wrapper's own type, as the input build receives it
            // (`EngineV2VisionPrefill`): the cap is priced only where it is built.
            let modelType = (context.model as? MLXVLM.Qwen4Exp)?.vlmConfiguration.modelType
            let processing = pixelTarget(request, modelType: modelType, maxTokens: qwen4ImageMaxTokens)
                .map { UserInput.Processing(maxPixels: $0) }
            return imageTokens(sizes: sizes) { height, width in
                try processor.imageVisualTokens(height: height, width: width, processing: processing)
            }
        }
        guard let priced else { return generic }
        return MediaIngest.projectedKVTokens(
            request, defaultMaxTokens: defaultMaxTokens, contextLength: contextLength, imageTokens: priced)
    }
}
