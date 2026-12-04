// Copyright © 2026 Eigen Labs.
import CoreGraphics
import DarkbloomClusterProtocol
import Foundation
import ImageIO
import Testing
@testable import ProviderCore

/// Which image types ImageIO decodes inside the process (`InProcessImageTypes`),
/// as observed: a fixture process decodes them, then reads the XPC services
/// launchd started for it. Also the refusal path, which no build turns on
/// today (T-063).
struct InProcessImageDecodeTests {
    private static let videoDecoderService = "com.apple.coremedia.videodecoder"

    private static func encoded(_ type: String, width: Int = 48, height: Int = 32) -> Data? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        for x in stride(from: 0, to: width, by: 8) {
            context.setFillColor(red: CGFloat(x) / CGFloat(width), green: 0.6, blue: 0.4, alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: 8, height: height))
        }
        let output = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(output, type as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    /// One encoding of every in-process type; ImageIO encodes all but WebP,
    /// which comes from the Nemotron fixtures (`cwebp` output).
    private static func inProcessSamples() throws -> [String: Data] {
        var samples: [String: Data] = [:]
        for type in InProcessImageTypes.identifiers where type != "org.webmproject.webp" {
            samples[type] = try #require(encoded(type), "ImageIO encodes \(type)")
        }
        samples["org.webmproject.webp"] = try NemotronSuperImageFixtures.data("webp-rgba8-lossy.webp")
        return samples
    }

    private static var fixture: String {
        let bundle = Bundle(for: InProcessImageDecodeAnchor.self).bundleURL
        let products = bundle.pathExtension == "xctest" ? bundle.deletingLastPathComponent() : bundle
        return products.appendingPathComponent("image-decode-service-fixture").path
    }

    /// The services launchd started for a fixture process that decoded `images`.
    private static func servicesAfterDecoding(_ images: [Data]) throws -> [String] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("in-process-image-decode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = try images.enumerated().map { index, data in
            let url = directory.appendingPathComponent("image-\(index)")
            try data.write(to: url)
            return url.path
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: fixture)
        process.arguments = paths
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        try #require(process.terminationReason == .exit && process.terminationStatus == 0,
                     "the fixture decoded every image and read its services")
        let lines = text.split(separator: "\n").map(String.init)
        try #require(lines.first == "services:")
        return Array(lines.dropFirst())
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/bin/launchctl")))
    func theInProcessTypesStartNoServiceAndHEICAndAVIFDo() throws {
        let samples = try Self.inProcessSamples()
        #expect(Set(samples.keys) == InProcessImageTypes.identifiers)
        for (type, data) in samples { #expect(InProcessImageTypes.typeIdentifier(of: data) == type) }
        // A fresh process decodes them all and launchd started nothing for it.
        #expect(try Self.servicesAfterDecoding(Array(samples.values)) == [])
        // The control: HEIC and AVIF, where this Mac encodes them, decode in
        // VideoToolbox's service (the accepted residual, T-063).
        for type in ["public.heic", "public.avif"] {
            guard let data = Self.encoded(type) else { continue }
            #expect(InProcessImageTypes.refusal(typeIdentifier: InProcessImageTypes.typeIdentifier(of: data))
                    == .notDecodedInProcess)
            #expect(try Self.servicesAfterDecoding([data]).contains(Self.videoDecoderService), "\(type)")
        }
    }

    @Test func theRefusalPathJudgesTheBytesWhereEnforced() throws {
        for type in ["public.heic", "public.heif", "public.avif", "com.adobe.raw-image"] {
            #expect(InProcessImageTypes.refusal(typeIdentifier: type) == .notDecodedInProcess, "\(type)")
        }
        #expect(InProcessImageTypes.refusal(typeIdentifier: nil) == .unrecognized)
        let png = try #require(Self.encoded("public.png"))
        try MediaIngest.requireInProcessImageType(png, enforced: true)
        let garbage = Data("not an image at all, only text".utf8)
        #expect(InProcessImageTypes.refusal(for: garbage, enforced: true) == .unrecognized)
        do {
            try MediaIngest.requireInProcessImageType(garbage, enforced: true)
            Issue.record("unrecognized bytes were admitted where enforced")
        } catch MediaIngest.MediaError.imageDecodeFailed {}
        if let heic = Self.encoded("public.heic") {
            do {
                try MediaIngest.requireInProcessImageType(heic, enforced: true)
                Issue.record("HEIC was admitted where enforced")
            } catch MediaIngest.MediaError.unsupportedMedia(let detail) {
                #expect(detail == InProcessImageTypes.refusalDetail)
            }
            // Not enforced: the decode decides, as before.
            try MediaIngest.requireInProcessImageType(heic, enforced: false)
        }
        try MediaIngest.requireInProcessImageType(garbage, enforced: false)
    }

    /// Release builds decode HEIC, AVIF and video (an accepted residual);
    /// local and test builds never refuse.
    @Test func noBuildRefusesToday() {
        #expect(!InProcessImageTypes.refusesOtherTypesInReleaseBuilds)
        #expect(!InProcessImageTypes.enforcedInThisBuild)
    }
}

private final class InProcessImageDecodeAnchor {}
