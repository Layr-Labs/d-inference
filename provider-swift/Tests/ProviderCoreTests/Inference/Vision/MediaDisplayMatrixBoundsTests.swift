import Foundation
import Testing
@testable import ProviderCore

@Suite("Media display bounds")
struct MediaDisplayMatrixBoundsTests {
    private static let identity: [Int32] = [65_536, 0, 0, 0, 65_536, 0, 0, 0, 0x4000_0000]

    private func atom(_ type: String, _ data: Data) -> Data {
        var length = UInt32(8 + data.count).bigEndian
        return withUnsafeBytes(of: &length) { Data($0) } + Data(type.utf8) + data
    }

    private func matrixBytes(_ matrix: [Int32], prefix: Int) -> Data {
        matrix.reduce(into: Data(repeating: 0, count: prefix)) { data, value in
            var raw = value.bigEndian
            withUnsafeBytes(of: &raw) { data.append(contentsOf: $0) }
        }
    }

    private func video(movie: [Int32] = identity, track: [Int32] = identity, duplicateTrackHeader: Bool = false) -> Data {
        let trackHeader = atom("tkhd", matrixBytes(track, prefix: 40))
        let media = atom("mdia", atom("hdlr", Data(repeating: 0, count: 8) + Data("vide".utf8)))
        return atom("moov", atom("mvhd", matrixBytes(movie, prefix: 36))
            + atom("trak", trackHeader + (duplicateTrackHeader ? trackHeader : Data()) + media))
    }

    @Test func affineBoundsComposeTheMovieAndTrackWithFractionalTranslation() {
        var movie = Self.identity
        movie[0] *= 2
        var track = Self.identity
        track[3] = 65_536
        track[7] = 32_768
        let data = video(movie: movie, track: track)
        let pixels = ISOBMFFDisplayMatrices.maxTransformedPixels(in: data, trackSizes: [(width: 10, height: 5)])
        #expect(pixels == 30 * 6)
        #expect(!ISOBMFFDisplayMatrices.onlyQuarterTurns(data))
        #expect(ISOBMFFDisplayMatrices.onlyQuarterTurns(video()))
    }

    @Test func perspectiveAndAmbiguousBoxesAreRefused() {
        var track = Self.identity
        track[2] = 1
        let sizes = [(width: 10.0, height: 5.0)]
        #expect(ISOBMFFDisplayMatrices.maxTransformedPixels(in: video(track: track), trackSizes: sizes) == nil)
        #expect(ISOBMFFDisplayMatrices.maxTransformedPixels(
            in: video(duplicateTrackHeader: true), trackSizes: sizes) == nil)
        #expect(ISOBMFFDisplayMatrices.maxTransformedPixels(in: video() + video(), trackSizes: sizes) == nil)
        #expect(ISOBMFFDisplayMatrices.maxTransformedPixels(
            in: video(), trackSizes: [(width: .infinity, height: 1)]) == nil)
    }

    @Test func boundsAccountForEveryPossibleMetadataTrackOrder() {
        var scaled = Self.identity
        scaled[0] *= 4
        scaled[4] *= 4
        let media = atom("mdia", atom("hdlr", Data(repeating: 0, count: 8) + Data("vide".utf8)))
        let tracks = [scaled, Self.identity].reduce(into: Data()) { data, transform in
            data.append(atom("trak", atom("tkhd", matrixBytes(transform, prefix: 40)) + media))
        }
        let data = atom("moov", atom("mvhd", matrixBytes(Self.identity, prefix: 36)) + tracks)
        let sizes = [[CGSize(width: 2, height: 2)], [CGSize(width: 10, height: 10)]]
        #expect(ISOBMFFDisplayMatrices.maxTransformedPixels(in: data, trackSizes: sizes) == 1_600)
        #expect(ISOBMFFDisplayMatrices.maxTransformedPixels(in: data, trackSizes: Array(sizes.reversed())) == 1_600)
    }

    @Test func undecodableImageHasNoRasterAdmission() {
        let data = Data("unreadable".utf8)
        #expect(MediaIngest.imagePixelSize(data) == nil)
        #expect(throws: MediaIngest.MediaError.self) {
            _ = try MediaIngest.decodeImageData(data)
        }
    }
}
