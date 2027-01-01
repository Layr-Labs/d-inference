// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// Single ASCII bytes, Gemma 4's call tokens, and pieces of many bytes: words,
/// runs of spaces, punctuation that crosses a string's end, UTF-8 characters
/// whole and as byte tokens.
private struct ScanTestTokenizer: MLXLMCommon.Tokenizer {
    static let pieces: [String] = {
        var all = (0 ..< 128).map { String(UnicodeScalar(UInt8($0))) }
        all += ["<eos>", "<|tool_call>", "<tool_call|>", "<|\"|>"]
        all += (2 ... 31).map { String(repeating: " ", count: $0) }
        all += ["be", "best", " best", " mechanical", " keyboards", " 2026", "query", "city", "reddit", ".com", "SKU", "SKU-", "KU-1",
                "12", "123", "123456", "0000000", "true", "false", "null", "day", "week", "month", "year", "any", "num_results",
                ":", ",", "},", "}}", "],", "\":", "\",\"", ":<", "<|", "|>", "<|\"", "-0", "1.", "e+", "2026-12-22", "T00:", "@example.com", "https://"]
        all += ["é", "日本", "日本語のキーボード", "👩‍👧", "e\u{301}", "ß", "…"]
        all += [0xE2, 0x80, 0xA6, 0xF0, 0x9F, 0x91, 0xC3, 0xA9, 0xED, 0xA0].map { String(format: "<0x%02X>", $0) }
        var seen = Set<String>()
        return all.filter { seen.insert($0).inserted }
    }()
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { text.utf8.map(Int.init) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { tokenIds.map { convertIdToToken($0) ?? "" }.joined() }
    func convertTokenToId(_ token: String) -> Int? { Self.pieces.firstIndex(of: token) }
    func convertIdToToken(_ id: Int) -> String? { Self.pieces.indices.contains(id) ? Self.pieces[id] : nil }
    let bosToken: String? = nil
    let eosToken: String? = "<eos>"
    let unknownToken: String? = nil
    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { [] }
}

/// `DARKBLOOM_GEMMA_FORCED_CALL_SCAN` (`GemmaForcedCallScan`): a forced call's
/// allowed tokens from one pass over the vocabulary per state, equal to those
/// of the walk of every token.
@Suite("Gemma forced calls: one pass over the vocabulary, the same tokens")
struct GemmaForcedCallScanTests {
    static let tokenizer = TokenizerHandle(ScanTestTokenizer(), toolConstraintContractVerified: true)
    static let eos = 128

    /// The tool whose forced call stalled an engine step for more than 30 s.
    static let search = #"{"type":"object","properties":{"query":{"type":"string","minLength":1,"maxLength":400},"num_results":{"type":"integer","minimum":1,"maximum":10,"default":5},"recency":{"type":"string","enum":["day","week","month","year","any"]},"include_domains":{"type":"array","items":{"type":"string"},"maxItems":5},"safe_search":{"type":"boolean"},"language":{"type":["string","null"]}},"required":["query"],"additionalProperties":false}"#
    static let schemas: [String: String] = [
        "search": search,
        "open string": #"{"type":"object","properties":{"city":{"type":"string"},"unit":{"type":"string","enum":["c","f"]}},"required":["city"],"additionalProperties":false}"#,
        "pattern": #"{"type":"object","properties":{"product_id":{"type":"string","pattern":"^SKU-[0-9]{6}$"},"quantity":{"type":"integer","minimum":1,"maximum":99},"gift_wrap":{"type":"boolean"},"options":{"type":"object","additionalProperties":{"type":"string"}}},"required":["product_id","quantity"],"additionalProperties":false}"#,
        "short string": #"{"type":"object","properties":{"code":{"type":"string","minLength":2,"maxLength":5},"ratio":{"type":"number"}},"required":["code","ratio"],"additionalProperties":false}"#,
        "formats": #"{"type":"object","properties":{"at":{"type":"string","format":"date-time"},"to":{"type":"string","format":"email"},"id":{"type":"string","format":"uuid"}},"required":["at"],"additionalProperties":false}"#,
        "bounded string": #"{"type":"object","properties":{"text":{"type":"string","minLength":3,"maxLength":300}},"required":["text"],"additionalProperties":false}"#,
        "bounded pattern": #"{"type":"object","properties":{"slug":{"type":"string","pattern":"^[a-z0-9-]+$","minLength":3,"maxLength":60}},"required":["slug"],"additionalProperties":false}"#,
        "nested": #"{"type":"object","properties":{"items":{"type":"array","items":{"type":"object","properties":{"name":{"type":"string","maxLength":40},"tags":{"type":"array","items":{"type":"string"}}},"required":["name"],"additionalProperties":false},"minItems":1,"maxItems":3},"note":{"type":["string","null"]}},"required":["items"],"additionalProperties":false}"#,
    ]

    /// Where a grammar's tables come from.
    enum Start: String, CaseIterable { case fresh, seed, seedWithSmallBudget }

    static func constraint(
        _ parameters: String, scan: Bool, masks: Bool = false, maxTokens: Int, start: Start = .fresh
    ) throws -> GemmaToolCallTokenConstraint {
        let json = #"{"model":"gemma-4-26b-qat-4bit","max_tokens":64,"tool_choice":"required","messages":[{"role":"user","content":"Go."}],"tools":[{"type":"function","function":{"name":"web_search","parameters":"#
            + parameters + "}}]}"
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        let compiled = try #require(try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4_text").compiledTools)
        let vocabulary = try tokenizer.gemmaVocabulary(stopTokenIDs: [eos])
        if start == .fresh {
            return try GemmaToolCallTokenConstraint(
                mode: .required, tools: compiled, allowsParallel: false, maxTokens: maxTokens,
                vocabulary: vocabulary, masksEnabled: masks, forcedScan: scan)
        }
        let seed = try GemmaToolCallTokenConstraint.compileSeed(
            tools: compiled, allowsParallel: false, vocabulary: vocabulary, masksEnabled: masks,
            minimumBudget: start == .seed ? maxTokens : 4_096, forcedScan: scan)
        return try GemmaToolCallTokenConstraint(
            mode: .required, seed: seed, maxTokens: maxTokens, vocabulary: vocabulary, masksEnabled: masks, forcedScan: scan)
    }

    #if DEBUG
    /// Along walks of drawn tokens, every lookup gives the walk's result: the
    /// tokens in their order at every budget where they can change (around the
    /// plan's length, around the envelope's and at the ends), whether a mask may
    /// be reused, the next states' contents, and the shortest way out.
    @Test(arguments: Self.schemas.keys.sorted(), Start.allCases)
    func theScanAllowsExactlyTheTokensOfTheWalk(_ name: String, _ start: Start) throws {
        let schema = try #require(Self.schemas[name])
        for (seed, masks) in [(1, false), (2, true), (3, false), (4, true), (5, false)] {
            let maxTokens = start == .seedWithSmallBudget ? 90 : 220
            let scan = try Self.constraint(schema, scan: true, masks: masks, maxTokens: maxTokens, start: start)
            let walk = try Self.constraint(schema, scan: false, masks: masks, maxTokens: maxTokens, start: start)
            var a = scan.initialState, b = walk.initialState, random = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15
            func next(_ bound: Int) -> Int {
                random ^= random << 13; random ^= random >> 7; random ^= random << 17
                return Int(random % UInt64(bound))
            }
            var ended = false
            for step in 0 ..< maxTokens {
                let remaining = maxTokens - step, at = "\(name) \(start) seed \(seed) masks \(masks) step \(step)"
                try #require(scan.stateContentForTesting(a) == walk.stateContentForTesting(b), "\(at)")
                let lengths = try #require(walk.lengthsForTesting(b)), mine = try #require(scan.lengthsForTesting(a))
                try #require(lengths == mine, "\(at)")
                let (l, e) = lengths
                for budget in Set([1, l - 1, l, l + 1, l + 2, e - 1, e, e + 1, remaining / 2, remaining, 16_384]) where budget > 0 {
                    try #require(scan.allowedTokenIDs(state: a, remainingTokens: budget)
                        == walk.allowedTokenIDs(state: b, remainingTokens: budget), "\(at) budget \(budget)")
                    try #require((scan.maskCacheKey(state: a, remainingTokens: budget) == nil)
                        == (walk.maskCacheKey(state: b, remainingTokens: budget) == nil), "\(at) budget \(budget)")
                }
                let shortest = scan.shortestCompletionFirstToken(state: a)
                try #require(shortest == walk.shortestCompletionFirstToken(state: b), "\(at)")
                try #require(scan.unbudgetedAllowedTokenIDs(state: a) == walk.unbudgetedAllowedTokenIDs(state: b), "\(at)")
                for token in [0, 34, 44, 60, 125, 129, 130, 131, Self.eos, next(ScanTestTokenizer.pieces.count)] {
                    let x = scan.nextState(state: a, tokenID: token), y = walk.nextState(state: b, tokenID: token)
                    try #require((x == nil) == (y == nil) && (x == -1) == (y == -1), "\(at) token \(token)")
                    if let x, let y, x >= 0 { try #require(scan.stateContentForTesting(x) == walk.stateContentForTesting(y), "\(at) token \(token)") }
                }
                let allowed = scan.allowedTokenIDs(state: a, remainingTokens: remaining)
                // Mostly free draws; now and then the shortest way on, so values end and the next one begins.
                let token = next(4) == 0 ? try #require(shortest) : try #require(allowed.isEmpty ? nil : allowed[next(allowed.count)])
                let stateA = try #require(scan.nextState(state: a, tokenID: token)), stateB = try #require(walk.nextState(state: b, tokenID: token))
                try #require((stateA == -1) == (stateB == -1), "\(at)")
                if stateA == -1 { ended = true; break }
                (a, b) = (stateA, stateB)
            }
            #expect(ended, "\(name): the budget must end the call")
        }
    }

    /// With masks on, a lookup at a confirmed state creates no state, tight budgets included.
    @Test(arguments: Self.schemas.keys.sorted())
    func aLookupAtAConfirmedStateCreatesNone(_ name: String) throws {
        let grammar = try Self.constraint(try #require(Self.schemas[name]), scan: true, masks: true, maxTokens: 120)
        var state = grammar.initialState
        for step in 0 ..< 60 {
            let states = grammar.internedStateCountForTesting
            for budget in 1 ... 40 { _ = grammar.allowedTokenIDs(state: state, remainingTokens: budget) }
            let allowed = grammar.allowedTokenIDs(state: state, remainingTokens: 120 - step)
            #expect(grammar.internedStateCountForTesting == states, "\(name) step \(step)")
            guard let next = grammar.nextState(state: state, tokenID: allowed[(step * 7919) % allowed.count]), next >= 0 else { break }
            state = next
        }
    }

    /// With room for the wide lists of two states, every lookup gives what it gives with all
    /// of them kept, also where an answer comes back to a state whose lists were dropped.
    @Test(arguments: Self.schemas.keys.sorted(), [false, true])
    func droppedListsAreBuiltAgainTheSame(_ name: String, _ masks: Bool) throws {
        let schema = try #require(Self.schemas[name])
        func narrow<Value>(_ body: () throws -> Value) rethrows -> Value {
            try GemmaToolCallTokenConstraint.$wideStateLimit.withValue(2) {
                try GemmaToolCallTokenConstraint.$wideListTokens.withValue(8, operation: body)
            }
        }
        let all = try Self.constraint(schema, scan: true, masks: masks, maxTokens: 400)
        let few = try narrow { try Self.constraint(schema, scan: true, masks: masks, maxTokens: 400) }
        var (a, b) = (all.initialState, few.initialState), seen: [(all: Int, few: Int)] = []
        var random: UInt64 = 0x9E37_79B9_7F4A_7C15, cameBack = 0
        func next(_ bound: Int) -> Int {
            random ^= random << 13; random ^= random >> 7; random ^= random << 17
            return Int(random % UInt64(bound))
        }
        for step in 0 ..< 300 {
            seen.append((a, b))
            // This state, and one the answer has left.
            for (x, y) in [(a, b), seen[next(seen.count)]] {
                if y != b { cameBack += 1 }
                for budget in [400 - step, 20, 4_096] {
                    let tokens = narrow { few.allowedTokenIDs(state: y, remainingTokens: budget) }
                    try #require(tokens == all.allowedTokenIDs(state: x, remainingTokens: budget), "step \(step)")
                }
                let pure = narrow { few.pureAllowedTokenIDs(state: y) }
                try #require(pure == all.pureAllowedTokenIDs(state: x), "step \(step)")
                #expect(narrow { few.wideListsForTesting } <= 6, "step \(step)")
            }
            let allowed = all.allowedTokenIDs(state: a, remainingTokens: 400 - step)
            let shortest = try #require(all.shortestCompletionFirstToken(state: a))
            let token = next(3) == 0 ? shortest : allowed[next(allowed.count)]
            let onwards = try #require(all.nextState(state: a, tokenID: token))
            let beside = try #require(narrow { few.nextState(state: b, tokenID: token) })
            try #require((onwards == -1) == (beside == -1), "step \(step)")
            if onwards == -1 { break }
            try #require(all.stateContentForTesting(onwards) == few.stateContentForTesting(beside))
            (a, b) = (onwards, beside)
        }
        #expect(cameBack > 0)
    }

    /// The stall: after a `<` in a text field, which could open the closing
    /// mark, nearly every token is still allowed but none stays in its state,
    /// so the walk read each of them byte by byte. The scan walks only the
    /// tokens it picks for the way out.
    @Test func theFirstAngleBracketInATextWalksNoVocabulary() throws {
        func walks(scan: Bool) throws -> Int {
            let grammar = try Self.constraint(Self.search, scan: scan, maxTokens: 1_536)
            var state = grammar.initialState
            for piece in ["<|tool_call>"] + "call:web_search{query:".map(String.init) + ["<|\"|>", "a", "<"] {
                let token = try #require(ScanTestTokenizer().convertTokenToId(piece))
                try #require(grammar.allowedTokenIDs(state: state, remainingTokens: 1_500).contains(token), "\(piece)")
                state = try #require(grammar.nextState(state: state, tokenID: token))
            }
            let before = grammar.tokenWalksForTesting
            #expect(grammar.allowedTokenIDs(state: state, remainingTokens: 1_500).count > ScanTestTokenizer.pieces.count / 2)
            return grammar.tokenWalksForTesting - before
        }
        let walk = try walks(scan: false), scan = try walks(scan: true)
        #expect(walk >= ScanTestTokenizer.pieces.count, "walk \(walk), scan \(scan), vocabulary \(ScanTestTokenizer.pieces.count)")
        #expect(scan < 20, "walk \(walk), scan \(scan), vocabulary \(ScanTestTokenizer.pieces.count)")
    }
    #endif

    @Test func theSwitchIsOnUnlessZeroAndReachesTheLaunchdJob() {
        #expect(GemmaForcedCallScan.environmentKey == "DARKBLOOM_GEMMA_FORCED_CALL_SCAN")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(GemmaForcedCallScan.environmentKey))
        #expect(GemmaForcedCallScan.isEnabled == (ProcessInfo.processInfo.environment[GemmaForcedCallScan.environmentKey] != "0"))
    }
}
