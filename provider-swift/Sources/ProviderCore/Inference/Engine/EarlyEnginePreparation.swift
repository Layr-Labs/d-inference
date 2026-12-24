// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import os

/// Steps of an engine build that need no weights, started while a load reads
/// them: the child process that tests the paged kernels
/// (`PagedKernelPreflight`) and the text decoder's byte vocabulary
/// (`PreparedByteVocabulary`). The build then finds their results instead of
/// waiting for them one after another.
enum EarlyEnginePreparation {
    /// On unless exactly `0`, which starts each step when the build reaches it.
    static let environmentKey = "DARKBLOOM_EARLY_ENGINE_PREPARATION"

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[environmentKey] != "0"
    }

    /// Starts the kernel test the engine build of `model` will ask for, where
    /// its engine uses paged KV by default. A wrong guess costs one unused
    /// child: the build takes only the result of exactly the test it asks for.
    static func startKernelTest(
        for model: any BaseLanguageModel, modelID: String, modelType: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard let layerKinds = kernelTestLayerKinds(
            for: model, modelID: modelID, modelType: modelType, environment: environment)
        else { return }
        PagedKernelPreflight.startEarly(layerKinds: layerKinds)
    }

    /// The layers the early test covers; nil for a load that starts none.
    static func kernelTestLayerKinds(
        for model: any BaseLanguageModel, modelID: String, modelType: String?,
        environment: [String: String]
    ) -> [CBv2LayerKind]? {
        guard isEnabled(environment: environment), usesPagedKV(modelID: modelID, modelType: modelType),
            !EngineV2KVBackendPolicy.killSwitchDisabled(environment: environment),
            (try? EngineV2KVQuantizationPolicy.resolve(modelType: nil, modelID: modelID, environment: environment))
                == .native,
            let model = model as? any LanguageModel
        else { return nil }
        // A Gemma load holds the image wrapper; its engine serves the text model inside.
        let served = (try? EngineV2Factory.directServingModel(model: model, isVLM: true)) ?? model
        return EngineV2Factory.cbv2LayerKinds(model: served)
    }

    private static func usesPagedKV(modelID: String, modelType: String?) -> Bool {
        switch modelType {
        case "qwen4_moe", "qwen4_moe_text": true
        case "gemma4", "inkling2_loop":
            EngineV2KVBackendPolicy.preferredBackend(selection: .auto, modelID: modelID) == .paged
        default: false
        }
    }
}

/// A child's kernel test started before the engine build asks for it.
final class EarlyKernelTest: @unchecked Sendable {
    let arguments: [String]
    let executableURL: URL
    private let done = DispatchGroup()
    private var passed = false

    init(arguments: [String], executableURL: URL, run: @escaping @Sendable () throws -> Void) {
        self.arguments = arguments
        self.executableURL = executableURL
        DispatchQueue.global(qos: .userInitiated).async(group: done) {
            self.passed = (try? run()) != nil
        }
    }

    /// Waits for the child to end.
    func passes() -> Bool {
        done.wait()
        return passed
    }
}

/// A tokenizer's byte vocabulary, built once on a background thread. It is
/// nil for a tokenizer that has none (`IncrementalByteLevelDecodeConfiguration`).
final class PreparedByteVocabulary: @unchecked Sendable {
    private let done = DispatchGroup()
    private var vocabulary: ByteLevelDetokenizationVocabulary?

    init(_ build: @escaping @Sendable () -> ByteLevelDetokenizationVocabulary?) {
        DispatchQueue.global(qos: .userInitiated).async(group: done) { self.vocabulary = build() }
    }

    /// Waits until it is built.
    func value() -> ByteLevelDetokenizationVocabulary? {
        done.wait()
        return vocabulary
    }
}
