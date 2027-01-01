// Copyright © 2026 Eigen Labs.
//
// Production bridge from a normalized OpenAI request to native CBv2 token
// constraints. Vocabulary decoding is cached per loaded tokenizer, and compiled
// Gemma tool-call / JSON-answer NFAs are cached in a bounded LRU keyed by
// schema and tokenizer identity (eliminating repeat 15–75 ms grammar compile
// TTFT). Qwen4 uses its rendered native channel boundary and opaque framed
// arguments; Gemma keeps its own schema automaton; GPT-OSS frames its Harmony
// call (GPTOSSForcedToolConstraint) and Inkling 2 its call message
// (InklingForcedToolConstraint); tool-free JSON answers of the families
// `JSONAnswerPolicy` admits use JSONAnswerConstraint.

import Foundation
import ProviderCoreFoundation
import MLXLMCommon
import MLXLMServer

enum ToolConstraintFactory {
    static let cacheEnvironmentKey = "DARKBLOOM_GEMMA_CONSTRAINT_CACHE"
    static let cacheDefault = true
    static func cacheEnabled(_ value: String?) -> Bool {
        value.map { InklingToolHeartbeatHold.isEnabled($0) } ?? cacheDefault
    }
    private static let reuse = cacheEnabled(ProcessInfo.processInfo.environment[cacheEnvironmentKey])
    private static func partition(_ scope: String?) -> Data? {
        guard reuse, let scope, !scope.isEmpty, scope.utf8.count <= 1024 else { return nil }
        return Data(scope.utf8)
    }

    private static let maxStopSequences = 4
    private static let maxStopBytes = 256
    /// Maximum compiled constraints kept per LRU cache (Gemma tool-call NFAs
    /// and Gemma JSON-answer constraints). Bounded so memory stays small while
    /// eliminating repeat 15–75 ms NFA compilation on hot agent tool schemas.
    static let constraintCacheCapacity = 64
    private static let gemmaToolSeedCache = ConstraintLRUCache<GemmaToolSeedCacheKey, GemmaToolCallTokenConstraint.CompiledSeed>(
        capacity: constraintCacheCapacity)
    private static let gemmaJSONFormatCache = ConstraintLRUCache<ResponseFormatKey, CompiledJSONAnswer>(
        capacity: constraintCacheCapacity)

    private struct CompiledJSONAnswer: Sendable {
        let format: JSONAnswerFormat
        let heldToObject: Bool
    }

    #if DEBUG
    struct ConstraintCacheStats: Equatable, Sendable {
        var toolHits: Int
        var toolMisses: Int
        var jsonHits: Int
        var jsonMisses: Int
    }

    static var constraintCacheStatsForTesting: ConstraintCacheStats {
        let tool = gemmaToolSeedCache.stats
        let json = gemmaJSONFormatCache.stats
        return ConstraintCacheStats(
            toolHits: tool.hits, toolMisses: tool.misses,
            jsonHits: json.hits, jsonMisses: json.misses)
    }

    static func resetToolCacheForTesting() { gemmaToolSeedCache.clear() }
    static func resetJSONCacheForTesting() { gemmaJSONFormatCache.clear() }
    #endif

    /// Builds a fresh per-request `GemmaToolCallTokenConstraint` for
    /// `GemmaAutoToolGrammar` (`mode: .required`, `masksEnabled: false`) from a
    /// cached immutable `CompiledSeed`, validating exact `minCompletionLength <= maxTokens`
    /// with zero cross-request mutable state sharing.
    static func cachedGemmaAutoCallConstraint(
        tools: [CompiledToolSchema],
        allowsParallel: Bool,
        maxTokens: Int,
        tokenizer: TokenizerHandle,
        stopTokenIDs: Set<Int>,
        vocabulary: GemmaTokenVocabulary, cacheScope: String?
    ) throws -> GemmaToolCallTokenConstraint {
        try cachedGemmaToolCallConstraint(
            mode: .required, tools: tools, allowsParallel: allowsParallel,
            maxTokens: maxTokens, tokenizer: tokenizer, stopTokenIDs: stopTokenIDs,
            vocabulary: vocabulary, masksEnabled: false, cacheScope: cacheScope,
            autoPlanning: ToolCallSchemaGuard.isEnabled)
    }

    /// Builds a fresh per-request `GemmaToolCallTokenConstraint` from a cached
    /// immutable `CompiledSeed` keyed by tokenizer identity, stop tokens,
    /// parallelism, mask policy, grammar text mode, and canonical compiled tool
    /// schemas. Each request owns its own lock and CoW memo tables and checks
    /// exact `maxTokens`. `compactsOversized` (a forced call) serves a grammar
    /// past the state limit compacted (`GemmaByteNFABuilder.forced`); without it
    /// that grammar throws, and an `auto` request goes on without one.
    static func cachedGemmaToolCallConstraint(
        mode: ToolConstraintMode,
        tools: [CompiledToolSchema],
        allowsParallel: Bool,
        maxTokens: Int,
        tokenizer: TokenizerHandle,
        stopTokenIDs: Set<Int>,
        vocabulary: GemmaTokenVocabulary,
        masksEnabled: Bool = ToolConstraintMasks.isEnabled, cacheScope: String? = nil,
        autoPlanning: Bool = false, compactsOversized: Bool = false
    ) throws -> GemmaToolCallTokenConstraint {
        let key = partition(cacheScope).map { scope in GemmaToolSeedCacheKey(
            scope: scope,
            tokenizerID: ObjectIdentifier(tokenizer),
            stopTokenIDs: stopTokenIDs.sorted(),
            allowsParallel: allowsParallel,
            masksEnabled: masksEnabled,
            autoPlanning: autoPlanning,
            compactsOversized: compactsOversized,
            gemmaGrammarText: GemmaGrammarText.enabled,
            tools: tools.map(CompiledToolSchemaKey.init)) }
        let seed: GemmaToolCallTokenConstraint.CompiledSeed
        if let key, let cached = gemmaToolSeedCache.get(key, tokenizer: tokenizer) {
            seed = cached
        } else {
            let built = try GemmaToolCallTokenConstraint.compileSeed(
                tools: tools,
                allowsParallel: allowsParallel,
                vocabulary: vocabulary,
                masksEnabled: masksEnabled,
                minimumBudget: maxTokens, autoPlanning: autoPlanning, compactsOversized: compactsOversized)
            if let key, built.fitsCacheBudget { gemmaToolSeedCache.set(key, value: built, tokenizer: tokenizer) }
            seed = built
        }
        return try GemmaToolCallTokenConstraint(
            mode: mode,
            seed: seed,
            maxTokens: maxTokens,
            vocabulary: vocabulary,
            masksEnabled: masksEnabled)
    }

    /// Builds a fresh per-request `GemmaJSONAnswerConstraint` using an
    /// LRU-cached immutable `(JSONAnswerFormat, heldToObject)` compiled NFA.
    /// Caching only the immutable format avoids `GemmaJSONAnswerConstraint`'s
    /// per-request mutable `nodes` state cap (`defaultMaximumStates`) ever
    /// accumulating across requests or contending on its lock.
    private static func cachedGemmaJSONAnswerConstraint(
        request: OpenAIChatCompletionRequest,
        tokenizer: TokenizerHandle,
        modelType: String?,
        defaultMaxTokens: Int,
        stopTokenIDs: Set<Int>,
        promptTokens: [Int]?, cacheScope: String?
    ) -> GemmaJSONAnswerConstraint? {
        guard GemmaJSONAnswerPolicy.enabled,
              GemmaJSONAnswerPolicy.admits(modelType: modelType),
              let format = request.responseFormat, format.requiresJSONOutput,
              request.tools?.isEmpty ?? true,
              request.toolChoice == nil || request.toolChoice == .mode(.auto),
              request.stop?.isEmpty ?? true,
              request.reasoningParser == .gemma4,
              !MediaIngest.hasMedia(request)
        else { return nil }
        let maxTokens = request.maxTokens ?? defaultMaxTokens
        let uncachedConstraint: () -> GemmaJSONAnswerConstraint? = {
            GemmaJSONAnswerPolicy.constraint(
                request: request, tokenizer: tokenizer, modelType: modelType,
                defaultMaxTokens: defaultMaxTokens, stopTokenIDs: stopTokenIDs,
                promptTokens: promptTokens)
        }
        guard tokenizer.toolConstraintContractVerified, maxTokens > 0,
              let promptTokens, !promptTokens.isEmpty,
              let phase = GemmaJSONAnswerPolicy.initialPhase(
                  promptTail: tokenizer.inner.decode(
                      tokenIds: Array(promptTokens.suffix(ReasoningPromptProbe.tailTokenCount)),
                      skipSpecialTokens: false)),
              let vocabulary = try? GemmaAnswerPieces.cachedVocabulary(
                  for: tokenizer, stopTokenIDs: stopTokenIDs)
        else {
            return uncachedConstraint()
        }
        let key = partition(cacheScope).flatMap { ResponseFormatKey(format, scope: $0) }
        let compiled: CompiledJSONAnswer
        if let key, let cached = gemmaJSONFormatCache.get(key) {
            compiled = cached
        } else {
            guard let answer = GemmaJSONAnswerPolicy.answerFormat(format) else {
                return uncachedConstraint()
            }
            let entry = CompiledJSONAnswer(format: answer.format, heldToObject: answer.heldToObject)
            if let key { gemmaJSONFormatCache.set(key, value: entry) }
            compiled = entry
        }
        return try? GemmaJSONAnswerConstraint(
            format: compiled.format,
            vocabulary: vocabulary,
            initialPhase: phase,
            maxTokens: maxTokens)
    }

    static func make(
        prepared: ToolChoicePromptPolicy.Prepared,
        request: OpenAIChatCompletionRequest,
        tokenizer: TokenizerHandle,
        modelContext: ChatTemplateFixContext,
        defaultMaxTokens: Int,
        stopTokenIDs: Set<Int>,
        nativePromptTokens: [Int]? = nil,
        servesDistributedPair: Bool = false,
        acceptsTokenConstraints: Bool = false,
        glmJSONAnswers: Bool = JSONAnswerPolicy.glmEnabled, cacheScope: String? = nil
    ) throws -> (any CBv2TokenConstraint)? {
        // Flint's automatic reasoning protocol needs framing even for no-tool
        // and auto requests. Do not broaden another family's admission policy.
        if modelContext.modelType == "flint" {
            guard let nativePromptTokens, !nativePromptTokens.isEmpty,
                  tokenizer.inner.decode(tokenIds: Array(nativePromptTokens.suffix(32)),
                    skipSpecialTokens: false).hasSuffix("<|assistant|>") else {
                throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                    "Flint native protocol requires the rendered assistant boundary")
            }
            do {
                // Client stops apply to visible answer bytes only. They are
                // matched here and in the stream filter, never by the engine's
                // raw-text holdback, which cannot see reasoning or call frames.
                let stops = try validatedStops(request.stop, owner: "Flint")
                let vocabulary = try FlintNativeVocabulary.cached(for: tokenizer, stopTokenIDs: stopTokenIDs)
                let constraint = try FlintNativeProtocolConstraint(mode: prepared.mode,
                    maxTokens: request.maxTokens ?? defaultMaxTokens, vocabulary: vocabulary,
                    allowsParallel: prepared.allowsParallelCalls, allowedToolNames: prepared.allowedToolNames,
                    tools: prepared.tools?.map { $0.toolSpec() }, responseFormat: prepared.responseFormat?.grammar)
                guard !stops.isEmpty else { return constraint }
                return FlintAnswerStopConstraint(base: constraint, vocabulary: vocabulary,
                    stops: FlintAnswerStops(stops))
            } catch let error as ToolConstraintSchemaError {
                throw MultiModelBatchSchedulerEngineError.invalidToolPayload(error.localizedDescription)
            }
        }
        // A tool-free Gemma 4 JSON answer: a free thought, then one JSON value.
        if let answer = cachedGemmaJSONAnswerConstraint(request: request, tokenizer: tokenizer,
            modelType: modelContext.modelType, defaultMaxTokens: defaultMaxTokens,
            stopTokenIDs: stopTokenIDs, promptTokens: nativePromptTokens, cacheScope: cacheScope) {
            return answer
        }
        // A tool-free JSON answer of a `JSONAnswerPolicy` family is constrained when everything it needs
        // verifies; otherwise it keeps prompt-only steering, never a refusal.
        if let answer = JSONAnswerPolicy.constraint(request: request, tokenizer: tokenizer,
            modelID: modelContext.modelId, modelType: modelContext.modelType, defaultMaxTokens: defaultMaxTokens,
            stopTokenIDs: stopTokenIDs, promptTokens: nativePromptTokens,
            servesDistributedPair: servesDistributedPair, acceptsTokenConstraints: acceptsTokenConstraints,
            glm: glmJSONAnswers) {
            return answer
        }
        guard prepared.mode.requiresInferenceConstraint else { return nil }
        // `.none` keeps Gemma's sampler guard when its prompt contract is
        // pinned, while every other family retains the existing prompt-only
        // behavior (the tools are removed before rendering).
        if prepared.mode == .none {
            guard Gemma4TemplateFix.applies(to: modelContext),
                tokenizer.toolConstraintContractVerified
            else { return nil }
        } else {
            let strategy = try ToolChoiceEnforcementPolicy.forcedStrategy(
                mode: prepared.mode, modelContext: modelContext)
            if strategy == .harmonyFraming {
                return try GPTOSSForcedToolConstraint.make(prepared: prepared, tokenizer: tokenizer,
                    maxTokens: request.maxTokens ?? defaultMaxTokens, stopTokenIDs: stopTokenIDs,
                    promptTokens: nativePromptTokens)
            }
            if strategy == .structuredPostValidation {
                // Inkling 2 frames its forced call in the sampler; its channel
                // lexer still checks every frame before it leaves.
                if InklingForcedToolCalls.applies(modelType: modelContext.modelType) {
                    return try InklingForcedToolConstraint.make(prepared: prepared, tokenizer: tokenizer,
                        maxTokens: request.maxTokens ?? defaultMaxTokens, stopTokenIDs: stopTokenIDs,
                        promptTokens: nativePromptTokens)
                }
                if Qwen4ModelIdentity.isQualified(modelContext.modelId,
                                                  nativeModelType: modelContext.modelType) {
                    guard let nativePromptTokens, !nativePromptTokens.isEmpty,
                          let prefix = ReasoningPromptProbe.streamingPrefix(forPromptTail:
                            tokenizer.inner.decode(tokenIds: Array(nativePromptTokens.suffix(ReasoningPromptProbe.tailTokenCount)),
                                skipSpecialTokens: false)) else {
                        throw ToolConstraintSchemaError.invalid("Native Qwen4 tool framing requires the rendered prompt boundary")
                    }
                    // `ToolArgumentGrammar`: the frame and its arguments held
                    // to the declaration; a declined request keeps the native
                    // framing below.
                    if let held = QwenStrictToolGrammar.forcedConstraint(prepared: prepared, request: request,
                        tokenizer: tokenizer, modelType: modelContext.modelType, defaultMaxTokens: defaultMaxTokens,
                        stopTokenIDs: stopTokenIDs, promptTokens: nativePromptTokens) {
                        return held
                    }
                    return try Qwen4NativeToolConstraint(mode: prepared.mode,
                        maxTokens: request.maxTokens ?? defaultMaxTokens,
                        vocabulary: tokenizer.qwen4FramingVocabulary(stopTokenIDs: stopTokenIDs),
                        nativePrefix: prefix, allowsParallel: prepared.allowsParallelCalls,
                        allowedToolNames: prepared.allowedToolNames)
                }
                // The structured parser withholds call bytes until finish; the
                // shared validator below the stream rejects missing, wrong,
                // undeclared, or schema-invalid calls before exposing them. To a
                // client that streams, Qwen 3.5–3.8 calls stream instead, each
                // checked when its frame closes (`ToolStreamPreparation`).
                return nil
            }
            guard tokenizer.toolConstraintContractVerified else {
                throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                    "inference-enforced tool_choice requires the pinned Gemma prompt contract")
            }
        }

        guard Gemma4TemplateFix.applies(to: modelContext) else {
            throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                "inference-enforced tool_choice requires the pinned Gemma prompt contract")
        }
        let maxTokens = request.maxTokens ?? defaultMaxTokens
        guard maxTokens > 0 else {
            throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                "max_tokens must be positive for inference-enforced tool_choice")
        }
        let vocabulary: GemmaTokenVocabulary
        do {
            vocabulary = try tokenizer.gemmaVocabulary(
                stopTokenIDs: stopTokenIDs)
        } catch let error as ToolConstraintSchemaError {
            throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                error.localizedDescription)
        }

        switch prepared.mode {
        case .auto:
            return nil
        case .none:
            return GemmaNoToolTokenConstraint(
                maxTokens: maxTokens, vocabulary: vocabulary)
        case .required, .named:
            // Under `ToolCallSchemaGuard` the grammar holds the declarations
            // as received with Draft 7's `nullable` (as written or widened);
            // the prompt's compile stays the fallback.
            let guarded = ToolCallSchemaGuard.isEnabled
                ? ToolCallSchemaGuard.grammarTools(for: prepared, modelType: modelContext.modelType,
                    mode: prepared.mode)?.compiled : nil
            guard let tools = guarded ?? prepared.compiledTools else {
                throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                    "required tool_choice schema was not compiled")
            }
            do {
                let grammar = try cachedGemmaToolCallConstraint(
                    mode: prepared.mode,
                    tools: tools,
                    allowsParallel: prepared.allowsParallelCalls,
                    maxTokens: maxTokens,
                    tokenizer: tokenizer,
                    stopTokenIDs: stopTokenIDs,
                    vocabulary: vocabulary, cacheScope: cacheScope, compactsOversized: true)
                let stops = try validatedStops(
                    request.stop, owner: "inference-enforced tool_choice"
                ).map { Array($0.utf8) }
                if stops.isEmpty { return grammar }
                return try ForbiddenSubstringTokenConstraint(
                    base: grammar, vocabulary: vocabulary, patterns: stops)
            } catch let error as ToolConstraintSchemaError {
                throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                    error.localizedDescription, refusal: .unsupportedForcedToolChoice)
            }
        }
    }

    /// Non-empty client stop sequences within the native constraint limits.
    private static func validatedStops(_ stops: [String]?, owner: String) throws -> [String] {
        let stops = stops?.filter { !$0.isEmpty } ?? []
        guard stops.count <= maxStopSequences, stops.allSatisfy({ $0.utf8.count <= maxStopBytes }) else {
            throw ToolConstraintSchemaError.unsupported(
                "\(owner) stop sequences exceed the \(maxStopSequences)-sequence or "
                    + "\(maxStopBytes)-byte safety limit")
        }
        return stops
    }

    // MARK: - Compiled Constraint LRU Cache

    private struct GemmaToolSeedCacheKey: Hashable, Sendable {
        let scope: Data
        let tokenizerID: ObjectIdentifier
        let stopTokenIDs: [Int]
        let allowsParallel: Bool
        let masksEnabled: Bool
        let autoPlanning: Bool
        let compactsOversized: Bool
        let gemmaGrammarText: Bool
        let tools: [CompiledToolSchemaKey]
    }

    private struct CompiledToolSchemaKey: Hashable, Sendable {
        let name: Data
        let parameters: ToolValueSchemaKey

        init(_ schema: CompiledToolSchema) {
            self.name = Data(schema.name.utf8)
            self.parameters = ToolValueSchemaKey(schema.parameters)
        }
    }

    private indirect enum ToolValueSchemaKey: Hashable, Sendable {
        struct PropertyKey: Hashable, Sendable {
            let name: Data
            let schema: ToolValueSchemaKey
            let required: Bool
        }

        case object(properties: [PropertyKey], allowsAdditional: Bool, nullable: Bool)
        case array(items: ToolValueSchemaKey, minItems: Int, maxItems: Int?, nullable: Bool)
        case string(values: [Data]?, nullable: Bool)
        case formatted(String, nullable: Bool)
        case boundedInteger(minimum: Int?, maximum: Int?, nullable: Bool)
        case boolean(values: [Bool]?, nullable: Bool)
        case integer(values: [Int]?, nullable: Bool)
        case number(values: [UInt64]?, nullable: Bool)
        case null

        init(_ schema: ToolValueSchema) {
            switch schema {
            case .object(let properties, let allowsAdditional, let nullable):
                self = .object(
                    properties: properties.map {
                        PropertyKey(name: Data($0.name.utf8), schema: ToolValueSchemaKey($0.schema), required: $0.required)
                    },
                    allowsAdditional: allowsAdditional,
                    nullable: nullable)
            case .array(let items, let minItems, let maxItems, let nullable):
                self = .array(items: ToolValueSchemaKey(items), minItems: minItems, maxItems: maxItems, nullable: nullable)
            case .string(let values, let nullable):
                self = .string(values: values?.map { Data($0.utf8) }, nullable: nullable)
            case .formatted(let format, let nullable):
                self = .formatted(format.rawValue, nullable: nullable)
            case .boundedInteger(let minimum, let maximum, let nullable):
                self = .boundedInteger(minimum: minimum, maximum: maximum, nullable: nullable)
            case .boolean(let values, let nullable):
                self = .boolean(values: values, nullable: nullable)
            case .integer(let values, let nullable):
                self = .integer(values: values, nullable: nullable)
            case .number(let values, let nullable):
                self = .number(values: values?.map(\.bitPattern), nullable: nullable)
            case .null:
                self = .null
            }
        }
    }

    // Swift String equality folds canonically equivalent spellings. The NFA
    // emits exact bytes, so preserve them even inside nested enum literals.
    private struct ResponseFormatKey: Hashable, Sendable {
        let scope: Data
        let bytes: Data

        init?(_ format: OpenAIResponseFormat, scope: Data) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let encoded = try? encoder.encode(format), encoded.count <= 64 << 10 else { return nil }
            self.scope = scope
            self.bytes = encoded
        }
    }

    /// Thread-safe bounded LRU cache. For tokenizer-keyed entries, validates weak
    /// `TokenizerHandle` identity so recycled `ObjectIdentifier` addresses never
    /// false-hit and unloaded tokenizers are never retained.
    private final class ConstraintLRUCache<Key: Hashable, Value>: @unchecked Sendable {
        private struct Entry {
            let scopedToTokenizer: Bool
            weak var tokenizer: TokenizerHandle?
            let value: Value
        }

        private let capacity: Int
        private let lock = NSLock()
        private var entries: [Key: Entry] = [:]
        private var order: [Key] = []
        private var hitCount = 0
        private var missCount = 0

        init(capacity: Int) {
            self.capacity = max(1, capacity)
        }

        var stats: (hits: Int, misses: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (hitCount, missCount)
        }

        func get(_ key: Key, tokenizer: TokenizerHandle? = nil) -> Value? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[key] else {
                missCount += 1
                return nil
            }
            if entry.scopedToTokenizer, entry.tokenizer !== tokenizer {
                entries.removeValue(forKey: key)
                if let index = order.firstIndex(of: key) { order.remove(at: index) }
                missCount += 1
                return nil
            }
            if let index = order.firstIndex(of: key), index != order.count - 1 {
                order.remove(at: index)
                order.append(key)
            }
            hitCount += 1
            return entry.value
        }

        func set(_ key: Key, value: Value, tokenizer: TokenizerHandle? = nil) {
            lock.lock()
            defer { lock.unlock() }
            if entries[key] != nil {
                if let index = order.firstIndex(of: key) { order.remove(at: index) }
            } else if order.count >= capacity {
                // Prefer evicting entries whose tokenizer was already deallocated.
                if let deadIndex = order.firstIndex(where: {
                    guard let entry = entries[$0] else { return false }
                    return entry.scopedToTokenizer && entry.tokenizer == nil
                }) {
                    let evicted = order.remove(at: deadIndex)
                    entries.removeValue(forKey: evicted)
                } else {
                    let evicted = order.removeFirst()
                    entries.removeValue(forKey: evicted)
                }
            }
            entries[key] = Entry(scopedToTokenizer: tokenizer != nil, tokenizer: tokenizer, value: value)
            order.append(key)
        }

        func clear() {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll()
            order.removeAll()
            hitCount = 0
            missCount = 0
        }
    }
}
