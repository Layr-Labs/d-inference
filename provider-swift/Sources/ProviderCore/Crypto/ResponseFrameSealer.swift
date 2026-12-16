import CryptoKit
import Foundation
import os

/// Seals one request's response frames, then its usage, in order.
///
/// Frame `i` (from 0) is sealed under the nonce `prefix || i`, where `prefix`
/// is 16 random bytes fixed for the request and `i` is a big-endian `UInt64`.
/// The usage that ends the request is sealed under the next number, with the
/// frame count inside it. The box authenticates its nonce, so the coordinator
/// can tell from the frames it opens whether any is missing, repeated or out of
/// place, and from the usage how many frames there were. The output is an
/// ordinary NaCl box, so a coordinator that ignores the order still opens it.
///
/// A sealer that pads its frames seals each one padded
/// (`ResponseFramePadding`); the usage is never padded.
final class ResponseFrameSealer: Sendable {
    static let prefixLength = 16

    private let keyPair: NodeKeyPair
    private let sharedKey: Data
    let prefix: [UInt8]
    private let padsFrames: Bool

    private struct Sealed {
        /// Frames sealed so far, which is also the next frame's number.
        var count: UInt64 = 0
        /// SHA-256 over the raw `nonce ‖ box` of every frame sealed so far,
        /// for a sealer that digests its frames.
        var digest: SHA256?
    }

    /// Held across each seal so that a number goes to exactly one box.
    private let sealed: os.OSAllocatedUnfairLock<Sealed>

    /// `digestsFrames`: keep `framesSHA256`, which a blind request's signed
    /// usage names. `padsFrames`: pad each frame before it is sealed.
    init(keyPair: NodeKeyPair, sharedKey: Data, prefix: [UInt8] = ResponseFrameSealer.randomPrefix(),
         digestsFrames: Bool = false, padsFrames: Bool = false) {
        precondition(prefix.count == Self.prefixLength)
        self.keyPair = keyPair
        self.sharedKey = sharedKey
        self.prefix = prefix
        self.padsFrames = padsFrames
        sealed = os.OSAllocatedUnfairLock(initialState: Sealed(digest: digestsFrames ? SHA256() : nil))
    }

    /// Seals the next frame of the response.
    func sealFrame(_ plaintext: some Collection<UInt8>) throws -> EncryptedPayload {
        EncryptedPayload(
            ephemeralPublicKey: keyPair.publicKeyBase64,
            ciphertext: try sealFrameRaw(plaintext).base64EncodedString()
        )
    }

    /// Seals the next frame and returns the raw nonce || box bytes, for wire v2
    /// chunk-batch records that carry no base64. Identical bytes to
    /// `sealFrame(plaintext).ciphertext` decoded, with the same nonce numbering
    /// and digest update.
    func sealFrameRaw(_ plaintext: some Collection<UInt8>) throws -> Data {
        guard padsFrames else { return try sealNextFrameRaw(plaintext) }
        // The padded copy holds the frame's text: zero it as the seal zeroes its own.
        var padded = ResponseFramePadding.pad(plaintext)
        defer { padded.withUnsafeMutableBytes { secureZero($0) } }
        return try sealNextFrameRaw(padded)
    }

    private func sealNextFrameRaw(_ plaintext: some Collection<UInt8>) throws -> Data {
        try sealed.withLockUnchecked { state in
            let raw = try keyPair.encryptRawWithSharedKey(
                sharedKey: sharedKey, plaintext: plaintext, nonce: nonce(state.count))
            if state.digest != nil {
                state.digest?.update(data: raw)
            }
            state.count += 1
            return raw
        }
    }

    /// Frames sealed so far: read before `sealUsage`, the count it seals.
    var framesSealed: UInt64 {
        sealed.withLock { $0.count }
    }

    /// SHA-256 over the raw `nonce ‖ box` of every frame sealed so far, in
    /// order; nil for a sealer that does not digest its frames.
    var framesSHA256: Data? {
        sealed.withLock { state in state.digest.map { Data($0.finalize()) } }
    }

    /// Seals the request's usage and frame count, and `terminal` when given,
    /// under the number after the last frame. Sealing it ends the sequence:
    /// call it once, after the last frame.
    func sealUsage(_ usage: UsageInfo, terminal: SealedTerminalFields? = nil) throws -> EncryptedPayload {
        try sealed.withLockUnchecked { state in
            let body = try Self.usageEncoder.encode(
                SealedResponseUsage(frameCount: state.count, usage: usage, terminal: terminal))
            let payload = try keyPair.encryptPayloadFast(
                sharedKey: sharedKey, plaintext: body, nonce: nonce(state.count))
            state.count += 1
            return payload
        }
    }

    /// Sorted keys keep the sealed bytes of one usage the same on every build.
    private static let usageEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private func nonce(_ number: UInt64) -> [UInt8] {
        prefix + withUnsafeBytes(of: number.bigEndian, Array.init)
    }

    /// The prefix only has to differ between requests: the system generator
    /// (arc4random on Darwin) cannot fail.
    static func randomPrefix() -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<prefixLength).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }
}

/// The plaintext of `inference_complete.encrypted_usage`. The inference
/// handler always seals the terminal fields with it (`SealedTerminalFields`).
/// A usage sealed without them encodes only the frame count and usage, so its
/// bytes match the vector shared with the coordinator's tests.
struct SealedResponseUsage: Codable, Equatable {
    /// Response frames sealed before the usage.
    var frameCount: UInt64
    var usage: UsageInfo
    var finishReason: SealedTerminalFields.FinishReason?
    var stopSequence: String?
    var responseHash: String?
    var seSignature: String?

    enum CodingKeys: String, CodingKey {
        case frameCount = "chunk_count"
        case usage
        case finishReason = "finish_reason"
        case stopSequence = "stop_sequence"
        case responseHash = "response_hash"
        case seSignature = "se_signature"
    }

    init(frameCount: UInt64, usage: UsageInfo, terminal: SealedTerminalFields? = nil) {
        self.frameCount = frameCount
        self.usage = usage
        finishReason = terminal?.finishReason
        stopSequence = terminal?.stopSequence
        responseHash = terminal?.responseHash
        seSignature = terminal?.seSignature
    }
}

/// The fields that end a response, sealed inside its usage in place of the
/// clear `stop_sequence`, `response_hash` and `se_signature` of
/// `inference_complete`, which the provider never sends: on the wire, only the
/// holder of the attempt's session key reads them.
struct SealedTerminalFields: Equatable, Sendable {
    /// `register.terminal_fields_sealed`: this provider seals them on every connection.
    static let protocolVersion = 1

    enum FinishReason: String, Codable, Sendable {
        case stop
        case length
        case toolCalls = "tool_calls"
        case cancelled
    }

    /// The longest stop string sealed, in UTF-8 bytes. The coordinator holds
    /// the same bound as `responseseq.MaxSealedStopSequenceBytes` (Go); the two
    /// must stay equal. A request with a longer stop string is refused before
    /// acceptance (`handleInferenceRequest`, `invalid_request_field`), so every
    /// stop string that ends a response fits; one that does not is still left
    /// out whole, never cut.
    static let maxStopSequenceBytes = 4096

    let finishReason: FinishReason
    /// The caller's stop string that ended the response, if one did and it
    /// fits `maxStopSequenceBytes`.
    let stopSequence: String?
    let responseHash: String
    let seSignature: String?

    init(finishReason: FinishReason, stopSequence: String?, responseHash: String, seSignature: String?) {
        self.finishReason = finishReason
        self.stopSequence = stopSequence.flatMap { $0.utf8.count <= Self.maxStopSequenceBytes ? $0 : nil }
        self.responseHash = responseHash
        self.seSignature = seSignature
    }

    /// The finish reason of a response whose last streamed frame named
    /// `streamed`: a stream the coordinator cancelled is `cancelled`, a
    /// reason outside the closed set is `stop`.
    static func finishReason(streamed: String?, cancelled: Bool) -> FinishReason {
        guard !cancelled else { return .cancelled }
        guard let streamed, let reason = FinishReason(rawValue: streamed), [.length, .toolCalls].contains(reason)
        else { return .stop }
        return reason
    }
}
