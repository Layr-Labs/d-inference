// Copyright © 2026 Eigen Labs.

import CryptoKit
import Foundation

extension SSDBlockStore {
    /// Exact size for raw files; upper bound for framed compressed files.
    static func serializedByteCount(metadata: SSDBlockMetadata) throws -> Int {
        let header = try assembleHeader(
            fileIV: Data(count: fileIVLength),
            wrappedDEK: Data(count: nonceLength + 32 + gcmTagLength),
            metadataJSON: canonicalEncode(metadata))
        var bytes = header.count + 4 // chunk count
        for size in metadata.chunkPlaintextSizes {
            let frameBytes = metadata.chunkCodec == nil ? 0 : SSDLosslessChunkCodec.frameBytes
            guard size >= 0, size <= Int.max - bytes - 4 - gcmTagLength - frameBytes else {
                throw SSDBlockStoreError.sizeOverflow("serialized block size overflow")
            }
            bytes += 4 + size + gcmTagLength + frameBytes
        }
        return bytes
    }

    /// Advisory lower bound before encoding. Actual compressed ciphertext is
    /// charged by the writer, so native tensor size cannot reject a small frame.
    static func minimumEncodedByteCount(metadata: SSDBlockMetadata) throws -> Int {
        let maximum = try serializedByteCount(metadata: metadata)
        guard metadata.chunkCodec != nil else { return maximum }
        return maximum - metadata.chunkPlaintextSizes.reduce(0, +)
    }

    /// DBK3 wire format with one plaintext chunk alive at a time. The producer
    /// may export a tensor segment directly; it need not retain a whole file.
    static func writeStreaming(
        to url: URL, metadata: SSDBlockMetadata, kekKey: SymmetricKey,
        maximumChunkBytes: Int, strictFsync: Bool = false,
        beforeOperation: (@Sendable (SSDActiveIOOperation) -> Void)? = nil,
        elementBytes: (Int) -> Int = { _ in 1 },
        beforeBytesWrite: (Int) throws -> Void = { _ in },
        chunk: (Int) throws -> Data
    ) throws -> Int {
        guard isSafeBlockURL(url) else {
            throw SSDBlockStoreError.ioFailure("unsafe block path")
        }
        let encoder = try StreamEncoder(metadata: metadata, kekKey: kekKey, maximumChunkBytes: maximumChunkBytes)
        return try SSDNoFollowIO.writeAtomically(
            to: url, strictFsync: strictFsync, beforeOperation: beforeOperation
        ) { handle in
            try encoder.encode(elementBytes: elementBytes, beforeBytesWrite: beforeBytesWrite, chunk: chunk) {
                for part in $0 { try handle.write(contentsOf: part) }
            }
        }
    }

    /// The same file as `writeStreaming` writes, as the pieces a reader asks for.
    static func encodePieces(
        metadata: SSDBlockMetadata, kekKey: SymmetricKey, maximumChunkBytes: Int,
        elementBytes: (Int) -> Int = { _ in 1 }, chunk: (Int) throws -> Data
    ) throws -> (pieces: [Data], memory: SSDHeldMemory) {
        let encoder = try StreamEncoder(metadata: metadata, kekKey: kekKey, maximumChunkBytes: maximumChunkBytes)
        // Pages past a compressed file's end are never touched, so they cost nothing.
        guard let memory = SSDHeldMemory(bytes: try serializedByteCount(metadata: metadata)) else {
            throw SSDBlockStoreError.sizeOverflow("no memory for a held block")
        }
        var pieces: [Data] = []
        try encoder.encode(elementBytes: elementBytes, beforeBytesWrite: { _ in }, chunk: chunk) { parts in
            guard let piece = memory.append(parts) else {
                throw SSDBlockStoreError.sizeOverflow("held block larger than announced")
            }
            pieces.append(piece)
        }
        return (pieces, memory)
    }

    /// One DBK3 file, record by record: header and chunk count, then for each
    /// chunk its length and its sealed bytes.
    private struct StreamEncoder {
        let metadata: SSDBlockMetadata
        let metadataJSON: Data
        let fileIV: Data
        let dek: SymmetricKey
        let header: Data

        init(metadata: SSDBlockMetadata, kekKey: SymmetricKey, maximumChunkBytes: Int) throws {
            try validateChunkSizes(metadata, maximumChunkBytes: maximumChunkBytes, maximumPlaintextBytes: Int.max)
            self.metadata = metadata
            metadataJSON = try canonicalEncode(metadata)
            fileIV = randomBytes(fileIVLength)
            dek = SymmetricKey(size: .bits256)
            let wrappedDEK = try wrapDEK(dek: dek, kekKey: kekKey, aad: metadataJSON)
            guard metadata.chunkCodec == nil || metadata.chunkCodec == SSDLosslessChunkCodec.identity else {
                throw SSDBlockStoreError.malformedHeader("unsupported chunk codec")
            }
            header = try assembleHeader(
                fileIV: fileIV, wrappedDEK: wrappedDEK, metadataJSON: metadataJSON,
                flags: metadata.chunkCodec == nil ? 0 : 1)
        }

        func encode(
            elementBytes: (Int) -> Int, beforeBytesWrite: (Int) throws -> Void, chunk: (Int) throws -> Data,
            emit: ([Data]) throws -> Void
        ) throws {
            try beforeBytesWrite(header.count + 4)
            try emit([header, uint32LE(UInt32(metadata.chunkPlaintextSizes.count))])
            for index in metadata.chunkPlaintextSizes.indices {
                let plaintext = try chunk(index)
                guard plaintext.count == metadata.chunkPlaintextSizes[index] else {
                    throw SSDBlockStoreError.malformedHeader("streamed chunk size mismatch")
                }
                let payload = try metadata.chunkCodec == nil ? plaintext
                    : SSDLosslessChunkCodec.encode(plaintext, elementBytes: elementBytes(index))
                let nonce = try deriveChunkNonce(dek: dek, fileIV: fileIV, chunkIndex: UInt32(index))
                let sealed = try AES.GCM.seal(
                    payload, using: dek, nonce: AES.GCM.Nonce(data: nonce), authenticating: metadataJSON)
                try beforeBytesWrite(payload.count + gcmTagLength + 4)
                try emit([uint32LE(UInt32(payload.count + gcmTagLength))])
                try emit([sealed.ciphertext, sealed.tag])
            }
        }
    }

    /// Authenticate the header before calling the allocation/identity validator.
    /// Each chunk is authenticated before it reaches the sink. A later failure
    /// requires the caller to discard its incomplete destination; this method
    /// never publishes a partially reconstructed checkpoint.
    @discardableResult
    static func readStreaming(
        from url: URL, kekKey: SymmetricKey, maximumChunkBytes: Int,
        maximumPlaintextBytes: Int,
        maximumMetadataBytes: Int = defaultMaximumMetadataBytes,
        maximumWrappedDEKBytes: Int = exactWrappedDEKBytes,
        requireEOF: Bool = false,
        checkCancellation: () throws -> Void = {},
        beforeRead: ((Int) throws -> Void)? = nil,
        onBytesRead: (Int) -> Void = { _ in },
        onAuthenticatedFile: ((SSDAuthenticatedFileIdentity) -> Void)? = nil,
        beforeOperation: (@Sendable (SSDActiveIOOperation) -> Void)? = nil,
        validateMetadata: (SSDBlockMetadata) throws -> Void,
        consumeChunk: (Int, Data) throws -> Void
    ) throws -> SSDBlockMetadata {
        try checkCancellation()
        return try withoutActuallyEscaping(onBytesRead) { onBytesRead in
            let cursor = try SSDBlockChunkCursor(
                url: url, kekKey: kekKey, maximumChunkBytes: maximumChunkBytes,
                maximumPlaintextBytes: maximumPlaintextBytes, maximumMetadataBytes: maximumMetadataBytes,
                maximumWrappedDEKBytes: maximumWrappedDEKBytes, tracksIdentity: onAuthenticatedFile != nil,
                beforeRead: beforeRead, onBytesRead: onBytesRead, beforeOperation: beforeOperation,
                validateMetadata: validateMetadata)
            for index in 0..<cursor.chunkCount {
                try checkCancellation()
                try consumeChunk(index, try cursor.next() ?? Data())
            }
            if let identity = try cursor.finish(requireEOF: requireEOF) { onAuthenticatedFile?(identity) }
            return cursor.metadata
        }
    }

    static func validateChunkSizes(
        _ metadata: SSDBlockMetadata, maximumChunkBytes: Int, maximumPlaintextBytes: Int
    ) throws {
        guard maximumChunkBytes >= 0, maximumPlaintextBytes >= 0,
            metadata.chunkPlaintextSizes.count == metadata.chunks.count,
            metadata.chunkPlaintextSizes.count <= UInt32.max
        else { throw SSDBlockStoreError.malformedHeader("invalid streamed chunk limits/count") }
        var total = 0
        for size in metadata.chunkPlaintextSizes {
            let overhead = metadata.chunkCodec == nil ? 0 : SSDLosslessChunkCodec.frameBytes
            guard size >= 0, size <= maximumChunkBytes, size <= Int(UInt32.max) - gcmTagLength - overhead else {
                throw SSDBlockStoreError.sizeOverflow("streamed chunk exceeds limit")
            }
            let (next, overflow) = total.addingReportingOverflow(size)
            guard !overflow, next <= maximumPlaintextBytes else {
                throw SSDBlockStoreError.sizeOverflow("streamed plaintext exceeds budget")
            }
            total = next
        }
    }
}
