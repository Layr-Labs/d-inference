/// ProviderLoop -- attestation + code-identity (APNs) challenge responses.
///
/// Answers coordinator attestation challenges (live model-hash binding) and
/// the APNs-delivered code-identity challenge.

import CryptoKit
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXLMServer
import MLXVLM

enum CodeChallengeChannel: Sendable {
    case apnsPush, webSocketResume
}

extension ProviderLoop {
    // MARK: - Attestation Challenge

    /// Synchronous on this actor, so the connection reader answers a challenge
    /// as it reads it (`ProviderLoop+Serve.swift`): the coordinator allows 30 s,
    /// and work queued ahead of it may wait on a pair's rank reservation that
    /// long. A challenge that is not the coordinator's shape, or not current,
    /// is refused unsigned (`AttestationBuilder.signChallenge`) and gets no reply,
    /// and so is one that asks for a signing protocol this provider does not know.
    internal func handleAttestationChallenge(
        nonce: String,
        timestamp: String,
        signingProtocol requested: Int?,
        modelArtifactProtocol: Int? = nil,
        send: SendHandle
    ) {
        logger.info(.attestationChallengeReceived)

        guard let builder = attestationBuilder else {
            logger.warning(.attestationIdentityUnavailable)
            return
        }
        guard let signingProtocol = AttestationSigningProtocol(requested: requested) else {
            logger.error(.attestationSigningProtocolRefused)
            return
        }

        do {
            let activeModelHash: String?
            if let modelId = state.currentModel {
                activeModelHash = liveModelHashes[modelId]
            } else {
                activeModelHash = nil
            }

            // Report hashes ONLY for models we are CURRENTLY SERVING (a live
            // slot this session), never for every advertised model. Registration
            // still advertises all models' startup hashes (the coordinator's
            // catalog routing filter needs them, and a stale IDLE model there
            // degrades to a gentle silent deroute). But the challenge response
            // feeds the coordinator's model-swap *hard-untrust* check: reporting
            // a hash for an idle, unloaded model would hard-untrust this provider
            // the moment that model's catalog hash changes (e.g. a re-publish)
            // before we re-download it — even though we never served stale
            // weights. A model that has been idle-unloaded drops out
            // automatically here because it no longer has a slot.
            let loadedModelHashes = loadedModelHashesSnapshot()
            // Only a coordinator that asks verifies them: signing them for
            // one that does not would change the status it rebuilds.
            let modelArtifactHashes = modelArtifactProtocol == ModelArtifactProtocol.v1
                ? loadedModelArtifactHashesSnapshot() : [:]

            let response = try builder.buildChallengeResponse(
                nonce: nonce,
                timestamp: timestamp,
                signingProtocol: signingProtocol,
                providerPublicKey: keyPair.publicKeyBase64,
                binaryHash: binaryHash,
                activeModelHash: activeModelHash,
                runtimeHashes: augmentRuntimeHashesWithMetallib(loopConfig.runtimeHashes),
                modelHashes: loadedModelHashes,
                modelArtifactHashes: modelArtifactHashes
            )

            send.send(.attestationResponse(AttestationResponsePayload(
                nonce: response.nonce,
                signature: response.signature,
                statusSignature: response.statusSignature,
                publicKey: response.publicKey,
                rdmaDisabled: response.rdmaDisabled,
                sipEnabled: response.sipEnabled,
                secureBootEnabled: response.secureBootEnabled,
                binaryHash: response.binaryHash,
                activeModelHash: response.activeModelHash,
                templateHashes: response.templateHashes,
                modelHashes: response.modelHashes,
                modelArtifactHashes: response.modelArtifactHashes
            )))

            logger.info(.attestationResponseSent)
        } catch {
            logger.error(.attestationSigningFailed)
            logger.error("Failed to sign attestation challenge: \(error)")
        }
    }

    /// The artifact digests of each model `loadedModelHashesSnapshot` reports:
    /// the files its slot's tokenizer was built from
    /// (`TokenizerHandle.artifactHashes`), for the slots that have them.
    internal func loadedModelArtifactHashesSnapshot() -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        for (modelId, slot) in modelSlots where !modelsUnloading.contains(modelId) {
            let hashes = slot.tokenizer.artifactHashes
            if !hashes.isEmpty { result[modelId] = hashes }
        }
        return result
    }

    // MARK: - Code-identity (APNs) challenge

    /// Decrypts an E_K(nonce) code-identity challenge and produces the WebSocket
    /// reply: the recovered nonce (proof of K-possession) + Sign_SE(nonce). Pure
    /// and testable. K (NodeKeyPair, X25519) is decrypt-only — the signature is
    /// the separate Secure-Enclave P-256 key. The coordinator verifies both
    /// (nonce equality + the SE signature against the registration-bound SE key).
    /// Each channel accepts only its own coordinator nonce shape.
    static func answerCodeChallenge(
        challenge: EncryptedPayload,
        keyPair: NodeKeyPair,
        signer: any AttestationSigner,
        channel: CodeChallengeChannel = .apnsPush
    ) throws -> (nonce: String, signature: String) {
        let nonceData = try keyPair.decryptPayload(challenge)
        let valid = switch channel {
        case .apnsPush: SealedChallengeShape.isCodeIdentityPushNonce(nonceData)
        case .webSocketResume: SealedChallengeShape.isCodeIdentityResumeNonce(nonceData)
        }
        guard valid else {
            throw NSError(domain: "ProviderCore.codeAttest", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "code-identity challenge is not a coordinator nonce"])
        }
        let signature = try signer.sign(nonceData)
        return (String(decoding: nonceData, as: UTF8.self), signature.base64EncodedString())
    }

    /// Extracts the code_challenge EncryptedPayload from an APNs push userInfo.
    static func extractCodeChallenge(_ userInfo: [String: Any]) -> EncryptedPayload? {
        guard let cc = userInfo["code_challenge"],
              let data = try? JSONSerialization.data(withJSONObject: cc)
        else {
            return nil
        }
        return try? JSONDecoder().decode(EncryptedPayload.self, from: data)
    }

    /// Handles an inbound APNs code-identity challenge (delivered by the app
    /// delegate): decrypt E_K(nonce) with K, sign the nonce with the SE key, and
    /// reply over the WebSocket. Only the genuine hardened process can do both,
    /// which is what binds the Apple-gated push proof onto this connection.
    /// Returns whether a reply was queued. onWritten runs only after a
    /// successful transport write.
    @discardableResult
    func handleCodeChallenge(_ challenge: EncryptedPayload, send: SendHandle,
                             onWritten: (@Sendable () -> Void)? = nil) -> Bool {
        respondToCodeChallenge(challenge, send: send, channel: .apnsPush, onWritten: onWritten)
    }

    @discardableResult
    func handleCodeResumeChallenge(_ challenge: EncryptedPayload, send: SendHandle) -> Bool {
        guard codeAttestationResumePending else {
            logger.warning("Refused unsolicited code-identity resume challenge")
            return false
        }
        codeAttestationResumePending = false
        return respondToCodeChallenge(challenge, send: send, channel: .webSocketResume)
    }

    private func respondToCodeChallenge(
        _ challenge: EncryptedPayload, send: SendHandle, channel: CodeChallengeChannel,
        onWritten: (@Sendable () -> Void)? = nil
    ) -> Bool {
        guard let signer = self.signer else {
            logger.warning(.codeAttestationSignerUnavailable)
            return false
        }
        do {
            let answer = try Self.answerCodeChallenge(
                challenge: challenge, keyPair: keyPair, signer: signer, channel: channel)
            send.send(.codeAttestationResponse(nonce: answer.nonce, signature: answer.signature, onWritten: onWritten))
            logger.info(.codeAttestationResponseSent)
            return true
        } catch {
            logger.error(.codeAttestationSigningFailed)
            logger.error("failed to answer code-identity challenge: \(error)")
            return false
        }
    }

}
