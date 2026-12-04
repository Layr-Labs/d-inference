// Copyright © 2026 Eigen Labs.
@preconcurrency import AVFoundation
import DarkbloomMediaDecoderProtocol
import Foundation

/// A movie's first video track split into coded samples with AVFoundation's
/// passthrough reader, which decodes nothing and so starts no decoder service.
/// The samples go to the helper; the timing, edits, transform and color tags
/// go into the proxy movie (`IsolatedVideoProxy`).
struct IsolatedVideoDemux: Sendable {
    /// One edit of the track's timeline: `duration` in the movie's timescale,
    /// `mediaStart` in the track's (nil for an empty edit), `rate` 16.16.
    struct Edit: Sendable, Equatable {
        var duration: Int64
        var mediaStart: Int64?
        var rate: Int32
    }

    struct ColorTags: Sendable, Equatable {
        var primaries: UInt16
        var transfer: UInt16
        var matrix: UInt16
    }

    var track: VideoTrackDescription
    /// The track's media timescale.
    var timescale: Int32
    /// Media (pre-edit) presentation times in `timescale`, ascending.
    var presentationTimes: [Int64]
    /// Where the last frame stops presenting, in `timescale`.
    var end: Int64
    var edits: [Edit]
    var preferredTransform: CGAffineTransform
    var naturalSize: CGSize
    /// ITU-T H.273 code points the source declares.
    var colorTags: ColorTags?

    enum Failure: Error, Equatable {
        /// The track's codec is not one the helper decodes.
        case notHelperCodec
        case invalid
        case limit
    }

    /// The most samples one track may have: 600 s at 240 frames per second.
    static let maxSamples = 144_000

    /// The helper's codec for the movie's first video track; nil when the
    /// helper does not decode it.
    static func helperCodec(of data: Data) async throws -> VideoCodec? {
        let asset = try InMemoryVideoAsset(videoData: data)
        return try await asset.withAsset { movie in
            guard let track = try await movie.loadTracks(withMediaType: .video).first,
                let description = try await track.load(.formatDescriptions).first
            else { return nil }
            return try? codec(of: description).0
        }
    }

    /// Splits `data` (an MP4 or QuickTime movie that passed
    /// `MemoryBackedVideoAsset`'s container check). `movieTimescale` is the
    /// timescale the edits are written in.
    static func read(_ data: Data, movieTimescale: Int32) async throws -> IsolatedVideoDemux {
        let asset = try InMemoryVideoAsset(videoData: data)
        return try await asset.withAsset { movie in
            guard let videoTrack = try await movie.loadTracks(withMediaType: .video).first,
                let description = try await videoTrack.load(.formatDescriptions).first
            else { throw Failure.invalid }
            let (codec, atom) = try codec(of: description)
            guard
                let atoms = CMFormatDescriptionGetExtension(
                    description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                    as? [String: Any], let configuration = atoms[atom] as? Data
            else { throw Failure.invalid }
            let dimensions = CMVideoFormatDescriptionGetDimensions(description)
            guard dimensions.width > 0, dimensions.height > 0 else { throw Failure.invalid }
            let timescale = try await videoTrack.load(.naturalTimeScale)
            guard timescale > 0 else { throw Failure.invalid }
            let (samples, end) = try readSamples(movie, track: videoTrack, timescale: timescale)
            let (matrix, fullRange) = colorConversion(description, width: dimensions.width, height: dimensions.height)
            let edits = try edits(
                try await videoTrack.load(.segments), movieTimescale: movieTimescale, mediaTimescale: timescale)
            return IsolatedVideoDemux(
                track: VideoTrackDescription(
                    codec: codec, configuration: configuration, width: UInt32(dimensions.width),
                    height: UInt32(dimensions.height), matrix: matrix, fullRange: fullRange, samples: samples),
                timescale: timescale,
                presentationTimes: samples.map(\.presentationTime).sorted(),
                end: end,
                edits: edits,
                preferredTransform: try await videoTrack.load(.preferredTransform),
                naturalSize: try await videoTrack.load(.naturalSize),
                colorTags: colorTags(description))
        }
    }

    static func codec(of description: CMFormatDescription) throws -> (VideoCodec, String) {
        switch CMFormatDescriptionGetMediaSubType(description) {
        case kCMVideoCodecType_H264: (.h264, "avcC")
        case kCMVideoCodecType_HEVC, FourCharCode(0x6865_7631): (.hevc, "hvcC")  // 'hvc1', 'hev1'
        case kCMVideoCodecType_AV1: (.av1, "av1C")
        default: throw Failure.notHelperCodec
        }
    }

    /// The YCbCr matrix and range the format description declares. Without a
    /// declared matrix, frames up to 704 × 576 are BT.601 and larger ones
    /// BT.709, as Apple's decoders tag them (720 × 480 is BT.709 there).
    static func colorConversion(_ description: CMFormatDescription, width: Int32, height: Int32)
        -> (VideoMatrix, Bool)
    {
        let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any] ?? [:]
        let fullRange = extensions[kCMFormatDescriptionExtension_FullRangeVideo as String] as? Bool ?? false
        let matrices: [String: VideoMatrix] = [
            kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String: .bt601,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String: .bt709,
            kCVImageBufferYCbCrMatrix_ITU_R_2020 as String: .bt2020,
            kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String: .smpte240m,
        ]
        let declared = extensions[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String
        let matrix = declared.flatMap { matrices[$0] } ?? (width <= 704 && height <= 576 ? .bt601 : .bt709)
        return (matrix, fullRange)
    }

    /// The source's color tags as H.273 code points, so the proxy declares
    /// the same primaries and transfer (consumers refuse PQ and HLG by them).
    static func colorTags(_ description: CMFormatDescription) -> ColorTags? {
        let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any] ?? [:]
        func code(_ key: CFString, _ convert: (CFString) -> Int32) -> UInt16? {
            (extensions[key as String] as? String).map { UInt16(clamping: convert($0 as CFString)) }
        }
        let primaries = code(
            kCMFormatDescriptionExtension_ColorPrimaries, CVColorPrimariesGetIntegerCodePointForString)
        let transfer = code(
            kCMFormatDescriptionExtension_TransferFunction, CVTransferFunctionGetIntegerCodePointForString)
        let matrix = code(kCMFormatDescriptionExtension_YCbCrMatrix, CVYCbCrMatrixGetIntegerCodePointForString)
        guard primaries != nil || transfer != nil || matrix != nil else { return nil }
        // 2 is H.273's "unspecified".
        return ColorTags(primaries: primaries ?? 2, transfer: transfer ?? 2, matrix: matrix ?? 2)
    }

    /// Every coded sample in decode order, with media presentation times, and
    /// where the track stops presenting.
    static func readSamples(_ movie: AVAsset, track: AVAssetTrack, timescale: Int32) throws
        -> ([VideoSample], Int64)
    {
        let reader = try AVAssetReader(asset: movie)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.invalid }
        reader.add(output)
        guard reader.startReading() else { throw Failure.invalid }
        defer { reader.cancelReading() }
        var samples: [VideoSample] = []
        var end = Int64.min
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(buffer), CMBlockBufferGetDataLength(block) > 0 else {
                continue  // an empty marker sample carries no frame
            }
            guard CMSampleBufferGetNumSamples(buffer) == 1, samples.count < maxSamples else { throw Failure.limit }
            let time = CMSampleBufferGetPresentationTimeStamp(buffer)
                .convertScale(timescale, method: .roundHalfAwayFromZero)
            guard time.isNumeric else { throw Failure.invalid }
            let duration = CMSampleBufferGetDuration(buffer).convertScale(timescale, method: .roundHalfAwayFromZero)
            end = max(end, time.value + (duration.isNumeric && duration.value > 0 ? duration.value : 1))
            let attachments =
                CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]]
            let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
            samples.append(VideoSample(data: try copy(block), presentationTime: time.value, isSync: !notSync))
        }
        guard reader.status == .completed, !samples.isEmpty,
            Set(samples.map(\.presentationTime)).count == samples.count
        else { throw Failure.invalid }
        return (samples, end)
    }

    /// The track's edit list, as AVFoundation reads it from the source.
    static func edits(_ segments: [AVAssetTrackSegment], movieTimescale: Int32, mediaTimescale: Int32) throws
        -> [Edit]
    {
        try segments.map { segment in
            let mapping = segment.timeMapping
            let duration = mapping.target.duration.convertScale(movieTimescale, method: .roundHalfAwayFromZero)
            guard duration.isNumeric, duration.value >= 0 else { throw Failure.invalid }
            guard !segment.isEmpty else { return Edit(duration: duration.value, mediaStart: nil, rate: 1 << 16) }
            let start = mapping.source.start.convertScale(mediaTimescale, method: .roundHalfAwayFromZero)
            guard start.isNumeric, mapping.target.duration.seconds > 0 else { throw Failure.invalid }
            let rate = (mapping.source.duration.seconds / mapping.target.duration.seconds * 65536).rounded()
            guard rate > 0, rate <= Double(Int32.max) else { throw Failure.invalid }
            return Edit(duration: duration.value, mediaStart: start.value, rate: Int32(rate))
        }
    }

    static func copy(_ block: CMBlockBuffer) throws -> Data {
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { throw Failure.invalid }
        return data
    }
}
