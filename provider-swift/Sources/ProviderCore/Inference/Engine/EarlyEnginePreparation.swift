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

    /// Starts the kernel test the engine build of `model` will ask for. Only
    /// for Qwen4-35B-A3B, whose engine uses paged KV by default. A wrong guess
    /// costs one unused child: the build takes only the result of exactly the
    /// test it asks for.
    static func startKernelTest(
        for model: any BaseLanguageModel, modelID: String, modelType: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard isEnabled(environment: environment), modelType == "qwen4_moe" || modelType == "qwen4_moe_text",
            !EngineV2KVBackendPolicy.killSwitchDisabled(environment: environment),
            (try? EngineV2KVQuantizationPolicy.resolve(modelType: nil, modelID: modelID, environment: environment))
                == .native,
            let model = model as? any LanguageModel,
            let layerKinds = EngineV2Factory.cbv2LayerKinds(model: model)
        else { return }
        PagedKernelPreflight.startEarly(layerKinds: layerKinds)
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
