import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Testing

@testable import ProviderCore

/// Opt-in, real-weight parity of Flash-Next's two n-gram (PLE) table
/// residencies. Release network serving keeps the table in memory
/// (`Qwen4NgramResidency.enforceMemoryResidencyForNetworkServing`), where
/// 0.10.28 read it from SSD; this checks that both serve the same tokens.
///
/// One process loads the snapshot through the serving path
/// (`ProviderLoop.ensureModelLoaded`: the production slot factory, MTP `auto`)
/// with the table in memory. It generates greedy tokens for three fixed
/// prompts, then unloads and waits until every owner and PLE resource is
/// released. Only then does it load the same snapshot with the table on SSD
/// and generate again. The two loads are never resident together. Each mode is
/// selected by `DARKBLOOM_QWEN4_PLE_RESIDENCY`, which a debug test build
/// honours (a release build strips it). No network, coordinator or launchd.
@Suite("Flash-Next n-gram residency parity (real weights)", .serialized)
struct FlashNextResidencyParityLiveTests {
    static let modelEnvironmentKey = "DARKBLOOM_FLASH_NEXT_PARITY_MODEL"
    static let maxTokens = 64
    static let prompts = [
        "Count from 1 to 40, separated by commas.",
        "Explain in three sentences why the sky looks blue.",
        "List the planets of the solar system in order from the Sun, one per line, with one fact about each.",
    ]

    struct ModeRun {
        var prompts: [[Int]]
        var tokens: [[Int]]
    }

    @Test(.enabled(
        if: ProcessInfo.processInfo.environment["DARKBLOOM_FLASH_NEXT_PARITY_MODEL"] != nil
            && ProcessInfo.processInfo.environment["DARKBLOOM_EXCLUSIVE_NATIVE_GPU_TEST"] == "1",
        "Set DARKBLOOM_FLASH_NEXT_PARITY_MODEL to a Flash-Next snapshot and reserve the exclusive GPU lane"))
    func memoryAndSSDResidencyGenerateTheSameGreedyTokens() async throws {
        let env = ProcessInfo.processInfo.environment
        try #require(env["DARKBLOOM_PREFIX_CACHE"] == "0", "Keep this process out of the live provider's prefix cache")
        try #require(env["DARKBLOOM_CBV2_MTP"] != "0", "Parity is measured with speculation on, as serving runs it")
        let supplied = try #require(env[Self.modelEnvironmentKey])
        let directory = URL(fileURLWithPath: supplied, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let restored = [Qwen4LocalModelPath.environmentKey, Qwen4NgramResidency.residencyEnvironmentKey,
                        Qwen4NgramResidency.environmentKey]
        defer {
            for key in restored {
                if let value = env[key] { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        // The owned identity serves this snapshot (`Qwen4LocalModelPath`), as
        // the other real-weight Flash-Next tests do.
        setenv(Qwen4LocalModelPath.environmentKey, directory.path, 1)
        let modelID = Qwen4SupportPolicy.ownedModelID
        try #require(ModelScanner.resolveLocalPath(modelID: modelID)?.path == directory.path,
                     "\(directory.path) is not a native Qwen4 snapshot with a config and weight index")
        // The serving process's defaults, applied first as `darkbloom` does at launch.
        SDKFeatureDefaults.apply(shippingProfile: nil)
        Qwen4ExpEnvironment.refresh()
        if let summary = SDKFeatureDefaults.summary() { print("[flash-next-parity] \(summary)") }

        let memory = try await run(.memory, modelID: modelID, directory: directory, prompts: nil)
        let ssd = try await run(.ssd, modelID: modelID, directory: directory, prompts: memory.prompts)
        for index in Self.prompts.indices {
            #expect(memory.tokens[index] == ssd.tokens[index],
                    "prompt \(index): memory \(memory.tokens[index]) vs ssd \(ssd.tokens[index])")
        }
        print("[flash-next-parity] prompts=\(Self.prompts.count) tokens_each=\(Self.maxTokens) "
            + "identical=\(memory.tokens == ssd.tokens)")
    }

    /// One residency: scan, load through the serving path, generate, unload and
    /// release everything. `given` reuses the first mode's prompt tokens.
    private func run(
        _ mode: Qwen4ExpPLEResidencyMode, modelID: String, directory: URL, prompts given: [[Int]]?
    ) async throws -> ModeRun {
        setenv(Qwen4NgramResidency.residencyEnvironmentKey, mode.rawValue, 1)
        unsetenv(Qwen4NgramResidency.environmentKey)
        try #require(Qwen4ExpPLEResidency.resolvedMode(forModelType: "qwen4_exp") == mode)
        try #require(Qwen4ExpPLEResidency.retainCount == 0, "Another Qwen4 checkpoint is still bound")
        let initialPLE = Qwen4ExpPLEResourceMetrics.snapshot()
        try #require(initialPLE.mappedFiles == 0, "The previous load must have released its PLE files")

        // The quote follows the residency: the whole table resident, or its bytes excluded for SSD.
        let model = try #require(ModelScanner.parseModelInfo(snapshotDir: directory, modelName: modelID))
        #expect(((model.ssdOffloadedWeightBytes ?? 0) > 0) == (mode == .ssd))
        print("[flash-next-parity] mode=\(mode.rawValue) quote_gb=\(model.estimatedMemoryGb) "
            + "size_bytes=\(model.sizeBytes) ssd_offloaded_bytes=\(model.ssdOffloadedWeightBytes ?? 0)")

        let hardware = try HardwareDetector.detect()
        let loop = try ProviderLoop(config: .init(
            coordinatorURL: "ws://127.0.0.1:1/unused", hardware: hardware, models: [model],
            config: .init(provider: .init(name: "flash-next-residency-parity"),
                          backend: .init(idleTimeoutMins: 0, maxModelSlots: 1, mtpMode: .auto))),
            attestationSigner: nil)
        await loop.setEngineV2RuntimeForTesting(EngineV2Runtime())
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("flash-next-residency-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        await loop.setDaemonStateFileForTesting(root.appendingPathComponent("state.json"))

        Memory.peakMemory = 0
        await loop.recordFlashNextLifecycleMemory("parity_\(mode.rawValue)_before_load")
        do {
            try await loop.ensureModelLoaded(modelId: modelID, allowEviction: false)
            await loop.recordFlashNextLifecycleMemory("parity_\(mode.rawValue)_after_load")
            let loadPeakGb = Double(Memory.peakMemory) / 1_073_741_824
            print("[flash-next-parity] mode=\(mode.rawValue) load_peak_gb=\(loadPeakGb) "
                + "resident_gb=\(Double(Memory.activeMemory) / 1_073_741_824)")
            #expect(loadPeakGb <= model.estimatedMemoryGb, "The load must fit the memory it was quoted")

            let bridge = try #require(await loop.slotBridgeForTesting(modelId: modelID))
            let owners = try await loop.flashNextLifecycleOwners(modelID)
            let loaded = try await loop.flashNextLoadedResidency(modelID)
            #expect(loaded == mode, "The model must be built with the requested residency")
            #expect(Qwen4NgramResidency.reportLoaded(loaded, modelType: model.modelType, modelID: modelID),
                    "The loaded residency must be the one the scanner quoted")
            #expect((Qwen4ExpPLEResourceMetrics.snapshot().mappedFiles > 0) == (mode == .ssd))
            try #require(await bridge.mtpStatusSnapshot().active, "Serving's MTP must be active")
            let engine = try #require(await bridge.ownedEngine as? EngineV2)
            let handle = await bridge.tokenizer
            let prompts = try given ?? Self.prompts.map {
                try Self.servingPromptTokens($0, modelID: modelID, tokenizer: handle.inner)
            }

            let gathersBefore = Qwen4ExpPLEResidentGatherInvocation.snapshot()
            let roundsBefore = engine.mtpMetricsSnapshot()?.rounds ?? 0
            var tokens: [[Int]] = []
            for (index, prompt) in prompts.enumerated() {
                tokens.append(try await Self.generate(engine, prompt: prompt, id: UInt64(9_000_001 + index)))
                print("[flash-next-parity] mode=\(mode.rawValue) prompt=\(index) prompt_tokens=\(prompt.count) "
                    + "tokens=\(tokens[index])")
            }
            let gathersAfter = Qwen4ExpPLEResidentGatherInvocation.snapshot()
            let metrics = engine.mtpMetricsSnapshot()
            print("[flash-next-parity] mode=\(mode.rawValue) mtp_rounds=\((metrics?.rounds ?? 0) - roundsBefore) "
                + "proposed=\(metrics?.proposedTokens ?? 0) accepted=\(metrics?.acceptedTokens ?? 0) "
                + "\(gathersAfter.line) peak_gb=\(Double(Memory.peakMemory) / 1_073_741_824)")
            #expect((metrics?.rounds ?? 0) > roundsBefore, "Generation must speculate, as serving does")
            if mode == .memory {
                #expect(gathersAfter.gpu + gathersAfter.host > gathersBefore.gpu + gathersBefore.host,
                        "A resident table must serve its rows")
            } else {
                #expect(gathersAfter == gathersBefore, "An SSD table must not use the resident gather")
            }
            await loop.recordFlashNextLifecycleMemory("parity_\(mode.rawValue)_after_generate")

            try #require(await loop.unloadModel(modelID), "The loaded slot must retire")
            try await Self.requireReleased(loop: loop, bridge: bridge, owners: owners, expectedPLE: initialPLE)
            Memory.clearCache()
            await loop.recordFlashNextLifecycleMemory("parity_\(mode.rawValue)_after_unload")
            return ModeRun(prompts: prompts, tokens: tokens)
        } catch {
            await loop.recordFlashNextLifecycleMemory("parity_\(mode.rawValue)_failure_before_cleanup")
            _ = await loop.unloadModel(modelID)
            throw error
        }
    }

    /// A user prompt tokenized as a served request is: decoded, prepared and
    /// rendered through the provider's prompt pipeline, thinking off.
    private static func servingPromptTokens(
        _ text: String, modelID: String, tokenizer: any MLXLMCommon.Tokenizer
    ) throws -> [Int] {
        let body = try JSONSerialization.data(withJSONObject: [
            "model": modelID, "temperature": 0, "seed": 0, "max_tokens": maxTokens,
            "messages": [["role": "user", "content": text]],
            "chat_template_kwargs": ["enable_thinking": false],
        ], options: [.sortedKeys])
        let request = try ProviderLoop.decodeOpenAIRequest(body)
        return try ProviderPromptContractPipeline.tokenize(
            prepared: ToolChoicePromptPolicy.prepare(request), request: request,
            tokenizer: tokenizer, modelType: "qwen4_exp",
            templateControls: ProviderLoop.extractChatTemplateControls(from: body).resolvingPromptDate())
    }

    /// Greedy tokens from the served engine. No stop tokens, so every prompt
    /// compares exactly `maxTokens` positions.
    private static func generate(_ engine: EngineV2, prompt: [Int], id: UInt64) async throws -> [Int] {
        var tokens: [Int] = []
        var finish: CBv2FinishReason?
        for await event in try engine.submit(.init(
            id: .init(id), promptTokens: prompt, sampling: .init(temperature: 0, seed: 0),
            maxTokens: maxTokens, stopTokens: [], prefixCacheEnabled: false)) {
            switch event {
            case .delta(_, let values, _): tokens += values
            case .finished(let reason, _): finish = reason
            }
        }
        #expect(finish == .length && tokens.count == maxTokens, "\(String(describing: finish)) after \(tokens.count)")
        return tokens
    }

    private static func requireReleased(
        loop: ProviderLoop, bridge: EngineV2Bridge, owners: FlashNextLifecycleWeakOwners,
        expectedPLE: Qwen4ExpPLEResourceMetrics.Snapshot
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while ContinuousClock.now < deadline {
            if !owners.isAlive && Qwen4ExpPLEResourceMetrics.snapshot() == expectedPLE { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(!owners.isAlive, "The model is still owned after its unload")
        try #require(Qwen4ExpPLEResourceMetrics.snapshot() == expectedPLE)
        try #require(Qwen4ExpPLEResidency.retainCount == 0)
        try #require(await bridge.ownedEngine == nil)
        try #require(await loop.hasEngineV2SlotsForTesting() == false)
        try #require(await loop.outstandingKVReservationBytesForTesting() == 0)
    }
}

extension ProviderLoop {
    /// The n-gram residency the loaded native Qwen4 model was built with.
    func flashNextLoadedResidency(_ modelID: String) async throws -> Qwen4ExpPLEResidencyMode {
        let container = try #require(modelSlots[modelID]?.container)
        let residency = await container.perform { context in
            (context.model as? any Qwen4ExpPLEResidencyReporting)?.pleResidency
        }
        return try #require(residency)
    }
}
