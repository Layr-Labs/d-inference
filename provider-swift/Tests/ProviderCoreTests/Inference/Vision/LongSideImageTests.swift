// Copyright © 2026 Eigen Labs.
//
// Images longer than 16,384 pixels on one side, the largest texture Metal
// makes, through each served family's image preparation; no model weights. A
// family prepares such an image to both ends or refuses it as the request's own
// 400, never with the retryable refusal another provider would only repeat.

import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import MLX
import MLXLMCommon
import MLXLMServer
import Testing
import UniformTypeIdentifiers

@testable import MLXVLM
@testable import ProviderCore

/// Renders every request as the same prompt.
private struct FixedPromptTokenizer: MLXLMCommon.Tokenizer {
    let prompt: [Int]
    var ids: [String: Int] = [:]
    let bosToken: String? = nil
    let eosToken: String? = nil
    let unknownToken: String? = nil

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { text.isEmpty ? [] : [1] }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "" }
    func convertTokenToId(_ token: String) -> Int? { ids[token] }
    func convertIdToToken(_ id: Int) -> String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { prompt }
}

/// A served family's path from an image's bytes to the pixels its tower reads.
enum LongSideImageFamily: String, CaseIterable, Sendable {
    case qwen4, qwen35, prism, gemma4, diffusionGemma, glm, inkling2, museGlimmer, mimo, nemotronSuper

    private static let qwenImages = Data(#"""
        {"size":{"shortest_edge":65536,"longest_edge":4194304},
         "patch_size":16,"temporal_patch_size":2,"merge_size":2,
         "image_mean":[0.5,0.5,0.5],"image_std":[0.5,0.5,0.5],
         "processor_class":"Qwen3VLProcessor","image_processor_type":"Qwen2VLImageProcessorFast"}
        """#.utf8)

    /// How bright each patch is, in raster order.
    func levels(_ png: Data) async throws -> [Float] {
        try await Device.withDefaultDevice(.cpu) { try await preparedLevels(png) }
    }

    private func preparedLevels(_ png: Data) async throws -> [Float] {
        switch self {
        case .mimo:
            let frame = try MiMoV26EncodedVisualDecoder.image(
                png,
                limits: .init(
                    maximumPixels: MediaIngest.maxImagePixels, maximumWorkingBytes: 4 << 30,
                    maximumSourceFrames: 1, maximumSampledFrames: 1))
            let settings = try MiMoV26MediaGeometry.Settings(
                patchSize: 16, mergeSize: 2, temporalPatchSize: 2, temporalCompressionRatio: 1,
                imageMinPixels: 4096, imageMaxPixels: 1 << 20, videoMinPixels: 4096,
                videoMaxPixels: 1 << 20, videoTotalMaxPixels: 1 << 22)
            let prepared = try MiMoV26Pixels.image(
                frame, settings: settings,
                limits: .init(
                    maximumInputElements: 1 << 30, maximumOutputElements: 1 << 30,
                    maximumWorkingBytes: 4 << 30))
            let geometry = prepared.geometry
            return try levels(
                of: MLXArray(prepared.patchValues, [geometry.patchCount, geometry.patchVectorSize]))
        case .nemotronSuper:
            let prepared = try NemotronSuperImageDecode.prepare(png, orientation: .applyEXIF)
            return try levels(
                of: MLXArray(prepared.normalizedCHW, [1, 3, prepared.grid.height, prepared.grid.width]))
        default:
            return try levels(of: await corePixels(png))
        }
    }

    /// The families that take the image from the shared ingest.
    private func corePixels(_ png: Data) async throws -> MLXArray {
        let input = try await MediaIngest.buildUserInput(
            from: Qwen4ImageReservationTests.request(images: [png]))
        let marker = QwenVideoImageBudgetTests.StubTokenizer(images: 1, videos: 0)
        switch self {
        case .qwen4:
            return try await Self.pixels(
                Qwen4ExpProcessor(
                    JSONDecoder().decode(Qwen4ExpProcessorConfiguration.self, from: Self.qwenImages),
                    tokenizer: Qwen4MediaDimensionFixture.MarkerTokenizer()
                ).prepare(input: input))
        case .qwen35:
            return try await Self.pixels(
                Qwen3VLProcessor(
                    JSONDecoder().decode(Qwen3VLProcessorConfiguration.self, from: Self.qwenImages),
                    tokenizer: marker
                ).prepare(input: input))
        case .prism:
            let processor = try await VLMProcessorTypeRegistry.shared.createModel(
                configuration: Self.qwenImages, processorType: "PrismHadamardImageProcessor",
                tokenizer: marker)
            return try await Self.pixels(processor.prepare(input: input))
        case .gemma4:
            // The checkpoint's values are the configuration's defaults.
            return try await Self.pixels(
                Gemma4Processor(
                    JSONDecoder().decode(Gemma4ProcessorConfiguration.self, from: Data("{}".utf8)),
                    tokenizer: FixedPromptTokenizer(prompt: [2, 258_880, 3])
                ).prepare(input: input))
        case .diffusionGemma:
            let image = try #require(input.images.first).asCIImage()
            let (width, height) = (Int(image.extent.width), Int(image.extent.height))
            return try DiffusionGemmaImagePixels.prepare(
                image, width: width, height: height,
                geometry: .resized(
                    width: width, height: height, patchSize: 16, poolingSize: 3, maxSoftTokens: 280))
        case .glm:
            let tokenizer = FixedPromptTokenizer(
                prompt: [154_830, GLM5NextProcessor.imageToken, 154_831],
                ids: [
                    "<|image|>": GLM5NextProcessor.imageToken, "<|video|>": GLM5NextProcessor.videoToken,
                    "<|begin_of_image|>": 154_830, "<|end_of_image|>": 154_831,
                    "<|begin_of_video|>": 154_832, "<|end_of_video|>": 154_833,
                ])
            return try await Self.pixels(
                GLM5NextProcessor(configuration: .init(), tokenizer: tokenizer)
                    .prepareDetailed(input: input).input)
        case .inkling2:
            return try await Self.pixels(
                Inkling2Processor(
                    Inkling2ProcessorConfiguration(),
                    tokenizer: FixedPromptTokenizer(prompt: [1, Inkling2Processor.defaultImageTokenId, 2])
                ).prepare(input: input))
        case .museGlimmer:
            return try MuseGlimmerImageEncoder.preprocess(
                image: #require(input.images.first).asCIImage()
            ).pixels
        case .mimo, .nemotronSuper:
            preconditionFailure("decodes its own images")
        }
    }

    private static func pixels(_ prepared: LMInput) throws -> MLXArray {
        try #require(prepared.image?.pixels)
    }

    /// The mean of each patch. Inkling 2 fills up the last patches of a row or
    /// column, so there it is the brightest value. `pixels` is
    /// `[1, 3, height, width]` or one patch a row.
    private func levels(of pixels: MLXArray) throws -> [Float] {
        var patches = pixels.asType(.float32)
        if pixels.ndim == 4, pixels.dim(0) == 1 {
            let (rows, columns) = (pixels.dim(2) / 16, pixels.dim(3) / 16)
            try #require(pixels.dim(2) == rows * 16 && pixels.dim(3) == columns * 16)
            patches = patches.reshaped(3, rows, 16, columns, 16).transposed(1, 3, 0, 2, 4)
                .reshaped(rows * columns, -1)
        } else {
            patches = patches.reshaped(pixels.dim(0), -1)
        }
        let levels = self == .inkling2 ? patches.max(axis: 1) : patches.mean(axis: 1)
        return levels.asArray(Float.self)
    }
}

@Suite("Images longer than a Metal texture", .serialized)
struct LongSideImageTests {
    private static let gray: UInt8 = 100
    private static let white: UInt8 = 255

    /// An image of `start` in the first half of its long side and `end` in the
    /// second. Neither is what an area nothing rendered holds: black, or on
    /// Inkling 2 squares of 153 and 204.
    private static func png(width: Int, height: Int, start: UInt8, end: UInt8) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let base = try #require(context.data)
        for row in 0 ..< height {
            let line = base + row * context.bytesPerRow
            if width >= height {
                memset(line, Int32(start), width / 2 * 4)
                memset(line + width / 2 * 4, Int32(end), (width - width / 2) * 4)
            } else {
                memset(line, Int32(row < height / 2 ? start : end), width * 4)
            }
        }
        let image = try #require(context.makeImage())
        let out = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return out as Data
    }

    /// A long image is prepared whole: it starts gray and ends white, as a square
    /// image does, half of its patches are gray and half white, and only the few at
    /// the change are neither.
    private static func expectWhole(_ family: LongSideImageFamily, width: Int, height: Int) async throws {
        // 280 pixels are a whole number of patches on GLM, which pads with black.
        let square = try await family.levels(png(width: 280, height: 280, start: gray, end: white)).sorted()
        let (dark, light) = (square[square.count / 4], square[square.count * 3 / 4])
        #expect(light - dark > 0.2)
        let tolerance = (light - dark) / 10  // the resize blends an image's border

        let long = try await family.levels(png(width: width, height: height, start: gray, end: white))
        let first = try #require(long.first)
        let last = try #require(long.last)
        #expect(abs(first - dark) < tolerance, "\(family) starts at \(first), not \(dark)")
        #expect(abs(last - light) < tolerance, "\(family) ends at \(last), not \(light)")
        let grays = long.filter { abs($0 - dark) < tolerance }.count
        let whites = long.filter { abs($0 - light) < tolerance }.count
        #expect(
            min(grays, whites) * 100 >= long.count * 48,
            "\(family): \(grays) gray (\(dark)) and \(whites) white (\(light)) of \(long.count) patches")
    }

    /// 20,020 x 140 pixels are a whole number of patches on GLM.
    @Test("20,020 pixels on one side", arguments: LongSideImageFamily.allCases, [true, false])
    func twentyThousandPixels(family: LongSideImageFamily, wide: Bool) async throws {
        try await Self.expectWhole(family, width: wide ? 20_020 : 140, height: wide ? 140 : 20_020)
    }

    /// The Qwen families and MiMo take at most 200:1, so their images are less thin.
    @Test("more than 65,536 pixels on one side",
          arguments: LongSideImageFamily.allCases.filter { $0 != .glm }, [true, false])
    func moreThan65536Pixels(family: LongSideImageFamily, wide: Bool) async throws {
        let short = [.qwen4, .qwen35, .prism, .mimo].contains(family) ? 330 : 40
        try await Self.expectWhole(family, width: wide ? 65_600 : short, height: wide ? short : 65_600)
    }

    @Test("GLM's own limit of 65,536 pixels is the request's fault", arguments: [true, false])
    func pastTheLimitOfGLM(wide: Bool) async throws {
        let png = try Self.png(
            width: wide ? 65_600 : 40, height: wide ? 40 : 65_600, start: Self.gray, end: Self.white)
        do {
            _ = try await LongSideImageFamily.glm.levels(png)
            Issue.record("GLM took the image")
        } catch {
            let input = (error as? GLM5NextVisionError).map(EngineV2VisionPrefill.glm5NextInputError)
            let failure = ProviderLoop.sanitizedInferenceFailure(
                from: MediaFailure.outward(
                    input ?? error, route: .singleMac, modelId: "glm", mediaKind: .image,
                    emitTelemetry: { _ in }),
                phase: .streamStart)
            #expect(failure.code == .invalidMedia && failure.statusCode == 400, "\(error)")
            #expect(failure.errorReason == .clientError)
        }
    }
}
