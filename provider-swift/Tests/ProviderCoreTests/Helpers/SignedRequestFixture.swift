import CryptoKit
import Foundation

@testable import ProviderCore

/// One ordinary `inference_request` as a signing coordinator writes it: a body
/// sealed to the provider's X25519 key and the coordinator's JWS over the
/// frame (`signed_request`). It signs with `BlindRequestFixture.signingKey`
/// (RFC 8032 section 7.1 TEST 1, which no build pins) unless `signingKey`
/// names another.
struct SignedRequestFixture {
    var requestID = "signed-\(UUID().uuidString)"
    var reservationID: String? = UUID().uuidString
    /// The signed `model`.
    var model = ServeLoopFixture.modelId
    /// The model the sealed body asks for.
    var bodyModel = ServeLoopFixture.modelId
    var issuedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
    /// The signed `cache_scope`; nil leaves it out of the payload.
    var cacheScope: String?
    /// Extra members of the signed payload.
    var payloadFields: [String: Any] = [:]
    var signingKey = BlindRequestFixture.signingKey
    let sender = NodeKeyPair.generate()

    /// The sealed body: a chat request for `bodyModel`, sealed to `recipient`.
    func ciphertext(to recipient: Data) throws -> Data {
        let body = #"{"model":"\#(bodyModel)","messages":[{"role":"user","content":"fixture"}],"max_tokens":1,"stream":true,"reasoning_parser":"none"}"#
        return try sender.encrypt(recipientPublicKey: recipient, plaintext: Data(body.utf8))
    }

    /// The JWS over a frame carrying `ciphertext` to `recipient`.
    func signedRequest(recipient: Data, ciphertext: Data) throws -> String {
        let digest = CoordinatorRequestJWS.sealedBodySHA256(senderPublicKey: sender.publicKeyBytes, ciphertext: ciphertext)
        var payload: [String: Any] = [
            "issued_at_ms": issuedAtMs, "request_id": requestID, "model": model,
            "recipient_public_key": recipient.base64EncodedString(),
            "sealed_body_sha256": digest.base64EncodedString(),
        ]
        if let reservationID { payload["service_reservation_id"] = reservationID }
        if let cacheScope { payload["cache_scope"] = cacheScope }
        payload.merge(payloadFields) { _, new in new }
        let kid = CoordinatorRequestJWS.keyID(of: signingKey.publicKey)
        let signingInput = CoordinatorRequestJWS.base64URL(Data(CoordinatorRequestJWS.protectedHeader(kid: kid).utf8))
            + "." + CoordinatorRequestJWS.base64URL(try JSONSerialization.data(withJSONObject: payload))
        let signature = try signingKey.signature(for: Data(signingInput.utf8))
        return signingInput + "." + CoordinatorRequestJWS.base64URL(signature)
    }

    /// The whole frame for a provider whose X25519 key is `recipient`, with
    /// `clearCacheScope` as the frame's unsigned `cache_scope`. `signed` false
    /// leaves `signed_request` out; `signedFor` signs for another provider.
    func frame(recipient: Data, signed: Bool = true, signedFor: Data? = nil,
               clearCacheScope: String? = nil) throws -> CoordinatorMessage.InferenceRequest {
        let ciphertext = try ciphertext(to: recipient)
        return CoordinatorMessage.InferenceRequest(
            requestId: requestID,
            encryptedBody: EncryptedPayload(
                ephemeralPublicKey: sender.publicKeyBytes.base64EncodedString(),
                ciphertext: ciphertext.base64EncodedString()),
            cacheScope: clearCacheScope,
            serviceReservationID: reservationID,
            signedRequest: signed ? try signedRequest(recipient: signedFor ?? recipient, ciphertext: ciphertext) : nil)
    }
}
