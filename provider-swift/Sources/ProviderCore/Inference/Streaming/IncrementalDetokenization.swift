// Copyright © 2026 Eigen Labs.
//
// Incremental byte-level detokenization for streaming text.
//
// The streaming engine's DetokenizerV2 re-decodes the token prefix on each
// token and emits the suffix beyond the previous text, which is O(n^2) in
// decoded text for byte-level BPE vocabularies. For that exact vocabulary shape
// each token IS its vocabulary byte piece, concatenation of all pieces is the
// decoded byte stream, and streaming detokenization is an incremental UTF-8
// decoder that holds back an incomplete trailing scalar (up to three bytes) and
// emits each complete scalar once. Concatenating emitted deltas equals
// `String(decoding: allBytes, as: UTF8.self)` byte for byte, including the
// replacement-scalar behavior for ill-formed sequences.
//
// This file is the pure core. It is not yet wired into the engine: DetokenizerV2
// lives in the mlx-swift-lm submodule (not this repository), so wiring is a
// provider-side follow-up once a tokenizer exposes per-token piece bytes on the
// engine event path. Until then the parent streaming path is unchanged.

import Foundation

public struct IncrementalDetokenizationCore: Sendable {
    public enum Piece: Sendable, Equatable {
        /// A byte-level BPE piece's raw bytes.
        case bytes([UInt8])
        /// Text decoded outside the byte stream (a sentencepiece piece or
        /// cleanup output); held bytes are flushed first.
        case text(String)
        /// A skipped special token.
        case skip
    }

    private var pending: [UInt8] = []
    public private(set) var emittedScalars = 0
    public private(set) var heldPartial = false

    public init() {}

    /// Appends one token piece and returns the new text delta. An incomplete
    /// trailing UTF-8 scalar stays held for later tokens.
    public mutating func append(_ piece: Piece) -> String {
        switch piece {
        case .skip:
            return ""
        case .text(let text):
            var out = flushPending(force: true)
            out += text
            return out
        case .bytes(let bytes):
            pending.append(contentsOf: bytes)
            return drain(force: false)
        }
    }

    /// Flushes any held bytes as replacement scalars and returns the tail.
    /// Call once at end of generation.
    public mutating func finish() -> String {
        flushPending(force: true)
    }

    private mutating func flushPending(force: Bool) -> String {
        drain(force: force)
    }

    private mutating func drain(force: Bool) -> String {
        guard !pending.isEmpty else {
            heldPartial = false
            return ""
        }
        var out = ""
        var index = 0
        let count = pending.count
        while index < count {
            let first = pending[index]
            if first < 0x80 {
                out.unicodeScalars.append(UnicodeScalar(first))
                index += 1
                emittedScalars += 1
                continue
            }
            let length: Int
            let secondRange: ClosedRange<UInt8>
            switch first {
            case 0xC2...0xDF:
                (length, secondRange) = (2, 0x80...0xBF)
            case 0xE0:
                (length, secondRange) = (3, 0xA0...0xBF)
            case 0xE1...0xEC, 0xEE...0xEF:
                (length, secondRange) = (3, 0x80...0xBF)
            case 0xED:
                (length, secondRange) = (3, 0x80...0x9F)
            case 0xF0:
                (length, secondRange) = (4, 0x90...0xBF)
            case 0xF1...0xF3:
                (length, secondRange) = (4, 0x80...0xBF)
            case 0xF4:
                (length, secondRange) = (4, 0x80...0x8F)
            default:
                // Invalid leading byte: one replacement scalar.
                out.unicodeScalars.append(UnicodeScalar(0xFFFD)!)
                index += 1
                emittedScalars += 1
                continue
            }
            if index + 1 >= count {
                if !force {
                    heldPartial = true
                    pending.removeFirst(index)
                    return out
                }
                out.unicodeScalars.append(UnicodeScalar(0xFFFD)!)
                emittedScalars += 1
                index = count
                continue
            }
            let second = pending[index + 1]
            if !secondRange.contains(second) {
                out.unicodeScalars.append(UnicodeScalar(0xFFFD)!)
                emittedScalars += 1
                index += 1
                continue
            }
            // Remaining continuation bytes: 0x80...0xBF.
            var consumed = 2
            var validPrefix = true
            while consumed < length {
                if index + consumed >= count {
                    if !force {
                        heldPartial = true
                        pending.removeFirst(index)
                        return out
                    }
                    // A truncated tail is one replacement for its maximal subpart.
                    out.unicodeScalars.append(UnicodeScalar(0xFFFD)!)
                    emittedScalars += 1
                    index = count
                    validPrefix = false
                    break
                }
                let next = pending[index + consumed]
                if next < 0x80 || next > 0xBF {
                    // Emit one replacement for the maximal subpart parsed so far,
                    // then reprocess this invalid byte.
                    out.unicodeScalars.append(UnicodeScalar(0xFFFD)!)
                    emittedScalars += 1
                    index += consumed
                    validPrefix = false
                    break
                }
                consumed += 1
            }
            if !validPrefix { continue }
            let scalarValue: UInt32
            switch length {
            case 2:
                scalarValue = (UInt32(first & 0x1F) << 6) | UInt32(second & 0x3F)
            case 3:
                scalarValue = (UInt32(first & 0x0F) << 12) | (UInt32(second & 0x3F) << 6)
                    | UInt32(pending[index + 2] & 0x3F)
            default:
                scalarValue = (UInt32(first & 0x07) << 18) | (UInt32(second & 0x3F) << 12)
                    | (UInt32(pending[index + 2] & 0x3F) << 6) | UInt32(pending[index + 3] & 0x3F)
            }
            out.unicodeScalars.append(UnicodeScalar(scalarValue)!)
            emittedScalars += 1
            index += length
        }
        pending.removeAll(keepingCapacity: true)
        heldPartial = false
        return out
    }
}
