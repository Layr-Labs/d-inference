import Foundation

/// Bounded inspection of the movie and video-track display matrices in an MP4 or QuickTime file.
public enum ISOBMFFDisplayMatrices {
    public static func onlyQuarterTurns(_ data: Data) -> Bool {
        guard let matrices = parse(data) else { return false }
        return matrices.movie.isQuarterTurn && matrices.tracks.allSatisfy(\.isQuarterTurn)
    }

    /// Bounds the coded, natural and rendered raster across all video tracks.
    public static func maxTransformedPixels(in data: Data, trackSizes: [[CGSize]]) -> Int? {
        guard let matrices = parse(data), trackSizes.count == matrices.tracks.count else { return nil }
        // AVFoundation metadata does not carry the track IDs. Charge the largest
        // extent across the possible associations between dimensions and matrices.
        let displays = Set(matrices.tracks.map { $0.followed(by: matrices.movie) })
        var remainingSizes = maximumBoxes
        var maximum = 0
        for sizes in trackSizes {
            guard !sizes.isEmpty, sizes.count <= remainingSizes else { return nil }
            remainingSizes -= sizes.count
            for size in sizes {
                guard let original = pixelCount(width: ceil(size.width), height: ceil(size.height)) else { return nil }
                maximum = max(maximum, original)
                for display in displays {
                    guard let transformed = display.pixels(for: size) else { return nil }
                    maximum = max(maximum, transformed)
                }
            }
        }
        return maximum
    }

    public static func maxTransformedPixels(in data: Data, trackSizes: [(width: Double, height: Double)]) -> Int? {
        maxTransformedPixels(in: data, trackSizes: trackSizes.map { [CGSize(width: $0.width, height: $0.height)] })
    }

    private static let maximumBoxes = 4096

    private struct Matrix: Hashable {
        let a: Double, b: Double, c: Double, d: Double, x: Double, y: Double

        var isQuarterTurn: Bool {
            guard x == floor(x), y == floor(y) else { return false }
            return (abs(a) == 1 && abs(d) == 1 && b == 0 && c == 0)
                || (abs(b) == 1 && abs(c) == 1 && a == 0 && d == 0)
        }

        func followed(by movie: Matrix) -> Matrix {
            Matrix(a: a * movie.a + b * movie.c, b: a * movie.b + b * movie.d,
                   c: c * movie.a + d * movie.c, d: c * movie.b + d * movie.d,
                   x: x * movie.a + y * movie.c + movie.x, y: x * movie.b + y * movie.d + movie.y)
        }

        func pixels(for size: CGSize) -> Int? {
            func extent(_ first: Double, _ second: Double, offset: Double) -> Double {
                let horizontal = first * Double(size.width)
                let vertical = second * Double(size.height)
                // Whole-pixel translation cancels out of the extent. Keep the fraction
                // when rounding the opposite edges outward to pixel boundaries.
                let fraction = offset - floor(offset)
                return ceil(max(0, horizontal) + max(0, vertical) + fraction)
                    - floor(min(0, horizontal) + min(0, vertical) + fraction)
            }
            return pixelCount(width: extent(a, c, offset: x), height: extent(b, d, offset: y))
        }
    }

    private static func pixelCount(width: Double, height: Double) -> Int? {
        guard let width = Int(exactly: width), let height = Int(exactly: height), width > 0, height > 0 else {
            return nil
        }
        let (count, overflow) = width.multipliedReportingOverflow(by: height)
        return overflow ? nil : count
    }

    private struct Box {
        let type: String
        let body: Range<Int>
    }

    private static func parse(_ data: Data) -> (movie: Matrix, tracks: [Matrix])? {
        data.withUnsafeBytes { raw in
            var remainingBoxes = maximumBoxes
            guard let top = boxes(raw, in: 0..<raw.count, remaining: &remainingBoxes),
                let moov = onlyBox("moov", in: top),
                let children = boxes(raw, in: moov.body, remaining: &remainingBoxes),
                let mvhd = onlyBox("mvhd", in: children),
                let movie = matrix(raw, mvhd.body, offsets: (version0: 36, version1: 48))
            else { return nil }

            var videoTracks: [Matrix] = []
            for track in children where track.type == "trak" {
                guard let fields = boxes(raw, in: track.body, remaining: &remainingBoxes),
                    let tkhd = onlyBox("tkhd", in: fields),
                    let mdia = onlyBox("mdia", in: fields),
                    let media = boxes(raw, in: mdia.body, remaining: &remainingBoxes),
                    let handler = onlyBox("hdlr", in: media), handler.body.count >= 12
                else { return nil }
                if fourCC(raw, handler.body.lowerBound + 8) == "vide" {
                    guard let display = matrix(raw, tkhd.body, offsets: (version0: 40, version1: 52)) else { return nil }
                    videoTracks.append(display)
                }
            }
            return videoTracks.isEmpty ? nil : (movie, videoTracks)
        }
    }

    private static func onlyBox(_ type: String, in boxes: [Box]) -> Box? {
        var match: Box?
        for box in boxes where box.type == type {
            guard match == nil else { return nil }
            match = box
        }
        return match
    }

    /// u, v and w use 2.30 fixed point. The affine coefficients and translations use 16.16.
    private static func matrix(
        _ raw: UnsafeRawBufferPointer, _ body: Range<Int>, offsets: (version0: Int, version1: Int)
    ) -> Matrix? {
        guard body.count >= 4 else { return nil }
        let version = raw[body.lowerBound]
        guard version <= 1 else { return nil }
        let offset = version == 0 ? offsets.version0 : offsets.version1
        guard body.count >= offset + 36 else { return nil }
        let start = body.lowerBound + offset
        func word(_ index: Int) -> UInt32 { uint32(raw, start + 4 * index) }
        func fixed(_ index: Int) -> Double { Double(Int32(bitPattern: word(index))) / 65_536 }
        guard word(2) == 0, word(5) == 0, word(8) == 0x4000_0000 else { return nil }
        return Matrix(a: fixed(0), b: fixed(1), c: fixed(3), d: fixed(4), x: fixed(6), y: fixed(7))
    }

    private static func boxes(
        _ raw: UnsafeRawBufferPointer, in range: Range<Int>, remaining: inout Int
    ) -> [Box]? {
        var result: [Box] = []
        var offset = range.lowerBound
        while offset < range.upperBound {
            let available = range.upperBound - offset
            guard available >= 8, remaining > 0 else { return nil }
            remaining -= 1
            var size = UInt64(uint32(raw, offset))
            var header = 8
            if size == 1 {
                guard available >= 16 else { return nil }
                size = UInt64(uint32(raw, offset + 8)) << 32 | UInt64(uint32(raw, offset + 12))
                header = 16
            } else if size == 0 {
                size = UInt64(available)
            }
            let type = fourCC(raw, offset + 4)
            if type == "uuid" { header += 16 }
            guard size >= UInt64(header), size <= UInt64(available) else { return nil }
            result.append(Box(type: type, body: (offset + header)..<(offset + Int(size))))
            offset += Int(size)
        }
        return result
    }

    private static func uint32(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 << 8 | UInt32(raw[offset + $1]) }
    }

    private static func fourCC(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> String {
        String(decoding: raw[offset..<(offset + 4)], as: UTF8.self)
    }
}
