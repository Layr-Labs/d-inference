import Foundation
import ProviderAppAttest

/// The exact challenge texts the coordinator sends this provider.
///
/// The provider answers a challenge only when its text has one of these shapes;
/// any other text gets no answer.
///
/// - Code identity (``isCodeIdentityNonce(_:)``), answered by
///   `ProviderLoop.answerCodeChallenge`:
///   - the APNs push nonce: standard base64 of 32 random bytes (44 characters);
///   - the WebSocket resume nonce: that value, ".", then the unpadded URL-safe
///     base64 of a 32-byte digest (88 characters).
/// - App Attest assertion (``isBase64Of32(_:)``): standard base64 of 32 random
///   bytes (44 characters).
/// - Attestation challenge (``isAttestationChallenge(nonce:timestamp:now:)``),
///   signed by `AttestationBuilder.signChallenge`: the nonce is standard base64
///   of 32 random bytes (44 characters); the timestamp is the coordinator's UTC
///   time to the second in RFC 3339 ("2026-01-02T15:04:05Z", 20 characters),
///   within ``attestationChallengeWindow`` of this Mac's clock.
///
/// Only the canonical encoding is accepted, which is what the coordinator writes. The standard base64 of 32 bytes is
/// `WorkerRequestValidation.canonical32`, the one rule for it, which the App Attest worker checks too.
enum SealedChallengeShape {
    /// How far an attestation challenge's timestamp may be from this Mac's
    /// clock. The coordinator stamps a challenge as it sends it and waits 30 s
    /// for the answer; the rest allows for clock skew.
    static let attestationChallengeWindow: TimeInterval = 5 * 60

    static func isAttestationChallenge(nonce: String, timestamp: String, now: Date) -> Bool {
        guard WorkerRequestValidation.canonical32(nonce), let issued = utcSecond(timestamp) else { return false }
        return abs(issued.timeIntervalSince(now)) <= attestationChallengeWindow
    }

    /// Go's `time.RFC3339` of a UTC time, exactly: "YYYY-MM-DDTHH:MM:SSZ".
    private static func utcSecond(_ text: String) -> Date? {
        guard text.utf8.count == 20, let date = try? Date(text, strategy: .iso8601),
              date.formatted(.iso8601) == text else { return nil }
        return date
    }

    static func isCodeIdentityNonce(_ text: Data) -> Bool {
        isCodeIdentityPushNonce(text) || isCodeIdentityResumeNonce(text)
    }

    static func isCodeIdentityPushNonce(_ text: Data) -> Bool {
        isBase64Of32(text)
    }

    static func isCodeIdentityResumeNonce(_ text: Data) -> Bool {
        guard text.count == 88 else { return false }
        let bytes = [UInt8](text)
        return bytes[44] == UInt8(ascii: ".")
            && isBase64Of32(Data(bytes[0..<44]))
            && isURLSafeBase64Of32(bytes[45..<88])
    }

    /// 44 characters: the canonical standard base64 of 32 bytes (`WorkerRequestValidation.canonical32`).
    static func isBase64Of32(_ text: Data) -> Bool {
        String(data: text, encoding: .utf8).map(WorkerRequestValidation.canonical32) ?? false
    }

    /// 43 characters of the URL-safe alphabet, no padding.
    static func isURLSafeBase64Of32<Text: BidirectionalCollection>(_ text: Text) -> Bool where Text.Element == UInt8 {
        guard text.count == 43 else { return false }
        return digitsCarry32Bytes(text, value: urlSafeDigit)
    }

    /// 43 base64 digits hold 258 bits and 32 bytes use 256 of them, so in the
    /// canonical encoding the last digit's two low bits are zero.
    private static func digitsCarry32Bytes<Digits: Collection>(
        _ digits: Digits, value: (UInt8) -> UInt8?
    ) -> Bool where Digits.Element == UInt8 {
        guard digits.count == 43 else { return false }
        var last: UInt8 = 0
        for character in digits {
            guard let digit = value(character) else { return false }
            last = digit
        }
        return last & 0b11 == 0
    }

    private static func standardDigit(_ character: UInt8) -> UInt8? {
        switch character {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): character - UInt8(ascii: "A")
        case UInt8(ascii: "a")...UInt8(ascii: "z"): character - UInt8(ascii: "a") + 26
        case UInt8(ascii: "0")...UInt8(ascii: "9"): character - UInt8(ascii: "0") + 52
        case UInt8(ascii: "+"): 62
        case UInt8(ascii: "/"): 63
        default: nil
        }
    }

    private static func urlSafeDigit(_ character: UInt8) -> UInt8? {
        switch character {
        case UInt8(ascii: "-"): 62
        case UInt8(ascii: "_"): 63
        case UInt8(ascii: "+"), UInt8(ascii: "/"): nil
        default: standardDigit(character)
        }
    }
}
