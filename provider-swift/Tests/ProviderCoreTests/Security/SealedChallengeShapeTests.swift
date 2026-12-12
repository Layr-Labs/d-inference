import CryptoKit
import Foundation
import Testing
@testable import ProviderCore

// The provider answers a challenge only when its text has one of the nonce
// shapes the coordinator generates. The nonces here are built exactly as the
// coordinator builds them:
// - APNs push: base64.StdEncoding of 32 random bytes;
// - WebSocket resume: that, ".", then base64.RawURLEncoding of SHA-256(APNs token);
// - App Attest assertion: base64.StdEncoding of 32 random bytes.
// A software P-256 signer stands in for the Secure Enclave key, so every test
// runs on any Mac, CI runners included.

final class SoftwareChallengeSigner: AttestationSigner, @unchecked Sendable {
    private let key = P256.Signing.PrivateKey()

    func sign(_ data: Data) throws -> Data {
        try key.signature(for: data).derRepresentation
    }

    var publicKeyBase64: String { key.publicKey.rawRepresentation.base64EncodedString() }

    func verifies(_ signatureBase64: String, over text: String) -> Bool {
        guard let der = Data(base64Encoded: signatureBase64),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: der) else { return false }
        return key.publicKey.isValidSignature(signature, for: Data(text.utf8))
    }
}

private func randomBytes(_ count: Int) -> Data {
    Data((0..<count).map { _ in UInt8.random(in: .min ... .max) })
}

private func base64URLUnpadded(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private func pushNonce(_ bytes: Data = randomBytes(32)) -> String {
    bytes.base64EncodedString()
}

private func resumeNonce(token: String = "apns-token-\(UUID().uuidString)") -> String {
    pushNonce() + "." + base64URLUnpadded(Data(SHA256.hash(data: Data(token.utf8))))
}

private func seal(_ text: Data, to provider: NodeKeyPair) throws -> EncryptedPayload {
    try NodeKeyPair.generate().encryptPayload(recipientPublicKey: provider.publicKeyBytes, plaintext: text)
}

private func shape(_ text: String) -> Bool {
    SealedChallengeShape.isCodeIdentityNonce(Data(text.utf8))
}

private let longText = Data("""
    {"name":"inventory-sync","version":3,"items":[{"sku":"A-1001","count":12,"bin":"north-04"},\
    {"sku":"B-2002","count":7,"bin":"south-11"},{"sku":"C-3003","count":30,"bin":"east-02"}],\
    "note":"Recount the east aisle before the weekly report is sent out on Friday morning.","final":true}
    """.utf8)

private let mediumText = Data("""
    {"id":"evt-6f1c2a9e4b7d","kind":"progress","created":1764547200,"source":"inventory-sync",\
    "steps":[{"index":0,"label":"north aisle counted","done":true},{"index":1,"done":false}],\
    "owner":"store-ops","retry":false,"eta_seconds":42}
    """.utf8)

@Suite("Sealed challenge shape")
struct SealedChallengeShapeTests {
    @Test func acceptsEachCoordinatorNonceShape() throws {
        let provider = NodeKeyPair.generate()
        let signer = SoftwareChallengeSigner()
        let nonces = [
            (pushNonce(), CodeChallengeChannel.apnsPush, CodeChallengeChannel.webSocketResume),
            (resumeNonce(), .webSocketResume, .apnsPush),
            (pushNonce(Data(repeating: 0, count: 32)), .apnsPush, .webSocketResume),
            (pushNonce(Data(repeating: 0xFF, count: 32)), .apnsPush, .webSocketResume),
            (resumeNonce(token: ""), .webSocketResume, .apnsPush),
        ]
        for (nonce, allowed, refused) in nonces {
            let challenge = try seal(Data(nonce.utf8), to: provider)
            let answer = try ProviderLoop.answerCodeChallenge(
                challenge: challenge, keyPair: provider, signer: signer, channel: allowed)
            #expect(answer.nonce == nonce)
            #expect(signer.verifies(answer.signature, over: nonce))
            #expect(throws: NSError.self) {
                try ProviderLoop.answerCodeChallenge(
                    challenge: challenge, keyPair: provider, signer: signer, channel: refused)
            }
        }
    }

    @Test func acceptsRandomNoncesOfBothShapes() {
        for _ in 0..<1_000 {
            let push = pushNonce()
            let resume = resumeNonce()
            #expect(push.utf8.count == 44 && resume.utf8.count == 88)
            #expect(shape(push))
            #expect(shape(resume))
            #expect(SealedChallengeShape.isBase64Of32(Data(push.utf8)))
        }
    }

    @Test func rejectsLongNonChallengeText() throws {
        let provider = NodeKeyPair.generate()
        let challenge = try seal(longText, to: provider)
        #expect(throws: (any Error).self) {
            _ = try ProviderLoop.answerCodeChallenge(
                challenge: challenge, keyPair: provider, signer: SoftwareChallengeSigner())
        }
        #expect(!SealedChallengeShape.isBase64Of32(longText))
    }

    @Test func rejectsMediumNonChallengeText() throws {
        let provider = NodeKeyPair.generate()
        #expect((200...260).contains(mediumText.count))
        let challenge = try seal(mediumText, to: provider)
        #expect(throws: (any Error).self) {
            _ = try ProviderLoop.answerCodeChallenge(
                challenge: challenge, keyPair: provider, signer: SoftwareChallengeSigner())
        }
        #expect(!SealedChallengeShape.isBase64Of32(mediumText))
    }

    @Test func rejectsNonChallengeTextOfNonceLength() throws {
        let provider = NodeKeyPair.generate()
        let texts = [
            String(repeating: "a", count: 43) + " ", // 44 bytes
            "Tell me about the weather in Lisbon, please?", // 44 bytes, with spaces
            String(repeating: "x", count: 44) + "." + String(repeating: "y", count: 43), // 88, no pad
            String(decoding: mediumText.prefix(88), as: UTF8.self),
        ]
        for text in texts {
            #expect(!shape(text), "\(String(text.utf8.count)) bytes")
            let challenge = try seal(Data(text.utf8), to: provider)
            #expect(throws: (any Error).self) {
                _ = try ProviderLoop.answerCodeChallenge(
                    challenge: challenge, keyPair: provider, signer: SoftwareChallengeSigner())
            }
        }
    }

    @Test func rejectsNearMissShapes() {
        let push: String = pushNonce()
        let resume: String = resumeNonce()
        let alphabet: [Character] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        let digits: [Character] = Array(push.dropLast())
        // The last digit of a canonical 32-byte encoding has its two low bits clear.
        let lastDigitValue: Int = alphabet.firstIndex(of: digits[42])!
        let nonCanonical: String = String(digits.prefix(42)) + String(alphabet[lastDigitValue | 1]) + "="
        let suffix: String = String(resume.split(separator: ".")[1])
        let head: String = String(push.prefix(10))
        let tail: String = String(push.dropFirst(11))
        let suffixHead: String = String(suffix.prefix(10))
        let suffixTail: String = String(suffix.dropFirst(11))
        var misses: [String] = ["", String(push.dropLast()), push + "\n", " " + push, push + "="]
        misses.append(String(push.dropLast()) + "A")
        misses.append(String(push.dropLast(2)) + "==")
        misses.append(nonCanonical)
        misses.append(head + "-" + tail)
        misses.append(head + "_" + tail)
        misses.append(push + "." + suffix + "=")
        misses.append(push + ":" + suffix)
        misses.append(push + push)
        misses.append(push + "." + suffixHead + "+" + suffixTail)
        misses.append(push + "." + suffixHead + "/" + suffixTail)
        misses.append(push + "." + pushNonce())
        misses.append(push + "." + suffix + ".")
        misses.append(push + ".." + String(suffix.dropFirst()))
        misses.append(String(decoding: randomBytes(32), as: UTF8.self))
        #expect(lastDigitValue & 0b11 == 0)
        for miss in misses {
            let length = miss.utf8.count
            #expect(!shape(miss), "\(String(length)) bytes")
        }
        #expect(!SealedChallengeShape.isBase64Of32(Data(resume.utf8)))
        #expect(!SealedChallengeShape.isBase64Of32(Data(nonCanonical.utf8)))
    }

    @Test func the32ByteRuleMatchesFoundationsCanonicalEncoding() {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        for _ in 0..<4_000 {
            let text = String(decoding: (0..<43).map { _ in alphabet.randomElement()! }, as: UTF8.self) + "="
            let canonical = Data(base64Encoded: text).map { $0.count == 32 && $0.base64EncodedString() == text } ?? false
            #expect(SealedChallengeShape.isBase64Of32(Data(text.utf8)) == canonical, "\(text)")
            #expect(shape(text) == canonical)
        }
    }
}
