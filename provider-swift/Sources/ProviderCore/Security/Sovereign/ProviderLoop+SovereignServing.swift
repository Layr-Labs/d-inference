import Foundation
import MLXLLM
import MLXLMCommon
#if canImport(Metal)
import Metal
#endif

extension ProviderLoop {
    func confidentialSiliconPosture() -> SiliconGenerationAssessment {
        AppleSiliconFloorEvaluator.detectLive()
    }

    func validateSovereignModelLoadAdmission(
        modelId: String, directory: URL, usesFileBackedMMap: Bool = false, usesLazyPread: Bool = false
    ) throws {
        let environment = ProcessInfo.processInfo.environment
        guard loopConfig.enforceSovereignWeightAdmission,
              !SovereignWeightAdmissionPolicy.isDisabledByOperator(in: environment) else { return }

        do {
            let config = try weightFileContents(of: directory.appendingPathComponent("config.json"))
            let modelType = try JSONDecoder().decode(BaseConfiguration.self, from: config).modelType
            let useQwenPLEMMap = Qwen4ExpPLEResidency.qwen4ExpModelTypes.contains(
                modelType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                && Qwen4ExpPLEResidency.useMmap(forModelType: modelType)
            try SovereignWeightAdmissionPolicy.validateLoadingPolicy(
                usesFileBackedMMap: usesFileBackedMMap || useQwenPLEMMap,
                usesLazyPread: usesLazyPread, enforced: true, environment: environment)
        } catch {
            throw InferenceError.modelLoadFailed("Sovereign weight admission refused '\(modelId)' (\(error))")
        }
    }

    func vaultPinnedModelWeights(in directory: URL, pins: [String: SovereignWeightPin]) throws
        -> [SovereignWeightVault] {
        try SovereignWeightAdmissionPolicy.vaultPinnedSafetensors(in: directory, pins: pins)
    }

    #if canImport(Metal)
    func vaultPinnedModelWeights(in directory: URL, pins: [String: SovereignWeightPin], device: any MTLDevice) throws
        -> [SovereignMetalWeightBuffer] {
        try vaultPinnedModelWeights(in: directory, pins: pins).map {
            try SovereignMetalWeightBuffer(vault: $0, device: device)
        }
    }

    func drainSovereignGPUKVScrubsForHandoff(buffers: [any MTLBuffer] = []) async -> Bool {
        do {
            if let scrubber = SovereignGPUKVScrubber.shared {
                try await scrubber.scrubForSandboxHandoff(buffers: buffers)
            } else {
                guard buffers.allSatisfy({ $0.storageMode == .shared }) else {
                    throw SovereignGPUHygieneError.metalUnavailable
                }
                for buffer in buffers { SovereignGPUKVScrubber.scrubSharedBufferCPU(buffer) }
            }
            return true
        } catch {
            logger.error("Sovereign GPU KV scrub failed during sandbox handoff (\(error))")
            return false
        }
    }
    #else
    func drainSovereignGPUKVScrubsForHandoff() async -> Bool { true }
    #endif

    func signTOPLOCCommitment(
        requestMode: TOPLOCRequestMode, requestID: String, modelID: String, modelWeightHash: String,
        chunks: [TOPLOCChunkCommitment], issuedAtMs: Int64
    ) throws -> SignedTOPLOCCommitment {
        try requestMode.requireCommitmentPermission()
        guard let signer else { throw TOPLOCError.signingFailed("Attestation signer unavailable") }
        return try SignedTOPLOCCommitment.sign(
            requestMode: requestMode, requestID: requestID, modelID: modelID, modelWeightHash: modelWeightHash,
            chipGeneration: confidentialSiliconPosture().generation.wireName, chunks: chunks,
            issuedAtMs: issuedAtMs, signer: signer)
    }
}
