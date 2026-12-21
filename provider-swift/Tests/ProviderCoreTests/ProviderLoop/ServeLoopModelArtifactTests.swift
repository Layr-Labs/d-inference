import Foundation
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

#if DEBUG
/// The model artifact protocol over the serve loop: the registration offers
/// it, and a challenge that asks for it gets, under the status signature, the
/// digests of the files each loaded model's tokenizer was built from.
@Suite("Serve loop model artifacts", .serialized)
struct ServeLoopModelArtifactTests {
    static let artifacts = [
        "config.json": String(repeating: "1", count: 64),
        "tokenizer.json": String(repeating: "2", count: 64),
        "chat_template.jinja": String(repeating: "3", count: 64),
    ]

    @Test("a challenge that asks for model artifacts gets them signed; one that does not, gets none")
    func modelArtifactsAreSignedOnlyWhenAsked() async throws {
        let fixture = try await ServeLoopFixture.make(artifactHashes: Self.artifacts)
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        let frame = try #require(await fixture.mock.snapshot().registerFrames.first)
        let registration = try #require(try JSONSerialization.jsonObject(with: frame) as? [String: Any])
        #expect(registration["model_artifact_protocol"] as? Int == ModelArtifactProtocol.v1)

        let signerKey = try #require(Data(base64Encoded: fixture.signer.publicKeyBase64))
        func verifies(_ signature: String, over bytes: Data) -> Bool {
            guard let der = Data(base64Encoded: signature) else { return false }
            return SecureEnclaveIdentity.verify(signature: der, for: bytes, publicKey: signerKey)
        }
        for (fill, asks) in [(UInt8(7), true), (UInt8(8), false)] {
            let nonce = MockCoordinator.challengeNonce(fill)
            let timestamp = MockCoordinator.challengeTimestamp()
            try await fixture.mock.pushAttestationChallenge(
                nonce: nonce, timestamp: timestamp, signingProtocol: 1,
                modelArtifactProtocol: asks ? ModelArtifactProtocol.v1 : nil)
            let answered = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
                $0.attestationResponses.contains { $0.nonce == nonce }
            }
            let response = try #require(answered?.attestationResponses.first { $0.nonce == nonce })
            #expect(response.modelArtifactHashes == (asks ? [ServeLoopFixture.modelId: Self.artifacts] : [:]))
            let status = try StatusCanonical.build(StatusCanonicalInput(
                nonce: nonce, timestamp: timestamp, rdmaDisabled: response.rdmaDisabled,
                sipEnabled: response.sipEnabled, secureBootEnabled: response.secureBootEnabled,
                binaryHash: response.binaryHash, activeModelHash: response.activeModelHash,
                templateHashes: response.templateHashes, modelHashes: response.modelHashes,
                modelArtifactHashes: response.modelArtifactHashes))
            #expect(String(decoding: status, as: UTF8.self).contains("model_artifact_hashes") == asks)
            let statusSignature = try #require(response.statusSignature)
            #expect(verifies(statusSignature, over: Data("darkbloom-attestation-status-v1\0".utf8) + status))
        }
        #expect(await fixture.stop(task))
    }

    @Test("a slot reports the digests of the artifacts its tokenizer was built from")
    func slotsReportTheirTokenizersArtifacts() async throws {
        let config = Data(#"{"model_type":"llama"}"#.utf8)
        let template = Data("{{ messages }}".utf8)
        let captured = try VerifiedModelArtifacts(files: ["config.json": config, "chat_template.jinja": template])
        #expect(captured.fileDigests.count == 2)
        let handle = TokenizerHandle.serving(
            StubBridgeTokenizer(), modelType: "llama",
            modelDirectory: FileManager.default.temporaryDirectory, verifiedArtifacts: captured)
        #expect(handle.artifactHashes == captured.fileDigests)
        #expect(TokenizerHandle(StubBridgeTokenizer()).artifactHashes.isEmpty)

        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
        await loop.modelLoadingInstallSlot("test/with-artifacts", bridge: makeInertStubBridge(modelId: "test/with-artifacts").bridge,
                                           tokenizer: handle)
        await loop.modelLoadingInstallSlot("test/without-artifacts", bridge: makeInertStubBridge(modelId: "test/without-artifacts").bridge)
        await loop.modelLoadingInstallSlot("test/unloading", bridge: makeInertStubBridge(modelId: "test/unloading").bridge,
                                           tokenizer: handle)
        await loop.modelLoadingMarkUnloading("test/unloading")
        #expect(await loop.loadedModelArtifactHashesSnapshot() == ["test/with-artifacts": captured.fileDigests])
        await loop.modelLoadingFinishUnloading("test/unloading")
    }
}
#endif
