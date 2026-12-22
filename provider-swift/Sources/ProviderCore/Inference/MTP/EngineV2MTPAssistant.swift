import Foundation
import MLXLLM
import MLXLMCommon
import MLXVLM

enum ProviderMTPAssistantLoadError: Error, CustomStringConvertible {
    case targetIncompatible(String)
    case loadFailed(String)
    case bindFailed(String)

    var reason: MTPFallbackReason {
        switch self {
        case .targetIncompatible, .bindFailed: .assistantTargetIncompatible
        case .loadFailed: .assistantLoadFailed
        }
    }

    var description: String {
        switch self {
        case .targetIncompatible(let detail): "target incompatible: \(detail)"
        case .loadFailed(let detail): "assistant load failed: \(detail)"
        case .bindFailed(let detail): "assistant bind failed: \(detail)"
        }
    }
}

protocol ProviderMTPAssistantLoading: Sendable {
    func loadAndBind(
        artifact: SpecDecArtifact,
        target: any LanguageModel
    ) async throws -> ProviderMTPAssistantHandle
}

/// The sole production assistant loader. Qwen targets accept either a
/// combined inline assistant or a separately published `qwen3_5_mtp`
/// artifact. Native Qwen4 uses its trained in-tree assistant; Gemma targets
/// retain their dedicated drafter path. Muse Glimmer loads only the pinned
/// quantized DFlash drafter.
struct ProductionProviderMTPAssistantLoader: ProviderMTPAssistantLoading {
    // Inspect only the bytes already admitted by SpecDecStore. SDK #507
    // supplies a draft model but no CBv2 adapter for exact block verification.
    static func requireSupportedGemmaConfiguration(_ data: Data) throws {
        let config = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if config?["dflash_config"] != nil || (config?["architectures"] as? [String])?.contains("DFlashDraftModel") == true {
            throw ProviderMTPAssistantLoadError.loadFailed("DFlash requires a qualified CBv2 drafter")
        }
    }

    /// Read only for Muse Glimmer's speculative-row switch.
    var environment: [String: String] = SSDPrefixCacheFactory.sanitizedProcessEnvironment()

    func loadAndBind(
        artifact: SpecDecArtifact,
        target: any LanguageModel
    ) async throws -> ProviderMTPAssistantHandle {
        if let glimmer = target as? MuseGlimmerTextModel {
            return try MuseGlimmerDrafterBinding.bind(
                directory: artifact.directory, target: glimmer, pin: .museGlimmer30BQuantized,
                environment: environment)
        }
        if let prism = target as? MLXVLM.PrismHadamardQwen35 {
            do {
                let assistant = try prism.loadValidated9BMTPAssistant(from: artifact.directory)
                return ProviderMTPAssistantHandle(owner: assistant, drafter: assistant)
            } catch {
                throw ProviderMTPAssistantLoadError.loadFailed(String(describing: error))
            }
        }
        if target is Qwen35TextModel || target is Qwen35Model {
            do {
                let assistant = try Qwen35InlineMTPAssistant.load(
                    from: artifact.directory, target: target)
                return ProviderMTPAssistantHandle(owner: assistant, drafter: assistant)
            } catch let error as ProviderMTPAssistantLoadError {
                throw error
            } catch let error as Qwen35InlineMTPError {
                throw ProviderMTPAssistantLoadError.loadFailed(
                    error.localizedDescription)
            } catch {
                throw ProviderMTPAssistantLoadError.loadFailed(String(describing: error))
            }
        }

        if target is any Qwen4ExpMTPTargeting {
            do {
                let assistant = try Qwen4ExpInlineMTPAssistant.load(
                    from: artifact.directory, target: target)
                return ProviderMTPAssistantHandle(owner: assistant, drafter: assistant)
            } catch let error as ProviderMTPAssistantLoadError {
                throw error
            } catch let error as Qwen4ExpInlineMTPError {
                throw ProviderMTPAssistantLoadError.loadFailed(error.localizedDescription)
            } catch {
                throw ProviderMTPAssistantLoadError.loadFailed(String(describing: error))
            }
        }

        // Inkling 2 Mini: the DSpark drafter beside the checkpoint
        // (`mtp.safetensors`, inspected by `SpecDecStore`), always bound to
        // the TEXT model, also when the VLM wrapper is served: a drafter built
        // against the wrapper would carry its identity and turn MTP off. No
        // `targetIdentity` argument.
        if let inkling = (target as? Inkling2Model) ?? (target as? MLXVLM.Inkling2VLM)?.languageModel {
            do {
                let drafter = try Inkling2DSparkDrafter.load(directory: artifact.directory, target: inkling)
                return ProviderMTPAssistantHandle(owner: drafter, drafter: drafter)
            } catch Inkling2DSparkError.target(let detail) {
                // Layer visits, width or token ranges that do not match this target.
                throw ProviderMTPAssistantLoadError.targetIncompatible(detail)
            } catch {
                throw ProviderMTPAssistantLoadError.loadFailed(String(describing: error))
            }
        }

        if let nemotron = target as? NemotronH35Model {
            do {
                let assistant = try NemotronH35MTPAssistant.load(from: artifact.directory, target: nemotron)
                return ProviderMTPAssistantHandle(owner: assistant, drafter: assistant)
            } catch {
                throw ProviderMTPAssistantLoadError.loadFailed(String(describing: error))
            }
        }

        guard let gemmaTarget = target as? Gemma4TextModel else {
            throw ProviderMTPAssistantLoadError.targetIncompatible(
                String(describing: type(of: target)))
        }

        let assistant: MLXLLM.Gemma4AssistantDraftModel
        do {
            // The bytes checked against the digests that admitted the assistant, read once.
            let files = try SpecDecStore.readVerifiedFiles(of: artifact)
            try Self.requireSupportedGemmaConfiguration(files.configuration)
            assistant = try MLXLLM.Gemma4AssistantDraftModel.load(
                configuration: files.configuration, safetensors: files.safetensors)
        } catch {
            throw ProviderMTPAssistantLoadError.loadFailed(String(describing: error))
        }
        do {
            let drafter = try Gemma4CBv2MTPDrafter(
                drafter: assistant, target: gemmaTarget)
            return ProviderMTPAssistantHandle(owner: assistant, drafter: drafter)
        } catch {
            throw ProviderMTPAssistantLoadError.bindFailed(String(describing: error))
        }
    }
}

/// Muse Glimmer's DFlash drafter over the served tower.
///
/// The store has already checked the artifact's files against its catalog or
/// local digests and `SpecDecLimits`; the SDK's pin checks both files' SHA-256
/// again and the configuration, so bytes other than the pinned quantized
/// drafter fail closed even if a catalog published them. The BF16 assistant
/// never gets here: the store refuses it on size.
///
/// Verification follows the tower: on exact verify windows (always on for
/// the served tower) one rectangular forward scores a round and each row
/// commits its own accepted prefix; otherwise rounds are serial, one request
/// per round. One request speculates per round by default;
/// `DARKBLOOM_MTP_MUSE_GLIMMER_ROWS=2` opts in to two (paired) and `wide` up
/// to four.
enum MuseGlimmerDrafterBinding {
    static func settings(
        target: MuseGlimmerTextModel,
        environment: [String: String] = SSDPrefixCacheFactory.sanitizedProcessEnvironment()
    ) -> MuseGlimmerDFlashDrafter.Settings {
        let rows = MTPAutomaticVerificationPolicy.museGlimmerSpeculativeRows(environment: environment).rows
        // `verifying` binds one row unless the tower verifies windows exactly.
        var settings = MuseGlimmerDFlashDrafter.Settings.verifying(target, maximumSpeculativeRows: rows.rows)
        settings.maximumDraftTokens = min(
            MuseGlimmerModelPolicy.maximumDraftTokens, CBv2MTPConfig.testedMaxDraftTokens)
        return settings
    }

    static func bind(
        directory: URL, target: MuseGlimmerTextModel, pin: MuseGlimmerDFlashArtifactPin,
        environment: [String: String] = SSDPrefixCacheFactory.sanitizedProcessEnvironment()
    ) throws -> ProviderMTPAssistantHandle {
        let model: MuseGlimmerDFlashDraftModel
        do {
            model = try MuseGlimmerDFlashDraftModel.load(
                directory: directory, pin: pin, maximumBytes: Int(SpecDecLimits.maximumArtifactBytes))
        } catch {
            throw ProviderMTPAssistantLoadError.loadFailed(String(describing: error))
        }
        do {
            let drafter = try MuseGlimmerDFlashDrafter(
                target: target, model: model, settings: settings(target: target, environment: environment))
            return ProviderMTPAssistantHandle(owner: model, drafter: drafter)
        } catch {
            throw ProviderMTPAssistantLoadError.bindFailed(String(describing: error))
        }
    }
}

func providerMTPVerificationPolicy(
    for drafter: (any CBv2MTPDrafter)?,
    automaticRectangularTokens: Int
) -> (mode: CBv2MTPVerificationMode, automaticRectangularTokens: Int) {
    if let required = drafter?.requiredVerificationMode {
        return (required, required == .automatic ? automaticRectangularTokens : 0)
    }
    // Verify a bounded window in one target traversal. Drafter-required
    // modes retain priority; the engine checks storage support and rolls
    // back rejected suffixes. Wider evaluation can change rounding and wording.
    return (.automatic, automaticRectangularTokens)
}
