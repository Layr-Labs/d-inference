// Copyright © 2026 Eigen Labs.
@preconcurrency import AVFoundation
import DarkbloomMediaDecoderProtocol
import Foundation
import MLXLMCommon

/// An H.264, HEVC or AV1 movie re-presented as an uncompressed BGRA movie
/// whose frames the sandboxed helper decodes when AVFoundation reads them. AVFoundation reads uncompressed frames without VideoToolbox's
/// decoder service (T-063, T-072), and every model reader keeps working
/// unchanged: the proxy keeps the source's frame times, edit list, transform,
/// natural size and color tags, and carries its sound tracks verbatim.
///
/// Layout: the source's `ftyp`, `moov` (the video track, then the sound
/// tracks), and one `mdat` holding the source's bytes (only when sound tracks
/// point into them) followed by one frame-sized sample per frame in
/// presentation order. AVFoundation parses sample descriptions the QuickTime
/// way when `qt  ` is among a movie's brands and the ISO way otherwise, so
/// the source's brands keep its sound tracks reading as they do there (an
/// MP4's AAC entry keeps its `esds` magic cookie only the ISO way). Each
/// frame row is padded to 32 bytes (`rowBytes`): AVFoundation reads a `BGRA`
/// sample with rows of that alignment and refuses a width that is not a
/// multiple of 8 pixels packed tight.
final class IsolatedVideoProxy: MemoryVideoSource, @unchecked Sendable {
    let byteCount: Int
    let encodedByteCount: Int
    /// The source's type, which the source's `ftyp` gives the proxy too.
    let contentType: AVFileType
    let frameCount: Int
    let frameBytes: Int
    /// One proxy frame row: the frame's width in BGRA, padded to 32 bytes.
    let rowBytes: Int
    private let width: Int
    private let height: Int

    private let header: Data
    private let source: Data
    private let framesStart: Int
    /// Internal so tests can stop it partway through a movie.
    let helper: MediaDecoderHelper
    private let lock = NSLock()
    private var cache: [(index: Int, pixels: Data)] = []
    private var failed = false

    /// Frames kept for reads that straddle a frame boundary.
    private static let cachedFrames = 2
    /// One frame may need its group of pictures decoded from the sync sample.
    static let frameTimeout: TimeInterval = 120

    /// The proxy for `data`, an MP4 or QuickTime movie that passed the
    /// container check and the request's video limits; nil when its first
    /// video track is not H.264, HEVC or AV1. Decodes the first frame before
    /// it returns, so a stream the helper cannot decode fails here.
    static func make(_ data: Data, launcher: MediaDecoderLauncher = .shared) async throws -> IsolatedVideoProxy? {
        guard let moov = QuickTimeBoxes.child("moov", of: data[...]) else {
            throw MediaIngest.MediaError.malformedDataURI("inline video is not a valid MP4 or QuickTime file")
        }
        let demux: IsolatedVideoDemux
        let layout: Layout
        let contentType: AVFileType
        do {
            contentType = try InMemoryVideoAsset.contentType(of: data)
            demux = try await IsolatedVideoDemux.read(
                data, movieTimescale: try QuickTimeBoxes.movieTimescale(in: moov))
            layout = try Self.layout(
                demux, moov: moov, fileType: QuickTimeBoxes.child("ftyp", of: data[...]), sourceLength: data.count)
        } catch IsolatedVideoDemux.Failure.notHelperCodec {
            return nil
        } catch is CancellationError {
            throw CancellationError()
        } catch IsolatedVideoDemux.Failure.limit {
            throw MediaIngest.MediaError.mediaTooLarge("video has too many frames")
        } catch QuickTimeBoxes.Failure.fragmentedSound {
            throw MediaIngest.MediaError.unsupportedMedia("fragmented movies with sound are not supported")
        } catch {
            throw MediaIngest.MediaError.malformedDataURI("inline video is not a valid MP4 or QuickTime file")
        }
        let pixels = UInt64(demux.track.width) * UInt64(demux.track.height)
        let sampleBytes = demux.track.samples.reduce(UInt64(0)) { $0 + UInt64($1.data.count) }
        // Decoder state, the request's copy of every sample, and up to the
        // reorder queue's frames in YUV and BGRA.
        let budget = (512 << 20) + 2 * sampleBytes + 160 * pixels
        let helper = try MediaDecoderHelper.start(memoryBudget: budget, launcher: launcher)
        do {
            _ = try helper.exchange(
                .openVideo(demux.track, threads: threads(pixels: pixels)), maxReplyBytes: 64, timeout: 60)
        } catch MediaDecoderHelper.Failure.refused(.limit) {
            throw MediaIngest.MediaError.mediaTooLarge("video frames are too large")
        } catch MediaDecoderHelper.Failure.refused(.unsupported) {
            throw MediaIngest.MediaError.unsupportedMedia("this video uses a coding this provider does not decode")
        } catch {
            throw MediaIngest.MediaError.malformedDataURI("inline video could not be decoded")
        }
        let proxy = IsolatedVideoProxy(layout: layout, source: data, contentType: contentType, helper: helper)
        do {
            _ = try proxy.frame(0)
        } catch {
            throw MediaIngest.MediaError.malformedDataURI("inline video could not be decoded")
        }
        return proxy
    }

    private init(layout: Layout, source: Data, contentType: AVFileType, helper: MediaDecoderHelper) {
        header = layout.header
        self.source = layout.carriesSource ? source : Data()
        self.contentType = contentType
        encodedByteCount = source.count
        framesStart = layout.framesStart
        frameBytes = layout.frameBytes
        rowBytes = layout.rowBytes
        width = layout.width
        height = layout.height
        frameCount = layout.frameCount
        byteCount = layout.framesStart + layout.frameBytes * layout.frameCount
        self.helper = helper
    }

    /// Decoder threads: one per megapixel, from two up to four.
    static func threads(pixels: UInt64) -> UInt32 {
        UInt32(min(4, max(2, pixels / 1_000_000)))
    }

    func bytes(in range: Range<Int>) throws -> Data {
        var out = Data(capacity: range.count)
        var position = range.lowerBound
        while position < range.upperBound {
            if position < header.count {
                let end = min(range.upperBound, header.count)
                out.append(header[position ..< end])
                position = end
            } else if position < framesStart {
                let end = min(range.upperBound, framesStart)
                out.append(source[(position - header.count) ..< (end - header.count)])
                position = end
            } else {
                let index = (position - framesStart) / frameBytes
                let start = framesStart + index * frameBytes
                let end = min(range.upperBound, start + frameBytes)
                out.append(try frame(index)[(position - start) ..< (end - start)])
                position = end
            }
        }
        return out
    }

    enum Failure: Error, Equatable {
        case helperFailed
    }

    /// The BGRA pixels of the frame at `index` in presentation order.
    func frame(_ index: Int) throws -> Data {
        try lock.withLock {
            guard !failed, index >= 0, index < frameCount else { throw Failure.helperFailed }
            if let hit = cache.first(where: { $0.index == index }) { return hit.pixels }
            do {
                let packedBytes = width * 4 * height
                let reply = try helper.exchange(
                    .videoFrame(presentationIndex: UInt32(index)), maxReplyBytes: packedBytes + 64,
                    timeout: Self.frameTimeout)
                guard case .videoFrame(let packed) = reply, packed.count == packedBytes else {
                    throw Failure.helperFailed
                }
                let pixels = padded(packed)
                cache.append((index, pixels))
                if cache.count > Self.cachedFrames { cache.removeFirst() }
                return pixels
            } catch {
                // A helper that failed once is killed; later reads fail too.
                failed = true
                helper.terminate()
                throw Failure.helperFailed
            }
        }
    }

    /// The helper's tightly packed rows, each padded to `rowBytes`.
    private func padded(_ packed: Data) -> Data {
        let packedRow = width * 4
        guard rowBytes != packedRow else { return packed }
        var frame = Data(count: frameBytes)
        frame.withUnsafeMutableBytes { destination in
            packed.withUnsafeBytes { source in
                for row in 0 ..< height {
                    destination.baseAddress!.advanced(by: row * rowBytes)
                        .copyMemory(from: source.baseAddress!.advanced(by: row * packedRow), byteCount: packedRow)
                }
            }
        }
        return frame
    }

    struct Layout {
        var header: Data
        var framesStart: Int
        var width: Int
        var height: Int
        var rowBytes: Int
        var frameBytes: Int
        var frameCount: Int
        var carriesSource: Bool
    }

    /// A `BGRA` row of `width` pixels padded to 32 bytes.
    static func rowBytes(width: Int) -> Int { (width * 4 + 31) & ~31 }

    /// The proxy's header boxes and where its frames start. Built twice: the
    /// first pass measures `moov`, whose size fixes where the media starts.
    /// `fileType` is the source's `ftyp`; a legacy movie without one is QuickTime.
    static func layout(
        _ demux: IsolatedVideoDemux, moov: QuickTimeBoxes.Box, fileType: QuickTimeBoxes.Box?, sourceLength: Int
    ) throws -> Layout {
        let ftyp = fileType.map { Data($0.whole) }
            ?? QuickTimeBoxes.box("ftyp", Data("qt  ".utf8) + QuickTimeBoxes.be32(0x200) + Data("qt  ".utf8))
        let mdatHeaderBytes = 16
        let width = Int(demux.track.width), height = Int(demux.track.height)
        let rowBytes = rowBytes(width: width)
        let frameBytes = rowBytes * height
        let frameCount = demux.presentationTimes.count
        let movieTimescale = try QuickTimeBoxes.movieTimescale(in: moov)
        func movie(mediaStart: UInt64) throws -> (moov: Data, carriesSource: Bool) {
            let sound = try QuickTimeBoxes.soundTracks(
                in: moov, sourceLength: sourceLength, firstTrackID: 2, base: mediaStart)
            let carriesSource = !sound.isEmpty
            let framesStart = mediaStart + (carriesSource ? UInt64(sourceLength) : 0)
            let video = try videoTrack(
                demux, frameBytes: frameBytes, framesStart: framesStart, movieTimescale: movieTimescale)
            let duration = sound.map(\.duration).reduce(video.duration, max)
            let header = try movieHeader(
                timescale: movieTimescale, duration: duration, nextTrackID: UInt32(2 + sound.count))
            return (QuickTimeBoxes.box("moov", header + video.trak + sound.reduce(Data()) { $0 + $1.trak }),
                    carriesSource)
        }
        let measured = try movie(mediaStart: 0).moov.count
        let mediaStart = ftyp.count + measured + mdatHeaderBytes
        let (moovBox, carriesSource) = try movie(mediaStart: UInt64(mediaStart))
        guard moovBox.count == measured else { throw IsolatedVideoDemux.Failure.invalid }
        let framesStart = mediaStart + (carriesSource ? sourceLength : 0)
        let (mediaBytes, overflow) = frameBytes.multipliedReportingOverflow(by: frameCount)
        guard !overflow, mediaBytes <= Int.max - framesStart else { throw IsolatedVideoDemux.Failure.limit }
        let mdatSize = UInt64(mdatHeaderBytes + (framesStart - mediaStart) + mediaBytes)
        let mdatHeader = QuickTimeBoxes.be32(1) + Data("mdat".utf8) + QuickTimeBoxes.be64(mdatSize)
        return Layout(
            header: ftyp + moovBox + mdatHeader, framesStart: framesStart, width: width, height: height,
            rowBytes: rowBytes, frameBytes: frameBytes, frameCount: frameCount, carriesSource: carriesSource)
    }

    private static func movieHeader(timescale: Int32, duration: UInt64, nextTrackID: UInt32) throws -> Data {
        guard duration <= UInt64(UInt32.max) else { throw IsolatedVideoDemux.Failure.limit }
        var body = Data(count: 8)  // creation and modification times
        body.append(QuickTimeBoxes.be32(UInt32(timescale)))
        body.append(QuickTimeBoxes.be32(UInt32(duration)))
        body.append(QuickTimeBoxes.be32(0x10000))  // rate 1.0
        body.append(QuickTimeBoxes.be16(0x100))  // volume 1.0
        body.append(Data(count: 10))
        body.append(matrix(.identity))
        body.append(Data(count: 24))  // preview, poster, selection and current times
        body.append(QuickTimeBoxes.be32(nextTrackID))
        return QuickTimeBoxes.fullBox("mvhd", body)
    }

    /// The video track: BGRA frames in presentation order, all sync samples,
    /// each lasting until the next one starts, behind the source's edits.
    private static func videoTrack(
        _ demux: IsolatedVideoDemux, frameBytes: Int, framesStart: UInt64, movieTimescale: Int32
    ) throws -> (trak: Data, duration: UInt64) {
        let times = demux.presentationTimes
        guard let first = times.first, frameBytes <= Int(UInt32.max) else { throw IsolatedVideoDemux.Failure.invalid }
        let mediaDuration = demux.end - first
        guard mediaDuration > 0, mediaDuration <= Int64(UInt32.max) else { throw IsolatedVideoDemux.Failure.limit }
        // A track AVFoundation reports no edits for presents its media as is.
        let sourceEdits =
            demux.edits.isEmpty
            ? [
                IsolatedVideoDemux.Edit(
                    duration: Int64(
                        (Double(mediaDuration) * Double(movieTimescale) / Double(demux.timescale)).rounded(.up)),
                    mediaStart: first, rate: 1 << 16)
            ] : demux.edits
        let edits = try proxyEdits(
            sourceEdits, firstTime: first, mediaTimescale: demux.timescale, movieTimescale: movieTimescale)
        let trackDuration = edits.reduce(UInt64(0)) { $0 + $1.duration }
        guard trackDuration <= UInt64(UInt32.max) else { throw IsolatedVideoDemux.Failure.limit }

        var header = Data(count: 8)
        header.append(QuickTimeBoxes.be32(1))  // track ID
        header.append(Data(count: 4))
        header.append(QuickTimeBoxes.be32(UInt32(trackDuration)))
        header.append(Data(count: 16))  // reserved, layer, alternate group, volume, reserved
        header.append(matrix(demux.preferredTransform))
        header.append(QuickTimeBoxes.be32(fixed(demux.naturalSize.width)))
        header.append(QuickTimeBoxes.be32(fixed(demux.naturalSize.height)))
        let tkhd = QuickTimeBoxes.fullBox("tkhd", flags: 3, header)  // enabled, in movie

        var list = QuickTimeBoxes.be32(UInt32(edits.count))
        for edit in edits {
            list.append(QuickTimeBoxes.be32(UInt32(edit.duration)))
            list.append(QuickTimeBoxes.be32(UInt32(bitPattern: edit.mediaTime)))
            list.append(QuickTimeBoxes.be32(UInt32(bitPattern: edit.rate)))
        }
        let edts = QuickTimeBoxes.box("edts", QuickTimeBoxes.fullBox("elst", list))

        let mdhd = QuickTimeBoxes.fullBox(
            "mdhd",
            Data(count: 8) + QuickTimeBoxes.be32(UInt32(demux.timescale)) + QuickTimeBoxes.be32(UInt32(mediaDuration))
                + QuickTimeBoxes.be16(0x7FFF) + QuickTimeBoxes.be16(0))
        let hdlr = QuickTimeBoxes.fullBox(
            "hdlr", Data("mhlr".utf8) + Data("vide".utf8) + Data(count: 12) + Data([0]))
        let vmhd = QuickTimeBoxes.fullBox("vmhd", flags: 1, Data(count: 8))
        let dataHandler = QuickTimeBoxes.fullBox(
            "hdlr", Data("dhlr".utf8) + Data("alis".utf8) + Data(count: 12) + Data([0]))
        let stbl = QuickTimeBoxes.box(
            "stbl",
            sampleDescription(demux)
                + timeToSample(times, end: demux.end)
                + QuickTimeBoxes.fullBox(
                    "stsc", QuickTimeBoxes.be32(1) + QuickTimeBoxes.be32(1) + QuickTimeBoxes.be32(UInt32(times.count))
                        + QuickTimeBoxes.be32(1))
                + QuickTimeBoxes.fullBox(
                    "stsz", QuickTimeBoxes.be32(UInt32(frameBytes)) + QuickTimeBoxes.be32(UInt32(times.count)))
                + QuickTimeBoxes.fullBox("co64", QuickTimeBoxes.be32(1) + QuickTimeBoxes.be64(framesStart)))
        let minf = QuickTimeBoxes.box(
            "minf", vmhd + dataHandler + QuickTimeBoxes.selfContainedDataInformation + stbl)
        let mdia = QuickTimeBoxes.box("mdia", mdhd + hdlr + minf)
        return (QuickTimeBoxes.box("trak", tkhd + edts + mdia), trackDuration)
    }

    struct ProxyEdit: Equatable {
        var duration: UInt64
        var mediaTime: Int32
        var rate: Int32
    }

    /// The source's edits over the proxy's media, whose first frame sits at
    /// media time 0 rather than at `firstTime`. An edit that would start
    /// before the first frame shows nothing until it.
    static func proxyEdits(
        _ edits: [IsolatedVideoDemux.Edit], firstTime: Int64, mediaTimescale: Int32, movieTimescale: Int32
    ) throws -> [ProxyEdit] {
        var result: [ProxyEdit] = []
        for edit in edits {
            guard edit.duration >= 0, edit.duration <= Int64(UInt32.max) else {
                throw IsolatedVideoDemux.Failure.limit
            }
            guard let start = edit.mediaStart else {
                result.append(ProxyEdit(duration: UInt64(edit.duration), mediaTime: -1, rate: edit.rate))
                continue
            }
            let mediaTime = start - firstTime
            guard mediaTime < Int64(Int32.max) else { throw IsolatedVideoDemux.Failure.limit }
            if mediaTime >= 0 {
                result.append(ProxyEdit(duration: UInt64(edit.duration), mediaTime: Int32(mediaTime), rate: edit.rate))
                continue
            }
            // Media advances rate × (media timescale / movie timescale) units
            // per movie unit.
            let mediaPerMovie = Double(edit.rate) / 65536 * Double(mediaTimescale) / Double(movieTimescale)
            let gap = min(edit.duration, Int64((Double(-mediaTime) / mediaPerMovie).rounded()))
            if gap > 0 { result.append(ProxyEdit(duration: UInt64(gap), mediaTime: -1, rate: 1 << 16)) }
            if edit.duration > gap {
                result.append(ProxyEdit(duration: UInt64(edit.duration - gap), mediaTime: 0, rate: edit.rate))
            }
        }
        return result
    }

    private static func sampleDescription(_ demux: IsolatedVideoDemux) -> Data {
        var entry = Data(count: 6)  // reserved
        entry.append(QuickTimeBoxes.be16(1))  // data reference index
        entry.append(Data(count: 4))  // version, revision
        entry.append(Data("    ".utf8))  // vendor
        entry.append(Data(count: 8))  // temporal and spatial quality
        entry.append(QuickTimeBoxes.be16(UInt16(demux.track.width)))
        entry.append(QuickTimeBoxes.be16(UInt16(demux.track.height)))
        entry.append(QuickTimeBoxes.be32(0x48_0000))  // 72 dpi
        entry.append(QuickTimeBoxes.be32(0x48_0000))
        entry.append(Data(count: 4))  // data size
        entry.append(QuickTimeBoxes.be16(1))  // frames per sample
        entry.append(Data(count: 32))  // compressor name
        entry.append(QuickTimeBoxes.be16(32))  // depth
        entry.append(QuickTimeBoxes.be16(0xFFFF))  // no color table
        if let tags = demux.colorTags {
            entry.append(
                QuickTimeBoxes.box(
                    "colr",
                    Data("nclc".utf8) + QuickTimeBoxes.be16(tags.primaries) + QuickTimeBoxes.be16(tags.transfer)
                        + QuickTimeBoxes.be16(tags.matrix)))
        }
        return QuickTimeBoxes.fullBox("stsd", QuickTimeBoxes.be32(1) + QuickTimeBoxes.box("BGRA", entry))
    }

    /// Run-length durations: each frame lasts until the next starts, the last
    /// until the track's end.
    private static func timeToSample(_ times: [Int64], end: Int64) -> Data {
        var runs: [(count: UInt32, delta: UInt32)] = []
        for (index, time) in times.enumerated() {
            let next = index + 1 < times.count ? times[index + 1] : max(end, time + 1)
            let delta = UInt32(clamping: next - time)
            if let last = runs.last, last.delta == delta {
                runs[runs.count - 1].count += 1
            } else {
                runs.append((1, delta))
            }
        }
        var body = QuickTimeBoxes.be32(UInt32(runs.count))
        for run in runs {
            body.append(QuickTimeBoxes.be32(run.count))
            body.append(QuickTimeBoxes.be32(run.delta))
        }
        return QuickTimeBoxes.fullBox("stts", body)
    }

    /// A QuickTime matrix: a, b, c, d and the translation 16.16, the
    /// projective column 2.30.
    private static func matrix(_ transform: CGAffineTransform) -> Data {
        var data = Data()
        for value in [
            fixed(transform.a), fixed(transform.b), 0, fixed(transform.c), fixed(transform.d), 0,
            fixed(transform.tx), fixed(transform.ty), 0x4000_0000,
        ] {
            data.append(QuickTimeBoxes.be32(value))
        }
        return data
    }

    private static func fixed(_ value: CGFloat) -> UInt32 {
        UInt32(bitPattern: Int32(clamping: Int64((value * 65536).rounded())))
    }
}
