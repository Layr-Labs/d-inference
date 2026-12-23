// Copyright © 2026 Eigen Labs.

import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import MLXLMCommon
import MLXVLM
import UniformTypeIdentifiers

/// Resizes 16 made-up photos, once per process, while a vision model loads.
///
/// Core Image resizes a request's images. macOS compiles the GPU code for it on
/// first use and keeps it on disk for this app. Until that is done, Core Image
/// draws the picture another way, and the pixels differ by up to a quarter of a
/// brightness step. So after an update the first request with a new kind of
/// picture could get another answer than the next one. The warm-up makes macOS
/// compile the code before the first request; the pixels of a compiled resize,
/// and so every settled answer, stay the same. Only JPEGs showed the effect.
enum ImageResizeWarmup {
    /// On unless exactly `0`.
    static let environmentKey = "DARKBLOOM_IMAGE_RESIZE_WARMUP"

    private static let running = DispatchGroup()

    /// Runs once per process, on first access.
    private static let run: Void = DispatchQueue.global(qos: .utility).async(group: running) {
        _ = resize(photos())
    }

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[environmentKey] != "0"
    }

    /// Call when a load starts; returns at once.
    static func start(modelID: String, directory: URL) {
        guard isEnabled(),
            ModelContainerLoading.factorySelection(at: directory, modelID: modelID) == .vision
        else { return }
        // Drawing would end the process (`CoreImageProgramFolder`). A later load asks again.
        guard CoreImageProgramFolder.shared.isUsable() else {
            let folder = CoreImageProgramFolder.shared.name
            FileHandle.standardError.write(Data(
                "Pictures can't be read for now: macOS can't make \(folder). Free disk space or repair its permissions; text is served.\n".utf8))
            return
        }
        _ = run
    }

    /// Returns when no photo is being resized, so a load can time kernels
    /// without that work beside it. At once if nothing was started, and after
    /// five seconds even if macOS still has not finished.
    static func waitUntilResized() { _ = running.wait(timeout: .now() + 5) }

    /// Without scaling, scaled a little, and scaled down, in sRGB and Display P3,
    /// upright and with an EXIF rotation.
    static func photos() -> [Data] {
        [(768, 768), (804, 600), (1360, 1024), (2304, 1536)].flatMap { width, height in
            [CGColorSpace.sRGB, CGColorSpace.displayP3].flatMap { space in
                [CGImagePropertyOrientation.up, .right].compactMap {
                    photo(width: width, height: height, space: space, orientation: $0)
                }
            }
        }
    }

    /// Resizes every photo as Qwen's and as Gemma 4's processor do, and returns
    /// the number of results.
    static func resize(_ photos: [Data]) -> Int {
        photos.reduce(0) { count, photo in count + autoreleasepool { resize(photo) } }
    }

    private static func resize(_ photo: Data) -> Int {
        guard let decoded = try? MediaIngest.decodeImageData(photo), let image = try? decoded.asCIImage()
        else { return 0 }
        let half: (CGFloat, CGFloat, CGFloat) = (0.5, 0.5, 0.5)
        let qwen = MediaProcessing.normalize(
            MediaProcessing.resampleBicubic(
                MediaProcessing.inSRGBToneCurveSpace(image),
                to: size(of: image, multiple: 32, pixels: 1280 * 32 * 32, enlarge: false)),
            mean: half, std: half)
        let gemma = MediaProcessing.inSRGBToneCurveSpace(
            MediaProcessing.resampleBicubic(
                image, to: size(of: image, multiple: 48, pixels: 280 * 48 * 48, enlarge: true)))
        return [qwen, gemma].map { MediaProcessing.asMLXArray($0) }.count
    }

    private static func size(
        of image: CIImage, multiple: CGFloat, pixels: CGFloat, enlarge: Bool
    ) -> CGSize {
        let (width, height) = (image.extent.width, image.extent.height)
        let fit = (pixels / (width * height)).squareRoot()
        let scale = enlarge ? fit : min(1, fit)
        func side(_ length: CGFloat) -> CGFloat {
            max(1, (length * scale / multiple).rounded(enlarge ? .down : .toNearestOrAwayFromZero)) * multiple
        }
        return CGSize(width: side(width), height: side(height))
    }

    private static func photo(
        width: Int, height: Int, space: CFString, orientation: CGImagePropertyOrientation
    ) -> Data? {
        guard let space = CGColorSpace(name: space),
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        for step in 0 ..< 30 {
            let (red, green) = (CGFloat(step * 7 % 11) / 10, CGFloat(step * 5 % 7) / 6)
            context.setFillColor(red: red, green: green, blue: 1 - red, alpha: 1)
            context.fill(
                CGRect(
                    x: step * 53 % 100 * width / 100, y: step * 37 % 100 * height / 100,
                    width: width / 7, height: height / 6))
        }
        let data = NSMutableData()
        guard let image = context.makeImage(),
            let file = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(
            file, image,
            [
                kCGImageDestinationLossyCompressionQuality: 0.8,
                kCGImagePropertyOrientation: orientation.rawValue,
            ] as CFDictionary)
        return CGImageDestinationFinalize(file) ? data as Data : nil
    }
}
