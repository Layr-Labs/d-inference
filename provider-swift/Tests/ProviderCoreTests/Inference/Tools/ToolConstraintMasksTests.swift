// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

// The ForTesting getters these tests read exist only in DEBUG builds.
#if DEBUG

/// ASCII bytes 0-127 as single tokens, `<eos>` 128, and Gemma 4's three
/// special call tokens: `<|tool_call>` 129, `<tool_call|>` 130 and `<|"|>` 131.
private struct MaskTestTokenizer: MLXLMCommon.Tokenizer {
    static let specials = [129: "<|tool_call>", 130: "<tool_call|>", 131: "<|\"|>"]
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { text.utf8.map(Int.init) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        tokenIds.map { id in
            if let special = Self.specials[id] { return special }
            guard id >= 0, id < 128, let scalar = UnicodeScalar(id) else { return "" }
            return String(Character(scalar))
        }.joined()
    }
    func convertTokenToId(_ token: String) -> Int? {
        if token == "<eos>" { return 128 }
        if let special = Self.specials.first(where: { $0.value == token }) { return special.key }
        let bytes = Array(token.utf8)
        return bytes.count == 1 ? Int(bytes[0]) : nil
    }
    func convertIdToToken(_ id: Int) -> String? {
        if id == 128 { return "<eos>" }
        if let special = Self.specials[id] { return special }
        guard id >= 0, id < 128, let scalar = UnicodeScalar(id) else { return nil }
        return String(Character(scalar))
    }
    let bosToken: String? = nil
    let eosToken: String? = "<eos>"
    let unknownToken: String? = nil
    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { [] }
}

private struct FixtureError: Error { let reason: String }

/// `DARKBLOOM_TOOL_CONSTRAINT_MASKS` (`ToolConstraintMasks`): the forced and
/// no-tool call grammars key the sampler's per-request mask cache and keep
/// chained decode, with the allowed sets unchanged. Each grammar is checked
/// switch on against switch off, state by state:
/// - the on path's sets EQUAL the off (interning) path's at every budget;
/// - a lookup creates no grammar state;
/// - equal keys give equal sets;
/// - a chained draw (masked with the state confirmed one token earlier,
///   redrawn when the confirmed token moved the state) emits the unchained
///   stream.
@Suite("Tool constraint masks: cached and chained, the same sets")
struct ToolConstraintMasksTests {
    static let tokenizer = TokenizerHandle(MaskTestTokenizer(), toolConstraintContractVerified: true)
    static let eos = 128

    static func ascii(_ text: String) -> [Int] { text.utf8.map(Int.init) }

    static func vocabulary() throws -> GemmaTokenVocabulary {
        try tokenizer.gemmaVocabulary(stopTokenIDs: [eos])
    }

    static func compiledTools() throws -> [CompiledToolSchema] {
        let tools = #","tools":[{"type":"function","function":{"name":"weather","parameters":{"type":"object","properties":{"city":{"type":"string"},"days":{"type":"integer"}},"required":["city"],"additionalProperties":false}}}]"#
        let json = #"{"model":"gemma-4-26b-qat-4bit","stream":true,"max_tokens":64,"tool_choice":"required","messages":[{"role":"user","content":"Weather in Paris?"}]"#
            + tools + "}"
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4_text")
        guard let compiled = prepared.compiledTools else { throw FixtureError(reason: "not compiled") }
        return compiled
    }

    static func forced(_ on: Bool, maxTokens: Int) throws -> GemmaToolCallTokenConstraint {
        try GemmaToolCallTokenConstraint(
            mode: .required, tools: compiledTools(), allowsParallel: false, maxTokens: maxTokens,
            vocabulary: vocabulary(), masksEnabled: on)
    }

    /// A fixed score per (token, step): greedy over it stands in for a model.
    static func draw(_ allowed: [Int], step: Int, seed: Int) -> Int {
        func score(_ token: Int) -> Int { (token &* 2_654_435_761 &+ step &* 40_503 &+ seed) & 0xFFFF }
        return allowed.max { (score($0), $0) < (score($1), $1) }!
    }

    // MARK: - The switch

    @Test func theSwitchIsOffUnlessAnOnWordAndReachesTheLaunchdJob() {
        #expect(ToolConstraintMasks.environmentKey == "DARKBLOOM_TOOL_CONSTRAINT_MASKS")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ToolConstraintMasks.environmentKey))
        for (raw, on) in [(nil, false), ("", false), ("0", false), ("off", false), ("2", false),
                          ("1", true), (" On ", true), ("true", true), ("YES", true)] as [(String?, Bool)] {
            #expect(ToolConstraintMasks.enabled(raw) == on, "\(raw ?? "unset")")
        }
        if ProcessInfo.processInfo.environment[ToolConstraintMasks.environmentKey] == nil {
            #expect(!ToolConstraintMasks.isEnabled)
        }
    }

    // MARK: - Gemma forced calls

    /// Along a walk of host-confirmed tokens, at every budget a lookup at that
    /// state can have (the step's own and below: a chained draw's is one less),
    /// the on grammar's sets EQUAL the off grammar's (the pure path equals the
    /// interning path), its lookups and keys create no state, and equal keys
    /// give equal sets. Off keeps no key and no chaining.
    @Test(arguments: [3, 7, 11])
    func theForcedGrammarGivesTheSameSetsAndLooksUpWithoutCreatingState(_ seed: Int) throws {
        let maxTokens = 48
        let on = try Self.forced(true, maxTokens: maxTokens)
        let off = try Self.forced(false, maxTokens: maxTokens)
        #expect(on.allowsChainedDecode && !off.allowsChainedDecode)
        var stateOn = on.initialState
        var stateOff = off.initialState
        var keyed: [Int: [Int]] = [:]
        for step in 0 ..< maxTokens {
            let remaining = maxTokens - step
            let interned = on.internedStateCountForTesting
            for budget in Set([1, 2, 3, remaining / 2, remaining - 1, remaining]) where budget > 0 {
                let allowed = on.allowedTokenIDs(state: stateOn, remainingTokens: budget)
                #expect(
                    allowed == off.allowedTokenIDs(state: stateOff, remainingTokens: budget),
                    "seed \(seed) step \(step) budget \(budget)")
                if let key = on.maskCacheKey(state: stateOn, remainingTokens: budget) {
                    if let seen = keyed[key] {
                        #expect(seen == allowed, "key \(key)")
                    } else {
                        keyed[key] = allowed
                    }
                }
                #expect(off.maskCacheKey(state: stateOff, remainingTokens: budget) == nil)
            }
            #expect(on.internedStateCountForTesting == interned, "lookups created a state at \(step)")
            let allowed = on.allowedTokenIDs(state: stateOn, remainingTokens: remaining)
            guard !allowed.isEmpty else { break }
            let token = Self.draw(allowed, step: step, seed: seed)
            let nextOn = try #require(on.nextState(state: stateOn, tokenID: token))
            let nextOff = try #require(off.nextState(state: stateOff, tokenID: token))
            #expect((nextOn == -1) == (nextOff == -1))
            if nextOn == -1 { break }
            stateOn = nextOn
            stateOff = nextOff
        }
        #expect(!keyed.isEmpty, "the budget-free regime was keyed")
    }

    /// The switch-off grammar's unchained stream: one lookup per step at the
    /// step's own budget, as the sampler makes it today.
    static func unchainedStream(_ grammar: GemmaToolCallTokenConstraint, maxTokens: Int, seed: Int)
        throws -> [Int]
    {
        try unchainedWalk(grammar, maxTokens: maxTokens, seed: seed).tokens
    }

    /// The stream and every state it visits (the initial state and each
    /// confirmed one).
    static func unchainedWalk(_ grammar: GemmaToolCallTokenConstraint, maxTokens: Int, seed: Int)
        throws -> (tokens: [Int], states: Set<Int>)
    {
        var stream: [Int] = []
        var state = grammar.initialState
        var visited: Set<Int> = [state]
        for step in 0 ..< maxTokens {
            let allowed = grammar.allowedTokenIDs(state: state, remainingTokens: maxTokens - step)
            guard !allowed.isEmpty else { break }
            let token = Self.draw(allowed, step: step, seed: seed)
            stream.append(token)
            guard let next = grammar.nextState(state: state, tokenID: token) else {
                throw FixtureError(reason: "a drawn token was refused")
            }
            if next == -1 { break }
            state = next
            visited.insert(state)
        }
        return (stream, visited)
    }

    /// The chained draw, switch on: step N+1 is masked with the state
    /// confirmed through N - 1 at N+1's budget, and redrawn from the confirmed
    /// state when N's token moved it. Both cases occur (a token inside a free
    /// string keeps the state; the structure moves it), the emitted stream
    /// EXACTLY equals the switch-off unchained stream, and no stale lookup
    /// creates a state.
    @Test(arguments: [3, 7, 11])
    func aChainedForcedDrawEmitsTheUnchainedStream(_ seed: Int) throws {
        let maxTokens = 48
        let reference = try Self.unchainedStream(
            try Self.forced(false, maxTokens: maxTokens), maxTokens: maxTokens, seed: seed)
        let on = try Self.forced(true, maxTokens: maxTokens)
        var chained: [Int] = []
        var confirmed = on.initialState
        var previous = on.initialState
        var agreed = 0
        var redrawn = 0
        for step in 0 ..< maxTokens {
            let budget = maxTokens - step
            let interned = on.internedStateCountForTesting
            let speculative = on.allowedTokenIDs(state: previous, remainingTokens: budget)
            #expect(on.internedStateCountForTesting == interned, "a stale lookup created a state")
            var token = speculative.isEmpty ? nil : Self.draw(speculative, step: step, seed: seed)
            if confirmed != previous || token == nil {
                let exact = on.allowedTokenIDs(state: confirmed, remainingTokens: budget)
                #expect(on.internedStateCountForTesting == interned, "the redraw created a state")
                guard !exact.isEmpty else { break }
                token = Self.draw(exact, step: step, seed: seed)
                if step > 0 { redrawn += 1 }
            } else if step > 0 {
                agreed += 1
            }
            let drawn = try #require(token)
            chained.append(drawn)
            let next = try #require(on.nextState(state: confirmed, tokenID: drawn))
            if next == -1 { break }
            previous = confirmed
            confirmed = next
        }
        #expect(chained == reference, "seed \(seed)")
        #expect(!reference.isEmpty)
        #expect(agreed > 0, "seed \(seed): no step kept the state (the agreeing case)")
        #expect(redrawn > 0, "seed \(seed): no step moved the state (the redraw case)")
    }

    /// The label, proven: ON interns a superset of OFF's states near the
    /// budget's end; bounded by one envelope per confirmed state; freed with
    /// the request (the memos live on this instance); no output change (the
    /// streams are equal). Off = today: the switch-off grammar prepares
    /// nothing. The extra states are EXACTLY those today's grammar interns
    /// when its lookups probe a loose budget at every state (then today too
    /// builds every visited state's envelope).
    @Test(arguments: [3, 7, 11])
    func theOnGrammarInternsTodaysStatesAndAtMostOneEnvelopePerState(_ seed: Int) throws {
        let maxTokens = 48
        let off = try Self.forced(false, maxTokens: maxTokens)
        let stream = try Self.unchainedStream(off, maxTokens: maxTokens, seed: seed)
        let on = try Self.forced(true, maxTokens: maxTokens)
        let walk = try Self.unchainedWalk(on, maxTokens: maxTokens, seed: seed)
        #expect(walk.tokens == stream)
        #expect(on.internedStateCountForTesting >= off.internedStateCountForTesting, "seed \(seed)")
        #expect(on.envelopeCountForTesting <= walk.states.count, "seed \(seed): one envelope per state")
        #expect(off.envelopeCountForTesting <= on.envelopeCountForTesting, "seed \(seed)")
        // Today's grammar probed at a loose budget at every confirmed state.
        let loose = try Self.forced(false, maxTokens: maxTokens)
        var state = loose.initialState
        for token in stream {
            _ = loose.allowedTokenIDs(state: state, remainingTokens: 4 * maxTokens)
            guard let next = loose.nextState(state: state, tokenID: token), next != -1 else { break }
            state = next
        }
        _ = loose.allowedTokenIDs(state: state, remainingTokens: 4 * maxTokens)
        #expect(on.internedStateCountForTesting == loose.internedStateCountForTesting, "seed \(seed)")
    }

    /// The sampler's replay mid-call: a row rebuilt on the SAME constraint
    /// instance confirms its output tokens again from the initial state. It
    /// reaches the same state, and every chained step after it (the stale
    /// lookup, the redraw and the key) creates no state, with the emitted
    /// stream still exactly the switch-off unchained one.
    @Test(arguments: [3, 7, 11])
    func aChainedStepAfterAMidCallReplayCreatesNoState(_ seed: Int) throws {
        let maxTokens = 48
        let reference = try Self.unchainedStream(
            try Self.forced(false, maxTokens: maxTokens), maxTokens: maxTokens, seed: seed)
        let half = reference.count / 2
        #expect(half > 1)
        let on = try Self.forced(true, maxTokens: maxTokens)
        var confirmed = on.initialState
        var previous = on.initialState
        for token in reference[..<half] {
            let next = try #require(on.nextState(state: confirmed, tokenID: token))
            previous = confirmed
            confirmed = next
        }
        // The replay, as the sampler's configure() rebuilds a row on the same
        // instance (TokenConstraintSamplerV2: nextState from the initial state
        // over the row's output tokens): it reaches the same state, and its
        // prepares are idempotent (every memo is already filled).
        let beforeReplay = on.internedStateCountForTesting
        let envelopesBeforeReplay = on.envelopeCountForTesting
        var replayed = on.initialState
        for token in reference[..<half] {
            replayed = try #require(on.nextState(state: replayed, tokenID: token))
        }
        #expect(replayed == confirmed)
        #expect(on.internedStateCountForTesting == beforeReplay, "the replay interned a state")
        #expect(on.envelopeCountForTesting == envelopesBeforeReplay, "the replay built an envelope")
        var emitted = Array(reference[..<half])
        for step in half ..< maxTokens {
            let budget = maxTokens - step
            let interned = on.internedStateCountForTesting
            let speculative = on.allowedTokenIDs(state: previous, remainingTokens: budget)
            _ = on.maskCacheKey(state: previous, remainingTokens: budget)
            var token = speculative.isEmpty ? nil : Self.draw(speculative, step: step, seed: seed)
            if confirmed != previous || token == nil {
                let exact = on.allowedTokenIDs(state: confirmed, remainingTokens: budget)
                _ = on.maskCacheKey(state: confirmed, remainingTokens: budget)
                guard !exact.isEmpty else { break }
                token = Self.draw(exact, step: step, seed: seed)
            }
            #expect(on.internedStateCountForTesting == interned, "seed \(seed) step \(step)")
            let drawn = try #require(token)
            emitted.append(drawn)
            let next = try #require(on.nextState(state: confirmed, tokenID: drawn))
            if next == -1 { break }
            previous = confirmed
            confirmed = next
        }
        #expect(emitted == reference, "seed \(seed)")
    }

    // MARK: - Gemma `none` with tools

    @Test func theNoToolGrammarKeysByStateWithTheSameSets() throws {
        let on = GemmaNoToolTokenConstraint(maxTokens: 32, vocabulary: try Self.vocabulary(), masksEnabled: true)
        let off = GemmaNoToolTokenConstraint(maxTokens: 32, vocabulary: try Self.vocabulary(), masksEnabled: false)
        #expect(on.allowsChainedDecode && !off.allowsChainedDecode)
        var stateOn = on.initialState
        var stateOff = off.initialState
        var keyed: [Int: [Int]] = [:]
        // Plain text, a lone '<', then a forbidden marker's prefix.
        for token in Self.ascii("Hi <b> <|tool_ca") {
            for budget in [1, 5, 32] {
                let allowed = on.allowedTokenIDs(state: stateOn, remainingTokens: budget)
                #expect(allowed == off.allowedTokenIDs(state: stateOff, remainingTokens: budget))
                if let key = on.maskCacheKey(state: stateOn, remainingTokens: budget) {
                    if let seen = keyed[key] { #expect(seen == allowed, "key \(key)") } else { keyed[key] = allowed }
                }
                #expect(off.maskCacheKey(state: stateOff, remainingTokens: budget) == nil)
            }
            #expect(on.maskCacheKey(state: stateOn, remainingTokens: 0) == nil)
            stateOn = try #require(on.nextState(state: stateOn, tokenID: token))
            stateOff = try #require(off.nextState(state: stateOff, tokenID: token))
            #expect(stateOn == stateOff)
        }
        #expect(keyed.count > 1, "more than one prefix state was keyed")
    }

    // MARK: - Qwen4 native framing

    static func qwen4(_ on: Bool) throws -> Qwen4NativeToolConstraint {
        let pieces = ["<eos>", "<tool_call>", "<function=add><parameter=a>", "7",
                      "</parameter></function></tool_call>", "</think>", "<think>", "plain", "\n", "x>y"]
        return try Qwen4NativeToolConstraint(
            mode: .required, maxTokens: 32,
            vocabulary: Qwen4ToolFramingVocabulary(pieces: pieces.map(Optional.some), stopTokenIDs: [0]),
            nativePrefix: "<think>", allowsParallel: false, allowedToolNames: ["add"], masksEnabled: on)
    }

    /// Reasoning, its close, a call header, an opaque payload and the frame's
    /// close: the same sets on and off, no state from a lookup, and the one
    /// key only where every '>' token leaves the opaque span open.
    @Test func theQwen4FramingKeysOnlyItsOpenOpaqueSpans() throws {
        let on = try Self.qwen4(true)
        let off = try Self.qwen4(false)
        #expect(on.allowsChainedDecode && !off.allowsChainedDecode)
        var stateOn = 0
        var stateOff = 0
        var keyed: [Int: [Int]] = [:]
        for token in [7, 8, 7, 5, 1, 2, 3, 4] {
            let created = on.stateCountForTesting
            for budget in [1, 16] {
                let allowed = on.allowedTokenIDs(state: stateOn, remainingTokens: budget)
                #expect(allowed == off.allowedTokenIDs(state: stateOff, remainingTokens: budget))
                if let key = on.maskCacheKey(state: stateOn, remainingTokens: budget) {
                    if let seen = keyed[key] { #expect(seen == allowed, "key \(key)") } else { keyed[key] = allowed }
                }
                #expect(off.maskCacheKey(state: stateOff, remainingTokens: budget) == nil)
            }
            #expect(on.stateCountForTesting == created, "a lookup created a state")
            stateOn = try #require(on.nextState(state: stateOn, tokenID: token))
            stateOff = try #require(off.nextState(state: stateOff, tokenID: token))
        }
        #expect(!keyed.isEmpty, "the reasoning span was keyed")
    }
}

#endif
