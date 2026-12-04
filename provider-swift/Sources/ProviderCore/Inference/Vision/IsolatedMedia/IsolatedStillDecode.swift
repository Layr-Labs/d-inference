// Copyright © 2026 Eigen Labs.
import CoreGraphics
import DarkbloomClusterProtocol
import DarkbloomMediaDecoderProtocol
import Foundation

/// HEIC/HEIF and AVIF stills, decoded in the sandboxed helper
/// (`MediaDecoderHelper`) instead of ImageIO, which hands their frames to
/// VideoToolbox's decoder service (T-063). The helper applies the file's
/// rotation, mirroring and crop, so the result needs no orientation.
enum IsolatedStillDecode {
    /// The still format the helper decodes for an ImageIO type identifier;
    /// nil for every type ImageIO decodes in process.
    static func format(typeIdentifier: String?) -> StillImageFormat? {
        switch typeIdentifier {
        case "public.heic", "public.heif", "public.heics": .heif
        case "public.avif", "public.avis": .avif
        default: nil
        }
    }

    /// The helper's format for `data`, from its signature alone.
    static func format(of data: Data) -> StillImageFormat? {
        format(typeIdentifier: InProcessImageTypes.typeIdentifier(of: data))
    }

    /// Decodes `data` in a fresh helper. `knownPixels` (the header's count,
    /// when ImageIO read one) sizes the helper's memory budget; `maxPixels`
    /// bounds what it decodes.
    static func decode(
        _ data: Data, format: StillImageFormat, maxPixels: Int, knownPixels: Int?,
        launcher: MediaDecoderLauncher = .shared
    ) throws -> CGImage {
        let limit = UInt64(max(maxPixels, 1))
        let pixels = UInt64(knownPixels.map { max($0, 1) } ?? maxPixels)
        // A helper that cannot start is this installation's fault, not the
        // request's: `MediaDecoderHelper.Failure` leaves as an internal failure.
        let helper = try MediaDecoderHelper.start(
            memoryBudget: memoryBudget(pixels: min(pixels, limit)), launcher: launcher)
        defer { helper.terminate() }
        let reply: MediaDecoderReply
        do {
            reply = try helper.exchange(
                .decodeStill(format: format, data: data, maxPixels: limit, threads: threads(pixels: pixels)),
                maxReplyBytes: Int(min(limit, UInt64(Int.max / 8)) * 4) + maxICCBytes + 64,
                timeout: 120)
        } catch MediaDecoderHelper.Failure.refused(.limit) {
            throw MediaIngest.MediaError.mediaTooLarge("image exceeds the per-image cap of \(maxPixels) px")
        } catch MediaDecoderHelper.Failure.refused(.unsupported) {
            throw MediaIngest.MediaError.unsupportedMedia("this HEIF or AVIF image uses a coding this provider does not decode")
        } catch {
            throw MediaIngest.MediaError.imageDecodeFailed
        }
        guard case .still(let still) = reply, UInt64(still.width) * UInt64(still.height) <= limit,
            let image = cgImage(still)
        else { throw MediaIngest.MediaError.imageDecodeFailed }
        return image
    }

    /// ICC profiles the provider accepts from the helper.
    static let maxICCBytes = 4 << 20

    /// The helper's footprint bound: decoder state, the RGB and RGBA copies.
    static func memoryBudget(pixels: UInt64) -> UInt64 {
        (384 << 20) + pixels.multipliedReportingOverflow(by: 24).partialValue
    }

    /// Decoder threads: one per 4 MP, up to four.
    static func threads(pixels: UInt64) -> UInt32 {
        UInt32(min(4, max(1, pixels / 4_000_000)))
    }

    /// Wraps the helper's RGBA (straight alpha) in a CGImage tagged with the
    /// file's ICC profile, or the color space its code points name.
    static func cgImage(_ still: DecodedStill) -> CGImage? {
        guard let provider = CGDataProvider(data: still.pixels as CFData) else { return nil }
        let space = still.iccProfile.flatMap { CGColorSpace(iccData: $0 as CFData) }
            ?? colorSpace(still.codePoints) ?? CGColorSpace(name: CGColorSpace.sRGB)!
        // An ICC profile for another model (grayscale, CMYK) cannot tag RGB data.
        let rgb = space.model == .rgb ? space : CGColorSpace(name: CGColorSpace.sRGB)!
        let alpha: CGImageAlphaInfo = still.hasAlpha ? .last : .noneSkipLast
        return CGImage(
            width: Int(still.width), height: Int(still.height), bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: Int(still.width) * 4, space: rgb, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// The named color space for ITU-T H.273 primaries and transfer; nil for
    /// pairs without one (sRGB is then assumed, as for an untagged image).
    static func colorSpace(_ points: ColorCodePoints?) -> CGColorSpace? {
        guard let points else { return nil }
        let name: CFString? = switch (points.primaries, points.transfer) {
        case (1, 13), (2, 13), (1, 2), (2, 2): CGColorSpace.sRGB
        case (1, 1), (1, 6), (1, 14), (1, 15): CGColorSpace.itur_709
        case (12, 13), (12, 2): CGColorSpace.displayP3
        case (9, 16): CGColorSpace.itur_2100_PQ
        case (9, 18): CGColorSpace.itur_2100_HLG
        case (9, 1), (9, 6), (9, 14), (9, 15): CGColorSpace.itur_2020
        default: nil
        }
        return name.flatMap { CGColorSpace(name: $0) }
    }
}
