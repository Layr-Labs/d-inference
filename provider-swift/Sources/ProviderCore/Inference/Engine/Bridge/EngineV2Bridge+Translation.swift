// Copyright © 2026 Eigen Labs.
//
// Pure translation between the provider's OpenAI-shaped
// `ChatCompletionRequest` and the frozen v2 engine contract
// (`CBv2Request` / `CBv2SamplingParams`), plus the admission-error →
// canonical capacity-string mapping. Everything here is static and
// side-effect-free so it can be unit-tested field-by-field without an
// engine or tokenizer.

import Foundation
import MLXLMCommon
#if canImport(os)
import os
#endif

/// `DARKBLOOM_LOGPROB_RAW_BYTES` (TESTAUDIT LP-1): a token's logprob `bytes`
/// (and its `top_logprobs` alternatives') are its own vocabulary bytes when it
/// is a byte-level BPE piece (`EngineV2Translation.sseTokenLogprobs`'s
/// `rawPiece`). Before, `bytes` came from the token's decoded text. A token
/// that cuts a multi-byte character (CJK, emoji, accents) decodes to U+FFFD,
/// so it reported U+FFFD's three bytes instead of its own, and a client
/// rebuilding the answer from `bytes` (OpenAI's contract) got garbage. Off (`0`,
/// `false`, `no`, `off`): the decoded text's bytes. On by default; read once
/// per process; the LaunchAgent forwards it.
///
/// `DARKBLOOM_LOGPROB_BYTE_FALLBACK`, with the above on: a SentencePiece
/// byte-fallback piece (`<0xNN>`, Gemma's spelling of a byte its vocabulary
/// has no piece for) is that byte. Such a token decodes to U+FFFD on its own,
/// so it too reported U+FFFD's bytes. Off: such a piece keeps the text's bytes,
/// as the byte-level reading alone gives. On by default; read once per
/// process; the LaunchAgent forwards it.
enum LogprobRawBytes {
    static let environmentKey = "DARKBLOOM_LOGPROB_RAW_BYTES"
    static let byteFallbackEnvironmentKey = "DARKBLOOM_LOGPROB_BYTE_FALLBACK"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment)
    static let byteFallbackEnabled = byteFallbackIsEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        on(environment[environmentKey])
    }

    static func byteFallbackIsEnabled(_ environment: [String: String]) -> Bool {
        on(environment[byteFallbackEnvironmentKey])
    }

    private static func on(_ value: String?) -> Bool {
        let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }
}

enum EngineV2Translation {

    #if canImport(os)
    private static let logger = Logger(
        subsystem: BuildEnvironment.current.logSubsystem, category: "engine_v2")
    #endif

    // MARK: - Request translation

    /// Build the `CBv2Request` for a tokenized prompt.
    ///
    /// * `maxTokens` defaulting matches the legacy path
    ///   (`BatchScheduler.resolvedMaxTokens`: `request.max_tokens ??
    ///   defaultMaxTokens`). The bridge then asks the engine for the output
    ///   it resolves for the prompt instead
    ///   (`EngineV2Bridge.outputTokens(requested:promptTokens:)`).
    /// * `stopTokens` is the bridge-resolved EOS set (see
    ///   ``stopTokenIds(eosTokenIds:tokenizerEOSTokenId:extraEOSTokens:convertTokenToId:)``)
    ///   — resolved once at engine construction per the contract, so B=1
    ///   and batched requests stop identically.
    /// * `stopStrings` carries the request's `stop` sequences; the v2
    ///   engine matches them against held-back detokenized text.
    /// * `cacheScope` is an authenticated remote scope or configured local
    ///   scope. It
    ///   maps onto `CBv2Request.cacheSalt` (TB-007/T-041): a non-empty
    ///   scope REPLACES the cache-level salt in the first block hash so
    ///   tenants can never share cached KV; "" maps to nil (cache-level
    ///   salt fallback for direct/local callers. Remote legacy requests set
    ///   `cacheEnabled=false` and never use that fallback.
    ///   LIVE as of v0.7.5: the production engine runs `PrefixCacheV2`
    ///   whenever `PrefixCachePolicy` funds it.
    /// * `multimodal` (v0.7.5) carries the precomputed vision-prefill spans
    ///   + embeddings for image requests (`EngineV2VisionPrefill`); nil for
    ///   text requests keeps the engine's text path byte-identical.
    /// * `samplingDefaults` are the artifact's `generation_config.json`
    ///   sampling values resolved once at slot construction
    ///   (`EngineV2SamplingDefaults`); they fill only the sampling fields
    ///   the request omits. `.legacy` reproduces the historical greedy
    ///   defaults exactly.
    /// * `prefixCheckpointTargetTokens` is the coordinator's repeated-prefix
    ///   length (`cache_repeated_prefix_tokens`): nil without a hint, 0 for a
    ///   fleet-novel prompt. The engine keeps the historical checkpoint at
    ///   the stride boundary at or below it as the donor's fork target.
    static func cbv2Request(
        id: CBv2RequestID,
        promptTokens: [Int],
        request: ChatCompletionRequest,
        defaultMaxTokens: Int,
        stopTokenIds: Set<Int>,
        cacheScope: String = "",
        cacheEnabled: Bool = true,
        memoryOnly: Bool = false,
        multimodal: CBv2MultimodalInput? = nil,
        tokenConstraint: (any CBv2TokenConstraint)? = nil,
        samplingDefaults: EngineV2SamplingDefaults = .legacy,
        prefixCheckpointTargetTokens: Int? = nil,
        stopStringScope: CBv2StopStringScope? = nil
    ) -> CBv2Request {
        CBv2Request(
            id: id,
            promptTokens: promptTokens,
            sampling: samplingParams(from: request, defaults: samplingDefaults),
            maxTokens: request.max_tokens ?? defaultMaxTokens,
            stopTokens: stopTokenIds,
            stopStrings: request.stop?.asArray ?? [],
            priority: 0,
            cacheSalt: cacheScope.isEmpty ? nil : cacheScope,
            prefixCacheEnabled: cacheEnabled,
            memoryOnly: memoryOnly,
            multimodal: multimodal,
            tokenConstraint: tokenConstraint,
            prefixCheckpointTargetTokens: cacheEnabled ? prefixCheckpointTargetTokens : nil,
            stopStringScope: stopStringScope
        )
    }

    /// The output of a request that omits `max_tokens`: `value`, cut to what
    /// the prompt leaves of `contextLimit` when that is known (a cluster pair's
    /// context, or a single Mac slot's window). At least 1, so a prompt that
    /// fills the context alone is refused for the context, not for its output.
    static func defaultOutputTokens(_ value: Int, promptTokens: Int, contextLimit: Int?) -> Int {
        guard let contextLimit else { return value }
        return max(1, min(value, contextLimit - promptTokens))
    }

    /// Per-request sampling translation. An omitted knob takes the
    /// artifact default when the model's family honors its
    /// `generation_config.json` (`EngineV2SamplingDefaults`), otherwise the
    /// legacy engine-path value (temperature `?? 0.0` — greedy — exactly as
    /// `BatchScheduler.submit`; unset knobs collapse to the contract's
    /// no-op values so the v2 sampler applies no transform the legacy
    /// sampler would not have applied). Explicit request values always win.
    static func samplingParams(
        from request: ChatCompletionRequest,
        defaults: EngineV2SamplingDefaults = .legacy
    ) -> CBv2SamplingParams {
        let (logitBias, droppedBiasKeys) = parseLogitBiasCountingDropped(request.logit_bias)
        if droppedBiasKeys > 0 {
            // Count only — NEVER the keys/values (they are request content).
            // Silent drops make a client's typo'd bias vanish with no signal;
            // this one-line WARN surfaces it without touching the E2E body.
            #if canImport(os)
            Self.logger.warning(
                "engine_v2: dropped \(droppedBiasKeys) invalid logit_bias key(s) (non-numeric or negative)")
            #endif
        }
        return CBv2SamplingParams(
            temperature: request.temperature ?? defaults.temperature ?? 0.0,
            topP: request.top_p ?? defaults.topP ?? 1.0,
            topK: request.top_k ?? defaults.topK ?? 0,
            minP: 0,
            repetitionPenalty: request.repetition_penalty ?? defaults.repetitionPenalty ?? 1.0,
            frequencyPenalty: request.frequency_penalty ?? 0,
            presencePenalty: request.presence_penalty ?? defaults.presencePenalty ?? 0,
            seed: request.seed,
            logitBias: logitBias,
            topLogprobs: topLogprobs(
                logprobs: request.logprobs, topLogprobs: request.top_logprobs
            )
        )
    }

    /// OpenAI `logit_bias` arrives as a JSON object keyed by token-id
    /// STRINGS (`{"50256": -100}`); the contract wants `[Int: Float]`.
    /// Non-numeric keys are dropped (never guessed) — an invalid key can't
    /// silently bias a random token id.
    static func parseLogitBias(_ raw: [String: Float]?) -> [Int: Float] {
        parseLogitBiasCountingDropped(raw).bias
    }

    /// Same parse as `parseLogitBias`, but also returns how many keys were
    /// dropped (non-numeric or negative) so the caller can surface a signal
    /// for an otherwise-silent drop. Pure — no logging here so it stays
    /// unit-testable field-by-field.
    static func parseLogitBiasCountingDropped(
        _ raw: [String: Float]?
    ) -> (bias: [Int: Float], dropped: Int) {
        guard let raw, !raw.isEmpty else { return ([:], 0) }
        var out: [Int: Float] = [:]
        out.reserveCapacity(raw.count)
        var dropped = 0
        for (key, value) in raw {
            guard let id = Int(key.trimmingCharacters(in: .whitespaces)), id >= 0 else {
                dropped += 1
                continue
            }
            out[id] = value
        }
        return (out, dropped)
    }

    /// OpenAI `logprobs`/`top_logprobs` → contract `topLogprobs`.
    ///
    /// CONTRACT NOTE (see docs/reports/2026-07-02-engine-v2-contract-issues-provider-bridge.md):
    /// `CBv2SamplingParams.topLogprobs == 0` means "no logprobs at all", so
    /// the OpenAI shape "logprobs=true, top_logprobs omitted/0" (chosen
    /// token's logprob only, no alternatives) has no exact representation.
    /// Closest conforming mapping: request 1 top alternative so the chosen
    /// token's logprob is still captured. `top_logprobs` is clamped to the
    /// OpenAI wire maximum of 20.
    static func topLogprobs(logprobs: Bool?, topLogprobs: Int?) -> Int {
        guard logprobs == true else { return 0 }
        let requested = topLogprobs ?? 0
        return min(20, max(1, requested))
    }

    // MARK: - Logprobs translation (CBv2TokenLogprob → OpenAI entry shape)

    /// Convert engine-emitted logprobs into the OpenAI streaming entry
    /// shape (`choices[].logprobs.content[]`): token text via the caller's
    /// detokenizer, raw UTF-8 `bytes` (the OpenAI escape hatch for BPE
    /// intermediates whose text is not valid standalone UTF-8), and the
    /// `top_logprobs` alternatives. Pure — the closures are the only
    /// dependencies, so this is unit-testable without an engine.
    ///
    /// `rawPiece` (`LogprobRawBytes`): a token's own bytes from its vocabulary
    /// piece, used when they decode to exactly the token's text. A byte-level
    /// BPE token that cuts a multi-byte character decodes to U+FFFD, as its
    /// own bytes do, so it reports its own bytes and a client rebuilds the
    /// text from them. A piece that is not a byte-level spelling (a
    /// SentencePiece piece, a `<0xNN>` byte fallback, an added token written
    /// literally) does not decode to the token's text and keeps the text's
    /// bytes, as without it. `token` stays the decoded text.
    static func sseTokenLogprobs(
        _ logprobs: [CBv2TokenLogprob],
        decodeToken: (Int) -> String,
        rawPiece: ((Int) -> [UInt8]?)? = nil
    ) -> [SSETokenLogprob] {
        func tokenBytes(_ id: Int, _ text: String) -> [Int] {
            if let rawPiece, let raw = rawPiece(id),
               Array(String(decoding: raw, as: UTF8.self).utf8) == Array(text.utf8) {
                return raw.map(Int.init)
            }
            return text.utf8.map(Int.init)
        }
        return logprobs.map { entry in
            let token = decodeToken(entry.token)
            let bytes = tokenBytes(entry.token, token)
            // A non-finite value can't be serialized (`LogprobFiniteClamp`).
            return SSETokenLogprob(
                token: token,
                logprob: LogprobFiniteClamp.finite(entry.logprob),
                bytes: bytes,
                topLogprobs: entry.topLogprobs.map { alt in
                    // The chosen token commonly also appears in top_logprobs.
                    // Its text and bytes are identical; decode it only once.
                    if alt.token == entry.token {
                        return SSETokenLogprob.Top(
                            token: token, logprob: LogprobFiniteClamp.finite(alt.logprob), bytes: bytes)
                    }
                    let altToken = decodeToken(alt.token)
                    return SSETokenLogprob.Top(
                        token: altToken,
                        logprob: LogprobFiniteClamp.finite(alt.logprob),
                        bytes: tokenBytes(alt.token, altToken)
                    )
                }
            )
        }
    }

    /// A token's own bytes as its vocabulary spells them, for `rawPiece`.
    static func vocabularyPiece(
        _ tokenizer: any MLXLMCommon.Tokenizer, _ id: Int, byteFallback: Bool
    ) -> [UInt8]? {
        tokenizer.convertIdToToken(id).flatMap { pieceBytes($0, byteFallback: byteFallback) }
    }

    /// One vocabulary entry's bytes: with `byteFallback`, a SentencePiece
    /// byte-fallback piece (`<0xNN>`, exactly two hex digits) is that byte;
    /// any other entry is read as a byte-level BPE spelling (`ByteLevelBPE`),
    /// nil outside its alphabet (a SentencePiece word piece's `▁`).
    /// `sseTokenLogprobs` uses them only when they decode to the token's text,
    /// so a literal `<0xNN>` added token or a SentencePiece piece that happens
    /// to be spelled in the byte alphabet keeps the text's bytes.
    static func pieceBytes(_ raw: String, byteFallback: Bool) -> [UInt8]? {
        if byteFallback, let byte = byteFallbackByte(raw) { return [byte] }
        return ByteLevelBPE.bytes(raw)
    }

    /// The byte a `<0xNN>` piece stands for (SentencePiece byte fallback, as
    /// swift-transformers' `ByteFallbackDecoder` reads it), else nil.
    static func byteFallbackByte(_ raw: String) -> UInt8? {
        let utf8 = Array(raw.utf8)
        guard utf8.count == 6, utf8.starts(with: Array("<0x".utf8)), utf8[5] == UInt8(ascii: ">"),
              utf8[3 ... 4].allSatisfy(hexDigits.contains)
        else { return nil }
        return UInt8(String(decoding: utf8[3 ... 4], as: UTF8.self), radix: 16)
    }

    private static let hexDigits = Set("0123456789abcdefABCDEF".utf8)

    // MARK: - Stop resolution (buildStopTokenIds semantics)

    /// Reimplements `MLXLMCommon.buildStopTokenIds` (private upstream) so
    /// the v2 stop set is resolved from the SAME three sources the B=1
    /// generate loop uses: the model configuration's `eosTokenIds`, the
    /// tokenizer's own EOS id, and the configuration's `extraEOSTokens`
    /// (converted via the tokenizer). Resolution happens once at engine
    /// construction — identical for B=1 and batched requests.
    static func stopTokenIds(
        eosTokenIds: Set<Int>,
        tokenizerEOSTokenId: Int?,
        extraEOSTokens: [String],
        convertTokenToId: (String) -> Int?
    ) -> Set<Int> {
        var stopTokenIds = eosTokenIds
        if let tokenizerEOS = tokenizerEOSTokenId {
            stopTokenIds.insert(tokenizerEOS)
        }
        for token in extraEOSTokens {
            if let id = convertTokenToId(token) {
                stopTokenIds.insert(id)
            }
        }
        return stopTokenIds
    }

    // MARK: - Admission-error mapping

    /// Map a thrown `CBv2Engine.submit` error onto the provider's canonical
    /// capacity-error strings. The `token_budget_exhausted:` prefix is the
    /// stable contract that `MultiModelBatchSchedulerEngineError
    /// .fromSchedulerMessage` (and the coordinator) string-match to produce
    /// the retryable 429/503 classification — identical to the legacy
    /// engine's admission rejections.
    /// Canonical marker for submit-time `CBv2MultimodalError` rejections.
    /// `MultiModelBatchSchedulerEngineError.fromSchedulerMessage` maps it to
    /// `.multimodalRejected` → 400: every case is a deterministic property
    /// of the request/engine pairing (bad spans, mismatched embeddings, an
    /// image block over the per-step budget, a non-multimodal model or
    /// backend), never transient capacity — a retry fails identically, so a
    /// retryable 429/503 signal would be a lie. In practice the provider's
    /// own construction (`EngineV2VisionPrefill`) validates spans/embeddings
    /// before submit and production engines always run the contiguous
    /// backend, so these rejections indicate a provider-side gating bug and
    /// double as its loud signal.
    ///
    /// Media preparation also refuses with this marker
    /// (`EngineV2VisionPrefill.clientFault(for:)`), but a video decode is not
    /// deterministic by itself: the video reader can fail on a valid clip. So
    /// a failed reader pass runs once more with a new reader (`VideoReaderRetry`)
    /// before any refusal, and a reader that fails again with a transient
    /// decoder or hardware fault (`VideoReaderFailure.isTransient`) refuses as
    /// a retryable 503 (`.mediaMemoryUnavailable`). Only a reader that fails twice
    /// without one reaches this marker.
    static let multimodalRejectedPrefix = "multimodal_rejected"

    /// Canonical marker for a cluster pair's refusal of a request it can
    /// never serve as asked: `distributed_request_refused: <code>: <text>`.
    /// `fromSchedulerMessage` restores the typed refusal (400 with its text).
    static let distributedRefusalPrefix = "distributed_request_refused: "
    /// The pair is not serving at the moment (lost a peer, starting,
    /// stopping): retry later, 503.
    static let distributedUnavailableMessage = "distributed_session_unavailable"

    /// A refusal and its client-facing text as the marker: the one encoding,
    /// whether the text was just rendered or carried by a typed refusal.
    static func distributedRefusalMessage(_ refusal: DistributedRequestRefusal, text: String) -> String {
        distributedRefusalPrefix + refusal.rawValue + ": " + text
    }

    static func distributedRefusal(fromMessage message: String) -> (refusal: DistributedRequestRefusal, message: String)? {
        guard message.hasPrefix(distributedRefusalPrefix) else { return nil }
        let rest = message.dropFirst(distributedRefusalPrefix.count)
        guard let separator = rest.range(of: ": "),
              let refusal = DistributedRequestRefusal(rawValue: String(rest[..<separator.lowerBound])) else { return nil }
        return (refusal, String(rest[separator.upperBound...]))
    }

    /// Canonical marker for an output control the slot's engine cannot honor.
    /// `MultiModelBatchSchedulerEngineError.fromSchedulerMessage` maps it to
    /// `.unsupportedOutputControl` → 400 on the non-throwing submit path.
    static let unsupportedOutputControlPrefix = "unsupported_output_control"

    /// On a bridge that may serve a pair: a pair's refusal of a request by its limits names the limits the pair
    /// serves the request's route, the owner's for the owner's request (`RoutePolicy`). Every other failure, and a
    /// refusal with no profile to name limits from, reads as below.
    static func admissionErrorMessage(for error: Error, distributedProfile: DistributedResidentExecutionProfile?,
                                      route: ServingRoute) -> String {
        guard let distributedProfile, case .refused(let refusal)? = error as? DistributedEngineError else {
            return admissionErrorMessage(for: error)
        }
        let served = RoutePolicy.limits(for: route, at: .pair).context
        return distributedRefusalMessage(refusal, text: refusal.message(distributedProfile,
                                                                        ownerRequest: served.servesOwner))
    }

    static func admissionErrorMessage(for error: Error) -> String {
        if let distributed = error as? DistributedEngineError {
            switch distributed {
            case .refused(let refusal):
                // No profile here: the words name no limit, so no route is read.
                return distributedRefusalMessage(refusal, text: refusal.message(nil, ownerRequest: false))
            case .unavailable:
                return distributedUnavailableMessage
            case .shuttingDown:
                // Same posture as the bridge's own shutdown refusal.
                return "request queue full: engine is shutting down"
            case .invalidConfiguration, .refusedForCapacity:
                // A capacity refusal keeps its retryable wording below.
                break
            }
        }
        if let mmError = error as? CBv2MultimodalError {
            switch mmError {
            case .unsupportedModel(let detail):
                return "\(multimodalRejectedPrefix): model cannot serve vision "
                    + "through engine_v2 (\(detail))"
            case .unsupportedBackend(let detail):
                return "\(multimodalRejectedPrefix): backend cannot serve vision "
                    + "through engine_v2 (\(detail))"
            case .invalidSpans(let detail):
                return "\(multimodalRejectedPrefix): invalid image spans (\(detail))"
            case .spanTooLong(let blockTokens, let maxBatchedTokensPerStep):
                return "\(multimodalRejectedPrefix): image block of \(blockTokens) "
                    + "tokens exceeds the engine's per-step budget "
                    + "(\(maxBatchedTokensPerStep))"
            case .embeddingMismatch(let detail):
                return "\(multimodalRejectedPrefix): image embeddings mismatch (\(detail))"
            }
        }
        if let kvError = error as? CBv2KVError {
            switch kvError {
            case .capacityExhausted(let needed, let available):
                // Two engine rejection families share this case (round-3
                // PR#499 P2 — `EngineV2.submit`):
                //
                //   * KV capacity ("could never fit"): thrown with the REAL
                //     byte figures — `needed` = `AdmissionV2.estimatedBytes`
                //     for prompt+max (a multiple of the per-token KV cost,
                //     never 1) and `available` = `admissibleBytesCapacity`
                //     (> 0 for any constructible engine, which requires
                //     `kvBytesCapacity > 0`).
                //   * Waiting-queue full / draining-for-shutdown guards:
                //     thrown with the sentinel shape `(needed: 1,
                //     available: 0)` — no byte estimate exists because the
                //     rejection is about SLOTS, not bytes.
                //
                // The legacy path distinguishes these — queue-full carries
                // the canonical "request queue full" marker that
                // `MultiModelBatchSchedulerEngineError.fromSchedulerMessage`
                // maps to `.queueFull` (429 + Retry-After), while budget
                // exhaustion maps to `.tokenBudgetExhausted` (503) — so map
                // the sentinel to the SAME legacy queue-full string
                // (`BatchSchedulerTypes.RejectionReason.queueFull`). The
                // shutdown-drain guard riding the same sentinel also lands
                // on queue-full, exactly like the legacy handler's
                // `.queueFull("provider shutting down")`. No new
                // classification strings.
                if needed == 1 && available <= 0 {
                    return "token_budget_exhausted: request queue full"
                }
                return "token_budget_exhausted: request requires \(needed) tokens "
                    + "but only \(available) available"
            case .backendIneligible(let reason):
                // Deterministic (this model/backend pair can never serve) —
                // NOT retryable capacity. Keep it off the capacity prefix so
                // it maps to a non-retryable failure.
                return "engine_v2 backend ineligible: \(reason)"
            }
        }
        if case DistributedEngineError.refusedForCapacity(let requested, let serving, let reason)? = error as? DistributedEngineError {
            // A pair refused this request alone for capacity (its serving
            // context, or a rank's host memory gate). Retryable capacity: the
            // canonical prefix maps it to 503 and the budget wording to
            // `request_exceeds_node_budget`.
            return "token_budget_exhausted: request requires \(requested) context tokens "
                + "but only \(serving) available on this cluster pair now (\(reason))"
        }
        // A pair engine's refusal names its reason (e.g. which admission rule
        // refused), which `localizedDescription` hides as "error 1".
        if let engineError = error as? DistributedEngineError {
            return "engine_v2 submit failed: \(engineError)"
        }
        // Unknown throw: do NOT claim capacity exhaustion (which would be
        // retried) — surface as a generic generation failure (500).
        return "engine_v2 submit failed: \(error.localizedDescription)"
    }

    /// The figures of a capacity refusal in `admissionErrorMessage`'s words:
    /// what the request needs and what the slot gives it. A single Mac's
    /// engine says its whole capacity (`pair` false); a pair says the context
    /// its Macs' memory holds with nothing else running, re-derived while idle.
    /// Nil for any other message.
    static func capacityRefusalFigures(_ message: String) -> (needed: Int, available: Int, pair: Bool)? {
        let prefix = "token_budget_exhausted: request requires "
        guard message.hasPrefix(prefix) else { return nil }
        let scanner = Scanner(string: String(message.dropFirst(prefix.count)))
        scanner.charactersToBeSkipped = nil
        guard let needed = scanner.scanInt() else { return nil }
        let pair: Bool
        if scanner.scanString(" context tokens but only ") != nil {
            pair = true
        } else if scanner.scanString(" tokens but only ") != nil {
            pair = false
        } else {
            return nil
        }
        guard let available = scanner.scanInt(), scanner.scanString(" available") != nil,
              pair ? scanner.scanString(" on this cluster pair now (") != nil : scanner.isAtEnd else { return nil }
        return (needed, available, pair)
    }
}

extension EngineV2Bridge {
    /// The output a request may write after a prompt of `promptTokens`: the one
    /// value its service allowance, KV reservation, engine request and token
    /// constraint are all sized for. No request reaches the engine past its
    /// window:
    /// - without `requested`, the default is cut to what the prompt leaves of
    ///   `defaultOutputContextLimit` (`EngineV2Translation.defaultOutputTokens`);
    /// - on a single Mac slot (`modelWindowTokens`: its advertised context, else
    ///   its model's window), `requested` is cut to what the prompt leaves. Cut,
    ///   not refused, so a client gets the model's whole window: OpenCode and
    ///   Hermes name a `max_tokens` on every request, and a long conversation
    ///   would otherwise be refused long before the window is full; the
    ///   coordinator sizes a request by its own estimate of the prompt, so one it
    ///   sends may pass the window once tokenized here, and is served within it.
    ///   Only a prompt that leaves no room is refused (`promptExceedsContext`);
    /// - on a pair (`pairServedLimits`) `requested` is cut by the same rule, to
    ///   the output limit and the context its mode serves (one Mac's output
    ///   limit is its window); a prompt that leaves no room is refused by the
    ///   pair's engine, in one Mac's code and words
    ///   (`DistributedRequestRefusal.contextLengthExceeded`). These are the
    ///   limits the pair lists in `/v1/models` and reports to the coordinator,
    ///   so a client that sizes `max_tokens` from the list is served.
    /// Resolving the result again for the same prompt gives the same value, so
    /// the text path can name it on the request before the bridge resolves it.
    /// `route`: whose request it is. A pair cuts the owner's request on its own API to what it serves the owner
    /// (`pairOwnerLimits`), and that request's default output to the owner's context (`RoutePolicy`).
    nonisolated func outputTokens(requested asked: Int?, promptTokens: Int, route: ServingRoute) -> Int {
        let pair: (outputTokens: Int, contextTokens: Int)?, defaultContextLimit: Int?
        switch RoutePolicy.limits(for: route, at: servingFrontEnd).context {
        case .modelWindow: (pair, defaultContextLimit) = (nil, defaultOutputContextLimit)
        case .pairServed: (pair, defaultContextLimit) = (pairServedLimits, defaultOutputContextLimit)
        case .pairOwnerServed:
            (pair, defaultContextLimit) = (pairOwnerLimits, pairOwnerLimits?.contextTokens ?? defaultOutputContextLimit)
        }
        guard let requested = BlindRequestBounds.current.map({ $0.outputLimit(requested: asked) }) ?? asked else {
            return EngineV2Translation.defaultOutputTokens(defaultMaxTokens, promptTokens: promptTokens,
                contextLimit: defaultContextLimit)
        }
        guard let limits = pair ?? modelWindowTokens.map({ (outputTokens: $0, contextTokens: $0) }),
              promptTokens < limits.contextTokens else { return requested }
        return min(requested, limits.outputTokens, limits.contextTokens - promptTokens)
    }
}
