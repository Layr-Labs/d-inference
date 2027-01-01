import ArgumentParser
import Foundation
import ProviderCore
import ProviderBenchmark
import ProviderCoreFoundation

struct Benchmark: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run standardized inference benchmarks.",
        discussion: "Loads an MLX model and measures prefill latency, decode throughput, and total generation time."
    )

    @OptionGroup var configOptions: ConfigOptions

    @Option(help: "Model ID to benchmark. Defaults to the largest model that fits.")
    var model: String?

    @Option(help: "Prompt for the benchmark generation.")
    var prompt = ModelBenchmark.defaultPrompt

    @Option(help: "Number of benchmark iterations.")
    var iterations = ModelBenchmark.defaultIterations

    @Option(name: .long, help: "Maximum tokens to generate per iteration.")
    var maxTokens = ModelBenchmark.defaultMaxTokens

    @Flag(name: .long, help: """
        Run the fail-closed signed-candidate cap-0/cap-1 scheduler-prefill \
        evaluation. This mode only runs from the packaged signed \
        \(BuildEnvironment.current.appBundleName) main executable.
        """)
    var schedulerPrefillDecision = false

    @Option(name: .long, help: "Signed decision: expected registered model aggregate SHA-256.")
    var expectedModelAggregateSHA256: String?

    @Option(name: .long, help: "Signed decision: expected registered signed \(BuildEnvironment.current.cliName) binary SHA-256.")
    var expectedRegisteredBinarySHA256: String?

    @Option(name: .long, help: "Signed decision: exact expected ProviderCore version.")
    var expectedVersion: String?

    @Option(name: .long, help: "Signed decision: source commit SHA (40 or 64 lowercase hex).")
    var sourceSHA: String?

    @Option(name: .long, help: "Signed decision: measured iterations per cap/workload cell (minimum/default 10).")
    var decisionIterations = SchedulerPrefillDecisionReport.minimumLiveIterations

    @Option(name: .long, help: "Signed decision: write JSON atomically to this file; omit for stdout.")
    var output: String?

    // MARK: - Throughput sweep mode (prefill tok/s × prompt length; decode tok/s × batch size)

    @Flag(name: .long, help: """
        Run the prefill+decode throughput sweep and print a JSON report \
        (instead of the standard latency benchmark). Measures prefill tok/s \
        across prompt lengths and decode tok/s at batch sizes 1...N, then \
        infers whether the model decodes dense-vs-sparse from the B=1 read.
        """)
    var sweep = false

    @Option(name: .long, help: "Sweep: comma-separated prefill prompt lengths in tokens (default 128,512,2048).")
    var prefillLengths = "128,512,2048"

    @Option(name: .long, help: "Sweep: maximum decode batch size; measures B=1...N (default 6).")
    var maxBatch = 6

    @Option(name: .long, help: """
        Sweep: explicit comma-separated decode batch sizes (e.g. 1,2,4,8). \
        When present this replaces the B=1...--max-batch ladder, so a release \
        gate measures only the cells it needs instead of the whole ramp.
        """)
    var batchSizes: String?

    @Option(name: .long, help: "Sweep: decode tokens generated per sequence (default 64).")
    var decodeTokens = ThroughputSweep.defaultDecodeTokens

    @Option(name: .long, help: "Sweep: decode prompt length in tokens per sequence (default 64).")
    var decodePromptTokens = ThroughputSweep.defaultDecodePromptTokens

    @Option(name: .long, help: """
        Sweep: measured repetitions of the whole decode batch curve (default 1). \
        Each repetition emits its own decode sample so callers can take a median.
        """)
    var decodeIterations = ThroughputSweep.defaultDecodeIterations

    @Option(name: .long, help: """
        KV-backend selection passed to every engine this command builds — \
        auto|contiguous|paged (default auto). Live quantization makes auto \
        require paged storage for supported targets. Use --kv-quantization \
        native for a native control or contiguous rollback. MiMo stays native. \
        Quantized construction refuses unavailable paged storage; native auto \
        retains its exact-model backend policy and observable fallback. \
        Applies to --sweep, --scheduler-prefill, \
        --scheduler-prefill-decision, and --arrival-invariance alike. Each \
        engine receives the same requested selection; automatic fallback \
        can produce different resolved backends. An explicit paged selection FAILS the \
        run rather than degrading: if paged cannot be served, engine \
        construction throws, the cell records no samples, and the command \
        exits non-zero naming the reason. DARKBLOOM_CBV2_PAGED_KV=0 and \
        capability/span-mask vetoes require native precision to serve contiguous. \
        The backend that actually served is recorded per \
        measured engine (decode[].resolvedKVBackend, \
        samples[].resolvedKVBackend) and de-duplicated in each report's \
        kvBackend block. Ordinary scalar MLX.generate does not exercise \
        production KV compression; use --runtime-generation. Ordinary native \
        DiffusionGemma benchmarks also honor this backend selection.
        """)
    var kvBackend = "auto"

    @Option(name: .long, help: "Live attention KV precision: balanced (K4/V4), k8v4, k8v8 or native. MiMo always remains native. Defaults to the provider config/environment or native; independent of checkpoint storage.")
    var kvQuantization: String?

    @Option(name: .long, help: "Complete-checkpoint storage precision: balanced (K4/V4), k8v4, k8v8 or native. Applies to eligible checkpoint codecs, not live attention. MiMo always remains native. Defaults to the provider config/environment or balanced.")
    var kvCheckpointQuantization: String?

    @Flag(name: .long, help: "Generate one request through the production CBv2 slot and print raw tokens, text, precision, timings and memory as JSON; prefix caches are off and --iterations does not apply.")
    var runtimeGeneration = false

    @Flag(name: .long, help: "Runtime generation: explicitly enable the artifact's MTP policy; default is target-only for paired precision controls.")
    var runtimeMtp = false

    @Option(name: .long, help: "Runtime MTP: offline local Gemma assistant directory; requires --runtime-generation --runtime-mtp and passes the normal artifact/target checks.")
    var runtimeAssistantDirectory: String?

    @Option(name: .long, help: "Runtime generation: read the public/synthetic prompt from a UTF-8 file (at most 4 MiB).")
    var runtimePromptFile: String?

    @Option(name: .long, help: "Runtime generation: comma-separated concurrent batch sizes from 1 to 64 (e.g. 1,2,4,8). One production slot per size, warmed by one identical batch; greedy rows with distinct prompts; per-token arrival timing as JSON.")
    var runtimeConcurrency: String?

    @Option(name: .long, help: "Runtime concurrency: a UTF-8 JSON array of 1 to 64 non-empty prompts (at most 4 MiB). Row r of every batch gets entry r (wrapping) verbatim, with no \"Request i.\" prefix; excludes --runtime-prompt-file.")
    var runtimePromptList: String?

    @Flag(name: .long, help: "Runtime concurrency: row i of a B-row batch stops after max-tokens*(B-i)/B tokens (max-tokens must be at least 3*B), so the decode cohort shrinks to one row.")
    var runtimeStagger = false

    @Option(name: .long, help: "Runtime concurrency: sampling temperature for every row (default 0, greedy). Rows above 0 are seeded per row, so paired runs draw the same tokens.")
    var runtimeTemperature: Double = 0

    @Option(name: .long, help: "Runtime concurrency: top_p for sampled rows (default 1, off).")
    var runtimeTopP: Double = 1

    @Option(name: .long, help: "Runtime concurrency: top_k for sampled rows, 1 to 1048576, sent as the request's top_k (default none, off). Production's Qwen 3.5-family and Qwen4 default is 20 (generation_config.json).")
    var runtimeTopK: Int?

    @Option(name: .long, help: "Runtime concurrency: the first N rows of each batch carry a zero logit_bias on token 0. It changes no token but, without the logit-bias row opt-in, keeps the row from drafting.")
    var runtimeBiasRows = 0

    @Flag(name: .long, help: "Runtime concurrency: every row asks for an answer without thinking (chat_template_kwargs enable_thinking false).")
    var runtimeNoThinking = false

    @Option(name: .long, help: "Runtime generation: fixed UTC template date YYYY-MM-DD for paired runs.")
    var runtimePromptDate = PromptRenderDate.capture().value

    @Flag(name: .long, help: """
        Run the cold-prefill TTFT benchmark through the production \
        ContinuousBatchingV2 engine and print a JSON report (engine-internal \
        chunked prefill, prefix cache off).
        """)
    var schedulerPrefill = false

    @Option(name: .long, help: "Scheduler prefill: measured iterations per length.")
    var prefillIterations = 2

    @Flag(name: .long, help: "Scheduler prefill only: repeat the same seed-token prompt at offset 0 for warmup and measured iterations; default rotates measured prompts by iteration * 17.")
    var prefillFixedPrompt = false

    @Flag(name: .long, help: "Measure production CBv2 burst-versus-staggered request arrivals and output invariance.")
    var arrivalInvariance = false

    @Option(name: .long, help: "Arrival benchmark: prompt tokens per request.")
    var arrivalPromptTokens = 512

    @Option(name: .long, help: "Arrival benchmark: concurrent rows (1...16); requested width is not proof of measured forward width.")
    var arrivalWidth = 4

    @Option(name: .long, help: "Arrival benchmark: one comma-separated prompt length per row, e.g. 8192,512,512,512 at width 4.")
    var arrivalPromptLengths: String?

    @Option(name: .long, help: "Arrival benchmark: generated tokens per request.")
    var arrivalDecodeTokens = 64

    @Option(name: .long, help: "Arrival benchmark: measured iterations per arrival pattern.")
    var arrivalIterations = 3

    // MARK: - Gate G2 parity mode (paged vs contiguous, PASS/FAIL per criterion)

    @Flag(name: .long, help: """
        Run the Gate G2 parity check: load the model on BOTH KV backends and \
        report each G2 criterion (token exactness, MTP, packed prefill, vision \
        spans, prefix reuse) as PASS/FAIL/UNAVAILABLE with its measured \
        evidence. JSON to stdout, operator table to stderr. Exit 0 only when at \
        least one criterion was evaluated and none failed; 1 on any failure; \
        2 when nothing could be evaluated.
        """)
    var parity = false

    @Option(name: .long, help: """
        Parity: MTP assistant/drafter model id. Without it the MTP criterion \
        reports UNAVAILABLE rather than passing by default.
        """)
    var assistantModel: String?

    @Option(name: .long, help: "Parity: generated tokens per compared row (default 48).")
    var parityMaxTokens = 48

    @Option(name: .long, help: """
        Parity: prompt tokens for the prefix-reuse probe (default 28672). Must \
        exceed the backend's frozen-replay bound — 26624 on paged gemma-4 — or \
        no prefill saving is reachable and the criterion reports UNAVAILABLE.
        """)
    var parityPrefixTokens = 28672

    @Option(name: .long, help: "Score bounded exact token contexts from JSON with an explicit --model and --kv-backend; ordinary target only, cache and MTP off.")
    var teacherForcedInput: String?

    @Option(name: .long, help: "KV quality gate: reference native teacher-forced report JSON. Requires --kv-quality-gate-candidate; exits 0 PASS, 1 FAIL, 2 INCONCLUSIVE.")
    var kvQualityGateReference: String?

    @Option(name: .long, help: "KV quality gate: candidate quantized teacher-forced report JSON paired with --kv-quality-gate-reference.")
    var kvQualityGateCandidate: String?

    @Flag(name: .long, help: """
        CPU only: time prompt preparation (template render and tokenization) \
        for synthetic chat and agent conversations, uncached and through the \
        prompt token cache, and print a JSON report. Loads only the tokenizer.
        """)
    var promptPrep = false

    @Option(name: .long, help: "Prompt prep: comma-separated approximate prompt lengths in tokens (default 2048,8192,32768).")
    var promptPrepLengths = "2048,8192,32768"

    mutating func run() async throws {
        try FlashNextLoadRefusal.check(model)
        if let conflict = benchmarkModeConflict() {
            printError(conflict)
            throw ExitCode(2)
        }
        if let error = teacherForcedOptionError() {
            printError(error)
            throw ExitCode(2)
        }
        if let error = kvQualityGateOptionError() {
            printError(error)
            throw ExitCode(2)
        }
        if let reference = kvQualityGateReference, let candidate = kvQualityGateCandidate {
            let result: KVQuantizationQualityGate.Result
            let json: String
            do {
                result = try KVQuantizationQualityGate.evaluate(
                    referenceURL: URL(fileURLWithPath: reference),
                    candidateURL: URL(fileURLWithPath: candidate))
                json = try KVQuantizationQualityGate.encode(result)
            } catch {
                printError("KV quality gate: \(error)")
                throw ExitCode(2)
            }
            print(json)
            if result.verdict != .pass {
                throw ExitCode(KVQuantizationQualityGate.exitCode(result.verdict))
            }
            return
        }
        if let error = schedulerPrefillOptionError() {
            printError(error)
            throw ExitCode(2)
        }
        // Keep explicit overrides raw until the model is known: MiMo ignores
        // both precision controls, including malformed irrelevant values.
        for (key, value) in kvQuantizationOverrides() {
            setenv(key, value, 1)
        }
        if schedulerPrefillDecision {
            try await runSignedSchedulerPrefillDecision()
            return
        }

        let snapshot = try loadRuntimeSnapshot(
            configPath: configOptions.config)
        ModelScanner.configureCacheDirectory(snapshot.configuredModelCacheDirectory)

        // The low-level Gemma controls are process-start latches, so
        // `provider.toml` must be projected BEFORE the first MLX device
        // access — exactly like the serve path (the shared seam is
        // `ServeRuntimePreparer.prepareRuntime`; `Start` forwards to it).
        // Otherwise a rollback A/B benchmark silently measures the
        // default-enabled stack instead of the configured serving stack. A
        // rejected projection aborts before engine construction.
        //
        // A/B integrity: benchmark artifacts record the process environment
        // (scripts/gemma_contbatch/runner.py logs os.environ). A shell-preset
        // low-level key that CONFLICTS with the config projection would be
        // silently overwritten by apply(), so the artifact metadata would
        // then disagree with what was actually measured — refuse to run.
        let gemmaSettings = snapshot.config.gemmaOptimizations
        if let conflict = ServeRuntimePreparer.conflictingEnvironmentOverride(
            settings: gemmaSettings
        ) {
            printError("""
                benchmark is config-driven: refusing to run with \
                \(conflict.key)=\(conflict.shellValue) set in this shell while \
                provider.toml projects \(conflict.configValue). Toggle with \
                `\(BuildEnvironment.current.cliName) beta` or edit [gemma_optimizations] in provider.toml, \
                then re-run benchmark without the low-level override.
                """)
            throw ExitCode.failure
        }
        // SDK feature defaults (main.swift and per engine); record them (stderr).
        if let sdkDefaults = SDKFeatureDefaults.summary() {
            FileHandle.standardError.write(Data("\(sdkDefaults)\n".utf8))
        }
        do {
            try ServeRuntimePreparer.prepareRuntime(settings: gemmaSettings)
        } catch {
            printError("\(error)")
            throw ExitCode.failure
        }
        // stderr, not stdout — benchmark subcommands emit machine-parsed JSON
        // on stdout (any stray line breaks `darkbloom benchmark`'s consumers).
        FileHandle.standardError.write(Data(
            "gemma optimizations: prefill_layer18=\(gemmaSettings.prefillLayer18 ? "on" : "off") weighted_r1=\(gemmaSettings.weightedR1 ? "on" : "off")\n"
            .utf8))

        guard let hardware = snapshot.hardware else {
            printError("hardware detection failed: \(snapshot.hardwareError?.localizedDescription ?? "unknown")")
            throw ExitCode.failure
        }

        let models = advertisedModels(from: snapshot.models, config: snapshot.config)

        guard let selectedModel = ModelBenchmark.selectModel(
            models: models,
            preferredModel: model ?? snapshot.config.backend.model
        ) else {
            printError("no suitable model found for benchmarking. Download an MLX model first.")
            throw ExitCode.failure
        }

        try FlashNextLoadRefusal.check(selectedModel.id, type: selectedModel.modelType)
        guard let modelPath = ModelScanner.resolveLocalPath(modelID: selectedModel.id) else {
            printError("could not resolve local path for model '\(selectedModel.id)'")
            throw ExitCode.failure
        }

        let precision = try EngineV2KVQuantizationPolicy.resolve(
            modelType: selectedModel.modelType, global: snapshot.config.backend.engineV2KVQuantization,
            byModel: snapshot.config.backend.engineV2KVQuantizationByModel,
            modelID: selectedModel.id, environment: ProcessInfo.processInfo.environment)
        let checkpointPrecision = try EngineV2KVQuantizationPolicy.resolveProviderCheckpoint(
            modelType: selectedModel.modelType, global: snapshot.config.backend.engineV2KVCheckpointQuantization,
            byModel: snapshot.config.backend.engineV2KVCheckpointQuantizationByModel,
            modelID: selectedModel.id, environment: ProcessInfo.processInfo.environment)
        setenv(EngineV2KVQuantizationPolicy.environmentKey, precision.rawValue, 1)

        if let error = nativeBlockModeError(modelType: selectedModel.modelType) {
            printError(error)
            throw ExitCode(2)
        }

        if promptPrep {
            let lengths = promptPrepLengths.split(separator: ",").compactMap {
                Int($0.trimmingCharacters(in: .whitespaces))
            }.filter { $0 > 0 }
            guard !lengths.isEmpty else {
                printError("--prompt-prep-lengths needs positive token counts")
                throw ExitCode(2)
            }
            let result = try await PromptPreparationBenchmark.run(
                modelID: selectedModel.id, modelDirectory: modelPath,
                modelType: selectedModel.modelType, lengths: lengths, iterations: iterations)
            print(result.json)
            if !result.identical { throw ExitCode(2) }
            return
        }

        if runtimeGeneration {
            let input: String
            if let runtimePromptFile {
                let file = URL(fileURLWithPath: runtimePromptFile)
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                let bytes = try handle.read(upToCount: (4 << 20) + 1) ?? Data()
                guard bytes.count <= 4 << 20, let text = String(data: bytes, encoding: .utf8)
                else { throw RuntimeGenerationBenchmark.Failure.invalidArguments }
                input = text
            } else { input = prompt }
            if let runtimeConcurrency {
                // At most 4 MiB + 1 byte is read, so a larger list is refused.
                let promptList = try runtimePromptList.map { path in
                    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
                    defer { try? handle.close() }
                    return try RuntimeConcurrencyBenchmark.promptList(
                        parsing: try handle.read(upToCount: (4 << 20) + 1) ?? Data())
                }
                let result = try await RuntimeConcurrencyBenchmark.run(
                    modelID: selectedModel.id, modelDirectory: modelPath, prompt: input,
                    batchSizes: try RuntimeConcurrencyBenchmark.batchSizes(
                        parsing: runtimeConcurrency),
                    maxTokens: maxTokens, staggered: runtimeStagger, backend: kvBackend,
                    mtpEnabled: runtimeMtp,
                    assistantDirectory: runtimeAssistantDirectory.map { URL(fileURLWithPath: $0) },
                    renderDate: runtimePromptDate,
                    checkpointQuantizationConfig: checkpointPrecision.rawValue,
                    sampling: .init(
                        temperature: runtimeTemperature, topP: runtimeTopP, topK: runtimeTopK,
                        biasRows: runtimeBiasRows, thinking: runtimeNoThinking ? false : nil),
                    promptList: promptList)
                print(result.json)
                if !result.succeeded { throw ExitCode(2) }
                return
            }
            let result = try await RuntimeGenerationBenchmark.run(
                modelID: selectedModel.id, modelDirectory: modelPath, prompt: input,
                maxTokens: maxTokens, backend: kvBackend, mtpEnabled: runtimeMtp,
                assistantDirectory: runtimeAssistantDirectory.map { URL(fileURLWithPath: $0) },
                renderDate: runtimePromptDate,
                checkpointQuantizationConfig: checkpointPrecision.rawValue)
            print(result.json)
            if !result.succeeded { throw ExitCode(2) }
            return
        }

        if let teacherForcedInput {
            let result = try await TeacherForcedBenchmark.run(
                modelID: selectedModel.id, modelDirectory: modelPath,
                inputURL: URL(fileURLWithPath: teacherForcedInput), backend: kvBackend,
                gemmaOptimizations: gemmaSettings,
                checkpointQuantizationConfig: checkpointPrecision.rawValue)
            // Preserve nonfinite/neutrality evidence even when inconclusive.
            print(result.json)
            if !result.controlsPassed { throw ExitCode(2) }
            return
        }

        if parity {
            try await runBackendParity(
                modelID: selectedModel.id,
                modelDirectory: modelPath
            )
            return
        }

        if sweep {
            try await runThroughputSweep(
                modelID: selectedModel.id,
                modelDirectory: modelPath,
                hardware: hardware,
                gemmaOptimizations: gemmaSettings,
                kvQuantization: precision,
                checkpointQuantizationConfig: checkpointPrecision.rawValue
            )
            return
        }

        if schedulerPrefill {
            try await runSchedulerPrefillBenchmark(
                modelID: selectedModel.id,
                modelDirectory: modelPath,
                gemmaOptimizations: gemmaSettings,
                checkpointQuantizationConfig: checkpointPrecision.rawValue
            )
            return
        }

        if arrivalInvariance {
            try await runArrivalInvarianceBenchmark(
                modelID: selectedModel.id,
                modelDirectory: modelPath,
                gemmaOptimizations: gemmaSettings,
                checkpointQuantizationConfig: checkpointPrecision.rawValue
            )
            return
        }

        print("\(BuildEnvironment.current.cliName) benchmark")
        print("")

        let report = try await ModelBenchmark.run(
            modelID: selectedModel.id,
            modelDirectory: modelPath,
            prompt: prompt,
            iterations: iterations,
            maxTokens: maxTokens,
            hardware: hardware,
            kvBackend: kvBackend,
            configuredMemoryReserveGB: snapshot.config.provider.memoryReserveGB,
            checkpointQuantizationConfig: checkpointPrecision.rawValue
        )

        report.printTable()
    }

    func kvQuantizationOverrides() -> [String: String] {
        var environment: [String: String] = [:]
        if let kvQuantization {
            environment[EngineV2KVQuantizationPolicy.environmentKey] = kvQuantization
        }
        if let kvCheckpointQuantization {
            environment[EngineV2KVQuantizationPolicy.checkpointEnvironmentKey] = kvCheckpointQuantization
        }
        return environment
    }

    func benchmarkModeConflict() -> String? {
        if !runtimeGeneration
            && (runtimeMtp || runtimePromptFile != nil || runtimeAssistantDirectory != nil
                || runtimeConcurrency != nil || runtimePromptList != nil)
        {
            return "Runtime options require --runtime-generation"
        }
        if runtimeStagger && runtimeConcurrency == nil {
            return "--runtime-stagger requires --runtime-concurrency"
        }
        if runtimeNoThinking && runtimeConcurrency == nil {
            return "--runtime-no-thinking requires --runtime-concurrency"
        }
        if runtimePromptList != nil && runtimeConcurrency == nil {
            return "--runtime-prompt-list requires --runtime-concurrency"
        }
        if runtimePromptList != nil && runtimePromptFile != nil {
            return "--runtime-prompt-list and --runtime-prompt-file are mutually exclusive"
        }
        if let runtimeConcurrency,
            (try? RuntimeConcurrencyBenchmark.batchSizes(parsing: runtimeConcurrency)) == nil
        {
            return "--runtime-concurrency takes comma-separated batch sizes from 1 to 64"
        }
        if let runtimeAssistantDirectory,
            !runtimeMtp || runtimeAssistantDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "--runtime-assistant-directory requires a nonempty path and --runtime-mtp"
        }
        let selected = [
            (schedulerPrefillDecision, "--scheduler-prefill-decision"),
            (sweep, "--sweep"),
            (schedulerPrefill, "--scheduler-prefill"),
            (arrivalInvariance, "--arrival-invariance"),
            (parity, "--parity"),
            (teacherForcedInput != nil, "--teacher-forced-input"),
            (kvQualityGateReference != nil || kvQualityGateCandidate != nil,
                "--kv-quality-gate-reference/--kv-quality-gate-candidate"),
            (runtimeGeneration, "--runtime-generation"),
            (promptPrep, "--prompt-prep"),
        ].compactMap { $0.0 ? $0.1 : nil }
        guard selected.count <= 1 else {
            return "benchmark modes are mutually exclusive: \(selected.joined(separator: ", "))"
        }
        return nil
    }

    func nativeBlockModeError(modelType: String?) -> String? {
        guard modelType == "diffusion_gemma",
            sweep || schedulerPrefill || arrivalInvariance || parity || teacherForcedInput != nil || runtimeGeneration else { return nil }
        return "Native block diffusion uses the ordinary benchmark command; AR sweep, teacher-forcing, arrival and parity modes are unsupported for this architecture."
    }

    func kvQualityGateOptionError() -> String? {
        guard kvQualityGateReference != nil || kvQualityGateCandidate != nil else { return nil }
        guard let reference = kvQualityGateReference, !reference.isEmpty,
            let candidate = kvQualityGateCandidate, !candidate.isEmpty
        else {
            return "--kv-quality-gate-reference and --kv-quality-gate-candidate require two nonempty report paths"
        }
        guard assistantModel == nil, output == nil else {
            return "KV quality gate writes JSON to stdout; assistant and signed-decision output options do not apply"
        }
        return nil
    }

    func teacherForcedOptionError() -> String? {
        guard let teacherForcedInput else { return nil }
        guard !teacherForcedInput.isEmpty, let model, !model.isEmpty else {
            return "--teacher-forced-input requires a file and explicit --model"
        }
        guard assistantModel == nil, output == nil else {
            return "--teacher-forced-input uses ordinary target scoring and JSON stdout; assistant and signed-decision output options do not apply"
        }
        do { try TeacherForcedBenchmark.validateBackend(kvBackend) }
        catch { return "--teacher-forced-input requires --kv-backend contiguous or paged" }
        return nil
    }
}
