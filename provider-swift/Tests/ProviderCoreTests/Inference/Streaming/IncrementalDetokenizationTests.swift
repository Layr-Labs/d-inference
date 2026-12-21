import Foundation
import Testing

@testable import ProviderCore

struct IncrementalDetokenizationTests {
    private func stream(_ bytes: [UInt8], chunks: [Int]) -> (
        deltas: [String], trailing: String
    ) {
        var core = IncrementalDetokenizationCore()
        var deltas: [String] = []
        var index = 0
        var chunkIndex = 0
        while index < bytes.count {
            let size = chunks.isEmpty ? 1 : chunks[chunkIndex % chunks.count]
            let end = min(bytes.count, index + size)
            deltas.append(core.append(.bytes(Array(bytes[index..<end]))))
            index = end
            chunkIndex += 1
        }
        return (deltas, core.finish())
    }

    @Test func byteStreamMatchesBatchDecodeExactly() {
        let samples: [String] = [
            "hello world",
            "café 東京 🙂𝔾𝕠𝕠𝕕",
            String(repeating: "a", count: 64) + "é" + String(repeating: "b", count: 33),
            "",
        ]
        for sample in samples {
            let bytes = Array(sample.utf8)
            for chunkSize in [1, 2, 3, 5, 7, 31] {
                let result = stream(bytes, chunks: [chunkSize])
                #expect(result.deltas.joined() + result.trailing == sample)
            }
        }
    }

    @Test func illFormedBytesMatchBatchDecodeReplacement() {
        var state = 0x9e37_79b9_7f4a_7c15 as UInt64
        for _ in 0..<200 {
            var bytes: [UInt8] = []
            let count = Int(state % 24) + 1
            for _ in 0..<count {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                bytes.append(UInt8(truncatingIfNeeded: state % 256))
            }
            let expected = String(decoding: bytes, as: UTF8.self)
            let result = stream(bytes, chunks: [1])
            #expect(result.deltas.joined() + result.trailing == expected, "bytes=\(bytes)")
            // Held bytes are only a trailing incomplete scalar (at most 3).
            var core = IncrementalDetokenizationCore()
            for byte in bytes { _ = core.append(.bytes([byte])) }
            #expect(core.finish().utf8.count <= 12)
        }
    }

    @Test func partialScalarIsHeldUntilComplete() {
        var core = IncrementalDetokenizationCore()
        #expect(core.append(.bytes([0xE2])) == "")
        #expect(core.emittedScalars == 0)
        #expect(core.append(.bytes([0x82])) == "")
        let delta = core.append(.bytes([0xAC]))
        #expect(delta == "€")
        #expect(core.emittedScalars == 1)
        #expect(core.finish() == "")
        #expect(core.append(.skip) == "")
    }

    @Test func textPieceFlushesHeldBytesThenAppends() {
        var core = IncrementalDetokenizationCore()
        #expect(core.append(.bytes([0xE2, 0x82])) == "")
        #expect(core.append(.text("X")) == "\u{FFFD}X")
        #expect(core.finish() == "")
    }
}
