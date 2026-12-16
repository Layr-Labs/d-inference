import CryptoKit
import Darwin
import Foundation
import Testing
@testable import DarkbloomClusterRuntime

// Every read of a verified checkpoint file covers whole chunks of the verifying read and checks them before any
// byte is copied out. CPU fixture, no model.

@Suite("Checkpoint reads are checked against the verifying read's chunks (CPU fixture)")
struct CheckpointChunkCheckTests {
    private static let payloadName = "model-00001-of-00001.safetensors"
    // Three and a half chunks: the last chunk is short.
    private static let payload = CheckpointStridedReadCheck.seeded(3 * CheckpointChunkDigests.chunkBytes + 524_301, seed: 7)

    private static func withPayload(_ body: (VerifiedCheckpoint.File) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("checkpoint-chunk-check-" + UUID().uuidString.lowercased())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let checkpoint = try CheckpointStridedReadCheck.fixture(root: root, files: [payloadName: payload])
        try body(try #require(checkpoint.files[payloadName]))
    }

    @Test func chunkDigestsAreTheVerifyingReadsChunks() throws {
        var builder = CheckpointChunkDigests.Builder()
        try Self.payload.withUnsafeBytes { bytes in
            // Updates that do not end on chunk boundaries give the same chunks.
            var offset = 0
            for size in [1, 4_000_000, 333, Self.payload.count] where offset < bytes.count {
                let end = min(bytes.count, offset + size)
                builder.update(UnsafeRawBufferPointer(rebasing: bytes[offset..<end]))
                offset = end
            }
            let (chunks, whole) = builder.finalize()
            #expect(whole == SHA256.hash(data: Self.payload))
            #expect(chunks.chunkCount == 4 && chunks.byteCount == Self.payload.count)
            let size = CheckpointChunkDigests.chunkBytes
            for index in 0..<4 {
                let chunk = UnsafeRawBufferPointer(rebasing: bytes[(index * size)..<min(bytes.count, (index + 1) * size)])
                #expect(chunks.matches(chunk: index, chunk))
                #expect(!chunks.matches(chunk: (index + 1) % 4, chunk))
            }
            #expect(!chunks.matches(chunk: 3, UnsafeRawBufferPointer(rebasing: bytes[(3 * size)..<(3 * size + 10)])))
            try Self.withPayload { file in #expect(file.chunks == chunks) }
        }
    }

    @Test func verifiedReadsReturnTheVerifiedBytes() throws {
        try Self.withPayload { file in
            let size = CheckpointChunkDigests.chunkBytes
            for (offset, count) in [(0, 1), (size - 3, 7), (123, 2 * size), (Self.payload.count - 9, 9)] {
                var bytes = Data(count: count)
                let accounting = try bytes.withUnsafeMutableBytes { try file.read(into: $0, offset: offset) }
                #expect(bytes == Self.payload.subdata(in: offset..<(offset + count)))
                #expect(accounting == nil)
            }
            var runs = Data(count: 40 * 300)
            _ = try runs.withUnsafeMutableBytes { try file.read(into: $0, offset: 77, length: 300, stride: 70_001, count: 40) }
            var expected = Data()
            for run in 0..<40 { expected.append(Self.payload.subdata(in: (77 + run * 70_001)..<(77 + run * 70_001 + 300))) }
            #expect(runs == expected)
        }
    }

    @Test func aChunkThatReadsBackDifferentlyIsRefusedBeforeItsBytesAreCopied() throws {
        try Self.withPayload { file in
            let chunks = try #require(file.chunks)
            let size = CheckpointChunkDigests.chunkBytes
            // The descriptor returns other bytes for the third chunk than the verifying read saw.
            let changed: CheckpointAlignedReader.Read = { descriptor, pointer, requested, at in
                let count = Darwin.pread(descriptor, pointer, requested, at)
                let target = 2 * size + 5 - Int(at)
                if count > 0, (0..<count).contains(target) { pointer.storeBytes(of: 0x5a ^ pointer.load(fromByteOffset: target, as: UInt8.self), toByteOffset: target, as: UInt8.self) }
                return count
            }
            let destination = UnsafeMutableRawBufferPointer.allocate(byteCount: 3 * size, alignment: 1)
            defer { destination.deallocate() }
            destination.initializeMemory(as: UInt8.self, repeating: 0)
            #expect(throws: ProbeError.self) {
                _ = try CheckpointAlignedReader.read(descriptor: file.descriptor, fileSize: file.size,
                    into: UnsafeMutableRawBufferPointer(rebasing: destination[..<(2 * size + 100)]), offset: 0,
                    chunks: chunks, checkUnchanged: {}, readCall: changed)
            }
            // One window held all three chunks, so nothing was copied out.
            #expect(destination.allSatisfy { $0 == 0 })
            #expect(throws: ProbeError.self) {
                _ = try CheckpointAlignedReader.read(descriptor: file.descriptor, fileSize: file.size,
                    into: UnsafeMutableRawBufferPointer(rebasing: destination[..<(40 * 300)]), offset: 77, length: 300,
                    stride: 70_001, count: 40, chunks: chunks, checkUnchanged: {}, readCall: changed)
            }
            // The same reads without the change pass.
            _ = try CheckpointAlignedReader.read(descriptor: file.descriptor, fileSize: file.size,
                into: UnsafeMutableRawBufferPointer(rebasing: destination[..<(2 * size + 100)]), offset: 0,
                chunks: chunks, checkUnchanged: {})
            #expect(Data(destination[..<(2 * size + 100)]) == Self.payload.prefix(2 * size + 100))
            // Digests of another size are refused.
            var other = CheckpointChunkDigests.Builder()
            Self.payload.prefix(10).withUnsafeBytes { other.update($0) }
            #expect(throws: ProbeError.self) {
                _ = try CheckpointAlignedReader.read(descriptor: file.descriptor, fileSize: file.size,
                    into: UnsafeMutableRawBufferPointer(rebasing: destination[..<10]), offset: 0,
                    chunks: other.finalize().chunks, checkUnchanged: {})
            }
        }
    }
}
