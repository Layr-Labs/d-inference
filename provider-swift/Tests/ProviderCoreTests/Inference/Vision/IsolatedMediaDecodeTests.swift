// Copyright © 2026 Eigen Labs.
@preconcurrency import AVFoundation
import CoreImage
import DarkbloomMediaDecoderProtocol
import DarkbloomMediaDecoderService
import Foundation
import ImageIO
import MLXLMCommon
import MLXVLM
import Testing
@testable import ProviderCore

/// The isolated media decoder: the sandboxed helper decodes HEIC, AVIF and
/// H.264/HEVC/AV1 video, and the provider reads video frames through a proxy
/// movie (T-072). Each reading is checked against ImageIO's or VideoToolbox's
/// own decode of the same file in this test process; the fixture process
/// checks that serving's path starts no decoder service.
@Suite(.serialized)
struct IsolatedMediaDecodeTests {
    private static let videoDecoderService = "com.apple.coremedia.videodecoder"

    /// The codec package's fixtures: 128 x 72 quadrant stills and 12-frame
    /// block-pattern movies (`libs/darkbloom-media-decoder/scripts/fixtures`).
    private static let codecFixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("libs/darkbloom-media-decoder/Tests/DarkbloomMediaCodecsTests/Fixtures")

    private static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: codecFixtures.appendingPathComponent(name))
    }

    private static var products: URL {
        let bundle = Bundle(for: IsolatedMediaDecodeAnchor.self).bundleURL
        return bundle.pathExtension == "xctest" ? bundle.deletingLastPathComponent() : bundle
    }

    // MARK: Helper process

    @Test func theHelperRunsConfinedInItsSandbox() throws {
        let helper = try MediaDecoderHelper.start(memoryBudget: 512 << 20)
        defer { helper.terminate() }
        let reply: MediaDecoderReply
        do {
            reply = try helper.exchange(.sandboxStatus, maxReplyBytes: 64, timeout: 30)
        } catch {
            // Exit 70 is the helper refusing its sandbox (`MediaDecoderProcess.ExitCode`).
            Issue.record("the helper failed (\(error)): \(Self.describe(waitStatus: helper.reapedWaitStatus))")
            return
        }
        guard case .sandboxStatus(let status) = reply else {
            Issue.record("the helper answered \(reply)")
            return
        }
        #expect(status.sandboxed)
        #expect(status.fileReadDenied && status.fileWriteDenied && status.networkDenied)
        #expect(status.processExecDenied && status.decoderServiceDenied)
        #expect(status.isConfined)
    }

    /// `sandbox_check` answers "denied" for a path that does not exist, so a
    /// self-check naming one would pass whatever the policy. This test process
    /// is not sandboxed, so it must see every check allowed.
    @Test func theSelfCheckSeesNothingDeniedOutsideASandbox() {
        let status = MediaDecoderProcess.sandboxStatus()
        #expect(!status.sandboxed)
        #expect(!status.fileReadDenied && !status.fileWriteDenied && !status.networkDenied)
        #expect(!status.processExecDenied && !status.decoderServiceDenied)
    }

    /// The helper's sandbox entry and self-check, run in the fixture process,
    /// which reports each step as it happens: on a Mac whose sandbox the
    /// helper refuses, or that ends a process entering it, the failure shows
    /// how far it got. (macOS 27.2 kills a process entering Apple's named
    /// pure-computation profile, which the helper therefore does not use.)
    @Test func thisMacsSandboxDeniesWhatTheHelperRequires() throws {
        let process = Process()
        process.executableURL = Self.products.appendingPathComponent("isolated-media-service-fixture")
        process.arguments = ["--sandbox-status"]
        let steps = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = steps
        try process.run()
        let lines = String(decoding: steps.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").map(String.init)
        process.waitUntilExit()
        let ending = "\(process.terminationReason == .exit ? "exit" : "signal") \(process.terminationStatus)"
        let reported = Dictionary(lines.compactMap { line -> (String, Bool)? in
            let pair = line.split(separator: " ")
            return pair.count == 2 ? (String(pair[0]), pair[1] == "true") : nil
        }, uniquingKeysWith: { $1 })
        let required = ["entered", "sandboxed", "fileReadDenied", "fileWriteDenied", "networkDenied",
                        "processExecDenied", "decoderServiceDenied"]
        #expect(ending == "exit 0" && required.allSatisfy { reported[$0] == true },
                "\(ending): \(lines.joined(separator: " | "))")
    }

    private static func describe(waitStatus: Int32?) -> String {
        guard let status = waitStatus else { return "not reaped" }
        let signal = status & 0x7f
        return signal == 0 ? "exit \((status >> 8) & 0xff)" : "signal \(signal)"
    }

    @Test func aMissingHelperFailsToLaunchAndAnOverBudgetHelperIsKilled() throws {
        let missing = MediaDecoderLauncher(executable: URL(fileURLWithPath: "/nonexistent/darkbloom-media-decoder"))
        #expect(throws: MediaDecoderHelper.Failure.launchFailed) {
            _ = try MediaDecoderHelper.start(memoryBudget: 512 << 20, launcher: missing)
        }
        // Any running process is over a one-byte budget: the watchdog kills it
        // and the pending read fails.
        let helper = try MediaDecoderHelper.start(memoryBudget: 1)
        #expect(throws: MediaDecoderHelper.Failure.helperFailed) {
            _ = try helper.exchange(
                .decodeStill(format: .heif, data: try Self.fixture("quadrants.heic"), maxPixels: 1 << 20, threads: 1),
                maxReplyBytes: 1 << 20, timeout: 30)
        }
    }

    // MARK: Stills

    /// RGBA8 sRGB pixels of an image rendered at its own extent.
    private static func pixels(_ image: CIImage) -> (width: Int, height: Int, bytes: [UInt8]) {
        let width = Int(image.extent.width), height = Int(image.extent.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        CIContext(options: [.useSoftwareRenderer: true]).render(
            image, toBitmap: &bytes, rowBytes: width * 4, bounds: image.extent, format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return (width, height, bytes)
    }

    /// ImageIO's oriented decode, as `decodeImageData` did before the helper.
    private static func imageIO(_ data: Data) throws -> CIImage {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? UInt32)
            .flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        let oriented = CIImage(cgImage: image).oriented(orientation)
        return oriented.transformed(
            by: CGAffineTransform(translationX: -oriented.extent.origin.x, y: -oriented.extent.origin.y))
    }

    @Test(arguments: ["quadrants.heic", "quadrants-orientation6.heic", "quadrants.avif", "quadrants-irot3.avif",
                      "alpha.heic", "alpha.avif"])
    func stillsDecodeInTheHelperAsImageIODoes(_ name: String) throws {
        let data = try Self.fixture(name)
        #expect(IsolatedStillDecode.format(of: data) != nil)
        guard case .ciImage(let helper) = try MediaIngest.decodeImageData(data).source else {
            Issue.record("\(name) did not decode to an image")
            return
        }
        let ours = Self.pixels(helper)
        let reference = Self.pixels(try Self.imageIO(data))
        #expect(ours.width == reference.width && ours.height == reference.height, "\(name)")
        guard ours.bytes.count == reference.bytes.count else { return }
        var total = 0, far = 0
        for (a, b) in zip(ours.bytes, reference.bytes) {
            let difference = abs(Int(a) - Int(b))
            total += difference
            if difference > 24 { far += 1 }
        }
        // Different YCbCr conversions and chroma upsampling: close everywhere
        // but along the color edges, where subsampled chroma is interpolated.
        let mean = Double(total) / Double(ours.bytes.count)
        let farShare = Double(far) / Double(ours.bytes.count)
        #expect(mean < 3, "\(name) mean difference \(mean)")
        #expect(farShare < 0.03, "\(name) share of samples off by more than 24: \(farShare)")
    }

    @Test func stillFailuresKeepTheirMediaErrors() throws {
        let data = try Self.fixture("quadrants.heic")
        // The header count refuses before any decode…
        #expect(throws: MediaIngest.MediaError.self) { _ = try MediaIngest.decodeImageData(data, maxImagePixels: 64) }
        // …and without it the helper's own limit does.
        do {
            _ = try IsolatedStillDecode.decode(data, format: .heif, maxPixels: 64, knownPixels: nil)
            Issue.record("an over-limit still decoded")
        } catch MediaIngest.MediaError.mediaTooLarge {}
        do {
            _ = try IsolatedStillDecode.decode(data.prefix(data.count / 2), format: .heif, maxPixels: 1 << 20,
                                               knownPixels: nil)
            Issue.record("a truncated still decoded")
        } catch MediaIngest.MediaError.imageDecodeFailed {}
    }

    // MARK: Video

    /// Every BGRA frame AVFoundation decodes from `movie`, with its time.
    private static func frames(_ movie: AVAsset) async throws -> [(time: CMTime, pixels: [UInt8], width: Int)] {
        let track = try #require(try await movie.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: movie)
        let output = AVAssetReaderTrackOutput(
            track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        #expect(reader.startReading())
        var frames: [(CMTime, [UInt8], Int)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            var pixels: [UInt8] = []
            pixels.reserveCapacity(width * height * 4)
            for row in 0 ..< height { pixels.append(contentsOf: UnsafeBufferPointer(start: base + row * stride, count: width * 4)) }
            frames.append((CMSampleBufferGetPresentationTimeStamp(sample), pixels, width))
        }
        #expect(reader.status == .completed)
        return frames
    }

    private static func compare(source data: Data, proxy: IsolatedVideoProxy, _ label: String) async throws {
        let reference = try await InMemoryVideoAsset(videoData: data).withAsset { try await Self.frames($0) }
        let ours = try await InMemoryVideoAsset(proxy: proxy).withAsset { try await Self.frames($0) }
        #expect(ours.count == reference.count && ours.count == proxy.frameCount, "\(label) frame count")
        for (index, (a, b)) in zip(ours, reference).enumerated() {
            #expect(abs(a.time.seconds - b.time.seconds) < 1e-6, "\(label) frame \(index) time")
            guard a.pixels.count == b.pixels.count else {
                Issue.record("\(label) frame \(index) size")
                continue
            }
            var total = 0
            for (x, y) in zip(a.pixels, b.pixels) { total += abs(Int(x) - Int(y)) }
            #expect(Double(total) / Double(a.pixels.count) < 4, "\(label) frame \(index) pixels")
        }
    }

    @Test(arguments: ["h264-bframes.mp4", "hevc-bframes.mov", "av1.mp4"])
    func moviesReadThroughTheProxyAsTheirSourcesDecode(_ name: String) async throws {
        let data = try Self.fixture(name)
        let proxy = try #require(try await IsolatedVideoProxy.make(data))
        if name == "av1.mp4", !(try await Self.decodesInThisProcess(data)) {
            // A Mac without an AV1 decoder has no reference; the proxy still reads.
            #expect(proxy.frameCount == 12)
            return
        }
        try await Self.compare(source: data, proxy: proxy, name)
    }

    private static func decodesInThisProcess(_ data: Data) async throws -> Bool {
        try await InMemoryVideoAsset(videoData: data).withAsset { movie in
            guard let track = try await movie.loadTracks(withMediaType: .video).first else { return false }
            return try await track.load(.isDecodable)
        }
    }

    /// A movie AVFoundation writes here: H.264 with frame reordering, rotated
    /// by its track transform, and one second of AAC sound.
    private static func writtenMovie(
        width: Int = 160, height: Int = 96, frames: Int = 30, fileType: AVFileType = .mov
    ) async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "isolated-\(UUID().uuidString).\(fileType == .mov ? "mov" : "mp4")")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: true, AVVideoMaxKeyFrameIntervalKey: 10],
        ])
        video.transform = CGAffineTransform(rotationAngle: .pi / 2)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
        ])
        writer.add(video)
        writer.add(audio)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0 ..< frames {
            while !video.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            let pool = try #require(adaptor.pixelBufferPool)
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = try #require(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pixels)
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let pixel = base + y * stride + x * 4
                    pixel[0] = UInt8((x * 255) / width)
                    pixel[1] = UInt8((y * 255) / height)
                    pixel[2] = UInt8((index * 8) % 256)
                    pixel[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(index), timescale: 30)))
        }
        video.markAsFinished()
        // One second of a 440 Hz tone in 1,024-frame buffers.
        let rate = 44_100.0
        var description = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 2,
            mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &format)
        for start in stride(from: 0, to: 44_100, by: 1024) {
            while !audio.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            let count = min(1024, 44_100 - start)
            var samples = (0 ..< count).map { Int16(sin(Double(start + $0) * 2 * .pi * 440 / rate) * 8000) }
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: count * 2, blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: count * 2, flags: 0, blockBufferOut: &block)
            samples.withUnsafeMutableBytes { _ = CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: count * 2) }
            var sample: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: count,
                presentationTimeStamp: CMTime(value: Int64(start), timescale: 44_100), packetDescriptions: nil,
                sampleBufferOut: &sample)
            #expect(audio.append(try #require(sample)))
        }
        audio.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
        return try Data(contentsOf: url)
    }

    /// AVFoundation reads a `BGRA` sample only with rows padded to 32 bytes,
    /// so a width that is not a multiple of 8 pixels (OpenRouter's 1490 px
    /// readiness clip) reads through padded proxy rows.
    @Test func aWidthOffTheRowAlignmentReadsThroughPaddedRows() async throws {
        let data = try await Self.writtenMovie(width: 1_002, height: 64, frames: 6)
        let proxy = try #require(try await IsolatedVideoProxy.make(data))
        #expect(proxy.rowBytes == 4_032 && proxy.frameBytes == 4_032 * 64)
        try await Self.compare(source: data, proxy: proxy, "1002 px")
    }

    @Test func aWrittenMovieKeepsItsTimingTransformAndSound() async throws {
        let data = try await Self.writtenMovie()
        let proxy = try #require(try await IsolatedVideoProxy.make(data))
        try await Self.compare(source: data, proxy: proxy, "written")
        let source = try InMemoryVideoAsset(videoData: data)
        let proxied = try InMemoryVideoAsset(proxy: proxy)
        typealias Shape = (CMTime, CGAffineTransform, CGSize, Int, CMTimeRange, AudioFormatID?)
        func shape(_ asset: InMemoryVideoAsset) async throws -> Shape {
            try await asset.withAsset { movie in
                let video = try #require(try await movie.loadTracks(withMediaType: .video).first)
                let sound = try await movie.loadTracks(withMediaType: .audio)
                let format = try await sound.first?.load(.formatDescriptions).first
                return (try await movie.load(.duration), try await video.load(.preferredTransform),
                        try await video.load(.naturalSize), sound.count,
                        try await sound.first?.load(.timeRange) ?? .zero,
                        format.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mFormatID })
            }
        }
        let (a, b) = (try await shape(source), try await shape(proxied))
        #expect(abs(a.0.seconds - b.0.seconds) < 0.002, "duration")
        #expect(a.1 == b.1, "transform")
        #expect(a.2 == b.2, "natural size")
        #expect(a.3 == 1 && b.3 == 1, "one sound track")
        #expect(a.4 == b.4, "sound time range")
        #expect(a.5 == kAudioFormatMPEG4AAC && b.5 == kAudioFormatMPEG4AAC, "AAC")
    }

    /// The sound decodes through the proxy exactly as through its source in
    /// either container. AVFoundation reads an MP4's AAC entry, and so finds
    /// its magic cookie, only when the movie's brands are not QuickTime's.
    @Test(arguments: [AVFileType.mov, .mp4])
    func soundDecodesThroughTheProxyAsThroughItsSource(_ fileType: AVFileType) async throws {
        let data = try await Self.writtenMovie(frames: 6, fileType: fileType)
        let proxy = try #require(try await IsolatedVideoProxy.make(data))
        #expect(proxy.contentType == fileType)
        let source = try await Self.decodedSound(try InMemoryVideoAsset(videoData: data))
        let proxied = try await Self.decodedSound(try InMemoryVideoAsset(proxy: proxy))
        #expect(source.count >= 44_100, "\(fileType.rawValue) source samples")
        #expect(proxied == source, "\(fileType.rawValue) samples")
    }

    /// The movie's sound decoded to 32-bit float samples.
    private static func decodedSound(_ asset: InMemoryVideoAsset) async throws -> [Float] {
        try await asset.withAsset { movie in
            let track = try #require(try await movie.loadTracks(withMediaType: .audio).first)
            let reader = try AVAssetReader(asset: movie)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
            ])
            reader.add(output)
            #expect(reader.startReading())
            var samples: [Float] = []
            while let buffer = output.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
                let length = CMBlockBufferGetDataLength(block)
                var chunk = [Float](repeating: 0, count: length / 4)
                chunk.withUnsafeMutableBytes {
                    _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
                }
                samples += chunk
            }
            #expect(reader.status == .completed, "\(String(describing: reader.error))")
            return samples
        }
    }

    @Test func decodeVideoServesHelperCodecsThroughTheProxy() async throws {
        let data = try Self.fixture("hevc-bframes.mov")
        let uri = "data:video/quicktime;base64," + data.base64EncodedString()
        let decoded = try await MediaIngest.decodeVideo(uri)
        guard case .memoryBacked(let owner) = decoded.video.source else {
            Issue.record("decodeVideo returned another source")
            return
        }
        #expect(owner.encodedByteCount == data.count)
        #expect(owner.byteCount > data.count, "the proxy movie, not the source")
        let metadata = try await MediaProcessing.metadata(for: owner)
        #expect(abs(metadata.duration.seconds - 1) < 0.01)
        #expect(metadata.tracks.first?.decodedFrameDimensions == [CGSize(width: 128, height: 72)])
        #expect(decoded.framePixels == 128 * 72)
    }

    @Test func aStreamTheHelperCannotDecodeFailsAtIngest() async throws {
        var data = try Self.fixture("h264-bframes.mp4")
        // Overwrite the coded samples (the mdat payload) with noise.
        let boxes = QuickTimeBoxes.children(of: data[...])
        let mdat = try #require(boxes.first { $0.type == "mdat" })
        for index in mdat.body.indices { data[index] = UInt8(truncatingIfNeeded: index &* 2_654_435_761 >> 13) }
        await #expect(throws: MediaIngest.MediaError.self) { _ = try await IsolatedVideoProxy.make(data) }
    }

    /// AVFoundation fills an uncompressed frame it could not read with blank or
    /// partial bytes and reports success, from a reader and an image generator
    /// alike (read on macOS 27.0 with 1280 × 720 frames). A helper that stops
    /// partway therefore fails the operation through both loaders.
    @Test func aHelperThatStopsPartwayFailsTheReadsOfItsMovie() async throws {
        let data = try await Self.writtenMovie(width: 1_280, height: 720, frames: 6)
        let proxy = try #require(try await IsolatedVideoProxy.make(data))
        proxy.helper.terminate()
        // The provider's loader, which Nemotron Super reads through.
        let provider = try InMemoryVideoAsset(proxy: proxy)
        await #expect(throws: VideoReaderFailure.self) {
            try await provider.withAsset { try await Self.readEveryFrame($0) }
        }
        // The SDK's loader, which every other reader uses.
        let owner = try MemoryBackedVideoAsset(source: proxy)
        do {
            _ = try await MediaProcessing.asProcessedSequence(.memoryBacked(owner), samplesPerSecond: 30)
            Issue.record("frames sampled past the stopped helper")
        } catch let failure as VideoReaderFailure {
            #expect(!failure.isTransient, "\(failure)")
        }
    }

    /// Reads every frame's pixels, whatever the reader's outcome.
    private static func readEveryFrame(_ movie: AVAsset) async throws {
        let track = try #require(try await movie.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: movie)
        let output = AVAssetReaderTrackOutput(
            track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        guard reader.startReading() else { return }
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            _ = CVPixelBufferGetBaseAddress(buffer)?.load(as: UInt8.self)
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
    }

    @Test func proxyEditsShiftTheSourceEditsToTheFirstFrame() throws {
        // A B-frame movie's edit starts at its first presented frame.
        #expect(try IsolatedVideoProxy.proxyEdits(
            [.init(duration: 1000, mediaStart: 2048, rate: 1 << 16)], firstTime: 2048, mediaTimescale: 12288,
            movieTimescale: 1000) == [.init(duration: 1000, mediaTime: 0, rate: 1 << 16)])
        // An edit before the first frame shows nothing until it.
        #expect(try IsolatedVideoProxy.proxyEdits(
            [.init(duration: 1000, mediaStart: 0, rate: 1 << 16)], firstTime: 1229, mediaTimescale: 12288,
            movieTimescale: 1000) == [.init(duration: 100, mediaTime: -1, rate: 1 << 16),
                                      .init(duration: 900, mediaTime: 0, rate: 1 << 16)])
        // Empty edits stay empty; later edits keep their offset.
        #expect(try IsolatedVideoProxy.proxyEdits(
            [.init(duration: 500, mediaStart: nil, rate: 1 << 16), .init(duration: 10, mediaStart: 300, rate: 1 << 15)],
            firstTime: 100, mediaTimescale: 600, movieTimescale: 600)
            == [.init(duration: 500, mediaTime: -1, rate: 1 << 16), .init(duration: 10, mediaTime: 200, rate: 1 << 15)])
    }

    /// Apple's decoders tag an untagged frame BT.601 up to 704 × 576 and
    /// BT.709 above it, read on macOS 27.0; the helper converts the same way.
    @Test func untaggedFramesTakeApplesMatrixForTheirSize() throws {
        func matrix(_ width: Int32, _ height: Int32) throws -> VideoMatrix {
            var description: CMFormatDescription?
            CMVideoFormatDescriptionCreate(
                allocator: nil, codecType: kCMVideoCodecType_H264, width: width, height: height, extensions: nil,
                formatDescriptionOut: &description)
            return IsolatedVideoDemux.colorConversion(try #require(description), width: width, height: height).0
        }
        for (width, height) in [(160, 96), (640, 480), (704, 576), (704, 64), (64, 576)] as [(Int32, Int32)] {
            #expect(try matrix(width, height) == .bt601, "\(width) x \(height)")
        }
        for (width, height) in [(706, 64), (64, 578), (720, 480), (720, 576), (1_002, 64)] as [(Int32, Int32)] {
            #expect(try matrix(width, height) == .bt709, "\(width) x \(height)")
        }
    }

    // MARK: Services

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/bin/launchctl")))
    func servingsDecodePathStartsNoDecoderService() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("isolated-media-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var paths: [String] = []
        for name in ["quadrants.heic", "quadrants.avif", "h264-bframes.mp4", "hevc-bframes.mov", "av1.mp4"] {
            let url = directory.appendingPathComponent(name)
            try Self.fixture(name).write(to: url)
            paths.append(url.path)
        }
        let written = directory.appendingPathComponent("written.mov")
        try await Self.writtenMovie().write(to: written)
        paths.append(written.path)

        let process = Process()
        process.executableURL = Self.products.appendingPathComponent("isolated-media-service-fixture")
        process.arguments = paths
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        try #require(process.terminationReason == .exit && process.terminationStatus == 0,
                     "the fixture decoded every file and read its services")
        let lines = text.split(separator: "\n").map(String.init)
        try #require(lines.first == "services:")
        #expect(!lines.contains(Self.videoDecoderService), "services: \(lines.dropFirst())")
    }
}

private final class IsolatedMediaDecodeAnchor {}
