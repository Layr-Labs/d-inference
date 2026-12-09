import CryptoKit
import Foundation
import Testing
@testable import ProviderCore

// The provider signs an attestation challenge only when it has the shape the
// coordinator generates, stamped close to this Mac's clock. The challenges here
// are built as the coordinator builds them: the nonce is base64.StdEncoding of
// 32 random bytes and the timestamp time.Now().UTC().Format(time.RFC3339).
// A software P-256 signer stands in for the Secure Enclave key.

private final class RecordingSigner: AttestationSigner, @unchecked Sendable {
    private let key = P256.Signing.PrivateKey()
    private let lock = NSLock()
    private var recorded: [Data] = []

    var signed: [Data] { lock.withLock { recorded } }
    var publicKeyBase64: String { key.publicKey.rawRepresentation.base64EncodedString() }

    func sign(_ data: Data) throws -> Data {
        lock.withLock { recorded.append(data) }
        return try key.signature(for: data).derRepresentation
    }

    func verifies(_ signatureBase64: String, over text: String) -> Bool {
        verifies(signatureBase64, over: Data(text.utf8))
    }

    func verifies(_ signatureBase64: String, over bytes: Data) -> Bool {
        guard let der = Data(base64Encoded: signatureBase64),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: der) else { return false }
        return key.publicKey.isValidSignature(signature, for: bytes)
    }
}

private let now = Date(timeIntervalSince1970: 1_796_000_000)

private func coordinatorNonce() -> String {
    Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
}

private func coordinatorTimestamp(_ offset: TimeInterval = 0) -> String {
    now.addingTimeInterval(offset).formatted(.iso8601)
}

private func accepted(_ nonce: String, _ timestamp: String) -> Bool {
    SealedChallengeShape.isAttestationChallenge(nonce: nonce, timestamp: timestamp, now: now)
}

@Suite("Attestation challenge shape")
struct AttestationChallengeShapeTests {
    @Test func acceptsCoordinatorChallengesWithinTheWindow() {
        #expect(coordinatorTimestamp() == "2026-11-30T00:53:20Z")
        let window = SealedChallengeShape.attestationChallengeWindow
        let offsets: [TimeInterval] = [0, 1, -1, 30, -30, window - 1, -(window - 1), window, -window]
        for offset in offsets {
            #expect(accepted(coordinatorNonce(), coordinatorTimestamp(offset)), "offset \(offset)")
        }
        for fill: UInt8 in [0, 0xFF] {
            #expect(accepted(Data(repeating: fill, count: 32).base64EncodedString(), coordinatorTimestamp()))
        }
    }

    @Test func refusesTimestampsOutsideTheWindow() {
        let window = SealedChallengeShape.attestationChallengeWindow
        let offsets: [TimeInterval] = [window + 1, -(window + 1), 3_600, -3_600, 86_400 * 365, -86_400 * 365]
        for offset in offsets {
            #expect(!accepted(coordinatorNonce(), coordinatorTimestamp(offset)), "offset \(offset)")
        }
    }

    @Test func refusesOtherTimestampForms() {
        let stamp = coordinatorTimestamp()
        let forms = [
            "", "fixture", "1796000000", stamp + " ", " " + stamp, stamp + "\n",
            "2026-11-30T00:53:20+00:00", "2026-11-30T00:53:20.000Z", "2026-11-30T00:53:20z",
            "2026-11-30 00:53:20Z", "2026-11-30T00:53:20", "2026-11-30T01:53:20+01:00",
            "2026-11-30t00:53:20Z", "2026-13-30T00:53:20Z", "2026-11-30T25:53:20Z", "2026-11-31T00:53:20Z",
        ]
        for form in forms {
            #expect(!accepted(coordinatorNonce(), form), "\(form)")
        }
    }

    @Test func refusesNoncesOfAnyOtherShape() {
        let nonce = coordinatorNonce()
        let urlSafe = nonce.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let others = [
            "", "nonce", "c2VydmUtbG9vcA==", String(nonce.dropLast()), nonce + "=", nonce + "\n", " " + nonce,
            Data(repeating: 1, count: 31).base64EncodedString(), Data(repeating: 1, count: 33).base64EncodedString(),
            String(repeating: "A", count: 44), nonce + "." + String(repeating: "A", count: 43), nonce + nonce,
            String(decoding: Data((0..<44).map { _ in UInt8(ascii: "a") + UInt8.random(in: 0..<26) }), as: UTF8.self),
        ] + (urlSafe == nonce ? [] : [urlSafe])
        for other in others {
            #expect(!accepted(other, coordinatorTimestamp()), "\(other)")
        }
    }

    @Test func signsOnlyAcceptedChallenges() throws {
        let signer = RecordingSigner()
        let builder = AttestationBuilder(identity: signer)
        let nonce = coordinatorNonce(), timestamp = coordinatorTimestamp(-10)
        let signature = try builder.signChallenge(
            nonce: nonce, timestamp: timestamp, signingProtocol: .unlabelled, now: now)
        #expect(signer.verifies(signature, over: nonce + timestamp))
        #expect(signer.signed == [Data((nonce + timestamp).utf8)])

        let refused = [
            ("not a nonce", coordinatorTimestamp()),
            (coordinatorNonce(), "fixture"),
            (coordinatorNonce(), coordinatorTimestamp(SealedChallengeShape.attestationChallengeWindow + 1)),
        ]
        for (nonce, timestamp) in refused {
            for signingProtocol in [AttestationSigningProtocol.unlabelled, .purposeLabelled] {
                #expect(throws: AttestationChallengeRefused()) {
                    _ = try builder.signChallenge(
                        nonce: nonce, timestamp: timestamp, signingProtocol: signingProtocol, now: now)
                }
                // The full response signs nothing either, its status included.
                #expect(throws: AttestationChallengeRefused()) {
                    _ = try builder.buildChallengeResponse(
                        nonce: nonce, timestamp: timestamp, signingProtocol: signingProtocol,
                        providerPublicKey: signer.publicKeyBase64, now: now)
                }
            }
        }
        #expect(signer.signed.count == 1)
    }
}

@Suite("Attestation signing protocol")
struct AttestationSigningProtocolTests {
    @Test func challengeRequestsMapToKnownProtocolsOnly() {
        #expect(AttestationSigningProtocol(requested: nil) == .unlabelled)
        #expect(AttestationSigningProtocol(requested: 0) == .unlabelled)
        #expect(AttestationSigningProtocol(requested: 1) == .purposeLabelled)
        for unknown in [-1, 2, 3, Int.max] {
            #expect(AttestationSigningProtocol(requested: unknown) == nil, "\(unknown)")
        }
        #expect(AttestationSigningProtocol.advertised == .purposeLabelled)
    }

    // The coordinator verifies these exact bytes (attestation.SigningProtocol in
    // darkbloom-platform); keep both sides on the same fixed vectors.
    @Test func labelledBytesAreTheFixedVectors() {
        let labelled = AttestationSigningProtocol.purposeLabelled
        #expect(labelled.challengeBytes(nonce: "n", timestamp: "t")
            == Data("darkbloom-attestation-challenge-v1\u{0}nt".utf8))
        #expect(labelled.statusBytes(Data(#"{"nonce":"n","timestamp":"t"}"#.utf8))
            == Data("darkbloom-attestation-status-v1\u{0}{\"nonce\":\"n\",\"timestamp\":\"t\"}".utf8))
        #expect(AttestationSigningProtocol.unlabelled.challengeBytes(nonce: "n", timestamp: "t") == Data("nt".utf8))
        #expect(AttestationSigningProtocol.unlabelled.statusBytes(Data("{}".utf8)) == Data("{}".utf8))
    }

    @Test func aReplyStillGoesOutWhenTheSecurityToolsHang() throws {
        let signer = RecordingSigner()
        let builder = AttestationBuilder(identity: signer)
        let hung = SecurityCommandRunner { _, _ in
            try SecurityCommandRunner.bounded(timeout: 1).run("/bin/sleep", ["600"])
        }
        let nonce = coordinatorNonce(), timestamp = coordinatorTimestamp()
        let started = Date()
        let response = try builder.buildChallengeResponse(
            nonce: nonce, timestamp: timestamp, signingProtocol: .purposeLabelled,
            providerPublicKey: signer.publicKeyBase64, now: now, securityCommands: hung)
        #expect(Date().timeIntervalSince(started) < 30)
        #expect(response.nonce == nonce)
        #expect(response.rdmaDisabled == false)
        #expect(response.secureBootEnabled == false)
        #expect(signer.verifies(response.signature,
                                over: AttestationSigningProtocol.purposeLabelled.challengeBytes(nonce: nonce, timestamp: timestamp)))
        #expect(signer.signed.count == 2)
    }

    @Test func labelledChallengeAndStatusSignaturesStayInTheirDomain() throws {
        let signer = RecordingSigner()
        let builder = AttestationBuilder(identity: signer)
        let nonce = coordinatorNonce(), timestamp = coordinatorTimestamp()
        let response = try builder.buildChallengeResponse(
            nonce: nonce, timestamp: timestamp, signingProtocol: .purposeLabelled,
            providerPublicKey: signer.publicKeyBase64, now: now)

        let challenge = Data((nonce + timestamp).utf8)
        #expect(signer.verifies(response.signature, over: Data(AttestationSigningProtocol.challengeLabel.utf8) + challenge))
        #expect(!signer.verifies(response.signature, over: challenge))

        let status = try #require(signer.signed.last)
        #expect(status.starts(with: Data(AttestationSigningProtocol.statusLabel.utf8)))
        let statusSignature = try #require(response.statusSignature)
        #expect(signer.verifies(statusSignature, over: status))
        #expect(!signer.verifies(statusSignature, over: Data(status.dropFirst(AttestationSigningProtocol.statusLabel.utf8.count))))
        #expect(!signer.verifies(response.signature, over: status))
        #expect(signer.signed.count == 2)
    }
}
