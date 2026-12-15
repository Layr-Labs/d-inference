import CryptoKit
import Foundation

/// SHA-256 of each chunk of a checkpoint file, taken in the read that verified
/// the file. Later reads cover whole chunks and check them before any byte is
/// used, so a load uses exactly the bytes that matched the manifest.
struct CheckpointChunkDigests: Equatable, Sendable {
    static let chunkBytes = 1 << 20

    let byteCount: Int
    private let digests: [SHA256.Digest]

    var chunkCount: Int { digests.count }

    func matches(chunk index: Int, _ bytes: UnsafeRawBufferPointer) -> Bool {
        guard index >= 0, index < digests.count,
              bytes.count == min(Self.chunkBytes, byteCount - index * Self.chunkBytes) else { return false }
        return SHA256.hash(data: bytes) == digests[index]
    }

    /// The chunk digests and the whole-file digest, from the file's bytes in order.
    struct Builder {
        private var whole = SHA256(), chunk = SHA256()
        private var chunkFill = 0, byteCount = 0
        private var digests: [SHA256.Digest] = []

        mutating func update(_ bytes: UnsafeRawBufferPointer) {
            whole.update(bufferPointer: bytes)
            byteCount += bytes.count
            var rest = bytes
            while !rest.isEmpty {
                let take = min(CheckpointChunkDigests.chunkBytes - chunkFill, rest.count)
                chunk.update(bufferPointer: UnsafeRawBufferPointer(rebasing: rest[..<take]))
                chunkFill += take
                rest = UnsafeRawBufferPointer(rebasing: rest[take...])
                if chunkFill == CheckpointChunkDigests.chunkBytes { closeChunk() }
            }
        }

        mutating func finalize() -> (chunks: CheckpointChunkDigests, sha256: SHA256.Digest) {
            if chunkFill > 0 { closeChunk() }
            return (CheckpointChunkDigests(byteCount: byteCount, digests: digests), whole.finalize())
        }

        private mutating func closeChunk() {
            digests.append(chunk.finalize())
            chunk = SHA256(); chunkFill = 0
        }
    }
}
