import Foundation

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
///
/// Only the canonical encoding is accepted, which is what the coordinator writes.
enum SealedChallengeShape {
    static func isCodeIdentityNonce(_ text: Data) -> Bool {
        text.withUnsafeBytes { bytes in
            switch bytes.count {
            case 44:
                return isStandardBase64Of32(bytes[0..<44])
            case 88:
                return bytes[44] == UInt8(ascii: ".")
                    && isStandardBase64Of32(bytes[0..<44])
                    && isURLSafeBase64Of32(bytes[45..<88])
            default:
                return false
            }
        }
    }

    static func isBase64Of32(_ text: Data) -> Bool {
        text.withUnsafeBytes { isStandardBase64Of32($0[...]) }
    }

    /// 44 characters: 43 digits of the standard alphabet, then one "=".
    static func isStandardBase64Of32<Text: BidirectionalCollection>(_ text: Text) -> Bool where Text.Element == UInt8 {
        guard text.count == 44, text.last == UInt8(ascii: "=") else { return false }
        return digitsCarry32Bytes(text.dropLast(), value: standardDigit)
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
