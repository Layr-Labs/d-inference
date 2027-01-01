// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon

/// Interned parse position of a constrained JSON answer: the phase, the
/// rolling marker window of that phase, the JSON lexer once answering and, on
/// a whitespace-capped answer, the current run of whitespace outside strings.
/// No reasoning text or string body is accumulated.
struct JSONAnswerBoundary: Hashable {
    /// Consecutive JSON whitespace bytes a capped answer allows outside
    /// strings, as on Gemma (`GemmaJSONAnswerBoundary.maximumWhitespaceRun`):
    /// room for any indentation, while a model that keeps reaching for a
    /// refused spelling (a code fence) cannot fill its budget with blank lines.
    static let maximumWhitespaceRun = GemmaJSONAnswerBoundary.maximumWhitespaceRun

    private(set) var phase: JSONAnswerPhase
    private(set) var window: [UInt8] = []
    private(set) var json: FlintJSONState?
    /// Always 0 on an uncapped answer.
    private(set) var whitespace = 0
    /// Qwen answers (`JSONAnswerPolicy.qwenWhitespaceCap`): the whitespace run
    /// is capped and a closed value is followed by its terminator only.
    let capsWhitespace: Bool
    /// Qwen4 answers (`JSONAnswerPolicy.qwen4EnvironmentKey`): on a capped
    /// answer the value starts at the answer's first byte, so the answer is
    /// exactly the value a client parses. The plain response trims surrounding
    /// whitespace and a stream does not, so they return the same text. The run
    /// starts full, so leading whitespace is refused through the cap itself.
    let startsAtValue: Bool

    init(phase: JSONAnswerPhase, grammar: FlintJSONGrammar, capsWhitespace: Bool = false,
         startsAtValue: Bool = false) {
        self.phase = phase
        self.capsWhitespace = capsWhitespace
        self.startsAtValue = startsAtValue
        if phase == .answer {
            json = FlintJSONState(grammar: grammar)
            whitespace = answerStartRun
        }
    }

    /// The whitespace run an answer starts with: full when it must start at its value.
    private var answerStartRun: Int { capsWhitespace && startsAtValue ? Self.maximumWhitespaceRun : 0 }

    /// Free string bodies admit every piece without a sensitive byte.
    var inStringBody: Bool { json?.inStringBody == true }

    func isComplete(_ grammar: FlintJSONGrammar) -> Bool { json?.isComplete(grammar) == true }

    /// The value is complete and delimits itself (a number or an integer
    /// literal could still grow).
    var isClosed: Bool { json.map { $0.stack.isEmpty && $0.lexer == .afterValue } == true }

    /// The same answer position with the longest run that admits exactly the
    /// same pieces. Outside strings a piece fits iff the whitespace run it
    /// starts with (one of `leadingRuns`, ascending with 0) is at most the
    /// room left, so the allowed set depends on the run only through the
    /// longest such length that fits, `l`; the canonical run is `64 - l`.
    /// Inside strings, keys and string enum / const values the run never
    /// counts (`isInStringContent`). Uncapped answers and
    /// reasoning are returned as they are.
    func maskEquivalent(leadingRuns: [Int]) -> JSONAnswerBoundary {
        guard capsWhitespace, phase == .answer else { return self }
        let room = Self.maximumWhitespaceRun - whitespace
        guard let fitting = leadingRuns.last(where: { $0 <= room }) else { return self }
        var canonical = self
        canonical.whitespace = Self.maximumWhitespaceRun - fitting
        return canonical
    }

    mutating func consume(_ byte: UInt8, profile: JSONAnswerProfile, grammar: FlintJSONGrammar) -> Bool {
        switch phase {
        case .reasoning:
            guard let marker = Self.advance(&window, with: byte, markers: profile.reasoningMarkers) else {
                return true
            }
            guard marker == profile.thinkClose else { return false }
            phase = .answer
            window = []
            whitespace = answerStartRun
            json = FlintJSONState(grammar: grammar)
            return true
        case .answer:
            guard Self.advance(&window, with: byte, markers: profile.contentMarkers) == nil else { return false }
            guard capsWhitespace else { return json?.consume(byte, grammar: grammar) == true }
            // A closed value is followed by its terminator only, never by
            // text the client would have to strip (a fence, blank lines).
            guard var json, !isClosed else { return false }
            if FlintJSONState.whitespace(byte), !json.isInStringContent(grammar) {
                whitespace += 1
                guard whitespace <= Self.maximumWhitespaceRun else { return false }
            } else {
                whitespace = 0
            }
            guard json.consume(byte, grammar: grammar) else { return false }
            self.json = json
            return true
        }
    }

    /// Keeps the longest window suffix that still starts a marker and returns
    /// a marker this byte completed. Every completed marker is a suffix of
    /// that window, however the output was split into tokens.
    private static func advance(_ window: inout [UInt8], with byte: UInt8, markers: [[UInt8]]) -> [UInt8]? {
        window.append(byte)
        while !window.isEmpty && !markers.contains(where: { $0.starts(with: window) }) {
            window.removeFirst()
        }
        return markers.first { window.count >= $0.count && window.suffix($0.count).elementsEqual($0) }
    }
}

extension FlintJSONState {
    /// Inside a string, a declared key, or a string `enum` / `const` value
    /// (compiled to a literal spelling that starts with its quote), where
    /// whitespace is content and never counts toward the cap. A complete
    /// string spelling is unique in its range, so it is never still `.literal`.
    func isInStringContent(_ grammar: FlintJSONGrammar) -> Bool {
        switch lexer {
        case .string, .key: return true
        case .literal(let set, let lower, _, _): return grammar.literalSets[Int(set)][Int(lower)].first == 34
        default: return false
        }
    }
}

/// Constrains one answer to a single JSON value of a compiled grammar, after
/// reasoning when the prompt opened it (`JSONAnswerProfile`). Reasoning stays
/// free apart from its markers and masked EOS; an answer EOS is allowed only
/// once the value is complete. Per-request and host-only: as in
/// `FlintNativeProtocolConstraint`, interning collapses free text to bounded
/// framing states, and it never forces a value or repairs a truncated one.
class JSONAnswerConstraint: CBv2TokenConstraint, @unchecked Sendable {
    let mode = CBv2TokenConstraintMode.auto
    let maxTokens: Int
    let initialState = 0
    let fallbackTokenID: Int
    let format: JSONAnswerFormat
    let initialPhase: JSONAnswerPhase
    /// The answer caps JSON whitespace (`JSONAnswerBoundary.capsWhitespace`).
    let capsWhitespace: Bool
    /// A capped answer starts at its value (`JSONAnswerBoundary.startsAtValue`).
    let startsAtValue: Bool
    /// Output kept back for the answer while the prompt-opened thought runs
    /// (the close marker plus `answerAllowance`), or nil: within it the
    /// thought must end, as GPT-OSS's analysis does
    /// (`GPTOSSJSONAnswerConstraint.analysisReserve`).
    let answerReserve: Int?
    /// The close marker's own token, the only one allowed within the reserve.
    private let thinkCloseTokenID: Int?
    private let profile: JSONAnswerProfile
    private let vocabulary: JSONAnswerVocabulary
    private let lock = NSLock()
    private var states: [JSONAnswerBoundary]
    private var stateIndex: [JSONAnswerBoundary: Int]
    /// Per state, its mask key: states with the same `maskEquivalent` share
    /// one allowed set (the first such state's id), so indentation on a
    /// whitespace-capped answer does not multiply mask builds.
    private var maskKeys: [Int]
    private var maskKeyIndex: [JSONAnswerBoundary: Int]
    private let leadingRuns: [Int]
    private var allowedCache: [(key: Int, tokens: [Int])] = []
    private var broadMasks: [(rejected: Set<Int>, tokens: [Int])] = []
    private var resourceExhausted = false
    /// Positions along the drafts of the step being built (`previewNextState`)
    /// that no confirmed token has reached, under ids no stored state has.
    private var previews: [(id: Int, boundary: JSONAnswerBoundary)] = []
    private var nextPreviewID = JSONAnswerConstraint.firstPreviewID
    private static let firstPreviewID = 1 << 40
    private static let maximumPreviews = 32
    static let maximumStates = 8192
    private static let maximumMaskEntries = 4
    /// The mask key of a thought that must end now; state ids are never negative.
    private static let thoughtMustEndKey = -1

    /// Answer budget kept back while a reserved thought runs: half the output,
    /// between 64 and 256 tokens, as GPT-OSS keeps for its JSON answers
    /// (`GPTOSSJSONAnswerConstraint.answerAllowance`).
    static func answerAllowance(maxTokens: Int) -> Int {
        GPTOSSJSONAnswerConstraint.answerAllowance(maxTokens: maxTokens)
    }

    init(format: JSONAnswerFormat, profile: JSONAnswerProfile, vocabulary: JSONAnswerVocabulary,
         initialPhase: JSONAnswerPhase, maxTokens: Int, capsWhitespace: Bool = false,
         reservesAnswer: Bool = false, startsAtValue: Bool = false) throws {
        guard maxTokens > 0 else {
            throw ToolConstraintSchemaError.invalid("\(profile.family) JSON answers require a positive output budget")
        }
        self.format = format
        self.profile = profile
        self.vocabulary = vocabulary
        self.initialPhase = initialPhase
        self.maxTokens = maxTokens
        self.capsWhitespace = capsWhitespace
        self.startsAtValue = startsAtValue
        let close = profile.pieceTokens.first { Array($0.spelling.utf8) == profile.thinkClose }?.id
        let reserved = reservesAnswer && initialPhase == .reasoning && close != nil
        thinkCloseTokenID = reserved ? close : nil
        answerReserve = reserved ? 1 + Self.answerAllowance(maxTokens: maxTokens) : nil
        fallbackTokenID = vocabulary.fallbackTokenID
        let runs = vocabulary.leadingWhitespaceRuns
        leadingRuns = runs
        let initial = JSONAnswerBoundary(phase: initialPhase, grammar: format.grammar, capsWhitespace: capsWhitespace,
                                         startsAtValue: startsAtValue)
        states = [initial]
        stateIndex = [initial: 0]
        maskKeys = [0]
        maskKeyIndex = [initial.maskEquivalent(leadingRuns: runs): 0]
    }

    /// The prompt-side channel state for the stream's native reasoning split.
    var channelPrefix: String {
        initialPhase == .reasoning
            ? ReasoningPromptProbe.thinkOpen : ReasoningPromptProbe.thinkOpen + ReasoningPromptProbe.thinkClose
    }

    func allowedTokenIDs(state: Int, remainingTokens: Int) -> [Int] {
        lock.lock(); defer { lock.unlock() }
        guard !resourceExhausted, remainingTokens > 0, let position = position(state) else { return [] }
        if let close = thinkCloseTokenID, thoughtMustEnd(position.boundary, remainingTokens: remainingTokens) {
            return [close]
        }
        let key = position.key
        if let key, let index = allowedCache.firstIndex(where: { $0.key == key }) {
            let entry = allowedCache.remove(at: index)
            allowedCache.append(entry)
            return entry.tokens
        }
        let boundary = position.boundary.maskEquivalent(leadingRuns: leadingRuns)
        var allowed: [Int]
        if let sensitive = broadCandidates(boundary) {
            // Opaque spans: only sensitive pieces can be refused, so the rest
            // of the vocabulary is admitted without simulation.
            let rejected = Set(sensitive.filter { transition(boundary, token: $0) == nil })
            if let index = broadMasks.firstIndex(where: { $0.rejected == rejected }) {
                let mask = broadMasks.remove(at: index)
                broadMasks.append(mask)
                allowed = mask.tokens
            } else {
                allowed = rejected.isEmpty ? vocabulary.pieceTokenIDs
                    : vocabulary.pieceTokenIDs.filter { !rejected.contains($0) }
                if broadMasks.count == Self.maximumMaskEntries { broadMasks.removeFirst() }
                broadMasks.append((rejected, allowed))
            }
        } else {
            allowed = vocabulary.acceptedTokens(from: boundary) {
                $0.consume($1, profile: profile, grammar: format.grammar)
            }
        }
        if boundary.isComplete(format.grammar) { allowed = (allowed + vocabulary.answerEOS).sorted() }
        guard let key else { return allowed }
        if allowedCache.count == Self.maximumMaskEntries { allowedCache.removeFirst() }
        allowedCache.append((key, allowed))
        return allowed
    }

    /// A stored state or a previewed one, with its mask key; a previewed
    /// position whose allowed set no stored state shares yet has none.
    private func position(_ state: Int) -> (boundary: JSONAnswerBoundary, key: Int?)? {
        if states.indices.contains(state) { return (states[state], maskKeys[state]) }
        guard let preview = previews.last(where: { $0.id == state }) else { return nil }
        return (preview.boundary, maskKeyIndex[preview.boundary.maskEquivalent(leadingRuns: leadingRuns)])
    }

    /// Qwen's answers can be masked along their drafts inside a verify step.
    var allowsSpeculativeGrammarPreview: Bool { profile.family == "Qwen" }

    /// `nextState` without storing the state: a position no confirmed token has
    /// reached gets an id of its own, valid while the step is built. nil as
    /// `nextState` returns it, exhaustion included.
    func previewNextState(state: Int, tokenID: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard !resourceExhausted, let boundary = position(state)?.boundary,
              vocabulary.pieces.indices.contains(tokenID) else { return nil }
        if vocabulary.stopTokenIDs.contains(tokenID) { return stopState(boundary, tokenID: tokenID) }
        guard let next = transition(boundary, token: tokenID) else { return nil }
        if let known = stateIndex[next] { return known }
        guard states.count < Self.maximumStates else { return nil }
        if previews.count == Self.maximumPreviews { previews.removeFirst() }
        let id = nextPreviewID
        nextPreviewID += 1
        previews.append((id, next))
        return id
    }

    /// The accepting state behind an answer EOS, which only a complete value has.
    private func stopState(_ boundary: JSONAnswerBoundary, tokenID: Int) -> Int? {
        vocabulary.answerEOS.contains(tokenID) && boundary.isComplete(format.grammar) ? -1 : nil
    }

    /// `allowedTokenIDs` for one token: its own transition, no set. A drafted
    /// answer is verified by it (`CBv2MTPNaturalGrammarSource`).
    func allows(state: Int, remainingTokens: Int, tokenID: Int) -> Bool? {
        lock.lock(); defer { lock.unlock() }
        guard !resourceExhausted, remainingTokens > 0, let position = position(state) else { return false }
        if let close = thinkCloseTokenID, thoughtMustEnd(position.boundary, remainingTokens: remainingTokens) {
            return tokenID == close
        }
        guard vocabulary.pieces.indices.contains(tokenID) else { return false }
        let boundary = position.boundary.maskEquivalent(leadingRuns: leadingRuns)
        if vocabulary.stopTokenIDs.contains(tokenID) { return stopState(boundary, tokenID: tokenID) != nil }
        return transition(boundary, token: tokenID) != nil
    }

    /// The allowed set depends on the budget only through `remainingTokens > 0`
    /// and, on a reserved thought, whether it must end now (one shared key),
    /// and interned state ids are never reused, so the CBv2 sampler may keep one
    /// uploaded device mask per mask key (a state id; mask-equivalent states
    /// share the first one's).
    func maskCacheKey(state: Int, remainingTokens: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard !resourceExhausted, remainingTokens > 0, let position = position(state) else { return nil }
        if thinkCloseTokenID != nil, thoughtMustEnd(position.boundary, remainingTokens: remainingTokens) {
            return Self.thoughtMustEndKey
        }
        return position.key
    }

    /// A reserved thought must end once the output left is within the reserve.
    /// A free span drafted by MTP (`isFreeSpanContinuation`) ends there too:
    /// `maskCacheKey` changes at that point, and the engine accepts no draft
    /// past a change of the key, so the thought ends at the same token for
    /// every draft depth and beside every other request.
    private func thoughtMustEnd(_ boundary: JSONAnswerBoundary, remainingTokens: Int) -> Bool {
        guard let reserve = answerReserve else { return false }
        return boundary.phase == .reasoning && remainingTokens <= reserve
    }

    /// `allowedTokenIDs` has no observable effect beyond its result, and
    /// `nextState` interns only host-confirmed tokens, so CBv2 may sample one
    /// step ahead and redraw it when the confirmed token changes the state.
    var allowsChainedDecode: Bool { true }

    func isFreeSpan(state: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !resourceExhausted && states.indices.contains(state) && isFree(states[state])
    }

    /// Preview never interns a state. Even a token that returns to reasoning
    /// is protected if any byte enters a marker prefix along the way.
    func isFreeSpanContinuation(state: Int, tokenID: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !resourceExhausted, states.indices.contains(state), isFree(states[state]),
              vocabulary.pieces.indices.contains(tokenID),
              !vocabulary.stopTokenIDs.contains(tokenID), !vocabulary.pieces[tokenID].isEmpty else {
            return false
        }
        var next = states[state]
        for byte in vocabulary.pieces[tokenID] {
            guard next.consume(byte, profile: profile, grammar: format.grammar), isFree(next) else { return false }
        }
        return next == states[state]
    }

    private func isFree(_ boundary: JSONAnswerBoundary) -> Bool {
        profile.family == "Qwen" && boundary.phase == .reasoning && boundary.window.isEmpty
    }

    func nextState(state: Int, tokenID: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard !resourceExhausted, states.indices.contains(state), vocabulary.pieces.indices.contains(tokenID) else {
            return nil
        }
        let boundary = states[state]
        if vocabulary.stopTokenIDs.contains(tokenID) { return stopState(boundary, tokenID: tokenID) }
        guard let next = transition(boundary, token: tokenID) else { return nil }
        if let known = stateIndex[next] { return known }
        guard states.count < Self.maximumStates else {
            // Resource exhaustion is a typed impossible-state failure, never an
            // unconstrained continuation or a fabricated successful stop.
            resourceExhausted = true
            allowedCache = []
            broadMasks = []
            return nil
        }
        states.append(next)
        let index = states.count - 1
        stateIndex[next] = index
        let equivalent = next.maskEquivalent(leadingRuns: leadingRuns)
        let maskKey = maskKeyIndex[equivalent] ?? index
        maskKeyIndex[equivalent] = maskKey
        maskKeys.append(maskKey)
        return index
    }

    var cachedStateCount: Int { lock.lock(); defer { lock.unlock() }; return states.count }

    /// Reasoning and free string bodies are opaque spans; structural JSON
    /// positions search the byte-ordered vocabulary instead.
    private func broadCandidates(_ boundary: JSONAnswerBoundary) -> [Int]? {
        if boundary.phase == .reasoning { return vocabulary.reasoningSensitive }
        return boundary.inStringBody ? vocabulary.stringSensitive : nil
    }

    private func transition(_ boundary: JSONAnswerBoundary, token: Int) -> JSONAnswerBoundary? {
        let piece = vocabulary.pieces[token]
        guard !piece.isEmpty else { return nil }
        var next = boundary
        for byte in piece {
            guard next.consume(byte, profile: profile, grammar: format.grammar) else { return nil }
        }
        return next
    }
}

/// The Qwen answers whose reasoning can hold a free span. The SDK makes a row
/// MTP history-eligible by `CBv2FreeSpanTokenConstraint` conformance alone, so
/// only this subclass conforms (`JSONAnswerPolicy` builds it for the Qwen
/// family); other families' JSON answers keep ordinary chained decode.
final class QwenJSONAnswerConstraint: JSONAnswerConstraint, CBv2FreeSpanTokenConstraint, @unchecked Sendable {}
