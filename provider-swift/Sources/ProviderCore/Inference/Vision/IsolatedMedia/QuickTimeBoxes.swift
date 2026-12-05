// Copyright © 2026 Eigen Labs.
import Foundation

/// Reads and writes the ISO BMFF (QuickTime/MP4) boxes the proxy movie needs:
/// the source's movie timescale and sound tracks, and new boxes.
enum QuickTimeBoxes {
    struct Box {
        var type: String
        var whole: Data.SubSequence
        var body: Data.SubSequence
    }

    enum Failure: Error, Equatable {
        case invalid
        /// A fragmented movie keeps its sound samples outside `moov`.
        case fragmentedSound
    }

    /// The boxes that tile `data`; stops at the first malformed one.
    static func children(of data: Data.SubSequence) -> [Box] {
        var boxes: [Box] = []
        var offset = data.startIndex
        while data.endIndex - offset >= 8 {
            let size32 = integer(data, at: offset, bytes: 4)
            let type = String(decoding: data[offset + 4 ..< offset + 8], as: UTF8.self)
            var header = 8
            var size = size32
            if size32 == 1 {
                guard data.endIndex - offset >= 16 else { break }
                size = integer(data, at: offset + 8, bytes: 8)
                header = 16
            } else if size32 == 0 {
                size = UInt64(data.endIndex - offset)
            }
            guard size >= UInt64(header), size <= UInt64(data.endIndex - offset) else { break }
            let end = offset + Int(size)
            boxes.append(Box(type: type, whole: data[offset ..< end], body: data[offset + header ..< end]))
            offset = end
        }
        return boxes
    }

    static func child(_ type: String, of data: Data.SubSequence) -> Box? {
        children(of: data).first { $0.type == type }
    }

    /// A big-endian unsigned integer of `bytes` bytes at `offset`; the caller
    /// checks the range.
    static func integer(_ data: Data.SubSequence, at offset: Int, bytes: Int) -> UInt64 {
        data[offset ..< offset + bytes].reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// `mvhd`'s timescale.
    static func movieTimescale(in moov: Box) throws -> Int32 {
        guard let mvhd = child("mvhd", of: moov.body), let version = mvhd.body.first else { throw Failure.invalid }
        let offset = mvhd.body.startIndex + (version == 1 ? 20 : 12)
        guard mvhd.body.endIndex - offset >= 4 else { throw Failure.invalid }
        let timescale = integer(mvhd.body, at: offset, bytes: 4)
        guard timescale > 0, timescale <= UInt64(Int32.max) else { throw Failure.invalid }
        return Int32(timescale)
    }

    /// The source's sound tracks, each rebuilt with track ID `firstTrackID`,
    /// `firstTrackID + 1`, … and chunk offsets moved by `base` (where the
    /// source's bytes start in the new file), with their durations in the
    /// movie's timescale. Everything that defines the sound (sample
    /// description, timing, sizes, chunking, edit list) is copied verbatim.
    static func soundTracks(in moov: Box, sourceLength: Int, firstTrackID: UInt32, base: UInt64) throws
        -> [(trak: Data, duration: UInt64)]
    {
        let tracks = children(of: moov.body).filter { $0.type == "trak" && handler(of: $0) == "soun" }
        guard !tracks.isEmpty else { return [] }
        guard child("mvex", of: moov.body) == nil else { throw Failure.fragmentedSound }
        return try tracks.enumerated().map { index, trak in
            try soundTrack(trak, trackID: firstTrackID + UInt32(index), sourceLength: sourceLength, base: base)
        }
    }

    static func handler(of trak: Box) -> String? {
        guard let mdia = child("mdia", of: trak.body), let hdlr = child("hdlr", of: mdia.body),
            hdlr.body.count >= 12
        else { return nil }
        let start = hdlr.body.startIndex + 8
        return String(decoding: hdlr.body[start ..< start + 4], as: UTF8.self)
    }

    private static func soundTrack(_ trak: Box, trackID: UInt32, sourceLength: Int, base: UInt64) throws
        -> (trak: Data, duration: UInt64)
    {
        guard let tkhd = child("tkhd", of: trak.body), let mdia = child("mdia", of: trak.body),
            let mdhd = child("mdhd", of: mdia.body), let hdlr = child("hdlr", of: mdia.body),
            let minf = child("minf", of: mdia.body), let stbl = child("stbl", of: minf.body),
            let version = tkhd.body.first
        else { throw Failure.invalid }
        // tkhd: version and flags, two times (32- or 64-bit), track ID,
        // a reserved word, then the duration.
        let idOffset = version == 1 ? 20 : 12
        let durationBytes = version == 1 ? 8 : 4
        guard tkhd.body.count >= idOffset + 8 + durationBytes else { throw Failure.invalid }
        var header = Data(tkhd.body)
        withUnsafeBytes(of: trackID.bigEndian) { header.replaceSubrange(idOffset ..< idOffset + 4, with: $0) }
        let duration = integer(tkhd.body, at: tkhd.body.startIndex + idOffset + 8, bytes: durationBytes)

        var table = Data()
        for box in children(of: stbl.body) {
            switch box.type {
            case "stco", "co64": table.append(try movedChunkOffsets(box, sourceLength: sourceLength, base: base))
            default: table.append(box.whole)
            }
        }
        let soundHeader = child("smhd", of: minf.body).map { Data($0.whole) } ?? fullBox("smhd", Data(count: 4))
        let media = box(
            "mdia",
            Data(mdhd.whole) + Data(hdlr.whole)
                + box("minf", soundHeader + selfContainedDataInformation + box("stbl", table)))
        let edits = child("edts", of: trak.body).map { Data($0.whole) } ?? Data()
        return (box("trak", box("tkhd", header) + edits + media), duration)
    }

    /// `stco` or `co64` rewritten as `co64` whose offsets point `base` further on.
    private static func movedChunkOffsets(_ box: Box, sourceLength: Int, base: UInt64) throws -> Data {
        let width = box.type == "co64" ? 8 : 4
        guard box.body.count >= 8 else { throw Failure.invalid }
        let count = Int(integer(box.body, at: box.body.startIndex + 4, bytes: 4))
        guard count <= (box.body.count - 8) / width else { throw Failure.invalid }
        var body = be32(UInt32(count))
        body.reserveCapacity(4 + count * 8)
        for index in 0 ..< count {
            let offset = integer(box.body, at: box.body.startIndex + 8 + index * width, bytes: width)
            guard offset < UInt64(sourceLength) else { throw Failure.invalid }
            body.append(be64(offset + base))
        }
        return fullBox("co64", body)
    }

    /// A data reference to this same file, the only kind the proxy uses.
    static let selfContainedDataInformation = box("dinf", fullBox("dref", be32(1) + fullBox("alis", flags: 1, Data())))

    static func box(_ type: String, _ body: Data) -> Data {
        precondition(body.count <= Int(UInt32.max) - 8, "a header box this large is never built")
        return be32(UInt32(8 + body.count)) + Data(type.utf8) + body
    }

    static func fullBox(_ type: String, version: UInt8 = 0, flags: UInt32 = 0, _ body: Data) -> Data {
        box(type, Data([version]) + be32(flags).suffix(3) + body)
    }

    static func be16(_ value: UInt16) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    static func be32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    static func be64(_ value: UInt64) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
}
