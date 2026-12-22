import Foundation
import MLXLMCommon
import MLXLMServer

/// Classify native reasoning BEFORE tool parsing. Tool-like text inside a
/// reasoning block is never an invocation. Original token accounting is owned
/// by the engine; this layer only routes already generated text.
struct NativeToolStreamRouter {
    private let handler: BatchedToolStreamHandler?
    private let requiresToolCall: Bool
    private var parser: NativeChannelSplitter?
    private var gemmaParser: DiffusionGemmaChannelSplitter?
    /// Inkling 2's own message protocol (`Inkling2OutputChannels`): its
    /// reasoning, answer and call frames are read here, with no SDK handler.
    private var inklingParser: Inkling2OutputChannels?
    /// Inkling 2 calls held for the end of generation (complete-call path).
    private var inklingCalls: [ToolCall] = []
    private var glimmerParser: MuseGlimmerChannelSplitter?
    /// Declared tool names, for the doubled name Muse Glimmer sometimes emits.
    private let declaredToolNames: Set<String>
    /// Muse Glimmer tool channels that held no parseable call.
    private var glimmerToolFailures = 0
    /// Muse Glimmer's reference reading of its invokes
    /// (`MuseGlimmerToolCallReading`); nil keeps the SDK's strict parser.
    private let glimmerReader: ATEMReferenceReader?
    /// The calls that reading returned, in order.
    private var glimmerCalls: [ToolCall] = []
    private let nativeGemmaReasoningEnabled: Bool
    private let nativeMiMoChannels: Bool
    private let nativeMiMoRequiresConstraint: Bool
    private let rejectMiMoThought: Bool
    private var rejectedNativeGemmaReasoning = false
    private let withholdReasoning: Bool
    private var withheldReasoning = ""
    /// Inkling 2: one empty answer delta when withholding starts
    /// (`InklingWithheldReasoningHeartbeat`).
    private let withheldReasoningHeartbeat: Bool
    private var sentWithheldReasoningHeartbeat = false
    private let tools: [[String: any Sendable]]?
    /// An `auto` GLM tool suffix that does not parse at EOS is text
    /// (`GLM5ToolSuffix`).
    private let glmUnparsedOutputIsText: Bool
    private let settlesGemmaFrameAtLimit: Bool
    private let allowsParallelCalls: Bool
    /// The request's tool choice is `auto`.
    private let autoToolChoice: Bool
    /// `finishCompleteCalls` has released the EOS suffix that way, which
    /// answers its parse failure.
    private var glmSuffixSplit = false
    /// Forced GPT-OSS calls: the analysis text before the call.
    private var harmonyAnalysis: HarmonyForcedCallText?
    /// GPT-OSS `auto` while its grammar is on: the choice whose calls to
    /// undeclared functions are refused (`refuseUndeclaredHarmonyCall`).
    private let harmonyAutoChoice: ToolChoicePromptPolicy.Prepared?
    /// For `harmonyAutoChoice`: each Harmony header's recipient, read from
    /// the raw output (`refuseUndeclaredHarmonyHeader`), and how many call
    /// headers have closed so far.
    private var harmonyRecipients = HarmonyRecipientWatch()
    private var harmonyCallHeaders = 0
    /// Validation contract for calls exposed while generated; nil keeps the
    /// complete-call path (calls flushed at the engine terminal).
    private let streamedCallPolicy: ToolChoicePromptPolicy.Prepared?
    /// GLM calls exposed while generated (`ToolStreamPreparation.streamsGLMCalls`):
    /// the SDK handler keeps its whole tool suffix to EOS, so these frames are
    /// read here instead.
    private let glmCalls: GLM5ToolCallStream?
    /// Strict Qwen text calls keep the parser's consistency check but wait to publish the validated call.
    private let buffersCallDeltas: Bool
    /// Qwen4's streamed calls: each is one its grammar held, and is checked
    /// whole before its end leaves.
    private let qwen4Calls: Qwen4StreamedCalls?
    private var exposedCallCount = 0
    private var openCallIndex: Int?
    private var openCallName: String?
    /// `parallel_tool_calls: false`: the frames of calls after the first.
    private var laterCalls = ParallelToolCallPolicy.LaterCallFilter()
    /// `InklingRepeatCallGuard`: end the response at an Inkling 2 call
    /// identical to the one before it (this process's switch; tests set it).
    var repeatCallGuard = InklingRepeatCallGuard.enabled
    /// Set at such a call, or at one a same-tool rule stops
    /// (`InklingSameToolGuard`): the response ended there, and every later
    /// piece is ignored (never routed or flushed). The scheduler stops the row.
    private(set) var stoppedAtRepeat = false
    /// The last Inkling 2 call this response kept, for `repeatCallGuard`.
    private var lastInklingCall: ToolCall?
    /// `InklingSameToolGuard`: end the response at an Inkling 2 call a
    /// same-tool rule stops (this process's switches; tests set them).
    var sameToolGrounding = InklingSameToolGuard.groundingEnabled
    var sameToolCap = InklingSameToolGuard.capEnabled
    /// The function of the run of calls this response kept, and its length.
    private var sameToolRun: (name: String, length: Int)?
    /// The request's messages, read as the conversation's text at the first
    /// grounding check, which is kept (`InklingSameToolGuard.conversationText`).
    private var groundingMessages: [OpenAIChatMessage] = []
    private var groundingText: String?
    /// Every call exposed so far whose frame parsed, each already accepted by
    /// `ToolConstraintValidation` (which returns `auto` calls as generated
    /// unless the request is `strict`).
    private(set) var completedToolCalls: [ToolCall] = []
    /// Set by the owner once an event of this response has left: a `strict`
    /// call that fails its check may then leave as generated
    /// (`StrictToolCallPolicy`).
    var responseStarted = false
    /// Telemetry: at a cut, streamed calls left open and calls never exposed
    /// that were dropped, and whether an `auto` GLM suffix lost the frames
    /// that end the cut output, closed or not (`finishCompleteCalls`), or a
    /// streamed GLM frame never exposed and still open (`finishToolCalls`);
    /// `strict` calls that failed their check and left as generated because
    /// the response started.
    private(set) var callsLeftOpenAtCut = 0
    private(set) var callsDroppedAtCut = 0
    /// The output limit cut a call frame after any whole calls: the response
    /// finishes `length` (`ServerGenerationInfo.truncatedToolCall`).
    private(set) var truncatedToolCall = false
    private(set) var settledGemmaCallsAtLimit = false
    private(set) var glmFramesDroppedAtCut = false
    private(set) var strictCallsReturnedAsGenerated = 0
    /// Calls this response returned as generated that break its declaration
    /// (`ToolConstraintValidation.breaksDeclaration`).
    private(set) var callsBreakingDeclaration = 0
    /// Failed calls closed with the arguments they sent
    /// (`refusesFailedStreamedCalls` off): returned, and breaking.
    private(set) var callsClosedUnparsed = 0
    /// Calls `ToolCallSchemaGuard` dropped (never sent) because they broke
    /// the declaration after the response started.
    private(set) var callsDroppedBySchemaGuard = 0
    /// `FailedStreamedCallPolicy`: injectable for tests.
    var refusesFailedStreamedCalls = FailedStreamedCallPolicy.refuses
    /// `QwenOpenCallClosurePolicy`: injectable for tests. Qwen 3.5–3.8 XML
    /// frames only (the `.qwen35` handler outside native channels).
    var closesOpenQwenCalls = QwenOpenCallClosurePolicy.closes
    /// The last Qwen XML frame in the answer text the handler read.
    private var qwenFrame = QwenOpenCallFrame()
    /// Telemetry: Qwen frames the output ended inside that were closed at
    /// the end (`closeOpenQwenCall`).
    private(set) var callsClosedAtEnd = 0
    /// Parse failures the handler counted at the end of generation for a lone
    /// partial start tag it released (`<`, `<tool_c`): the SDK reads the held
    /// prefix as a frame that did not parse, though it opened none
    /// (`notePartialStartTag`).
    private var partialStartTagFailures = 0
    /// Flint: the residual text `finishText`'s flush released, which
    /// `finishCompleteCalls` returns (its own flush finds nothing held).
    private var flintResidual: String?

    // Pass the same prepared schemas used by the handler: Flint's raw-string
    // boundaries must agree before and after reasoning-channel separation.
    init(handler: BatchedToolStreamHandler?, requiresToolCall: Bool, nativePrefix: String?,
         tools: [[String: any Sendable]]? = nil,
         preserveInnerReasoningSpans: Bool = false, promotesTrailingReasoningCalls: Bool = false,
         nativeGemmaChannels: Bool = false,
         nativeGemmaReasoningEnabled: Bool = true, nativeMiMoChannels: Bool = false,
         nativeMiMoThinkingEnabled: Bool = true, nativeMiMoRequiresConstraint: Bool = false,
         absorbStrayThinkClose: Bool = false, withholdReasoning: Bool = false,
         streamedCalls: ToolChoicePromptPolicy.Prepared? = nil,
         streamsGLMCalls: Bool = false,
         glmUnparsedOutputIsText: Bool = GLM5ToolSuffix.returnsUnparsedOutputAsTextByDefault,
         harmonyAutoToolGrammar: Bool = GPTOSSAutoToolGrammar.enabled,
         nativeInklingChannels: Bool = false, inklingStreamsCalls: Bool = false,
         inklingUndeclaredCallsAreText: Bool = Inkling2OutputChannels.undeclaredCallsAreTextByDefault,
         inklingStartsInAnswer: Bool = false,
         withheldReasoningHeartbeat: Bool = false,
         nativeGlimmerChannels: Bool = false,
         glimmerReferenceCalls: Bool = MuseGlimmerToolCallReading.current,
         glimmerDeclaredTools: [[String: any Sendable]]? = nil,
         qwen4Calls: Qwen4StreamedCalls? = nil) {
        self.qwen4Calls = qwen4Calls
        buffersCallDeltas = handler?.format == .qwen35 && streamedCalls?.buffersStrictQwen36Calls == true
        self.handler = handler
        self.declaredToolNames = nativeGlimmerChannels
            ? Set((tools ?? []).compactMap { tool in
                ((tool["function"] as? [String: any Sendable]) ?? tool)["name"] as? String
            }) : []
        // Values are typed by the caller's declarations as sent, when kept.
        self.glimmerReader = nativeGlimmerChannels && glimmerReferenceCalls
            ? ATEMReferenceReader(tools: glimmerDeclaredTools ?? tools) : nil
        self.withholdReasoning = withholdReasoning
        self.withheldReasoningHeartbeat = withheldReasoningHeartbeat && withholdReasoning && nativeInklingChannels
        self.tools = tools
        self.glmUnparsedOutputIsText = glmUnparsedOutputIsText
        self.requiresToolCall = requiresToolCall
        self.nativeGemmaReasoningEnabled = nativeGemmaReasoningEnabled
        self.nativeMiMoChannels = nativeMiMoChannels
        self.nativeMiMoRequiresConstraint = nativeMiMoRequiresConstraint
        self.rejectMiMoThought = nativeMiMoChannels && !nativeMiMoThinkingEnabled
        if streamsGLMCalls, handler?.format == .glm5, let allowed = streamedCalls?.allowedToolNames {
            glmCalls = GLM5ToolCallStream(tools: tools, exposesName: { allowed.contains($0) })
        } else {
            glmCalls = nil
        }
        // An Inkling 2 call is exposed when its frame closes, complete and
        // validated, to a client that streams (`inklingStreamsCalls`).
        self.streamedCallPolicy = handler?.streamsCalls == true || glmCalls != nil
            || (nativeInklingChannels && inklingStreamsCalls) ? streamedCalls : nil
        // The scheduler passes the prepared choice here on every path.
        settlesGemmaFrameAtLimit = streamedCalls?.settlesGemmaFrameAtLimit ?? GemmaAutoCallCheck.frameAtLimitEnabled
        self.allowsParallelCalls = streamedCalls?.allowsParallelCalls ?? true
        self.autoToolChoice = streamedCalls.map { $0.mode == .auto } ?? !requiresToolCall
        if requiresToolCall, handler?.format == .harmony { harmonyAnalysis = HarmonyForcedCallText() }
        harmonyAutoChoice = harmonyAutoToolGrammar && handler?.format == .harmony && streamedCalls?.mode == .auto
            ? streamedCalls : nil
        if nativeInklingChannels {
            groundingMessages = streamedCalls?.messages ?? []
            // An `auto` request that declares no tools renders no
            // `tool_declare`, so no call can be valid: a frame is answer text,
            // never a refusal (422 `undeclared_name`, or 422 `native_output`
            // unparsed).
            // Client stops follow (`Inkling2PromptContract.stopStringScope`).
            // A prompt that ends with an open answer message
            // (`Inkling2AnswerPrefill`) starts the output inside it.
            inklingParser = Inkling2OutputChannels(
                callsAreText: inklingUndeclaredCallsAreText && autoToolChoice && tools?.isEmpty != false,
                readsCallOpeningAnswer: tools?.isEmpty == false,
                startsInAnswer: inklingStartsInAnswer)
        } else if nativeGemmaChannels {
            gemmaParser = DiffusionGemmaChannelSplitter()
        } else if nativeGlimmerChannels {
            glimmerParser = MuseGlimmerChannelSplitter()
        } else if let nativePrefix {
            self.parser = NativeChannelSplitter(prefix: nativePrefix, protectToolFrames: handler != nil,
                qwenStructuredFrames: handler?.format == .qwen35 || handler?.format == .mimoV2,
                flintFrames: handler?.format == .flint,
                glmFrames: handler?.format == .glm5,
                tools: tools,
                preserveInnerReasoningSpans: preserveInnerReasoningSpans,
                absorbStrayThinkClose: absorbStrayThinkClose,
                // Nemotron 3.5 drafts calls after an early `</think>`, then closes again.
                holdsFramesAfterThought: handler?.format == .nemotron,
                promotesTrailingCalls: promotesTrailingReasoningCalls)
        }
    }

    /// Forward a completed message before a later message in the same
    /// chunk can fail. The lexer still owns recognition, including when a
    /// marker is split across chunks. No change to the generated bytes.
    static func forEachInklingMessageSlice(_ text: String, _ forward: (String) throws -> Void) rethrows {
        let bytes = text.utf8
        let close = Inkling2OutputChannels.endMessage.utf8
        let closeCount = close.count
        var start = bytes.startIndex
        for i in bytes.indices where bytes[i] == UInt8(ascii: ">") {
            let end = bytes.index(after: i)
            guard end != bytes.endIndex else { break }
            guard let markerStart = bytes.index(end, offsetBy: -closeCount, limitedBy: start),
                  bytes[markerStart..<end].elementsEqual(close) else { continue }
            try forward(String(decoding: bytes[start..<end], as: UTF8.self))
            start = end
        }
        try forward(start == bytes.startIndex ? text : String(decoding: bytes[start...], as: UTF8.self))
    }

    var usesNativeChannels: Bool { parser != nil || gemmaParser != nil || inklingParser != nil || glimmerParser != nil }

    /// True when calls leave as `.toolCallDelta` events while generated.
    var streamsToolCalls: Bool { streamedCallPolicy != nil }

    /// Streamed GLM frames never exposed that became text
    /// (`GLM5ToolCallStream.unparsedFrames`): the complete-call path's parse
    /// failures, for its `auto` fallback telemetry.
    var glmUnparsedFrames: Int { glmCalls?.unparsedFrames ?? 0 }

    /// The engine stopped at the token limit (`length`): a thought it cut off
    /// promotes none of its frames.
    mutating func outputReachedTokenLimit() {
        parser?.outputReachedTokenLimit()
    }

    /// Reasoning classified since the last call but withheld from the events
    /// at the caller's request. Its owner counts it as generated reasoning; it
    /// is never emitted, logged or part of the response hash.
    mutating func takeWithheldReasoning() -> String {
        defer { withheldReasoning = "" }
        return withheldReasoning
    }

    mutating func process(_ text: String) throws -> [MLXServerGenerationEvent] {
        guard let qwen4Calls else { return try classify(text) }
        // The grammar reads each piece before the parser does, one call at a time.
        var events: [MLXServerGenerationEvent] = []
        var rest = text[...]
        while !rest.isEmpty { events += try classify(qwen4Calls.read(&rest)) }
        return events
    }

    private mutating func classify(_ text: String) throws -> [MLXServerGenerationEvent] {
        try refuseUndeclaredHarmonyHeader(text)
        if inklingParser != nil {
            guard !stoppedAtRepeat else { return [] }
            let pieces = inklingParser!.parse(text)
            try checkNativeToolFailure()
            return try routeInkling(pieces, cutAtLimit: false)
        }
        if glimmerParser != nil { return try route(glimmerParser!.parse(text)) }
        let pieces: [ParsedReasoning]
        if gemmaParser != nil { pieces = gemmaParser!.parse(text) }
        else { pieces = parser != nil ? parser!.parse(text) : [.init(content: text, reasoningContent: nil)] }
        try checkReasoningState()
        try checkNativeToolFailure()
        return try route(pieces)
    }

    /// `cutAtLimit`: the engine cut the answer at the token limit and it ends
    /// as `length` (`TokenLimitCutPolicy`). What the flush releases is then an
    /// unfinished frame: forced-choice text is dropped and a native frame
    /// that no longer parses is not refused (the caller drops its text).
    /// Muse Glimmer then drops a tool call cut off mid-invoke.
    mutating func finishText(cutAtLimit: Bool = false) throws -> [MLXServerGenerationEvent] {
        if inklingParser != nil {
            // After a repeat-call guard's stop the parser's held bytes are
            // output after the response ended: never flushed.
            guard !stoppedAtRepeat else { return [] }
            let pieces = inklingParser!.finish()
            let events = try routeInkling(pieces, cutAtLimit: cutAtLimit)
            if !cutAtLimit { try checkNativeToolFailure() }
            return events
        }
        if glimmerParser != nil {
            return try route(glimmerParser!.finish(truncated: cutAtLimit), cutAtLimit: cutAtLimit)
        }
        let pieces = gemmaParser != nil ? gemmaParser!.finish() : (parser?.finish() ?? [])
        try checkReasoningState()
        try checkNativeToolFailure()
        let events = try route(pieces, cutAtLimit: cutAtLimit)
        if let handler, handler.format == .flint {
            // EOF can expose an incomplete frame only when the handler flushes.
            // Validate it here, before the caller's generic auto-mode residual
            // fallback can publish tool syntax as ordinary content. finish() is
            // idempotent for completed frames and does not drain validated calls.
            let failures = handler.parseFailureCount
            _ = handler.finish()
            flintResidual = handler.takeResidualText()
            notePartialStartTag(flintResidual, failuresBefore: failures)
            if !cutAtLimit { try checkNativeToolFailure() }
        }
        return events
    }

    /// End of generation for streamed calls: completes a call whose end tag
    /// is a stop token and flushes unexposed buffers. A call cut off by the
    /// output-token limit stays truncated, as in OpenAI streams, even when a
    /// lenient EOS parse reads its partial arguments as a different call;
    /// any other unfinished exposed call is model noncompliance. When the cut
    /// ends as `length` (`cutAtLimit`, `TokenLimitCutPolicy`), a call whose
    /// arguments the cut left incomplete stays open with the fragments it
    /// sent, unclosed, so the stream finishes `length` and no client can parse
    /// it, and one never exposed is not exposed. A call the flush completed
    /// on a format whose flush completes only closed payloads
    /// (`flushCompletesWholeCalls`) is complete and leaves as at a normal close.
    mutating func finishToolCalls(truncated: Bool, cutAtLimit: Bool = false) throws
        -> [MLXServerGenerationEvent]
    {
        guard let handler, let prepared = streamedCallPolicy else { return [] }
        var events = try closeOpenQwenCall(truncated: truncated, cutAtLimit: cutAtLimit)
        let unparsed = glmUnparsedFrames
        // Whichever source is in use: GLM's own stream or the handler. GLM's
        // never counts in `handler.parseFailureCount`, so the native checks
        // below never fire for it; its unparsed frames have their own rule.
        let gemma = settlesGemmaFrameAtLimit && cutAtLimit && autoToolChoice ? handler.finishGemmaFrameAtLimit() : nil
        var segments: [ToolCallStreamSegment]
        if let settled = gemma ?? glmCalls?.finish(cutAtLimit: cutAtLimit) {
            segments = settled
        } else {
            let failures = handler.parseFailureCount
            segments = handler.finishSegments()
            if segments.count == 1, case .text(let text) = segments[0] {
                notePartialStartTag(text, failuresBefore: failures)
            }
        }
        try refuseUnparsedGLMFrames(since: unparsed, cutAtLimit: cutAtLimit)
        if glmCalls?.droppedFrameAtCut == true {
            glmFramesDroppedAtCut = true
            if cutAtLimit { recordCutFrame(prepared) }
        }
        if cutAtLimit, hasNativeToolFailure {
            // A native frame the cut left unparsed is never published as text,
            // as on the complete-call path.
            segments.removeAll { if case .text = $0 { true } else { false } }
            recordCutFrame(prepared)
        } else {
            try refuseUnexposedNativeFailure(segments)
        }
        for segment in segments {
            // `parallel_tool_calls: false` drops a later call at a cut as
            // anywhere (`ParallelToolCallPolicy`): not the cut's to count.
            if cutAtLimit, laterCalls.drops(segment, exposedCalls: exposedCallCount, prepared: prepared) { continue }
            switch segment {
            case .callFailed where truncated:
                if (buffersCallDeltas || gemma != nil) && (allowsParallelCalls || completedToolCalls.isEmpty) {
                    truncatedToolCall = true
                }
                if cutAtLimit {
                    recordCut(leftOpen: openCallIndex != nil)
                    recordCutFrame(prepared)
                }
                openCallIndex = nil
            case .callCompleted(let call, _) where cutAtLimit && gemma == nil && flushCompletesWholeCalls
                && passesAtClose(call, prepared: prepared):
                // The flush completed this call, which on these formats it
                // does only when the payload closed (`</function>`, or the
                // JSON call object): complete and usable, routed as at a
                // normal close, and the response finishes `tool_calls`. One
                // whose start was never exposed leaves whole. A call that
                // fails the check a normal close applies stays the cut's
                // (below): at a cut nothing is refused.
                events += try routeToolSegment(buffersCallDeltas || openCallIndex != nil ? segment : .call(call),
                    prepared: prepared)
            case .call(let call) where cutAtLimit && gemma == nil && flushCompletesWholeCalls
                && passesAtClose(call, prepared: prepared):
                events += try routeToolSegment(segment, prepared: prepared)
            case .callCompleted where cutAtLimit && gemma == nil:
                // Its remainder is the parse's closure, not generated text.
                if buffersCallDeltas { truncatedToolCall = true }
                recordCut(leftOpen: openCallIndex != nil)
                recordCutFrame(prepared)
                openCallIndex = nil
            case .callStarted where cutAtLimit && gemma == nil:
                continue
            case .call where cutAtLimit && gemma == nil:
                if buffersCallDeltas { truncatedToolCall = true }
                recordCut(leftOpen: false)
                recordCutFrame(prepared)
            case .text(let text) where cutAtLimit && TokenLimitCutPolicy.cutFramesEndAtLength && opensFrame(text):
                // A frame the cut left before any of it was exposed: dropped,
                // never its markup as text.
                recordCut(leftOpen: false)
                recordCutFrame(prepared)
            case .text(let text) where cutAtLimit && TokenLimitCutPolicy.cutFramesEndAtLength && holdsCall
                && droppingPartialStartTag(text).unicodeScalars.count < text.unicodeScalars.count:
                // A start tag the cut left partial (`<tool_`) after a call
                // opens no call: its text is dropped; the text before it
                // stays. In an answer that holds no call it is text (default).
                let kept = droppingPartialStartTag(text)
                if !kept.isEmpty {
                    events += try routeToolSegment(.text(kept), prepared: prepared, truncated: truncated,
                        cutAtLimit: cutAtLimit)
                }
            default:
                events += try routeToolSegment(segment, prepared: prepared, truncated: truncated && gemma == nil,
                    cutAtLimit: cutAtLimit && gemma == nil)
            }
        }
        return events
    }

    /// A call recovered at the end of generation (`GPTOSSToolCallRecovery`),
    /// exposed and checked as a call never streamed is.
    mutating func recovered(_ call: ToolCall) throws -> [MLXServerGenerationEvent] {
        guard let prepared = streamedCallPolicy else { return [] }
        return try routeToolSegment(.call(call), prepared: prepared)
    }

    /// End of generation on its own (not at the token limit): a Qwen 3.5–3.8
    /// frame the output ends inside is closed with the framing it lacks, read
    /// like generated text, so its call completes or fails its checks as any
    /// other (`QwenOpenCallClosurePolicy`).
    private mutating func closeOpenQwenCall(truncated: Bool, cutAtLimit: Bool) throws
        -> [MLXServerGenerationEvent]
    {
        guard closesOpenQwenCalls, !truncated, !cutAtLimit, handler?.format == .qwen35, !nativeMiMoChannels,
            let closing = qwenFrame.closingAtEnd
        else { return [] }
        callsClosedAtEnd += 1
        return try route([.init(content: closing, reasoningContent: nil)])
    }

    private mutating func recordCut(leftOpen: Bool) {
        if leftOpen { callsLeftOpenAtCut += 1 } else { callsDroppedAtCut += 1 }
    }

    /// The cut fell inside an unfinished call frame: the response finishes
    /// `length` (`TokenLimitCutPolicy.cutFramesEndAtLength`). A later frame
    /// `parallel_tool_calls: false` drops anyway is not the cut's.
    private mutating func recordCutFrame(_ prepared: ToolChoicePromptPolicy.Prepared) {
        guard TokenLimitCutPolicy.cutFramesEndAtLength,
            prepared.allowsParallelCalls || completedToolCalls.isEmpty
        else { return }
        truncatedToolCall = true
    }

    /// The response holds a call: one exposed, completed or cut. A partial
    /// start tag the cut left after one is the next call's frame
    /// (`TokenLimitCutPolicy`).
    private var holdsCall: Bool {
        exposedCallCount > 0 || !completedToolCalls.isEmpty || callsLeftOpenAtCut + callsDroppedAtCut > 0
    }

    /// The format's call start tags; none without a handler.
    private var startTags: [String] {
        guard let parser = handler?.format.createParser() else { return [] }
        return ([parser.startTag].compactMap { $0 } + parser.alternateStartTags).filter { !$0.isEmpty }
    }

    /// The formats whose parser holds nothing but a frame at the end of
    /// generation; GLM keeps its own cut rules (a mention stays text,
    /// `GLM5ToolSuffix.textAtCut`).
    private var cutRuleReadsStartTags: Bool {
        guard let format = handler?.format else { return false }
        return [.qwen35, .xmlFunction, .nemotron, .json].contains(format)
    }

    /// Text the parser held at the end of generation that opens a call frame
    /// (it starts with one of the format's start tags): the frame the end
    /// left unfinished, not answer text. A partial start tag is not one. Only
    /// the formats `cutRuleReadsStartTags` names.
    func opensFrame(_ text: String) -> Bool {
        guard cutRuleReadsStartTags else { return false }
        let starts = startTags
        if ProviderScalarMarkers.isEnabled {
            // By scalar: a start tag followed by a combining mark still opens a frame.
            let trimmed = String(text.unicodeScalars.drop { $0.properties.isWhitespace })
            return starts.contains { ProviderScalarMarkers.hasPrefix(trimmed, $0) }
        }
        let trimmed = text.drop(while: \.isWhitespace)
        return starts.contains { trimmed.hasPrefix($0) }
    }

    /// The cut rule's second case (`TokenLimitCutPolicy`): on `.qwen35`,
    /// `.nemotron` and `.json` the end-of-generation flush completes a call
    /// only when its payload closed (`</function>`, or the JSON call object);
    /// a cut before that gives `.callFailed(.unterminated)` or the frame as
    /// text. So a call the flush completes at a cut is complete. GLM, Gemma,
    /// Harmony and MiMo keep their own rules.
    var flushCompletesWholeCalls: Bool {
        guard TokenLimitCutPolicy.cutFramesEndAtLength, let format = handler?.format else { return false }
        return [.qwen35, .nemotron, .json].contains(format)
    }

    /// Whether `call` passes the check a normal close would apply to it
    /// (`ToolConstraintValidation.validate`, without side effects). A flush-
    /// completed call that fails it at a cut (a forced call missing a required
    /// argument) is read as cut, `length`, as before: never refused there.
    func passesAtClose(_ call: ToolCall, prepared: ToolChoicePromptPolicy.Prepared) -> Bool {
        (try? ToolConstraintValidation.validate([call], prepared: prepared, responseStarted: responseStarted)) != nil
    }

    /// `text` without a trailing partial start tag (a proper prefix of one of
    /// the format's start tags, compared by scalar): at a cut after a call it
    /// opens no call and is dropped (`TokenLimitCutPolicy`). Same formats as
    /// `opensFrame`.
    func droppingPartialStartTag(_ text: String) -> String {
        guard cutRuleReadsStartTags else { return text }
        let drop = partialStartTagLength(text)
        guard drop > 0 else { return text }
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: text.unicodeScalars.dropLast(drop))
        return String(kept)
    }

    /// Whether `text` is, whole, a proper prefix of one of the format's start
    /// tags, by scalar (`<`, `<tool_c`): held at the end of generation, it
    /// opened no frame.
    func isPartialStartTag(_ text: String) -> Bool {
        let count = text.unicodeScalars.count
        return count > 0 && partialStartTagLength(text) == count
    }

    /// The scalar length of the longest suffix of `text` that is a proper
    /// prefix of one of the format's start tags.
    private func partialStartTagLength(_ text: String) -> Int {
        let scalars = Array(text.unicodeScalars)
        var longest = 0
        for tag in startTags {
            let tagScalars = Array(tag.unicodeScalars)
            var length = min(tagScalars.count - 1, scalars.count)
            while length > longest {
                if scalars.suffix(length).elementsEqual(tagScalars.prefix(length)) {
                    longest = length
                    break
                }
                length -= 1
            }
        }
        return longest
    }

    /// A lone partial start tag the handler's end-of-generation flush released
    /// (`released`) opened no frame, so the one parse failure that flush
    /// counted for it is not one (`partialStartTagFailures`). The SDK counts
    /// it because it parses every held buffer at the end, a held start-tag
    /// prefix included.
    private mutating func notePartialStartTag(_ released: String?, failuresBefore: Int) {
        guard let released, let handler, handler.parseFailureCount == failuresBefore + 1,
            isPartialStartTag(released)
        else { return }
        partialStartTagFailures += 1
    }

    /// The handler's parse failures, without those its end-of-generation flush
    /// counted for a lone partial start tag (`notePartialStartTag`).
    var toolParseFailures: Int { (handler?.parseFailureCount ?? 0) - partialStartTagFailures }

    /// The complete-call path at a cut (`finishCompleteCalls`): the residual
    /// text and the calls the withheld check dropped. A residual that opens a
    /// frame is the frame the cut left, dropped instead of shown, and the
    /// response finishes `length`, as when the check dropped a cut call
    /// (`TokenLimitCutPolicy.cutFramesEndAtLength`). Returns the residual to
    /// show.
    mutating func settleCompleteCallsAtCut(residual: String?, droppedCalls: Int, calls: Int,
                                           prepared: ToolChoicePromptPolicy.Prepared) -> String? {
        guard TokenLimitCutPolicy.cutFramesEndAtLength else { return residual }
        let frame = residual.map(opensFrame) ?? false
        if frame || droppedCalls > 0 || glmFramesDroppedAtCut || hasNativeToolFailure,
            prepared.allowsParallelCalls || calls == 0
        {
            truncatedToolCall = true
        }
        // A partial start tag the cut left after calls opens no call: dropped.
        // In an answer that holds no call it is the answer's text (`<`).
        guard !frame, let residual else { return nil }
        return calls + droppedCalls > 0 ? droppingPartialStartTag(residual) : residual
    }

    private func checkReasoningState() throws {
        if rejectedNativeGemmaReasoning {
            throw disabledNativeReasoningFailure
        }
        if parser?.reasoningNestingLimitExceeded == true {
            throw MultiModelBatchSchedulerEngineError.toolChoiceViolation(
                "native reasoning span nesting exceeded the safety limit")
        }
    }

    func visibleEvent(_ text: String) -> MLXServerGenerationEvent {
        usesNativeChannels ? .parsed(.init(content: text, reasoningContent: nil)) : .content(text)
    }

    private var disabledNativeReasoningFailure: MultiModelBatchSchedulerEngineError {
        let message = "native reasoning output is disabled for this request"
        // A forced-tool failure stays model noncompliance (422), preserving
        // bounded failover and the existing provider-reputation exemption.
        return requiresToolCall || nativeMiMoRequiresConstraint
            ? .toolChoiceViolation(message) : .generationFailed(message)
    }

    /// A native family's (Inkling 2, MiMo, GLM, Flint, Muse Glimmer) own call
    /// frame failed to parse.
    /// An `auto` GLM suffix that `finishCompleteCalls` returned as text is not
    /// a failure; one the SDK refused while streaming still is. Neither is a
    /// lone partial start tag held at the end (`notePartialStartTag`).
    var hasNativeToolFailure: Bool {
        if let inklingParser { return !inklingParser.toolFailures.isEmpty }
        if glimmerParser != nil {
            return (glimmerReader == nil ? handler?.parseFailureCount ?? 0 : 0) + glimmerToolFailures > 0
        }
        return (nativeMiMoChannels || handler?.format == .glm5 || handler?.format == .flint)
            && toolParseFailures > 0 && !glmSuffixSplit
    }

    /// The first Inkling 2 call frame that did not parse, for telemetry.
    var inklingToolFailure: Inkling2ToolFrameFailure? { inklingParser?.toolFailures.first }

    /// The public line naming an Inkling 2 frame failure (`checkNativeToolFailure`).
    private static let frameFailureLogger = ProviderLogger(
        subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "inference")

    /// Streamed path: a native frame that failed to parse before any of it
    /// was exposed comes back as text; refuse it before that text leaves, as
    /// the complete-call path does. An exposed call that failed is refused by
    /// its own segment, with its check (`routeToolSegment`).
    private func refuseUnexposedNativeFailure(_ segments: [ToolCallStreamSegment]) throws {
        guard hasNativeToolFailure,
            !segments.contains(where: { if case .callFailed = $0 { true } else { false } })
        else { return }
        try checkNativeToolFailure()
    }

    /// Also called after the SDK EOS flush, before residual text or any call
    /// is published. GLM validates the entire retained suffix only at EOS; on
    /// an `auto` request a suffix that does not parse there is text
    /// (`finishCompleteCalls`), not a failure. A suffix the SDK rejects as
    /// oversized while streaming still fails. A Muse Glimmer tool frame that
    /// holds no call is the model's output failing, never the provider's:
    /// it is refused as noncompliance (422) on every request.
    func checkNativeToolFailure() throws {
        guard hasNativeToolFailure else { return }
        let model = inklingParser != nil ? "Inkling"
            : glimmerParser != nil ? "Muse Glimmer"
            : handler?.format == .glm5 ? "GLM" : handler?.format == .flint ? "Flint" : "MiMo"
        let message = "native \(model) tool output is invalid"
        // An Inkling 2 or Muse Glimmer frame that does not parse is the model's
        // answer breaking its own call contract, whatever the request's choice:
        // model noncompliance (422 `tool_noncompliance`, `tool_check`
        // `native_output`), as a forced choice's failure is. An untyped 500
        // would count against the Mac that served it, although the frame is
        // the model's output.
        if let failure = inklingToolFailure {
            // Which frame check failed, as a fixed public line (no content), so
            // a run of these failures names its kind without a code read.
            Self.frameFailureLogger.error(ProviderOperationalMessage(inklingToolFrameFailure: failure))
        }
        if requiresToolCall || nativeMiMoRequiresConstraint || inklingParser != nil || glimmerParser != nil {
            throw MultiModelBatchSchedulerEngineError.toolChoiceViolation(message)
        }
        throw MultiModelBatchSchedulerEngineError.generationFailed(message)
    }

    /// End of generation on the complete-call path: the handler's calls and
    /// its residual text. An `auto` GLM suffix that did not parse as one batch
    /// is split into text and its final calls (`GLM5ToolSuffix`; such a suffix
    /// in an output the token limit cut off is all text, while one that parses
    /// keeps its calls). A suffix whose release would expose a think marker
    /// from inside a tool frame keeps failing, as before. When the cut ends
    /// the answer as `length` (`cutAtLimit`, `TokenLimitCutPolicy`), such a
    /// suffix is not split, the frames that end it are dropped, and one whose
    /// kept text would still expose a think marker is dropped whole
    /// (`GLM5ToolSuffix.textAtCut`), never failing.
    mutating func finishCompleteCalls(truncated: Bool, cutAtLimit: Bool = false) throws
        -> (calls: [ToolCall], residual: String?)
    {
        if inklingParser != nil {
            // Every frame closed in `finishText`; no text is held as a suffix.
            defer { inklingCalls = [] }
            return (inklingCalls, nil)
        }
        // The reference reading's calls, with or without declared tools: the
        // request's validation decides what leaves (`MuseGlimmerToolCallReading`).
        if glimmerReader != nil { return (glimmerCalls, nil) }
        guard let handler else { return ([], nil) }
        // Only framing enters the handler here; it reads it into the frame.
        _ = try closeOpenQwenCall(truncated: truncated, cutAtLimit: cutAtLimit)
        settledGemmaCallsAtLimit = settlesGemmaFrameAtLimit && cutAtLimit && autoToolChoice && handler.supportsGemmaFrameAtLimit
        let gemma = settledGemmaCallsAtLimit ? handler.finishGemmaFrameAtLimit() : nil
        let failures = handler.parseFailureCount
        let calls = handler.finish()
        if allowsParallelCalls || calls.isEmpty {
            truncatedToolCall = gemma?.contains { if case .callFailed = $0 { true } else { false } } ?? false
        }
        // A held partial Gemma start tag the limit cut is the answer's own
        // text (`GemmaHeldStartAtLimit`): it ends the residual, as on the
        // streamed path, never a cut call.
        let heldText = gemma?.compactMap { segment -> String? in
            if case .text(let text) = segment { return text }
            return nil
        }.joined() ?? ""
        let flushed = handler.takeResidualText()
        notePartialStartTag(flushed, failuresBefore: failures)
        // Flint's flush ran in `finishText`, which noted its residual; this
        // one finds nothing held.
        let taken = flushed ?? flintResidual
        flintResidual = nil
        let residual = heldText.isEmpty ? taken : (taken ?? "") + heldText
        for call in calls { try refuseUndeclaredHarmonyCall(call) }
        guard returnsUnparsedGLMOutputAsText, calls.isEmpty, let residual else { return (calls, residual) }
        if cutAtLimit {
            guard let kept = GLM5ToolSuffix.textAtCut(residual, tools: tools) else {
                glmFramesDroppedAtCut = true
                return ([], nil)
            }
            glmSuffixSplit = true
            glmFramesDroppedAtCut = kept.utf8.count < residual.utf8.count
            return ([], kept)
        }
        switch GLM5ToolSuffix.split(residual, tools: tools, truncated: truncated) {
        case .text(let text, calls: let found):
            glmSuffixSplit = true
            return (found, text)
        case .ambiguous:
            throw MultiModelBatchSchedulerEngineError.generationFailed("native GLM tool output is invalid")
        }
    }

    private var returnsUnparsedGLMOutputAsText: Bool {
        handler?.format == .glm5 && glmUnparsedOutputIsText && autoToolChoice
    }

    /// Inkling 2's pieces: reasoning as on every native channel; answer text
    /// as visible content, refused for a forced choice; each call when its
    /// frame closed, checked before it leaves (streamed) or held to the end.
    private mutating func routeInkling(_ pieces: [Inkling2OutputPiece], cutAtLimit: Bool) throws
        -> [MLXServerGenerationEvent]
    {
        var events: [MLXServerGenerationEvent] = []
        for piece in pieces {
            switch piece {
            case .reasoning(let reasoning):
                guard !reasoning.isEmpty else { continue }
                if withholdReasoning {
                    withheldReasoning += reasoning
                    if withheldReasoningHeartbeat, !sentWithheldReasoningHeartbeat {
                        sentWithheldReasoningHeartbeat = true
                        events.append(InklingWithheldReasoningHeartbeat.event)
                    }
                } else {
                    events.append(.parsed(.init(content: "", reasoningContent: reasoning)))
                }
            case .content(let text):
                guard !text.isEmpty else { continue }
                if requiresToolCall {
                    try refuseForcedText(text, cutAtLimit: cutAtLimit)
                    continue
                }
                events.append(visibleEvent(text))
            case .toolCall(let call):
                // An identical repeat of the call before it is consumed, never
                // exposed, validated or held, and ends the response: nothing
                // after it is routed (`InklingRepeatCallGuard`).
                if repeatCallGuard, InklingRepeatCallGuard.isRepeat(call, of: lastInklingCall) {
                    InklingRepeatCallGuard.recordStop()
                    stoppedAtRepeat = true
                    return events
                }
                // A same-tool rule ends it the same way (`InklingSameToolGuard`).
                let run = sameToolRun?.name == call.function.name ? (sameToolRun?.length ?? 0) + 1 : 1
                if let stop = sameToolStop(call, run: run) {
                    InklingSameToolGuard.recordStop(stop)
                    stoppedAtRepeat = true
                    return events
                }
                sameToolRun = (call.function.name, run)
                lastInklingCall = call
                if let prepared = streamedCallPolicy {
                    events += try routeToolSegment(.call(call), prepared: prepared)
                } else {
                    inklingCalls.append(call)
                }
            }
        }
        return events
    }

    /// The same-tool rule that ends the response at `call`, `run` its place in
    /// its run; the conversation's text is read once, at the first grounding check.
    private mutating func sameToolStop(_ call: ToolCall, run: Int) -> InklingSameToolGuard.Stop? {
        guard sameToolCap || sameToolGrounding else { return nil }
        if sameToolGrounding, run > InklingSameToolGuard.groundedRun, groundingText == nil {
            groundingText = InklingSameToolGuard.conversationText(groundingMessages)
        }
        return InklingSameToolGuard.stop(call, run: run, text: groundingText ?? "",
            grounding: sameToolGrounding, capping: sameToolCap)
    }

    /// Muse Glimmer's channels are already scoped: reasoning and the answer
    /// never pass the tool parser, and only a tool channel's invokes reach it.
    /// A call leaves at the engine terminal, validated like any complete call.
    /// At a cut (`cutAtLimit`) a frame that failed is dropped, not refused.
    private mutating func route(
        _ pieces: [MuseGlimmerChannelSplitter.Piece], cutAtLimit: Bool = false
    ) throws -> [MLXServerGenerationEvent] {
        var events: [MLXServerGenerationEvent] = []
        for piece in pieces {
            switch piece {
            case .reasoning(let text):
                if withholdReasoning {
                    withheldReasoning += text
                } else {
                    events.append(.parsed(.init(content: "", reasoningContent: text)))
                }
            case .content(let text):
                if requiresToolCall {
                    try refuseForcedText(text, cutAtLimit: cutAtLimit)
                    continue
                }
                events.append(visibleEvent(text))
            case .invoke(let element):
                if let glimmerReader {
                    let reading = glimmerReader.read(element)
                    glimmerCalls += reading.calls.map(\.toolCall)
                    // An invoke that names no tool is no call.
                    if reading.calls.isEmpty || reading.unnamedInvokes > 0 || reading.endsInsideInvoke {
                        glimmerToolFailures += 1
                    }
                    continue
                }
                // Without declared tools there is no parser: the call is invalid.
                guard let handler else {
                    glimmerToolFailures += 1
                    continue
                }
                // The parser returns a frame it rejects as text. On a tool
                // channel that text is protocol, never an answer: the count
                // below fails the request instead.
                _ = handler.processChunk(
                    MuseGlimmerToolFrame.block(invoke: element, declaredNames: declaredToolNames))
            case .malformedToolFrame:
                glimmerToolFailures += 1
            }
        }
        if !cutAtLimit { try checkNativeToolFailure() }
        return events
    }

    private mutating func route(_ pieces: [ParsedReasoning], cutAtLimit: Bool = false) throws
        -> [MLXServerGenerationEvent]
    {
        var events: [MLXServerGenerationEvent] = []
        for piece in pieces {
            if let reasoning = piece.reasoningContent, !reasoning.isEmpty {
                if (gemmaParser != nil && !nativeGemmaReasoningEnabled) || rejectMiMoThought {
                    // Empty native envelopes may contain framing whitespace.
                    // Never promote a call/example from an unclosed thought,
                    // or expose disabled thought before a later error frame.
                    if !ToolChoiceEnforcementPolicy.isFramingWhitespace(reasoning) {
                        rejectedNativeGemmaReasoning = true
                        throw disabledNativeReasoningFailure
                    }
                } else if withholdReasoning {
                    // Classified exactly like visible reasoning, so its
                    // tool-like text stays inert; only emission differs.
                    withheldReasoning += reasoning
                } else {
                    events.append(.parsed(.init(content: "", reasoningContent: reasoning)))
                }
            }
            guard !piece.content.isEmpty else { continue }
            if handler != nil { qwenFrame.observe(piece.content) }
            if let handler, let prepared = streamedCallPolicy {
                let unparsed = glmUnparsedFrames
                let segments = glmCalls?.process(piece.content) ?? handler.processChunkSegments(piece.content)
                try refuseUnparsedGLMFrames(since: unparsed, cutAtLimit: cutAtLimit)
                try refuseUnexposedNativeFailure(segments)
                for segment in segments {
                    events += try routeToolSegment(segment, prepared: prepared, cutAtLimit: cutAtLimit)
                }
                continue
            }
            let visible: String?
            if let handler { visible = handler.processChunk(piece.content) }
            else { visible = piece.content }
            // Complete malformed frames may be returned as visible fallback
            // by the shared parser. Refuse BEFORE exposing that return value,
            // including pieces produced by finishText. Other families retain
            // their existing fallback contract.
            try checkNativeToolFailure()
            guard let visible, !visible.isEmpty else { continue }
            if let shown = try showHarmonyAnalysis(visible) {
                if !shown.isEmpty { events.append(visibleEvent(shown)) }
                continue
            }
            if requiresToolCall {
                try refuseForcedText(visible, cutAtLimit: cutAtLimit)
                continue
            }
            events.append(visibleEvent(visible))
        }
        return events
    }

    /// A streamed GLM frame never exposed that did not parse (more than
    /// `count` now) fails as the complete-call path's parse failure does,
    /// before its text is routed: forced, with that path's
    /// `toolChoiceViolation` (`native_output`); `auto` with
    /// `DARKBLOOM_GLM_TOOL_TEXT_FALLBACK` off, with its `generationFailed`.
    /// Otherwise an `auto` frame is text. At a cut, the cut decides.
    private func refuseUnparsedGLMFrames(since count: Int, cutAtLimit: Bool) throws {
        guard !cutAtLimit, glmUnparsedFrames > count else { return }
        let message = "native GLM tool output is invalid"
        if requiresToolCall { throw MultiModelBatchSchedulerEngineError.toolChoiceViolation(message) }
        if !glmUnparsedOutputIsText { throw MultiModelBatchSchedulerEngineError.generationFailed(message) }
    }

    /// A forced GPT-OSS answer's text, streamed calls or complete: its
    /// analysis messages, which the stream's Harmony parser turns into
    /// reasoning, are shown; any other text is refused. Nil for every other
    /// request.
    private mutating func showHarmonyAnalysis(_ text: String) throws -> String? {
        guard var analysis = harmonyAnalysis else { return nil }
        guard let shown = analysis.filter(text) else {
            throw MultiModelBatchSchedulerEngineError.toolChoiceViolation(
                "forced tool_choice produced visible text before a validated call")
        }
        harmonyAnalysis = analysis
        return shown
    }

    /// A forced answer is calls only, streamed or complete. Framing
    /// whitespace around and between call frames is not an answer on any
    /// path, including legacy Qwen text without native channels. Neither is
    /// the unfinished frame a cut flushes. Any other text is refused.
    private func refuseForcedText(_ text: String, cutAtLimit: Bool) throws {
        if cutAtLimit || ToolChoiceEnforcementPolicy.isFramingWhitespace(text) { return }
        throw MultiModelBatchSchedulerEngineError.toolChoiceViolation(
            "forced tool_choice produced visible text before a validated call")
    }

    /// Streamed calls are `auto`, the forced calls of Gemma 4, Qwen 3.5–3.8,
    /// GPT-OSS, MiMo V2.6, Nemotron 3.5 and Bonsai 2, and GLM's `auto` and
    /// forced calls, to a client that streams (`ToolStreamPreparation`).
    /// Each is validated (declared name, schema, cardinality) as soon as that
    /// is decidable: the cardinality at its first fragment, the arguments
    /// when its frame closes. For `auto` without `strict`, or once the
    /// response started (`StrictToolCallPolicy`), only the cardinality is
    /// (`returnsAutoCallsAsGenerated(afterResponseStarted:)`); a forced call
    /// is always checked in full.
    private mutating func routeToolSegment(
        _ segment: ToolCallStreamSegment, prepared: ToolChoicePromptPolicy.Prepared, truncated: Bool = false,
        cutAtLimit: Bool = false
    ) throws -> [MLXServerGenerationEvent] {
        if laterCalls.drops(segment, exposedCalls: exposedCallCount, prepared: prepared) { return [] }
        if case .call(let call) = segment { try refuseUndeclaredHarmonyCall(call) }
        switch segment {
        case .text(let text):
            // The SDK returns the original framed text when it cannot start a call.
            // A literal partial marker in a normal answer is still text.
            if buffersCallDeltas, (handler?.parseFailureCount ?? 0) > 0, Self.isQwenFrameFallback(text) {
                if cutAtLimit {
                    if allowsParallelCalls || completedToolCalls.isEmpty { truncatedToolCall = true }
                    return []
                }
                throw MultiModelBatchSchedulerEngineError.toolChoiceViolation(
                    ToolNoncomplianceCheck.streamedCallViolation(.malformed))
            }
            // What a cut's flush releases is the unfinished frame, dropped
            // below (`refuseForcedText`), never a message to show.
            if !cutAtLimit, !text.isEmpty, let shown = try showHarmonyAnalysis(text) {
                return shown.isEmpty ? [] : [visibleEvent(shown)]
            }
            if requiresToolCall {
                try refuseForcedText(text, cutAtLimit: cutAtLimit)
                return []
            }
            return text.isEmpty ? [] : [visibleEvent(text)]
        case .callStarted(let name):
            // The SDK still checks its incremental arguments against the final parse.
            // Leave the wire index unassigned until the complete call passes validation.
            if buffersCallDeltas { return [] }
            let index = try admitCall(prepared)
            openCallIndex = index
            openCallName = name
            qwen4Calls?.start()
            return [.toolCallDelta(.init(index: index, name: name))]
        case .callArguments(let fragment):
            guard let index = openCallIndex, !fragment.isEmpty else { return [] }
            try qwen4Calls?.append(fragment)
            return [.toolCallDelta(.init(index: index, arguments: fragment))]
        case .callCompleted(let call, let remainder):
            if buffersCallDeltas { return try publishWhole(call, prepared: prepared, truncated: truncated) }
            guard let index = openCallIndex else { return [] }
            openCallIndex = nil
            try qwen4Calls?.requireWholeCall()
            do {
                try validate(call, prepared: prepared, truncated: truncated)
            } catch {
                guard let qwen4Calls else { throw error }
                throw qwen4Calls.failure(.schema)
            }
            try qwen4Calls?.finish(call, remainder: remainder, prepared: prepared)
            completedToolCalls.append(call)
            return [.toolCallDelta(.init(index: index, arguments: remainder, completed: call))]
        case .callFailed(let failure):
            defer { openCallIndex = nil }
            if let qwen4Calls, openCallIndex != nil { throw qwen4Calls.parseFailure(failure) }
            // Only the part already sent left, so this is never a finished
            // call (`FailedStreamedCallPolicy`): refused with its check.
            guard !refusesFailedStreamedCalls,
                prepared.returnsAutoCallsAsGenerated(afterResponseStarted: responseStarted),
                let index = openCallIndex, let name = openCallName
            else {
                throw MultiModelBatchSchedulerEngineError.toolChoiceViolation(
                    ToolNoncomplianceCheck.streamedCallViolation(failure))
            }
            if !prepared.returnsAutoCallsAsGenerated { strictCallsReturnedAsGenerated += 1 }
            callsClosedUnparsed += 1
            // Switched off: the arguments already left as generated (OpenAI's
            // raw `arguments` string for JSON that does not parse). Only close
            // the call, so the response finishes with `tool_calls`; the closing
            // call's empty arguments are never sent, and a call that did not
            // parse is not one of `completedToolCalls`.
            return [.toolCallDelta(.init(index: index,
                completed: ToolCall(function: .init(name: name, arguments: [String: MLXLMCommon.JSONValue]()))))]
        case .call(let call):
            // Never exposed (e.g. an undeclared name): validate before showing.
            let events = try publishWhole(call, prepared: prepared, truncated: truncated)
            if !events.isEmpty { qwen4Calls?.holdWhole() }
            return events
        }
    }

    /// The Qwen parser accepts an XML function or a JSON object inside this wrapper.
    /// An unfinished wrapper by itself can be a literal in ordinary answer text.
    private static func isQwenFrameFallback(_ text: String) -> Bool {
        let opening = "<tool_call>"
        if ProviderScalarMarkers.isEnabled {
            // By scalar: a mark next to the wrapper's tags does not hide them.
            guard ProviderScalarMarkers.hasPrefix(text, opening) else { return false }
            let payload = String(text.unicodeScalars.dropFirst(opening.unicodeScalars.count)
                .drop { $0.properties.isWhitespace })
            return ProviderScalarMarkers.hasSuffix(text, "</tool_call>")
                || ProviderScalarMarkers.hasPrefix(payload, "<function=") || ProviderScalarMarkers.hasPrefix(payload, "{")
        }
        guard text.hasPrefix(opening) else { return false }
        let payload = text.dropFirst(opening.count).drop(while: \.isWhitespace)
        return text.hasSuffix("</tool_call>") || payload.hasPrefix("<function=") || payload.hasPrefix("{")
    }

    private mutating func publishWhole(_ call: ToolCall, prepared: ToolChoicePromptPolicy.Prepared,
                                      truncated: Bool) throws -> [MLXServerGenerationEvent] {
        // `ToolCallSchemaGuard`: the call as checked against the declaration
        // as received (repaired where that is safe), dropped from a response
        // that started, or refused.
        guard let call = try ToolCallSchemaGuard.admit(call, prepared: prepared, modelID: prepared.guardModelID,
            modelType: prepared.guardModelType, responseStarted: responseStarted, cutAtLimit: truncated)
        else {
            callsDroppedBySchemaGuard += 1
            return []
        }
        try validate(call, prepared: prepared, truncated: truncated)
        let index = try admitCall(prepared)
        completedToolCalls.append(call)
        // The call's own JSON: members in generation order when its parser kept
        // them (`ToolArgumentOrder`), as the non-stream response writes them.
        let arguments = String(decoding: try call.function.encodedArguments(using: .openAIServer), as: UTF8.self)
        return [.toolCallDelta(.init(index: index, name: call.function.name, arguments: arguments, completed: call))]
    }

    /// One call's check; counts a `strict` call that fails it but leaves as
    /// generated because the response started, and any call returned as
    /// generated that breaks the request's declaration.
    private mutating func validate(_ call: ToolCall, prepared: ToolChoicePromptPolicy.Prepared, truncated: Bool)
        throws
    {
        try ToolConstraintValidation.validate([call], prepared: prepared, truncated: truncated,
            responseStarted: responseStarted)
        if responseStarted, prepared.strictCallsAsGenerated, !prepared.returnsAutoCallsAsGenerated,
            (try? ToolConstraintValidation.validate([call], prepared: prepared, truncated: truncated)) == nil
        {
            strictCallsReturnedAsGenerated += 1
        }
        callsBreakingDeclaration += ToolConstraintValidation.countBreakingDeclaration([call], prepared: prepared,
            responseStarted: responseStarted)
    }

    /// A GPT-OSS `auto` call to a function the request did not declare is
    /// refused as a `strict` request refuses it (`undeclared_name`, 422 model
    /// noncompliance), with or without `strict` and before or after the
    /// response started: no declared function can stand in for it, and its
    /// frame is not an answer. Reached where the grammar released the name (a
    /// name no declared function continues, `GPTOSSAutoToolConstraint`) or did
    /// not run (a cluster pair, a native-tracked engine, a declined request).
    /// With `DARKBLOOM_HARMONY_AUTO_TOOL_GRAMMAR` off, calls leave as generated.
    private func refuseUndeclaredHarmonyCall(_ call: ToolCall) throws {
        guard let prepared = harmonyAutoChoice, !prepared.allowedToolNames.contains(call.function.name) else { return }
        throw MultiModelBatchSchedulerEngineError.toolChoiceViolation(ToolNoncomplianceCheck.undeclaredNameViolation)
    }

    /// The same refusal, when the header that names an undeclared function
    /// closes (`<|message|>`), read from the raw output before any parser:
    /// the call is refused whatever the Harmony parsers make of its frame
    /// after that. A frame they return as no call and no text (one whose
    /// arguments spell another call header) is never dropped silently, and
    /// never served or recovered as a declared call. It covers every call
    /// that would be served: each call when parallel calls are on, the first
    /// call header under `parallel_tool_calls: false`. A call past that
    /// one-call limit is dropped unvalidated, as before
    /// (`ParallelToolCallPolicy.LaterCallFilter`).
    private mutating func refuseUndeclaredHarmonyHeader(_ text: String) throws {
        guard let prepared = harmonyAutoChoice else { return }
        for name in harmonyRecipients.recipients(closedBy: text) {
            harmonyCallHeaders += 1
            if !prepared.allowsParallelCalls, harmonyCallHeaders > 1 { continue }
            guard !prepared.allowedToolNames.contains(name) else { continue }
            throw MultiModelBatchSchedulerEngineError.toolChoiceViolation(ToolNoncomplianceCheck.undeclaredNameViolation)
        }
    }

    private mutating func admitCall(_ prepared: ToolChoicePromptPolicy.Prepared) throws -> Int {
        if !prepared.allowsParallelCalls, exposedCallCount > 0 {
            throw MultiModelBatchSchedulerEngineError.toolChoiceViolation(
                ToolNoncomplianceCheck.parallelViolation)
        }
        defer { exposedCallCount += 1 }
        return exposedCallCount
    }
}

/// The function each Harmony header names, read from GPT-OSS's raw output as
/// it streams. A header runs from the end of the last message (or from the
/// start of the output, which follows the prompt's `<|start|>assistant`) to
/// `<|message|>`; its recipient is `to=functions.<name>`. Text inside a
/// message, up to `<|end|>`, `<|call|>` or `<|return|>`, is never a header:
/// a recipient spelled in an analysis or in a call's arguments is not one.
struct HarmonyRecipientWatch: Sendable {
    private static let messageOpener = "<|message|>"
    private static let messageEnds = ["<|end|>", "<|call|>", "<|return|>"]
    private static let recipient = "to=functions."
    /// The most open-header text kept (UTF-8 bytes).
    private static let headerLimit = 4_096
    /// Kept from an open message: longer than any end marker.
    private static let markerTail = 16
    private var inMessage = false
    /// The open header so far, or the tail of the open message.
    private var pending = ""

    /// The function names of the headers `text` closes, in order.
    mutating func recipients(closedBy text: String) -> [String] {
        pending += text
        var names: [String] = []
        while true {
            if inMessage {
                let ends = Self.messageEnds.compactMap { pending.range(of: $0, options: .literal) }
                guard let end = ends.min(by: { $0.lowerBound < $1.lowerBound }) else {
                    pending = String(pending.suffix(Self.markerTail))
                    return names
                }
                pending = String(pending[end.upperBound...])
                inMessage = false
            } else {
                guard let opener = pending.range(of: Self.messageOpener, options: .literal) else {
                    if pending.utf8.count > Self.headerLimit { pending = String(pending.suffix(Self.headerLimit)) }
                    return names
                }
                let header = pending[..<opener.lowerBound]
                if let start = header.range(of: Self.recipient, options: [.backwards, .literal]) {
                    let name = String(header[start.upperBound...].prefix {
                        $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "."
                    })
                    if !name.isEmpty { names.append(name) }
                }
                pending = String(pending[opener.upperBound...])
                inMessage = true
            }
        }
    }
}
