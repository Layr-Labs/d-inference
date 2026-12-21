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
/// retain their dedicated drafter path.
struct ProductionProviderMTPAssistantLoader: ProviderMTPAssistantLoading {
    func loadAndBind(
        artifact: SpecDecArtifact,
        target: any LanguageModel
    ) async throws -> ProviderMTPAssistantHandle {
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
