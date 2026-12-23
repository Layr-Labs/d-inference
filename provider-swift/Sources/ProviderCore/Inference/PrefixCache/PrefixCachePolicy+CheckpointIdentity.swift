import CryptoKit
import Foundation
import MLXLMCommon

extension PrefixCachePolicy {
    /// Computed once per process, not per model or request. The bound metallib
    /// digest is read separately after MLX startup has pinned its immutable file.
    static let checkpointBinaryHash = selfBinaryHash()

    static func completeCheckpointIdentity(
        modelAggregateHash: String?, promptContractID: String?,
        binaryHash: String?, loadedMetallibHash: String?, osVersion: String,
        mtpConfig: CBv2MTPConfig, assistantCodecID: String?,
        environment: [String: String], processEnvironment: [String: String],
        storage: CompleteCheckpointStorageIdentity? = nil,
        additionalNumerics: [String: String] = [:],
        nativeModelType: String? = nil
    ) -> CBv2CompleteCheckpointIdentity? {
        guard let modelHash = checkpointIdentityHash(modelAggregateHash),
            let promptHash = checkpointIdentityHash(promptContractID),
            let binaryHash = checkpointIdentityHash(binaryHash),
            let loadedMetallibHash = checkpointIdentityHash(loadedMetallibHash),
            !osVersion.isEmpty
        else { return nil }
        let buildID = checkpointFingerprint([
            "binary": binaryHash, "metallib": loadedMetallibHash,
            "format": "complete-checkpoint-v1",
        ])
        var numerics = [
            "os": osVersion,
            "mtp.enabled": String(mtpConfig.enabled),
            "mtp.codec": assistantCodecID ?? "none",
            "mtp.verification": mtpConfig.verificationMode.rawValue,
            "mtp.maxDraftTokens": String(mtpConfig.maxDraftTokens),
            "mtp.fixedDraftTokens": mtpConfig.fixedDraftTokens.map(String.init) ?? "adaptive",
            "mtp.maxSpeculativeBatch": String(mtpConfig.maxSpeculativeBatch),
            "mtp.maxAutomaticRectangularTokens": String(mtpConfig.maxAutomaticRectangularTokens),
        ]
        if let storage { numerics.merge(storage.fingerprintFields) { _, actual in actual } }
        for (key, value) in additionalNumerics { numerics["native." + key] = value }
        bindCheckpointSettings(to: &numerics, environment: environment,
            processEnvironment: processEnvironment, nativeModelType: nativeModelType)
        // Terminal generated-token checkpoints stage decode-path state whose
        // decode-vs-prefill parity is unqualified. Bind the switch to identity
        // so a switch-off process never restores a terminal file written while
        // it was on; an off or unset switch adds nothing, leaving parent
        // identities byte-identical.
        if SSDPrefixCachePolicy.terminalGeneratedCheckpoint(environment: processEnvironment)
            || SSDPrefixCachePolicy.terminalGeneratedCheckpoint(environment: environment)
        {
            numerics["checkpoint.terminalGeneratedCheckpoint"] = "on"
        }
        return CBv2CompleteCheckpointIdentity(
            modelAggregateHash: modelHash, promptContractID: promptHash,
            buildID: buildID, numericsFingerprint: checkpointFingerprint(numerics))
    }

    // Fail closed for new forwarding entries. MiMo stays model-scoped, stream
    // placement is non-numerical, and generated checkpoints use the normalized
    // on-only binding above. Keep the legacy families for foreground-only flags.
    private static let forwardedCheckpointKeys = Set(LaunchAgent.inferencePassthroughEnvKeys)
        .union(Qwen4KillSwitches.byKey.keys)
        .filter { !$0.hasPrefix("DARKBLOOM_MIMO_") }
        .subtracting([EngineV2VisionPrefill.mediaPrepStreamEnvironmentKey,
                      EngineV2VisionPrefill.gemmaMediaPrepStreamEnvironmentKey,
                      FastBase64Media.environmentKey, FastImagePreparation.environmentKey, GemmaImageByImage.environmentKey,
                      ImagePromptsInTurn.environmentKey,
                      ImageResizeWarmup.environmentKey, CoreImageProgramFolder.repairKey,
                      LaunchAgentForwardingRegistry.gemmaVisionFastPathKey,
                      LaunchAgentForwardingRegistry.qwen4ImagePipelineKey,
                      LaunchAgentForwardingRegistry.qwenVisionLayoutKey,
                      SSDPrefixCachePolicy.terminalGeneratedCheckpointFlag])

    /// Whether memory stays resident for the GPU changes no number, and neither
    /// does the order in which Qwen4's images are prepared.
    private static let resultNeutralKeys: Set<String> = [
        Qwen4WiredResidency.environmentKey, Qwen4WiredResidency.heartbeatEnvironmentKey,
        LaunchAgentForwardingRegistry.qwen4ImagePipelineKey,
        LaunchAgentForwardingRegistry.qwenVisionLayoutKey,
    ]

    private static func bindCheckpointSettings(
        to numerics: inout [String: String], environment: [String: String],
        processEnvironment: [String: String], nativeModelType: String?
    ) {
        for (scope, values) in [("process", processEnvironment), ("slot", environment)] {
            for (key, value) in values where
                forwardedCheckpointKeys.contains(key) || key.hasPrefix("MLX_") || key.hasPrefix("DARKBLOOM_CBV2_")
                    || key.hasPrefix("DARKBLOOM_QWEN_") || key.hasPrefix("DARKBLOOM_MTP_")
                    || key.hasPrefix("DARKBLOOM_QWEN4_")
                    || key.hasPrefix("DARKBLOOM_QWEN36_DEMANDED_")
                    || key.hasPrefix("DARKBLOOM_NEMOTRON35_")
                    || key.hasPrefix("DARKBLOOM_GPTOSS_") || key.hasPrefix("DARKBLOOM_GEMMA4_")
                    || key.hasPrefix("DARKBLOOM_DIFFUSION_") {
                if resultNeutralKeys.contains(key) { continue }
                numerics[scope + "." + key] = value
            }
            if nativeModelType == "mimo_v2" {
                for (key, value) in values where key.hasPrefix("DARKBLOOM_MIMO_") {
                    numerics[scope + "." + key] = value
                }
            }
        }
    }

    /// What computed a saved block: this program, its Metal library and macOS.
    /// A block another one computed can differ in its low bits, so it is never
    /// continued. A hash that can't be read takes a value of this process's
    /// own, so its blocks are reused in this process only.
    struct CheckpointBuild: Sendable, Equatable {
        let binary: String?
        let metallib: String?
        let osVersion: String

        static func current() -> Self {
            Self(binary: checkpointBinaryHash, metallib: metallibHash(),
                 osVersion: ProcessInfo.processInfo.operatingSystemVersionString)
        }

        private static let unreadable = "unreadable-" + UUID().uuidString

        var fields: [String: String] {
            ["build.binary": checkpointIdentityHash(binary) ?? Self.unreadable,
             "build.metallib": checkpointIdentityHash(metallib) ?? Self.unreadable,
             "build.os": osVersion.isEmpty ? Self.unreadable : osVersion]
        }
    }

    // Attention-only blocks validate their layout epoch instead of a complete manifest.
    static func attentionCheckpointEpoch(
        build: CheckpointBuild = .current(), layout: String,
        environment: [String: String], processEnvironment: [String: String]
    ) -> String {
        var fields = build.fields
        bindCheckpointSettings(to: &fields, environment: environment,
            processEnvironment: processEnvironment, nativeModelType: nil)
        return layout + "|" + checkpointFingerprint(fields)
    }

    /// Attested identities use canonical SHA-256 hex, never a model name or
    /// caller-supplied nonempty placeholder. Do not rehash the underlying files.
    static func checkpointIdentityHash(_ value: String?) -> String? {
        guard let value, value.utf8.count == 64,
            value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        return value
    }

    /// Sorted length-delimited fields prevent concatenation ambiguity. Only
    /// the digest reaches the store; raw settings never enter its index/logs.
    private static func checkpointFingerprint(_ fields: [String: String]) -> String {
        var hasher = SHA256()
        for (key, fieldValue) in fields.sorted(by: { $0.key < $1.key }) {
            for value in [key, fieldValue] {
                let bytes = Data(value.utf8)
                var length = UInt64(bytes.count).bigEndian
                withUnsafeBytes(of: &length) { hasher.update(data: Data($0)) }
                hasher.update(data: bytes)
            }
        }
        return hasher.finalize().hexString
    }
}
