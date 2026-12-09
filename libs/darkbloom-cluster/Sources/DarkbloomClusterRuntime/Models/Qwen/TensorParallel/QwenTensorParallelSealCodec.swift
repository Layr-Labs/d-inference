import CryptoKit
import Foundation

/// The codec of the sealed all-sum (`mlx_distributed_all_sum_sealed`, the
/// fork's `SealedAllSum`): every partial leaves a rank as one AES-256-GCM
/// frame under that rank's direction key (pieces sealed in parallel, each
/// with a nonce of (piece, sender rank, counter) that never repeats under a
/// key and authenticated data binding the run's scope, the counter, the
/// length and the piece). On a JACCL mesh the frame is streamed
/// (`sealPiece`/`openPiece`): each piece carries its own tag, so it is sent
/// when sealed and opened when it lands.
/// A peer frame that does not open is refused: the evaluation fails, and the
/// codec stays refused (`refused`), so nothing after a tamper is summed.
///
/// Keys: the product's (`product(collective:scope:)`) come from the pinned
/// data-plane exchange (S16, `ClusterDataPlaneKeyExchange`) of this session,
/// rekeyed by frame count and bytes. `bench(group:scope:)` derives them from
/// an ephemeral, UNAUTHENTICATED P-256 exchange over the rank group: a bench
/// measurement of the sealed path's cost only, never the product's trust.
public final class QwenTensorParallelSealCodec: @unchecked Sendable {
    public static let tagBytes = 16
    public let rank: Int
    private let baseSendKey: SymmetricKey
    private let baseReceiveKey: SymmetricKey
    private let scope: Data
    /// Rekey: a new key generation (HKDF of the base keys) after this many
    /// frames or bytes per direction (`ClusterRecordRekeyPolicy`'s count and
    /// byte limits). Both ranks seal and open frames of the same sizes in the
    /// same order, so both cross a generation at the same counter. Age is not
    /// a trigger here: two clocks would not agree on the frame.
    public let rekeyFrames: UInt64
    public let rekeyBytes: UInt64
    private struct CounterGeometry: Equatable {
        enum Mode { case whole, streamed }

        let mode: Mode
        let totalBytes: Int
        let pieceCount: Int
    }

    private enum Direction { case send, receive }

    private var lastCounter: UInt64?
    private var geometry: CounterGeometry?
    private var usedSendPieces: Set<Int> = []
    private var usedReceivePieces: Set<Int> = []
    private var generation: UInt64 = 0, framesInGeneration: UInt64 = 0, bytesInGeneration: UInt64 = 0
    private var generationKeys: (generation: UInt64, send: SymmetricKey, receive: SymmetricKey)?
    public var keyGeneration: UInt64 { lock.lock(); defer { lock.unlock() }; return generation }
    private let lock = NSLock()
    private var refusedFlag = false
    public private(set) var sealedFrames: UInt64 = 0

    public var refused: Bool { lock.lock(); defer { lock.unlock() }; return refusedFlag }
    /// Test only (bench): flip one ciphertext byte of the frame this rank
    /// seals at this counter, to prove the peer refuses it.
    public var tamperAtCounter: UInt64?

    init(rank: Int, sendKey: SymmetricKey, receiveKey: SymmetricKey, scope: Data,
         rekeyFrames: UInt64 = 262_144, rekeyBytes: UInt64 = 2 << 30) {
        self.rank = rank; baseSendKey = sendKey; baseReceiveKey = receiveKey; self.scope = scope
        self.rekeyFrames = max(1, rekeyFrames); self.rekeyBytes = max(1, rekeyBytes)
    }

    /// Reserve pieces before cryptography. Even a failed seal or open consumes
    /// its reservation, and a counter has one geometry shared by both ranks.
    private func reserve(
        _ direction: Direction, counter: UInt64, geometry: CounterGeometry, pieces: Range<Int>
    ) -> SymmetricKey? {
        lock.lock(); defer { lock.unlock() }
        guard !refusedFlag else { return nil }
        if let previous = lastCounter, counter < previous { return nil }
        if counter == lastCounter {
            guard self.geometry == geometry else { return nil }
        } else {
            let bytes = UInt64(geometry.totalBytes)
            let (projectedBytes, overflow) = bytesInGeneration.addingReportingOverflow(bytes)
            if lastCounter != nil, framesInGeneration >= rekeyFrames || overflow || projectedBytes > rekeyBytes {
                generation += 1
                framesInGeneration = 0
                bytesInGeneration = bytes
            } else {
                bytesInGeneration = projectedBytes
            }
            framesInGeneration += 1
            lastCounter = counter
            self.geometry = geometry
            usedSendPieces.removeAll(keepingCapacity: true)
            usedReceivePieces.removeAll(keepingCapacity: true)
        }
        switch direction {
        case .send:
            guard usedSendPieces.isDisjoint(with: pieces) else { return nil }
            usedSendPieces.formUnion(pieces)
        case .receive:
            guard usedReceivePieces.isDisjoint(with: pieces) else { return nil }
            usedReceivePieces.formUnion(pieces)
        }
        if let cached = generationKeys, cached.generation == generation {
            return direction == .send ? cached.send : cached.receive
        }
        func derive(_ base: SymmetricKey) -> SymmetricKey {
            guard generation > 0 else { return base }
            var info = Data("darkbloom/tensor-parallel-seal/generation/v1\0".utf8)
            info.append(contentsOf: withUnsafeBytes(of: generation.bigEndian) { Array($0) })
            return HKDF<SHA256>.deriveKey(inputKeyMaterial: base, salt: scope, info: info, outputByteCount: 32)
        }
        let value = (generation, derive(baseSendKey), derive(baseReceiveKey))
        generationKeys = value
        return direction == .send ? value.1 : value.2
    }

    /// Two codecs with the same keys seen from each side (tests).
    public static func pair(scope: Data, rekeyFrames: UInt64 = 262_144,
                            rekeyBytes: UInt64 = 2 << 30) -> (QwenTensorParallelSealCodec, QwenTensorParallelSealCodec) {
        let a = SymmetricKey(size: .bits256), b = SymmetricKey(size: .bits256)
        return (QwenTensorParallelSealCodec(rank: 0, sendKey: a, receiveKey: b, scope: scope, rekeyFrames: rekeyFrames, rekeyBytes: rekeyBytes),
                QwenTensorParallelSealCodec(rank: 1, sendKey: b, receiveKey: a, scope: scope, rekeyFrames: rekeyFrames, rekeyBytes: rekeyBytes))
    }

    /// A frame is the partial cut into `chunks(bytes)` pieces sealed in
    /// parallel (prefill partials are megabytes; one AES-GCM pass over 10.5 MB
    /// cost about 2 ms per side per reduction): the pieces' ciphertexts in
    /// order, then one 16-byte tag per piece, then zero padding up to
    /// `frameOverhead`. Each piece has its own nonce (sender, counter, piece).
    public static let maximumChunks = 64
    public static let frameOverhead = maximumChunks * tagBytes
    static let chunkTarget = 256 << 10

    static func chunks(_ bytes: Int) -> Int {
        bytes <= 0 ? 1 : min(maximumChunks, (bytes - 1) / chunkTarget + 1)
    }
    static func piece(_ index: Int, of count: Int, bytes: Int) -> Range<Int> {
        let per = (bytes + count - 1) / count
        return min(bytes, index * per) ..< min(bytes, (index + 1) * per)
    }

    func nonce(sender: Int, counter: UInt64, piece: Int) throws -> AES.GCM.Nonce {
        var bytes = [UInt8](repeating: 0, count: 12)
        bytes[0] = UInt8(piece >> 8); bytes[1] = UInt8(piece & 0xFF)
        bytes[3] = UInt8(sender)
        for i in 0..<8 { bytes[4 + i] = UInt8((counter >> (8 * UInt64(7 - i))) & 0xFF) }
        return try AES.GCM.Nonce(data: bytes)
    }

    private func aad(counter: UInt64, bytes: Int, sender: Int, piece: Int, of count: Int) -> Data {
        var data = scope
        data.append(contentsOf: withUnsafeBytes(of: counter.bigEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt64(bytes).bigEndian) { Array($0) })
        data.append(UInt8(sender))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(piece).bigEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt32(count).bigEndian) { Array($0) })
        return data
    }

    /// The streamed frame: pieces of `streamedPieceBytes` plaintext bytes (the
    /// last can be shorter), each its ciphertext then its tag. Sealed, a piece
    /// is 256 KiB, so four fill one 1 MiB RDMA frame.
    public static let streamedPieceBytes = (256 << 10) - tagBytes

    /// True when `length` is piece `piece` of a `total`-byte partial cut into
    /// `count` streamed pieces (both ranks cut it the same way).
    static func isStreamedPiece(_ piece: Int, of count: Int, total: Int, length: Int) -> Bool {
        let size = streamedPieceBytes
        guard total >= 0, piece >= 0, piece < count, count <= 0xFFFF else { return false }
        let expectedCount = total == 0 ? 1 : (total - 1) / size + 1
        return count == expectedCount && length == min(size, total - piece * size)
    }

    /// `aad` and the piece size: no streamed piece opens as a whole-frame
    /// piece (the data differ in length), and a rank that cuts other pieces
    /// is refused.
    func streamedAAD(counter: UInt64, bytes: Int, sender: Int, piece: Int, of count: Int) -> Data {
        var data = aad(counter: counter, bytes: bytes, sender: sender, piece: piece, of: count)
        data.append(contentsOf: withUnsafeBytes(of: UInt32(Self.streamedPieceBytes).bigEndian) { Array($0) })
        return data
    }

    /// Runs `body` for every piece, in parallel when there is more than one.
    private func eachPiece(_ count: Int, _ body: @Sendable (Int) -> Bool) -> Bool {
        if count == 1 { return body(0) }
        let guardLock = NSLock()
        // Every write holds the lock and concurrentPerform joins before the read.
        nonisolated(unsafe) var failed = false
        DispatchQueue.concurrentPerform(iterations: count) { index in
            if !body(index) { guardLock.withLock { failed = true } }
        }
        return !failed
    }

    func seal(_ plaintext: UnsafeRawPointer, _ bytes: Int, _ frame: UnsafeMutableRawPointer, _ counter: UInt64) -> Int32 {
        guard (0...Int.max - Self.frameOverhead).contains(bytes) else { return 1 }
        let count = Self.chunks(bytes)
        let geometry = CounterGeometry(mode: .whole, totalBytes: bytes, pieceCount: count)
        guard let sendKey = reserve(.send, counter: counter, geometry: geometry, pieces: 0..<count) else { return 1 }
        // The loop joins before these buffers leave scope. Each piece writes
        // disjoint ciphertext and tag ranges.
        nonisolated(unsafe) let source = plaintext
        nonisolated(unsafe) let out = frame.assumingMemoryBound(to: UInt8.self)
        let ok = eachPiece(count) { index in
            let range = Self.piece(index, of: count, bytes: bytes)
            do {
                let box = try AES.GCM.seal(UnsafeRawBufferPointer(start: source + range.lowerBound, count: range.count),
                    using: sendKey, nonce: try nonce(sender: rank, counter: counter, piece: index),
                    authenticating: aad(counter: counter, bytes: bytes, sender: rank, piece: index, of: count))
                guard box.ciphertext.count == range.count, box.tag.count == Self.tagBytes else { return false }
                box.ciphertext.copyBytes(to: out + range.lowerBound, count: range.count)
                box.tag.copyBytes(to: out + bytes + index * Self.tagBytes, count: Self.tagBytes)
                return true
            } catch { return false }
        }
        guard ok else { return 1 }
        (out + bytes + count * Self.tagBytes).initialize(repeating: 0, count: Self.frameOverhead - count * Self.tagBytes)
        if let tamper = tamperAtCounter, tamper == counter {
            out[bytes / 2] ^= 0x01
            FileHandle.standardError.write(Data("[tp-sealed] TEST: flipped one byte of sealed frame \(counter)\n".utf8))
        }
        lock.lock(); sealedFrames += 1; lock.unlock()
        return 0
    }

    func open(_ frame: UnsafeRawPointer, _ bytes: Int, _ plaintext: UnsafeMutableRawPointer, _ counter: UInt64, _ peer: Int) -> Int32 {
        guard peer == 1 - rank, (0...Int.max - Self.frameOverhead).contains(bytes) else { return 1 }
        let count = Self.chunks(bytes)
        let geometry = CounterGeometry(mode: .whole, totalBytes: bytes, pieceCount: count)
        guard let receiveKey = reserve(.receive, counter: counter, geometry: geometry, pieces: 0..<count) else { return 1 }
        // The loop joins before these buffers leave scope and each output
        // range belongs to one piece.
        nonisolated(unsafe) let source = frame.assumingMemoryBound(to: UInt8.self)
        nonisolated(unsafe) let target = plaintext.assumingMemoryBound(to: UInt8.self)
        var padding = true
        for offset in (bytes + count * Self.tagBytes) ..< (bytes + Self.frameOverhead) where source[offset] != 0 { padding = false; break }
        let ok = padding && eachPiece(count) { index in
            let range = Self.piece(index, of: count, bytes: bytes)
            do {
                // Views of the received frame: the piece is not first copied out of it.
                let box = try AES.GCM.SealedBox(nonce: try nonce(sender: peer, counter: counter, piece: index),
                    ciphertext: UnsafeRawBufferPointer(start: source + range.lowerBound, count: range.count),
                    tag: UnsafeRawBufferPointer(start: source + bytes + index * Self.tagBytes, count: Self.tagBytes))
                let opened = try AES.GCM.open(box, using: receiveKey,
                    authenticating: aad(counter: counter, bytes: bytes, sender: peer, piece: index, of: count))
                guard opened.count == range.count else { return false }
                opened.copyBytes(to: target + range.lowerBound, count: range.count)
                return true
            } catch { return false }
        }
        guard ok else {
            lock.lock(); refusedFlag = true; lock.unlock()
            FileHandle.standardError.write(Data("[tp-sealed] a peer frame did not authenticate (counter \(counter)): refused\n".utf8))
            return 1
        }
        return 0
    }

    /// `streamedAAD`'s and `nonce`'s bytes, built on the stack: a decode-sized
    /// sum seals and opens one piece on its critical path, where the Data and
    /// array allocations of building them cost about as much as the AES-GCM
    /// call itself. The bytes are the same (`streamedHeaderMatchesTheReference`).
    func withStreamedHeader<R>(counter: UInt64, bytes: Int, sender: Int, piece: Int, of count: Int,
                               _ body: (AES.GCM.Nonce, UnsafeRawBufferPointer) throws -> R) throws -> R {
        let aadCount = scope.count + 8 + 8 + 1 + 4 + 4 + 4
        return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: aadCount + 12) { buffer in
            let base = buffer.baseAddress!
            func put<T: FixedWidthInteger>(_ value: T, at offset: Int) {
                withUnsafeBytes(of: value.bigEndian) { raw in
                    for (i, byte) in raw.enumerated() { base[offset + i] = byte }
                }
            }
            scope.copyBytes(to: base, count: scope.count)
            var at = scope.count
            put(counter, at: at); at += 8
            put(UInt64(bytes), at: at); at += 8
            base[at] = UInt8(sender); at += 1
            put(UInt32(piece), at: at); at += 4
            put(UInt32(count), at: at); at += 4
            put(UInt32(Self.streamedPieceBytes), at: at); at += 4
            // The nonce: piece (big-endian, 2 bytes), 0, sender, counter (big-endian).
            let nonce = base + aadCount
            nonce[0] = UInt8(piece >> 8); nonce[1] = UInt8(piece & 0xFF); nonce[2] = 0; nonce[3] = UInt8(sender)
            put(counter, at: aadCount + 4)
            return try body(
                try AES.GCM.Nonce(data: UnsafeRawBufferPointer(start: nonce, count: 12)),
                UnsafeRawBufferPointer(start: base, count: aadCount))
        }
    }

    /// One streamed piece: `length` plaintext bytes become `length` ciphertext
    /// bytes, then the tag. Any thread, any order within a counter.
    func sealPiece(_ plaintext: UnsafeRawPointer, _ length: Int, _ sealed: UnsafeMutableRawPointer, _ counter: UInt64,
                   _ piece: Int, _ count: Int, _ total: Int) -> Int32 {
        guard Self.isStreamedPiece(piece, of: count, total: total, length: length) else { return 1 }
        let geometry = CounterGeometry(mode: .streamed, totalBytes: total, pieceCount: count)
        guard let sendKey = reserve(.send, counter: counter, geometry: geometry, pieces: piece..<piece + 1) else { return 1 }
        do {
            let box = try withStreamedHeader(counter: counter, bytes: total, sender: rank, piece: piece, of: count) {
                try AES.GCM.seal(UnsafeRawBufferPointer(start: plaintext, count: length), using: sendKey,
                    nonce: $0, authenticating: $1)
            }
            guard box.ciphertext.count == length, box.tag.count == Self.tagBytes else { return 1 }
            let out = sealed.assumingMemoryBound(to: UInt8.self)
            box.ciphertext.copyBytes(to: out, count: length)
            box.tag.copyBytes(to: out + length, count: Self.tagBytes)
            if piece == count / 2, let tamper = tamperAtCounter, tamper == counter {
                out[length / 2] ^= 0x01
                FileHandle.standardError.write(Data("[tp-sealed] TEST: flipped one byte of sealed frame \(counter)\n".utf8))
            }
            if piece == 0 { lock.lock(); sealedFrames += 1; lock.unlock() }
            return 0
        } catch { return 1 }
    }

    /// One streamed peer piece: `length` ciphertext bytes and the tag become
    /// `length` plaintext bytes, or a refusal that holds for the session.
    func openPiece(_ sealed: UnsafeRawPointer, _ length: Int, _ plaintext: UnsafeMutableRawPointer, _ counter: UInt64,
                   _ piece: Int, _ count: Int, _ total: Int, _ peer: Int) -> Int32 {
        guard peer == 1 - rank, Self.isStreamedPiece(piece, of: count, total: total, length: length) else { return 1 }
        let geometry = CounterGeometry(mode: .streamed, totalBytes: total, pieceCount: count)
        guard let receiveKey = reserve(.receive, counter: counter, geometry: geometry, pieces: piece..<piece + 1) else { return 1 }
        let source = sealed.assumingMemoryBound(to: UInt8.self)
        let opened: Data
        do {
            // Views of the received frame: the piece is not first copied out of it.
            opened = try withStreamedHeader(counter: counter, bytes: total, sender: peer, piece: piece, of: count) {
                let box = try AES.GCM.SealedBox(nonce: $0,
                    ciphertext: UnsafeRawBufferPointer(start: source, count: length),
                    tag: UnsafeRawBufferPointer(start: source + length, count: Self.tagBytes))
                return try AES.GCM.open(box, using: receiveKey, authenticating: $1)
            }
        } catch { return refuse(counter: counter, piece: piece) }
        guard opened.count == length else { return refuse(counter: counter, piece: piece) }
        opened.copyBytes(to: plaintext.assumingMemoryBound(to: UInt8.self), count: length)
        return 0
    }

    private func refuse(counter: UInt64, piece: Int) -> Int32 {
        lock.lock(); refusedFlag = true; lock.unlock()
        FileHandle.standardError.write(Data(
            "[tp-sealed] a peer piece did not authenticate (counter \(counter), piece \(piece)): refused\n".utf8))
        return 1
    }
}
