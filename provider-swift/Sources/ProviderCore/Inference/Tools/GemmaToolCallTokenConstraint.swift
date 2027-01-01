// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon

/// `DARKBLOOM_GEMMA_FORCED_CALL_SCAN`: on unless `0`. A forced Gemma call's
/// grammar reads the vocabulary once per state, sharing byte transitions
/// (`GemmaToolCallTokenConstraint.scannedEnvelopeUnlocked`), instead of walking
/// every token by itself. The allowed tokens are the same. The first `<` in a
/// text field, which could open the closing mark, held the walk past the 30 s
/// step watchdog, which ends every request of the model.
enum GemmaForcedCallScan {
    static let environmentKey = "DARKBLOOM_GEMMA_FORCED_CALL_SCAN"
    static let isEnabled = ProcessInfo.processInfo.environment[environmentKey] != "0"
}

final class GemmaToolCallTokenConstraint: CBv2TokenConstraint, @unchecked Sendable {
    let mode: CBv2TokenConstraintMode
    let maxTokens: Int
    let fallbackTokenID: Int
    let initialState: Int

    private let nfa: GemmaByteNFA
    private let vocabulary: GemmaTokenVocabulary
    private let lock = NSLock()
    private var dfaStates: [[Int]] = []
    private var dfaIndex: [String: Int] = [:]
    private var transitionCache: [UInt64: Int] = [:]
    private var invalidTransitions = Set<UInt64>()
    private var allowedCache: [Int: [Int]] = [:]
    /// `pureAllowedTokenIDs`'s memo, per state. Never interns a state.
    private var pureAllowedCache: [Int: [Int]] = [:]
    fileprivate struct CompletionPlan: Sendable {
        let firstToken: Int
        let length: Int
    }
    fileprivate struct ViabilityEnvelope: Sendable {
        let tokens: [Int]
        let requiredRemaining: Int
        /// For each of `tokens`, how many more its shortest completion needs
        /// after it (0 for a stop token); nil where the walk built it.
        var remainingAfter: [Int32]? = nil
    }
    private var completionCache: [Int: CompletionPlan] = [:]
    private var impossibleCompletionStates = Set<Int>()
    private var viabilityEnvelopeCache: [Int: ViabilityEnvelope] = [:]
    /// The states whose lists of allowed tokens hold much of the vocabulary, oldest first.
    /// Past `wideStateLimit` the oldest one's go: built again, they are the same.
    private var wideStates: [Int] = []
    @TaskLocal static var wideStateLimit = 32
    @TaskLocal static var wideListTokens = 1_024
    /// Per state, the bytes that lead from it back to itself
    /// (`selfLoopBytesUnlocked`). A token of those bytes alone stays in the
    /// state, read without an NFA walk: a format value's loops (a URI path,
    /// an email's labels) admit most of the vocabulary at every position.
    private var selfLoopCache: [Int: [Bool]] = [:]
    /// `ToolConstraintMasks`, read when the request's constraint is built.
    private let masksEnabled: Bool
    private let fastScan = ToolCallSchemaGuard.isEnabled
    private let forcedScan: Bool
    /// Per state, `completionPlanUnlocked`'s next step (nil where none gets
    /// closer to the end). It depends on the state alone, never on a budget.
    private var planStepCache: [Int: (token: Int, next: Int)?] = [:]

    /// Immutable compiled NFA and state-0 seed tables for a tool-schema set and
    /// vocabulary. Every field is a Swift value type, so `ToolConstraintFactory`
    /// can cache `CompiledSeed` across requests while each request builds a
    /// fresh, isolated `GemmaToolCallTokenConstraint` in O(1) via CoW with zero
    /// cross-request lock contention, zero unbounded state accumulation, and
    /// exact `minCompletionLength <= maxTokens` validation.
    struct CompiledSeed: Sendable {
        fileprivate let nfa: GemmaByteNFA
        fileprivate let initialClosure: [Int]
        fileprivate let initialStateKey: String
        fileprivate let dfaStates: [[Int]]
        fileprivate let dfaIndex: [String: Int]
        fileprivate let transitionCache: [UInt64: Int]
        fileprivate let invalidTransitions: Set<UInt64>
        fileprivate let allowedCache: [Int: [Int]]
        fileprivate let completionCache: [Int: CompletionPlan]
        fileprivate let impossibleCompletionStates: Set<Int>
        fileprivate let viabilityEnvelopeCache: [Int: ViabilityEnvelope]
        fileprivate let masksPrepared: Bool
        fileprivate let envelopeRequiredRemaining: Int
        let minCompletionLength: Int

        // Bound retained payload, not transient compilation. Charge dictionary
        // entries separately from their variable-size buffers and strings.
        var fitsCacheBudget: Bool {
            var bytes = nfa.nodes.count * (MemoryLayout<GemmaByteNFA.Node>.stride + 16)
            for node in nfa.nodes {
                bytes += node.epsilon.count * 8 + node.edges.count * MemoryLayout<GemmaByteNFA.Edge>.stride
            }
            bytes += (transitionCache.count + invalidTransitions.count + completionCache.count
                + impossibleCompletionStates.count + dfaIndex.count + allowedCache.count
                + viabilityEnvelopeCache.count) * 64
            for key in dfaIndex.keys { bytes += key.utf8.count }
            for state in dfaStates { bytes += state.count * 8 + 24 }
            for ids in allowedCache.values { bytes += ids.count * 8 }
            for plan in viabilityEnvelopeCache.values {
                bytes += plan.tokens.count * 8 + (plan.remainingAfter?.count ?? 0) * 4
            }
            return bytes <= 1 << 20
        }
    }

    /// Maximum completion-path budget used when building a reusable seed.
    private static let seedBudgetFloor = 16_384

    static func compileSeed(
        tools: [CompiledToolSchema],
        allowsParallel: Bool,
        vocabulary: GemmaTokenVocabulary,
        masksEnabled: Bool,
        minimumBudget: Int = 1, autoPlanning: Bool = false,
        forcedScan: Bool = GemmaForcedCallScan.isEnabled, compactsOversized: Bool = false
    ) throws -> CompiledSeed {
        let seedBudget = max(seedBudgetFloor, minimumBudget)
        let proto = try GemmaToolCallTokenConstraint(
            mode: .required,
            tools: tools,
            allowsParallel: allowsParallel,
            maxTokens: seedBudget,
            vocabulary: vocabulary,
            masksEnabled: masksEnabled, autoPlanning: autoPlanning, forcedScan: forcedScan,
            compactsOversized: compactsOversized)
        let minLength = proto.completionCache[0]?.length ?? 1
        let envelopeRequired = proto.viabilityEnvelopeCache[0]?.requiredRemaining ?? 0
        let initialClosure = proto.dfaStates[0]
        return CompiledSeed(
            nfa: proto.nfa,
            initialClosure: initialClosure,
            initialStateKey: Self.stateKey(initialClosure),
            dfaStates: proto.dfaStates,
            dfaIndex: proto.dfaIndex,
            transitionCache: proto.transitionCache,
            invalidTransitions: proto.invalidTransitions,
            allowedCache: proto.allowedCache,
            completionCache: proto.completionCache,
            impossibleCompletionStates: proto.impossibleCompletionStates,
            viabilityEnvelopeCache: proto.viabilityEnvelopeCache,
            masksPrepared: masksEnabled,
            envelopeRequiredRemaining: envelopeRequired,
            minCompletionLength: minLength)
    }

    init(
        mode: ToolConstraintMode,
        seed: CompiledSeed,
        maxTokens: Int,
        vocabulary: GemmaTokenVocabulary,
        masksEnabled: Bool = ToolConstraintMasks.isEnabled,
        forcedScan: Bool = GemmaForcedCallScan.isEnabled
    ) throws {
        self.masksEnabled = masksEnabled
        self.forcedScan = forcedScan
        switch mode {
        case .required:
            self.mode = .required
        case .named:
            self.mode = .named
        case .none, .auto:
            throw ToolConstraintSchemaError.invalid(
                "Gemma tool-call grammar requires required or named mode")
        }
        guard maxTokens > 0, seed.minCompletionLength <= maxTokens else {
            throw ToolConstraintSchemaError.invalid(
                "max_tokens is too small to complete the constrained tool envelope")
        }
        self.maxTokens = maxTokens
        self.vocabulary = vocabulary
        self.fallbackTokenID = vocabulary.fallbackTokenID
        self.nfa = seed.nfa
        self.initialState = 0
        let canReusePreparedTables =
            (!masksEnabled && !seed.masksPrepared)
            || (masksEnabled && seed.masksPrepared && seed.envelopeRequiredRemaining <= maxTokens)
        if canReusePreparedTables {
            self.dfaStates = seed.dfaStates
            self.dfaIndex = seed.dfaIndex
            self.transitionCache = seed.transitionCache
            self.invalidTransitions = seed.invalidTransitions
            self.allowedCache = seed.allowedCache
            self.completionCache = seed.completionCache
            self.impossibleCompletionStates = seed.impossibleCompletionStates
            self.viabilityEnvelopeCache = seed.viabilityEnvelopeCache
        } else {
            self.dfaStates = [seed.initialClosure]
            self.dfaIndex = [seed.initialStateKey: 0]
            guard let plan = completionPlanUnlocked(from: 0), plan.length <= maxTokens else {
                throw ToolConstraintSchemaError.invalid(
                    "max_tokens is too small to complete the constrained tool envelope")
            }
            if masksEnabled { prepareUnlocked(0) }
        }
    }

    init(
        mode: ToolConstraintMode,
        tools: [CompiledToolSchema],
        allowsParallel: Bool,
        maxTokens: Int,
        vocabulary: GemmaTokenVocabulary,
        masksEnabled: Bool = ToolConstraintMasks.isEnabled, autoPlanning: Bool = false,
        forcedScan: Bool = GemmaForcedCallScan.isEnabled, compactsOversized: Bool = false
    ) throws {
        self.masksEnabled = masksEnabled
        self.forcedScan = forcedScan
        switch mode {
        case .required:
            self.mode = .required
        case .named:
            self.mode = .named
        case .none, .auto:
            throw ToolConstraintSchemaError.invalid(
                "Gemma tool-call grammar requires required or named mode")
        }
        self.maxTokens = maxTokens
        self.vocabulary = vocabulary
        self.fallbackTokenID = vocabulary.fallbackTokenID
        let nfa: GemmaByteNFA = try GemmaGrammarStack.run {
            if compactsOversized {
                return try GemmaByteNFABuilder.forced(tools: tools, allowsParallel: allowsParallel)
            }
            var builder = GemmaByteNFABuilder()
            return try builder.build(tools: tools, allowsParallel: allowsParallel)
        }
        guard nfa.nodes.count <= GemmaByteNFABuilder.maxStates else {
            throw GemmaByteNFABuilder.stateLimitError
        }
        self.nfa = nfa
        self.initialState = 0
        let closure = Self.epsilonClosure([nfa.start], nodes: nfa.nodes)
        dfaStates = [closure]
        dfaIndex[Self.stateKey(closure)] = 0
        guard let plan = completionPlanUnlocked(from: 0, autoPlanning: autoPlanning), plan.length <= maxTokens else {
            throw ToolConstraintSchemaError.invalid(
                "max_tokens is too small to complete the constrained tool envelope")
        }
        if masksEnabled { prepareUnlocked(0) }
    }

    func allowedTokenIDs(state: Int, remainingTokens: Int) -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        guard state >= 0, state < dfaStates.count, remainingTokens > 0,
            let completion = completionPlanUnlocked(from: state),
            completion.length <= remainingTokens
        else { return [] }
        if remainingTokens <= completion.length + 1 {
            return [completion.firstToken]
        }
        let envelope = viabilityEnvelopeUnlocked(from: state)
        if remainingTokens >= envelope.requiredRemaining {
            return envelope.tokens
        }
        if let after = envelope.remainingAfter {
            let viable = zip(envelope.tokens, after).filter { Int($1) <= remainingTokens - 1 }.map(\.0)
            return viable.isEmpty ? [completion.firstToken] : viable
        }
        let viable = envelope.tokens.filter { token in
            guard let next = nextStateUnlocked(
                state: state, tokenID: token)
            else { return false }
            return next == -1 ||
                completionPlanUnlocked(from: next).map {
                    $0.length <= remainingTokens - 1
                } ?? false
        }
        return viable.isEmpty ? [completion.firstToken] : viable
    }

    func nextState(state: Int, tokenID: Int) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        let next = nextStateUnlocked(state: state, tokenID: tokenID)
        if masksEnabled, let next, next >= 0 { prepareUnlocked(next) }
        return next
    }

    /// Under `ToolConstraintMasks` only (the switch off runs today's code):
    /// everything `allowedTokenIDs` reads for a state at ANY budget, built
    /// whenever a token is confirmed (or replayed) into it, and for the
    /// initial state: its completion plan and, where it can complete, its
    /// viability envelope (each envelope token's successor and that
    /// successor's plan). A later `allowedTokenIDs` at that state then only
    /// reads (it creates no state), so a chained draw that is discarded leaves
    /// no trace beyond its result; a replay from the initial state only hits
    /// these memos again. The allowed sets are unchanged. Near the end of a
    /// call, where a budget-tight lookup today returns the plan's first token
    /// without an envelope, this still builds that envelope: on, the grammar
    /// interns a superset of today's states, bounded by one envelope per
    /// visited state of the request, with no change to any output.
    private func prepareUnlocked(_ state: Int) {
        guard completionPlanUnlocked(from: state) != nil else { return }
        _ = viabilityEnvelopeUnlocked(from: state)
    }

    /// Under `ToolConstraintMasks`, the key of the budget-free regime: where
    /// the budget covers both the state's completion and its envelope's
    /// longest viable completion, `allowedTokenIDs` returns the envelope
    /// itself, a function of the state alone. Reads prepared memos only; nil
    /// (no caching) for the budget-tight steps and any unprepared state.
    func maskCacheKey(state: Int, remainingTokens: Int) -> Int? {
        guard masksEnabled else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard state >= 0, state < dfaStates.count,
            let completion = completionCache[state],
            let envelope = viabilityEnvelopeCache[state],
            remainingTokens > completion.length + 1,
            remainingTokens >= envelope.requiredRemaining
        else { return nil }
        return state
    }

    /// Under `ToolConstraintMasks`: `allowedTokenIDs` reads only what
    /// `nextState` prepared for the confirmed state (`prepareUnlocked`), so
    /// the batch keeps chained decode.
    var allowsChainedDecode: Bool { masksEnabled }

    #if DEBUG
    /// Tests only: tokens walked byte by byte on their own (`nextStateUnlocked`).
    private(set) var tokenWalksForTesting = 0

    /// Tests only: a state's grammar nodes, equal for equal states whatever their numbers.
    func stateContentForTesting(_ state: Int) -> [Int]? {
        lock.lock()
        defer { lock.unlock() }
        return dfaStates.indices.contains(state) ? dfaStates[state] : nil
    }

    /// Tests only: the shortest completion's length and the envelope's `requiredRemaining`.
    func lengthsForTesting(_ state: Int) -> (plan: Int, envelope: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard let plan = completionPlanUnlocked(from: state) else { return nil }
        return (plan.length, viabilityEnvelopeUnlocked(from: state).requiredRemaining)
    }

    /// Tests only: the interned DFA states.
    var internedStateCountForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return dfaStates.count
    }

    /// Tests only: the wide lists kept, of all three kinds.
    var wideListsForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        let lists = Array(allowedCache.values) + pureAllowedCache.values
            + viabilityEnvelopeCache.values.map(\.tokens)
        return lists.count { $0.count >= Self.wideListTokens }
    }

    /// Tests only: the viability envelopes built (at most one per state).
    var envelopeCountForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return viabilityEnvelopeCache.count
    }
    #endif

    /// `unbudgetedAllowedTokenIDs`'s set, computed WITHOUT interning a state:
    /// every token with a transition from `state`, and the stop tokens where it
    /// accepts. Only a memo per state changes, so a speculative (chained) draw
    /// whose sample is discarded leaves no trace beyond its result
    /// (`GemmaAutoToolConstraint.allowsChainedDecode`); `nextState` still
    /// interns, for host-confirmed tokens only.
    func pureAllowedTokenIDs(state: Int) -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        guard state >= 0, state < dfaStates.count else { return [] }
        if let cached = pureAllowedCache[state] { return cached }
        defer { boundWideListsUnlocked(state) }
        if fastScan {
            if let cached = allowedCache[state] { return cached }
            if let scan = scanPieces(state, planning: false) {
                pureAllowedCache[state] = scan.ids
                return scan.ids
            }
        }
        var candidates = Set<Int>()
        var directlyAllowed: [Int] = []
        if isAccepting(state) {
            candidates.formUnion(vocabulary.stopTokenIDs)
        }
        if isPermissiveStringState(state) {
            directlyAllowed = vocabulary.stringSafeTokenIDs
            candidates.formUnion(vocabulary.nonStringSafeTokenIDs)
        } else {
            for byte in firstBytes(state) {
                candidates.formUnion(vocabulary.byFirstByte[Int(byte)])
            }
        }
        let extra = candidates.filter {
            transitionExistsUnlocked(state: state, tokenID: $0)
        }.sorted()
        let allowed = gemmaMergeSortedUnique(directlyAllowed, extra)
        pureAllowedCache[state] = allowed
        return allowed
    }

    /// Whether `tokenID` has a transition from `state` (a stop token only where
    /// it accepts), walking the NFA without interning the state it reaches.
    private func transitionExistsUnlocked(state: Int, tokenID: Int) -> Bool {
        if vocabulary.stopTokenIDs.contains(tokenID) { return isAccepting(state) }
        guard tokenID >= 0, tokenID < vocabulary.pieces.count,
            let piece = vocabulary.pieces[tokenID], !piece.isEmpty
        else { return false }
        let key = transitionKey(state: state, tokenID: tokenID)
        if transitionCache[key] != nil { return true }
        if invalidTransitions.contains(key) { return false }
        let loops = selfLoopBytesUnlocked(state)
        if piece.allSatisfy({ loops[Int($0)] }) { return true }
        var active = dfaStates[state]
        for byte in piece {
            var next = Set<Int>()
            for node in active {
                for edge in nfa.nodes[node].edges where edge.range.contains(byte) {
                    next.insert(edge.destination)
                }
            }
            if next.isEmpty {
                invalidTransitions.insert(key)
                return false
            }
            active = Self.epsilonClosure(Array(next), nodes: nfa.nodes)
        }
        return true
    }

    func unbudgetedAllowedTokenIDs(state: Int) -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        guard state >= 0, state < dfaStates.count else { return [] }
        return allowedTokensUnlocked(from: state)
    }

    func shortestCompletionFirstToken(state: Int) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return completionPlanUnlocked(from: state)?.firstToken
    }

    private func allowedTokensUnlocked(from state: Int) -> [Int] {
        if let cached = allowedCache[state] { return cached }
        defer { boundWideListsUnlocked(state) }
        if forcedScan, let scan = scanPieces(state, planning: false, limit: Self.forcedScanLimit) {
            allowedCache[state] = scan.ids
            return scan.ids
        }
        var candidates = Set<Int>()
        var directlyAllowed: [Int] = []
        if isAccepting(state) {
            candidates.formUnion(vocabulary.stopTokenIDs)
        }
        if isPermissiveStringState(state) {
            directlyAllowed = vocabulary.stringSafeTokenIDs
            candidates.formUnion(vocabulary.nonStringSafeTokenIDs)
        } else {
            for byte in firstBytes(state) {
                candidates.formUnion(vocabulary.byFirstByte[Int(byte)])
            }
        }
        let extra = candidates.filter {
            nextStateUnlocked(state: state, tokenID: $0) != nil
        }.sorted()
        let allowed = gemmaMergeSortedUnique(directlyAllowed, extra)
        allowedCache[state] = allowed
        return allowed
    }

    private func boundWideListsUnlocked(_ state: Int) {
        let tokens = max(
            allowedCache[state]?.count ?? 0, pureAllowedCache[state]?.count ?? 0,
            viabilityEnvelopeCache[state]?.tokens.count ?? 0)
        guard tokens >= Self.wideListTokens, !wideStates.contains(state) else { return }
        wideStates.append(state)
        guard wideStates.count > Self.wideStateLimit else { return }
        let oldest = wideStates.removeFirst()
        allowedCache[oldest] = nil
        pureAllowedCache[oldest] = nil
        viabilityEnvelopeCache[oldest] = nil
    }

    private func viabilityEnvelopeUnlocked(
        from state: Int
    ) -> ViabilityEnvelope {
        if let cached = viabilityEnvelopeCache[state] { return cached }
        defer { boundWideListsUnlocked(state) }
        if forcedScan, let envelope = scannedEnvelopeUnlocked(from: state) {
            viabilityEnvelopeCache[state] = envelope
            return envelope
        }
        var viable: [Int] = []
        var requiredRemaining = 1
        for token in allowedTokensUnlocked(from: state) {
            guard let next = nextStateUnlocked(
                state: state, tokenID: token)
            else { continue }
            if next == -1 {
                viable.append(token)
                continue
            }
            guard let completion = completionPlanUnlocked(
                from: next)
            else { continue }
            viable.append(token)
            requiredRemaining = max(
                requiredRemaining, completion.length + 1)
        }
        let envelope = ViabilityEnvelope(
            tokens: viable,
            requiredRemaining: requiredRemaining)
        viabilityEnvelopeCache[state] = envelope
        return envelope
    }

    private func nextStateUnlocked(state: Int, tokenID: Int) -> Int? {
        guard state >= 0, state < dfaStates.count else { return nil }
        if vocabulary.stopTokenIDs.contains(tokenID) {
            return isAccepting(state) ? -1 : nil
        }
        guard tokenID >= 0, tokenID < vocabulary.pieces.count,
            let piece = vocabulary.pieces[tokenID], !piece.isEmpty
        else { return nil }
        let key = transitionKey(state: state, tokenID: tokenID)
        if let cached = transitionCache[key] { return cached }
        if invalidTransitions.contains(key) { return nil }
        #if DEBUG
        tokenWalksForTesting += 1
        #endif
        let loops = selfLoopBytesUnlocked(state)
        if piece.allSatisfy({ loops[Int($0)] }) {
            transitionCache[key] = state
            return state
        }

        var active = dfaStates[state]
        for byte in piece {
            var next = Set<Int>()
            for node in active {
                for edge in nfa.nodes[node].edges where edge.range.contains(byte) {
                    next.insert(edge.destination)
                }
            }
            if next.isEmpty {
                invalidTransitions.insert(key)
                return nil
            }
            active = Self.epsilonClosure(Array(next), nodes: nfa.nodes)
        }
        let nextState = intern(active)
        transitionCache[key] = nextState
        return nextState
    }

    /// The bytes whose step from `state` is `state` itself (cached).
    private func selfLoopBytesUnlocked(_ state: Int) -> [Bool] {
        if let cached = selfLoopCache[state] { return cached }
        var loops = [Bool](repeating: false, count: 256)
        let current = dfaStates[state]
        for byte in firstBytes(state) {
            var next = Set<Int>()
            for node in current {
                for edge in nfa.nodes[node].edges where edge.range.contains(byte) {
                    next.insert(edge.destination)
                }
            }
            loops[Int(byte)] = Self.epsilonClosure(Array(next), nodes: nfa.nodes) == current
        }
        selfLoopCache[state] = loops
        return loops
    }

    /// Share byte transitions across pieces in one scan. The temporary DFA
    /// never changes the confirmed states (including on speculative draws).
    /// Limit scratch space and fall back to the original walk on large NFAs.
    /// During planning retain the same ordering: least remaining bytes, then
    /// longest piece, then lowest token ID. Only the winner needs interning.
    private func scanPieces(_ state: Int, planning: Bool, limit: Int = 128) -> (ids: [Int], best: Int?)? {
        let string = isPermissiveStringState(state)
        let initial = dfaStates[state]
        var closures = [initial]
        var index = [initial: 0]
        var distances = [byteDistance(state)]
        var table = [Int](repeating: -2, count: 256)
        var ids: [Int] = []
        var best: Int?
        var distance = distances[0], length = 0
        let accepting = isAccepting(state)
        let batches = string ? [vocabulary.nonStringSafeTokenIDs]
            : firstBytes(state).map { vocabulary.byFirstByte[Int($0)] }
        for batch in batches {
            tokens: for token in batch {
                guard let piece = vocabulary.pieces[token], !piece.isEmpty else { continue }
                var row = 0
                for byte in piece {
                    let offset = row * 256 + Int(byte)
                    var target = table[offset]
                    if target == -2 {
                        var seeds: [Int] = []
                        for node in closures[row] {
                            for edge in nfa.nodes[node].edges where edge.range.contains(byte) {
                                seeds.append(edge.destination)
                            }
                        }
                        if seeds.isEmpty { target = -1 }
                        else {
                            let active = Self.epsilonClosure(seeds, nodes: nfa.nodes)
                            if let known = index[active] { target = known }
                            else {
                                guard closures.count < limit else { return nil }
                                target = closures.count
                                index[active] = target
                                closures.append(active)
                                distances.append(active.map { nfa.minBytesToAccept[$0] }.min() ?? .max)
                                table.append(contentsOf: repeatElement(-2, count: 256))
                            }
                        }
                        table[offset] = target
                    }
                    if target < 0 { continue tokens }
                    row = target
                }
                if vocabulary.stopTokenIDs.contains(token) { continue }
                if !planning { ids.append(token); continue }
                let d = distances[row]
                if d < distance || (d == distance && d < distances[0] &&
                    (piece.count > length || (piece.count == length && token < (best ?? .max)))) {
                    best = token; distance = d; length = piece.count
                }
            }
        }
        if !planning {
            if accepting { ids.append(contentsOf: vocabulary.stopTokenIDs) }
            ids.sort()
            if string { ids = gemmaMergeSortedUnique(vocabulary.stringSafeTokenIDs, ids) }
        }
        return (ids, best)
    }

    /// Scratch states of one scan. A bounded string counts characters, so one
    /// long token passes through a state per character and UTF-8 prefix.
    private static let forcedScanLimit = 4_096

    /// `viabilityEnvelopeUnlocked` from one scan: tokens that end in the same
    /// state share its completion plan, and only those end states are interned.
    /// nil past the scratch limit, where the walk decides as before.
    private func scannedEnvelopeUnlocked(from state: Int) -> ViabilityEnvelope? {
        var closures = [dfaStates[state]]
        var index = [closures[0]: 0]
        var table = [Int32](repeating: -2, count: 256)
        var ends: [(token: Int, row: Int32)] = []
        let batches = isPermissiveStringState(state)
            ? [vocabulary.stringSafeTokenIDs, vocabulary.nonStringSafeTokenIDs]
            : firstBytes(state).map { vocabulary.byFirstByte[Int($0)] }
        for batch in batches {
            tokens: for token in batch {
                guard let piece = vocabulary.pieces[token], !piece.isEmpty,
                    !vocabulary.stopTokenIDs.contains(token)
                else { continue }
                var row = 0
                for byte in piece {
                    let offset = row * 256 + Int(byte)
                    var target = table[offset]
                    if target == -2 {
                        var seeds: [Int] = []
                        for node in closures[row] {
                            for edge in nfa.nodes[node].edges where edge.range.contains(byte) {
                                seeds.append(edge.destination)
                            }
                        }
                        if seeds.isEmpty {
                            target = -1
                        } else {
                            let active = Self.epsilonClosure(seeds, nodes: nfa.nodes)
                            if let known = index[active] {
                                target = Int32(known)
                            } else {
                                guard closures.count < Self.forcedScanLimit else { return nil }
                                target = Int32(closures.count)
                                index[active] = closures.count
                                closures.append(active)
                                table.append(contentsOf: repeatElement(-2, count: 256))
                            }
                        }
                        table[offset] = target
                    }
                    if target < 0 { continue tokens }
                    row = Int(target)
                }
                ends.append((token, Int32(row)))
            }
        }
        var after = [Int32](repeating: -2, count: closures.count)
        var kept: [(token: Int, after: Int32)] = []
        kept.reserveCapacity(ends.count)
        var requiredRemaining = 1
        for (token, row) in ends {
            var length = after[Int(row)]
            if length == -2 {
                length = completionPlanUnlocked(from: intern(closures[Int(row)])).map { Int32($0.length) } ?? -1
                after[Int(row)] = length
            }
            guard length >= 0 else { continue }
            kept.append((token, length))
            requiredRemaining = max(requiredRemaining, Int(length) + 1)
        }
        if isAccepting(state) { kept.append(contentsOf: vocabulary.stopTokenIDs.map { ($0, 0) }) }
        kept.sort { $0.token < $1.token }
        return ViabilityEnvelope(
            tokens: kept.map(\.token), requiredRemaining: requiredRemaining, remainingAfter: kept.map(\.after))
    }

    private func completionPlanUnlocked(from state: Int, autoPlanning: Bool = false) -> CompletionPlan? {
        if state == -1 {
            return .init(firstToken: fallbackTokenID, length: 0)
        }
        if let cached = completionCache[state] { return cached }
        if impossibleCompletionStates.contains(state) { return nil }
        if isAccepting(state) {
            let plan = CompletionPlan(firstToken: fallbackTokenID, length: 1)
            completionCache[state] = plan
            return plan
        }

        var path: [(state: Int, token: Int)] = []
        var current = state
        var visited = Set<Int>()
        for _ in 0 ..< maxTokens {
            if isAccepting(current) {
                var length = 1
                completionCache[current] = .init(
                    firstToken: fallbackTokenID, length: length)
                for step in path.reversed() {
                    length += 1
                    completionCache[step.state] = .init(
                        firstToken: step.token, length: length)
                }
                return completionCache[state]
            }
            guard visited.insert(current).inserted else { break }
            if forcedScan, let known = planStepCache[current] {
                guard let known else { break }
                path.append((current, known.token))
                current = known.next
                continue
            }
            if forcedScan, let scan = scanPieces(current, planning: true, limit: Self.forcedScanLimit) {
                let step = scan.best.flatMap { token in
                    nextStateUnlocked(state: current, tokenID: token).map { (token: token, next: $0) }
                }
                planStepCache[current] = .some(step)
                guard let step else { break }
                path.append((current, step.token))
                current = step.next
                continue
            }
            if fastScan && autoPlanning && !masksEnabled, let scan = scanPieces(current, planning: true) {
                guard let token = scan.best, let next = nextStateUnlocked(state: current, tokenID: token) else { break }
                path.append((current, token))
                current = next
                continue
            }
            let currentDistance = byteDistance(current)
            let candidates = isPermissiveStringState(current)
                ? vocabulary.nonStringSafeTokenIDs
                : allowedTokensUnlocked(from: current)
            var best: (token: Int, state: Int, distance: Int, pieceLength: Int)?
            for token in candidates {
                guard !vocabulary.stopTokenIDs.contains(token),
                    let next = nextStateUnlocked(state: current, tokenID: token)
                else { continue }
                let distance = byteDistance(next)
                guard distance < currentDistance else { continue }
                let pieceLength = vocabulary.pieces[token]?.count ?? .max
                if best == nil
                    || distance < best!.distance
                    || (distance == best!.distance && pieceLength > best!.pieceLength)
                {
                    best = (token, next, distance, pieceLength)
                }
            }
            guard let best else { break }
            path.append((current, best.token))
            current = best.state
        }
        impossibleCompletionStates.insert(state)
        return nil
    }

    private func firstBytes(_ state: Int) -> Set<UInt8> {
        var bytes = Set<UInt8>()
        for node in dfaStates[state] {
            for edge in nfa.nodes[node].edges {
                for value in Int(edge.range.lowerBound) ... Int(edge.range.upperBound) {
                    bytes.insert(UInt8(value))
                }
            }
        }
        return bytes
    }

    private func isPermissiveStringState(_ state: Int) -> Bool {
        dfaStates[state].contains { nfa.nodes[$0].permissiveStringLoop }
    }

    private func byteDistance(_ state: Int) -> Int {
        dfaStates[state].map { nfa.minBytesToAccept[$0] }.min() ?? .max
    }

    private func isAccepting(_ state: Int) -> Bool {
        !nfa.accepting.isDisjoint(with: dfaStates[state])
    }

    private func intern(_ active: [Int]) -> Int {
        let key = Self.stateKey(active)
        if let existing = dfaIndex[key] { return existing }
        let id = dfaStates.count
        dfaStates.append(active)
        dfaIndex[key] = id
        return id
    }

    private func transitionKey(state: Int, tokenID: Int) -> UInt64 {
        (UInt64(UInt32(state)) << 32) | UInt64(UInt32(tokenID))
    }

    private static func epsilonClosure(
        _ seeds: [Int],
        nodes: [GemmaByteNFA.Node]
    ) -> [Int] {
        var seen = Set(seeds)
        var stack = seeds
        while let state = stack.popLast() {
            for destination in nodes[state].epsilon where seen.insert(destination).inserted {
                stack.append(destination)
            }
        }
        return seen.sorted()
    }

    private static func stateKey(_ states: [Int]) -> String {
        states.map(String.init).joined(separator: ",")
    }
}
