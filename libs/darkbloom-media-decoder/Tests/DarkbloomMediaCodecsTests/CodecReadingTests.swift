// Copyright © 2026 Eigen Labs.
import AVFoundation
import DarkbloomMediaCodecs
import Foundation
import Testing

/// Fixed readings of the synthetic fixtures (`scripts/fixtures/`): four colored
/// quadrants and a centered 16 x 16 gray block. Lossy coding moves a sample a
/// few levels, so readings carry a tolerance.
struct CodecReadingTests {
    static let red: (Int, Int, Int) = (220, 40, 40)
    static let green: (Int, Int, Int) = (40, 200, 60)
    static let blue: (Int, Int, Int) = (40, 60, 210)
    static let white: (Int, Int, Int) = (235, 235, 235)

    static func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    static func decodeImage(_ name: String, maxPixels: UInt64 = 1 << 24) throws -> (dmd_status, dmd_image) {
        let data = try fixture(name)
        var image = dmd_image()
        let status = data.withUnsafeBytes { bytes in
            let base = bytes.bindMemory(to: UInt8.self).baseAddress
            return name.hasSuffix(".heic")
                ? dmd_decode_heif(base, bytes.count, maxPixels, 2, &image)
                : dmd_decode_avif(base, bytes.count, maxPixels, 2, &image)
        }
        return (status, image)
    }

    /// RGBA at (x, y) of a decoded still.
    static func rgba(_ image: dmd_image, _ x: Int, _ y: Int) -> (Int, Int, Int, Int) {
        let p = image.pixels + y * image.bytes_per_row + x * 4
        return (Int(p[0]), Int(p[1]), Int(p[2]), Int(p[3]))
    }

    static func expectColor(
        _ actual: (Int, Int, Int), _ expected: (Int, Int, Int), tolerance: Int = 10,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let close = abs(actual.0 - expected.0) <= tolerance && abs(actual.1 - expected.1) <= tolerance
            && abs(actual.2 - expected.2) <= tolerance
        #expect(close, "read \(actual), expected \(expected)", sourceLocation: sourceLocation)
    }

    @Test(arguments: ["quadrants.heic", "quadrants.avif"])
    func stillReadsQuadrants(name: String) throws {
        var (status, image) = try Self.decodeImage(name)
        defer { dmd_image_free(&image) }
        #expect(status == DMD_OK)
        #expect(image.width == 128 && image.height == 72)
        func color(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let p = Self.rgba(image, x, y)
            return (p.0, p.1, p.2)
        }
        Self.expectColor(color(16, 12), Self.red)
        Self.expectColor(color(112, 12), Self.green)
        Self.expectColor(color(16, 60), Self.blue)
        Self.expectColor(color(112, 60), Self.white)
        Self.expectColor(color(64, 36), (130, 130, 130))
        #expect(image.icc_size > 0 || image.has_cicp != 0)
    }

    /// A 90-degree clockwise rotation (`irot` angle 3; ImageIO reports EXIF
    /// orientation 6): the decoder applies it, as ImageIO's oriented decode does.
    /// ImageIO writes the HEIC's `irot`; the AVIF is ImageIO's file with its
    /// `irot` angle (written as 0) set to 3.
    @Test(arguments: ["quadrants-orientation6.heic", "quadrants-irot3.avif"])
    func stillAppliesRotation(name: String) throws {
        var (status, image) = try Self.decodeImage(name)
        defer { dmd_image_free(&image) }
        #expect(status == DMD_OK)
        #expect(image.width == 72 && image.height == 128)
        func color(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let p = Self.rgba(image, x, y)
            return (p.0, p.1, p.2)
        }
        Self.expectColor(color(12, 16), Self.blue)
        Self.expectColor(color(60, 16), Self.red)
        Self.expectColor(color(12, 112), Self.white)
        Self.expectColor(color(60, 112), Self.green)
    }

    @Test(arguments: ["alpha.avif", "alpha.heic"])
    func stillKeepsStraightAlpha(name: String) throws {
        var (status, image) = try Self.decodeImage(name)
        defer { dmd_image_free(&image) }
        #expect(status == DMD_OK)
        #expect(image.has_alpha != 0)
        let left = Self.rgba(image, 2, 12), right = Self.rgba(image, 125, 12)
        #expect(abs(left.3 - 251) <= 6 && abs(right.3 - 59) <= 6, "alpha \(left.3) ... \(right.3)")
        // Not premultiplied: the color holds where alpha falls.
        Self.expectColor((right.0, right.1, right.2), Self.green, tolerance: 14)
    }

    @Test(arguments: ["quadrants.heic", "quadrants.avif"])
    func stillOverThePixelLimitIsRefused(name: String) throws {
        var (status, image) = try Self.decodeImage(name, maxPixels: 128 * 72 - 1)
        defer { dmd_image_free(&image) }
        #expect(status == DMD_ERROR_LIMIT)
        #expect(image.pixels == nil)
    }

    @Test func truncatedStillIsInvalid() throws {
        let data = try Self.fixture("quadrants.heic").prefix(200)
        var image = dmd_image()
        let status = data.withUnsafeBytes {
            dmd_decode_heif($0.bindMemory(to: UInt8.self).baseAddress, $0.count, 1 << 24, 1, &image)
        }
        #expect(status == DMD_ERROR_INVALID)
        dmd_image_free(&image)
    }

    /// BT.709 limited-range code points to RGB: black, white, and the primaries.
    @Test func yuvConversionReadsKnownCodePoints() {
        let cases: [(y: UInt8, cb: UInt8, cr: UInt8, rgb: (Int, Int, Int))] = [
            (16, 128, 128, (0, 0, 0)),
            (235, 128, 128, (255, 255, 255)),
            (63, 102, 240, (255, 0, 0)),
            (173, 42, 26, (0, 255, 0)),
            (32, 240, 118, (0, 0, 255)),
        ]
        for c in cases {
            var y = c.y, cb = c.cb, cr = c.cr
            var bgra = [UInt8](repeating: 0, count: 4)
            withUnsafePointer(to: &y) { yp in
                withUnsafePointer(to: &cb) { cbp in
                    withUnsafePointer(to: &cr) { crp in
                        let planes: [UnsafePointer<UInt8>?] = [yp, cbp, crp]
                        let strides = [1, 1, 1]
                        planes.withUnsafeBufferPointer { p in
                            strides.withUnsafeBufferPointer { s in
                                dmd_yuv_to_bgra(p.baseAddress, s.baseAddress, 1, 1, 0, 0, 8, 0, DMD_MATRIX_BT709, 0,
                                                &bgra, 4)
                            }
                        }
                    }
                }
            }
            Self.expectColor((Int(bgra[2]), Int(bgra[1]), Int(bgra[0])), c.rgb, tolerance: 3)
            #expect(bgra[3] == 255)
        }
    }

    // MARK: - Video

    struct Track {
        var codec: dmd_codec
        var configuration: Data
        var width: UInt32
        var height: UInt32
        var samples: [(data: Data, pts: Int64, isSync: Bool)]

        /// Each sample's `later_pts_floor`: the earliest timestamp after it.
        var laterFloors: [Int64] {
            var floors = [Int64](repeating: .max, count: samples.count)
            var floor = Int64.max
            for index in samples.indices.reversed() {
                floors[index] = floor
                floor = min(floor, samples[index].pts)
            }
            return floors
        }
    }

    /// Reads a fixture's coded samples in decode order through AVFoundation's
    /// passthrough reader, which decodes nothing.
    static func readTrack(_ name: String) async throws -> Track {
        try await readTrack(at: try #require(Bundle.module.url(forResource: name, withExtension: nil,
                                                                subdirectory: "Fixtures")))
    }

    static func readTrack(at url: URL) async throws -> Track {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let description = try #require(try await track.load(.formatDescriptions).first)
        let subtype = CMFormatDescriptionGetMediaSubType(description)
        let (codec, atom): (dmd_codec, String) = switch subtype {
        case kCMVideoCodecType_H264: (DMD_CODEC_H264, "avcC")
        case kCMVideoCodecType_HEVC: (DMD_CODEC_HEVC, "hvcC")
        default: (DMD_CODEC_AV1, "av1C")
        }
        let atoms = try #require(
            CMFormatDescriptionGetExtension(
                description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                as? [String: Any])
        let configuration = try #require(atoms[atom] as? Data)
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        #expect(reader.startReading())
        var samples: [(Data, Int64, Bool)] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var data = Data(count: CMBlockBufferGetDataLength(block))
            data.withUnsafeMutableBytes { bytes in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count,
                                               destination: bytes.baseAddress!)
            }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[CFString: Any]]
            let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
            samples.append((data, CMSampleBufferGetPresentationTimeStamp(buffer).value, !notSync))
        }
        return Track(codec: codec, configuration: configuration, width: UInt32(dimensions.width),
                     height: UInt32(dimensions.height), samples: samples)
    }

    @Test(arguments: ["h264-bframes.mp4", "hevc-bframes.mov", "av1.mp4"])
    func videoReadsEveryFrameInPresentationOrder(name: String) async throws {
        let track = try await Self.readTrack(name)
        #expect(track.samples.count == 12)
        var video: OpaquePointer?
        let opened = track.configuration.withUnsafeBytes {
            dmd_video_open(track.codec, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, track.width,
                           track.height, DMD_MATRIX_BT709, 0, 2, &video)
        }
        #expect(opened == DMD_OK)
        defer { dmd_video_close(video) }
        var frames: [(levels: (Int, Int, Int), quadrant: (Int, Int, Int), pts: Int64)] = []
        func drain() {
            var bgra: UnsafePointer<UInt8>?
            var pts: Int64 = 0
            while dmd_video_receive(video, &bgra, &pts) == 1, let bgra {
                let at = { (x: Int, y: Int) -> (Int, Int, Int) in
                    let p = bgra + (y * Int(track.width) + x) * 4
                    return (Int(p[2]), Int(p[1]), Int(p[0]))
                }
                frames.append((at(64, 36), at(16, 12), pts))
            }
        }
        for (sample, floor) in zip(track.samples, track.laterFloors) {
            let sent = sample.data.withUnsafeBytes {
                dmd_video_send(video, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, sample.pts, floor)
            }
            #expect(sent == DMD_OK)
            drain()
        }
        #expect(dmd_video_finish(video) == DMD_OK)
        drain()
        #expect(frames.count == 12)
        for (index, frame) in frames.enumerated() {
            let level = 16 + 19 * index
            Self.expectColor(frame.levels, (level, level, level), tolerance: 8)
            Self.expectColor(frame.quadrant, Self.red, tolerance: 12)
        }
        #expect(frames.map(\.pts) == frames.map(\.pts).sorted())
    }

    /// Apple's HEVC encoder codes a small picture larger than it shows (at
    /// least 160 x 64, here 160 x 64 for 48 x 48) and crops it with a
    /// conformance window. Every frame still decodes at the track's size.
    @Test func croppedHEVCPicturesDecodeAtTheTracksSize() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cropped-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 48, AVVideoHeightKey: 48,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 48, kCVPixelBufferHeightKey as String: 48,
        ])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0 ..< 4 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            var buffer: CVPixelBuffer?
            #expect(CVPixelBufferPoolCreatePixelBuffer(nil, try #require(adaptor.pixelBufferPool), &buffer) == 0)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = try #require(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
            let level = UInt8(40 + 50 * index)
            for row in 0 ..< 48 {
                let line = base + row * CVPixelBufferGetBytesPerRow(pixels)
                for x in 0 ..< 48 { (line + x * 4).initialize(from: [level, level, level, 255], count: 4) }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(index), timescale: 2)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)

        let track = try await Self.readTrack(at: url)
        #expect(track.codec == DMD_CODEC_HEVC && track.width == 48 && track.height == 48)
        var video: OpaquePointer?
        let opened = track.configuration.withUnsafeBytes {
            dmd_video_open(track.codec, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, track.width,
                           track.height, DMD_MATRIX_BT709, 0, 1, &video)
        }
        #expect(opened == DMD_OK)
        defer { dmd_video_close(video) }
        var levels: [Int] = []
        func drain() {
            var bgra: UnsafePointer<UInt8>?
            var pts: Int64 = 0
            while dmd_video_receive(video, &bgra, &pts) == 1, let bgra { levels.append(Int(bgra[(24 * 48 + 24) * 4])) }
        }
        for (sample, floor) in zip(track.samples, track.laterFloors) {
            #expect(sample.data.withUnsafeBytes {
                dmd_video_send(video, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, sample.pts, floor)
            } == DMD_OK)
            drain()
        }
        #expect(dmd_video_finish(video) == DMD_OK)
        drain()
        #expect(levels.count == 4)
        for (index, level) in levels.enumerated() { #expect(abs(level - (40 + 50 * index)) <= 8, "frame \(index)") }
    }

    @Test func videoFrameOfAnotherSizeFailsTheStream() async throws {
        let track = try await Self.readTrack("h264-bframes.mp4")
        var video: OpaquePointer?
        let opened = track.configuration.withUnsafeBytes {
            dmd_video_open(track.codec, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, track.width,
                           track.height - 2, DMD_MATRIX_BT709, 0, 1, &video)
        }
        #expect(opened == DMD_OK)
        defer { dmd_video_close(video) }
        var failed = false
        for (sample, floor) in zip(track.samples, track.laterFloors) where !failed {
            failed = sample.data.withUnsafeBytes {
                dmd_video_send(video, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, sample.pts, floor)
            } != DMD_OK
        }
        if !failed { failed = dmd_video_finish(video) != DMD_OK }
        #expect(failed)
    }

    @Test(arguments: ["h264-bframes.mp4", "hevc-bframes.mov", "av1.mp4"])
    func videoRestartsAfterReset(name: String) async throws {
        let track = try await Self.readTrack(name)
        var video: OpaquePointer?
        _ = track.configuration.withUnsafeBytes {
            dmd_video_open(track.codec, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, track.width,
                           track.height, DMD_MATRIX_BT709, 0, 1, &video)
        }
        defer { dmd_video_close(video) }
        for (sample, floor) in zip(track.samples, track.laterFloors).prefix(5) {
            _ = sample.data.withUnsafeBytes {
                dmd_video_send(video, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, sample.pts, floor)
            }
        }
        dmd_video_reset(video)
        var count = 0
        var first: Int?
        var bgra: UnsafePointer<UInt8>?
        var pts: Int64 = 0
        for (sample, floor) in zip(track.samples, track.laterFloors) {
            #expect(sample.data.withUnsafeBytes {
                dmd_video_send(video, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, sample.pts, floor)
            } == DMD_OK)
            while dmd_video_receive(video, &bgra, &pts) == 1, let bgra {
                if first == nil { first = Int(bgra[(36 * Int(track.width) + 64) * 4]) }
                count += 1
            }
        }
        _ = dmd_video_finish(video)
        while dmd_video_receive(video, &bgra, &pts) == 1 { count += 1 }
        #expect(count == 12)
        #expect(abs((first ?? 0) - 16) <= 8)
    }
}
