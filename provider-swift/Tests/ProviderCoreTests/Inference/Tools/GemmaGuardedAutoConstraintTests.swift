import Foundation
import MLXLMCommon
import MLXLMServer
import Testing
@testable import ProviderCore

struct GemmaGuardedAutoConstraintTests {
    private typealias F = StrictToolFixture
    private typealias T = GemmaPieceTestTokenizer
    private static let handle = TokenizerHandle(T(), toolConstraintContractVerified: true)
    private static let tools = #"""
    [{"type":"function","function":{"name":"read","parameters":{"type":"object",
      "properties":{"path":{"type":"string"}},"required":["path"]}}}]
    """#
    private static let body = F.body(tools: tools, model: "gemma-4-26b-qat-4bit")

    private func selected(_ mode: GemmaOrphanCallGuard.Mode, grammar: Bool = true,
                          body: String = Self.body, pair: Bool = false, native: Bool = false,
                          logprobs: Bool = false, budget: Int = 512, handle: TokenizerHandle = Self.handle)
        throws -> (any CBv2TokenConstraint)? {
        let (request, prepared) = try F.prepared(body, modelType: "gemma4")
        return MultiModelBatchSchedulerEngine.gemmaAutoConstraint(
            prepared: prepared, request: request, tokenizer: handle, modelType: "gemma4",
            maxTokens: budget, stopTokenIDs: [1, 50, 106], logprobs: logprobs,
            servesDistributedPair: pair, tracksNativeShutdown: native, logitsWidth: T.vocabularySize,
            cacheScope: "gemma-test", orphanMode: mode, grammarEnabled: grammar)
    }

    @Test func schedulerSelectionAndIndependentRollback() throws {
        for guardEnabled in [false, true] {
            try ToolCallSchemaGuard.$enabled.withValue(guardEnabled) {
                for mode in [GemmaOrphanCallGuard.Mode.on, .strict, .off] {
                    for grammar in [false, true] {
                        let result = try selected(mode, grammar: grammar)
                        if mode == .off {
                            if grammar { #expect(result is GemmaAutoToolConstraint) }
                            else { #expect(result == nil) }
                        } else if guardEnabled && grammar {
                            #expect(result is GemmaGuardedAutoConstraint)
                        } else {
                            #expect((result as? GemmaOrphanCallGuardConstraint)?.guardMode == mode)
                        }
                        #expect(try selected(mode, grammar: grammar, pair: true) == nil)
                        #expect(try selected(mode, grammar: grammar, native: true) == nil)
                    }
                }
            }
        }
    }

    @Test func fastPathRollbackIsForwarded() {
        let key = GemmaToolFastPath.environmentKey
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        if ProcessInfo.processInfo.environment[key] == nil { #expect(GemmaToolFastPath.enabled) }
    }

    @Test func guardedStringsRemainTargetOnly() throws {
        let prefix = T().encode(text: #"<|tool_call>call:read{path:<|"|>abc"#, addSpecialTokens: false)
        for mode in [GemmaOrphanCallGuard.Mode.on, .strict] {
            let c = try #require(try selected(mode) as? GemmaGuardedAutoConstraint)
            let resumed = try c.continuing(after: prefix, maxTokens: 128)
            let state = resumed.initialState
            let before = resumed.allowedTokenIDs(state: state, remainingTokens: 128)
            #expect(!resumed.isFreeSpan(state: state))
            for token in [T.id("x"), T.id("▁hello")] {
                #expect(!resumed.isFreeSpanContinuation(state: state, tokenID: token))
                #expect(before.maskContains(token))
                #expect(resumed.nextState(state: state, tokenID: token) != nil)
            }
            for token in [-1, 1, 48, 49, 50, 52, 106, T.id("<"), T.id("é"), 262_144] {
                #expect(!resumed.isFreeSpanContinuation(state: state, tokenID: token))
            }
            #expect(resumed.allowedTokenIDs(state: state, remainingTokens: 1) == before)
        }
    }

    @Test func schedulerDeclinesAndPreservesFallback() throws {
        let strict = Self.body.replacingOccurrences(of: #""name":"read""#, with: #""name":"read","strict":true"#)
        let penalty = String(Self.body.dropLast()) + #", "frequency_penalty":0.1}"#
        let stop = String(Self.body.dropLast()) + #", "stop":["end"]}"#
        for mode in [GemmaOrphanCallGuard.Mode.on, .strict] {
            #expect(try selected(mode, body: strict) is GemmaGuardedAutoConstraint)
            #expect(try selected(mode, body: penalty) is GemmaAutoToolConstraint)
            for result in try [selected(mode, logprobs: true), selected(mode, body: stop),
                               selected(mode, budget: 1), selected(mode, handle: TokenizerHandle(T()))] {
                #expect((result as? GemmaOrphanCallGuardConstraint)?.guardMode == mode)
            }
            #expect(try selected(mode, body: F.body(tools: Self.tools, choice: #""required""#)) == nil)
        }
        #expect(try selected(.off, logprobs: true) == nil)
    }

    @Test func parallelByteSplitMarkersAndSpeculativeMasks() throws {
        let body = T().encode(text: #"call:read{path:<|"|>a<|"|>}"#, addSpecialTokens: false)
        let open = "<|tool_call>".utf8.map(T.byteFallback)
        let close = "<tool_call|>".utf8.map(T.byteFallback)
        for mode in [GemmaOrphanCallGuard.Mode.on, .strict] {
            let c = try #require(try selected(mode) as? GemmaGuardedAutoConstraint)
            let first = [48] + body
            let splitOpen = first + [49] + open + body + [49]
            let splitClose = first + close
            for path in [splitOpen, splitClose, splitClose + [48] + body + [49]] {
                var state = c.initialState
                for id in path {
                    let mask = c.allowedTokenIDs(state: state, remainingTokens: 512)
                    let key = c.maskCacheKey(state: state, remainingTokens: 512)
                    #expect(c.allowsChainedDecode && !c.allowsSpeculativeGrammarPreview)
                    #expect(c.maskCacheKey(state: state, remainingTokens: 1) == key)
                    #expect(c.allowedTokenIDs(state: state, remainingTokens: 1) == mask)
                    if !mask.maskContains(50) { #expect(c.nextState(state: state, tokenID: 50) == nil) }
                    try #require(mask.maskContains(id))
                    state = try #require(c.nextState(state: state, tokenID: id))
                }
                #expect(c.allowedTokenIDs(state: state, remainingTokens: 1).maskContains(50))
                #expect(c.nextState(state: state, tokenID: 50) == -1)
                #expect(c.nextState(state: state, tokenID: 49) == nil)
            }
        }
    }

    @Test func orphanMasksGrammarAndContinuation() throws {
        let text = T().encode(text: #"<|tool_call>call:read{path:<|"|>a<|"|>}<tool_call|>"#, addSpecialTokens: false)
        for mode in [GemmaOrphanCallGuard.Mode.on, .strict] {
            let c = try #require(try selected(mode) as? GemmaGuardedAutoConstraint)
            let idle = c.initialState
            let mask = c.allowedTokenIDs(state: idle, remainingTokens: 512)
            #expect(!c.leavesUnmasked(state: idle))
            #expect(!mask.maskContains(49))
            #expect(c.nextState(state: idle, tokenID: 49) == nil)
            #expect(mask.maskContains(50) == (mode == .on))
            #expect(c.isFreeSpan(state: idle))
            for id in [48, 49, 50, 1, 106] { #expect(!c.isFreeSpanContinuation(state: idle, tokenID: id)) }
            let afterExit = try c.continuing(after: [100, T.id("thought"), 101], maxTokens: 400)
            #expect(afterExit.maxTokens == 400 && afterExit.initialState == idle)
            #expect(afterExit.allowedTokenIDs(state: idle, remainingTokens: 400) == mask)
            var state = idle
            for (i, token) in text.enumerated() {
                let ids = c.allowedTokenIDs(state: state, remainingTokens: 512 - i)
                if i == 1 {
                    #expect(!ids.maskContains(50) && !ids.maskContains(T.id("x")))
                    #expect(!c.isFreeSpan(state: state))
                }
                try #require(ids.maskContains(token))
                state = try #require(c.nextState(state: state, tokenID: token))
                if i == 6 {
                    let resumed = try c.continuing(after: Array(text.prefix(i + 1)), maxTokens: 123)
                    #expect(resumed.initialState == state && resumed.maxTokens == 123)
                }
            }
            let closed = c.allowedTokenIDs(state: state, remainingTokens: 20)
            #expect(!closed.maskContains(49) && closed.maskContains(50))
            #expect(c.nextState(state: state, tokenID: 50) == -1)
            #expect(throws: (any Error).self) { try c.continuing(after: [49], maxTokens: 20) }
            let (request, prepared) = try F.prepared(Self.body, modelType: "gemma4")
            let exit = GenerationLoopExitThinking(openMarker: "<|channel>", closeMarker: "<channel|>",
                exitTokens: [101], exitText: "<channel|>", startsInside: false, record: GenerationLoopExitRecord())
            let loop = GenerationLoopGuardPolicy.resolve(modelType: "gemma4", request: request, prepared: prepared,
                tokenConstraint: c, setting: .modelTypes(["gemma4"]), exitThinking: exit)
            #expect(loop?.exitThinking != nil)
        }
    }
}
