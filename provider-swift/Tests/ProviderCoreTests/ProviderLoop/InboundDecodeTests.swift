import Foundation
import MLXLMServer
import Testing

@testable import ProviderCore

// Regression coverage for #252: the inbound chat-request decoder used to
// reject several *valid* OpenAI shapes with HTTP 400 and surface a
// misleading `tools[0].function` error (from a legacy fallback decoder)
// instead of the real reason. `decodeOpenAIRequest` now strict-decodes on
// the fast path and normalises the known valid-but-rejected shapes on the
// cold path, surfacing the genuine error when it can't repair the body.
@Suite("Inbound chat-request decode (#252)")
struct InboundDecodeTests {

    private func decode(_ json: String) throws -> OpenAIChatCompletionRequest {
        try ProviderLoop.decodeOpenAIRequest(Data(json.utf8))
    }

    // MARK: - Fast path (unchanged behaviour)

    @Test("well-formed request decodes unchanged")
    func wellFormedRequestDecodes() throws {
        let req = try decode(#"""
        {"model":"m","messages":[{"role":"user","content":"hi"}],"temperature":0.7}
        """#)
        #expect(req.model == "m")
        #expect(req.messages.count == 1)
        #expect(req.messages[0].role == .user)
        #expect(req.messages[0].textContent == "hi")
        #expect(req.temperature == 0.7)
        #expect(req.tools == nil)
    }

    @Test("standard function tool decodes on the fast path")
    func standardFunctionToolDecodes() throws {
        let req = try decode(#"""
        {"model":"m","messages":[{"role":"user","content":"x"}],
         "tools":[{"type":"function","function":{"name":"add"}}]}
        """#)
        #expect(req.tools?.count == 1)
        #expect(req.tools?.first?.function.name == "add")
    }

    @Test("OpenRouter reasoning and named tool choice survive inbound decoding")
    func openRouterToolControlsDecode() throws {
        let req = try decode(#"""
        {
          "model":"gemma-4-26b",
          "messages":[{"role":"user","content":"weather in Boston?"}],
          "tools":[{"type":"function","function":{"name":"get_current_weather","strict":true,
            "parameters":{"type":"object","properties":{"location":{"type":"string"}}}}}],
          "tool_choice":{"type":"function","function":{"name":"get_current_weather"}},
          "reasoning":{"enabled":true},
          "stream":true
        }
        """#)

        #expect(req.reasoning?.enabled == true)
        #expect(req.toolChoice == .function(name: "get_current_weather"))
        #expect(req.tools?.first?.function.name == "get_current_weather")
    }

    // MARK: - Hosted / builtin / custom tools (pass-through ignore)

    @Test("hosted web_search tool is dropped, request still decodes")
    func hostedToolIsDropped() throws {
        let req = try decode(#"""
        {"model":"m","messages":[{"role":"user","content":"search"}],
         "tools":[{"type":"web_search"}]}
        """#)
        #expect(req.messages[0].textContent == "search")
        #expect(req.tools?.isEmpty == true)
    }

    @Test("custom tool is dropped, request still decodes")
    func customToolIsDropped() throws {
        let req = try decode(#"""
        {"model":"m","messages":[{"role":"user","content":"x"}],
         "tools":[{"type":"custom","custom":{"name":"my_tool"}}]}
        """#)
        #expect(req.tools?.isEmpty == true)
    }

    @Test("mixed tools keep function shapes and drop hosted/builtin ones")
    func mixedToolsKeepFunctionDropHosted() throws {
        let req = try decode(#"""
        {"model":"m","messages":[{"role":"user","content":"x"}],
         "tools":[
           {"type":"function","function":{"name":"add","parameters":{"type":"object"}}},
           {"type":"web_search"},
           {"type":"file_search"},
           {"type":"code_interpreter"}
         ]}
        """#)
        #expect(req.tools?.count == 1)
        #expect(req.tools?.first?.function.name == "add")
    }

    // MARK: - Messages that omit `content`

    @Test("assistant message with tool_calls and no content decodes")
    func contentlessAssistantToolCallsDecodes() throws {
        let req = try decode(#"""
        {"model":"m","messages":[
           {"role":"assistant","tool_calls":[
             {"id":"call_1","type":"function",
              "function":{"name":"get_weather","arguments":"{\"city\":\"SF\"}"}}
           ]}
        ]}
        """#)
        #expect(req.messages.count == 1)
        #expect(req.messages[0].role == .assistant)
        #expect(req.messages[0].textContent == "")
        #expect(req.messages[0].toolCalls?.count == 1)
        #expect(req.messages[0].toolCalls?.first?.function.name == "get_weather")
        #expect(req.messages[0].toolCalls?.first?.function.arguments == #"{"city":"SF"}"#)
    }

    @Test("explicit content:null survives the cold path")
    func explicitNullContentSurvives() throws {
        // `developer` forces the cold path; the explicit null must be left
        // intact (not clobbered) and decode to empty content.
        let req = try decode(#"""
        {"model":"m","messages":[{"role":"developer","content":null}]}
        """#)
        #expect(req.messages[0].role == .system)
        #expect(req.messages[0].textContent == "")
    }

    // MARK: - Scalar stop (regression from retiring the legacy lift)

    @Test("scalar stop string is wrapped into a one-element array")
    func scalarStopStringIsWrapped() throws {
        let req = try decode(#"""
        {"model":"m","messages":[{"role":"user","content":"hi"}],"stop":"</s>"}
        """#)
        #expect(req.stop == ["</s>"])
    }

    @Test("array stop decodes unchanged on the fast path")
    func arrayStopDecodes() throws {
        let req = try decode(#"""
        {"model":"m","messages":[{"role":"user","content":"hi"}],"stop":["</s>","<|eot|>"]}
        """#)
        #expect(req.stop == ["</s>", "<|eot|>"])
    }

    @Test("scalar stop composes with other cold-path repairs")
    func scalarStopComposesWithOtherRepairs() throws {
        // developer role forces the cold path; the scalar stop must also be
        // repaired in the same pass.
        let req = try decode(#"""
        {"model":"m","messages":[{"role":"developer","content":"x"}],"stop":"\n\n"}
        """#)
        #expect(req.messages[0].role == .system)
        #expect(req.stop == ["\n\n"])
    }

    // MARK: - Roles

    @Test("developer role is aliased to system")
    func developerRoleAliasedToSystem() throws {
        let req = try decode(#"""
        {"model":"m","messages":[{"role":"developer","content":"be concise"}]}
        """#)
        #expect(req.messages[0].role == .system)
        #expect(req.messages[0].textContent == "be concise")
    }

    @Test("legacy function role is aliased to tool")
    func functionRoleAliasedToTool() throws {
        let req = try decode(#"""
        {"model":"m","messages":[
           {"role":"user","content":"hi"},
           {"role":"function","name":"get_weather","content":"sunny"}
        ]}
        """#)
        #expect(req.messages[1].role == .tool)
        #expect(req.messages[1].textContent == "sunny")
    }

    @Test("legacy assistant function_call is translated to tool_calls")
    func legacyFunctionCallTranslatedToToolCalls() throws {
        let req = try decode(#"""
        {"model":"m","messages":[
           {"role":"user","content":"weather?"},
           {"role":"assistant","function_call":{"name":"get_weather","arguments":"{\"city\":\"SF\"}"}},
           {"role":"function","name":"get_weather","content":"sunny"}
        ]}
        """#)

        #expect(req.messages[1].role == .assistant)
        #expect(req.messages[1].textContent == "")
        #expect(req.messages[1].toolCalls?.count == 1)
        #expect(req.messages[1].toolCalls?.first?.id == "call_legacy_1")
        #expect(req.messages[1].toolCalls?.first?.function.name == "get_weather")
        #expect(req.messages[1].toolCalls?.first?.function.arguments == #"{"city":"SF"}"#)
        #expect(req.messages[2].role == .tool)
        #expect(req.messages[2].toolCallID == "call_legacy_1")
    }

    @Test("malformed legacy function_call throws invalidToolPayload")
    func malformedLegacyFunctionCallThrowsInvalidToolPayload() throws {
        #expect(throws: MultiModelBatchSchedulerEngineError.invalidToolPayload(
            "assistant function_call is missing a function name")) {
            _ = try decode(#"""
            {"model":"m","messages":[
               {"role":"assistant","function_call":{"arguments":"{}"}}
            ]}
            """#)
        }
    }

    @Test("unrecognised role throws a clear invalidRole (not a masked decode error)")
    func unknownRoleThrowsInvalidRole() throws {
        #expect(throws: MultiModelBatchSchedulerEngineError.invalidRole("robot")) {
            _ = try decode(#"""
            {"model":"m","messages":[{"role":"robot","content":"beep"}]}
            """#)
        }
    }

    // MARK: - Error surfacing (no masking)

    @Test("genuine error is surfaced, not the tools[0].function red herring")
    func realErrorIsSurfacedNotToolRedHerring() throws {
        // A hosted tool (the historical source of the `tools[0].function`
        // red herring) plus a genuinely broken body (missing `messages`).
        // The surfaced error must name the real problem, not the tool.
        do {
            _ = try decode(#"""
            {"model":"m","tools":[{"type":"web_search"}]}
            """#)
            Issue.record("expected decode to throw for the missing messages key")
        } catch {
            let description = String(describing: error)
            #expect(description.contains("messages"))
            #expect(!description.lowercased().contains("function"))
        }
    }

    @Test("non-object body surfaces the primary strict-decoder error")
    func nonObjectBodySurfacesPrimaryError() throws {
        #expect(throws: (any Error).self) {
            _ = try decode("[]")
        }
    }

    // MARK: - reasoning_effort extraction

    private func effort(_ json: String) -> String? {
        ProviderLoop.extractChatTemplateControls(from: Data(json.utf8)).reasoningEffort
    }

    @Test("reasoning_effort is extracted verbatim")
    func reasoningEffortExtracted() {
        #expect(effort(#"{"model":"m","messages":[],"reasoning_effort":"high"}"#) == "high")
        #expect(effort(#"{"model":"m","messages":[],"reasoning_effort":"low"}"#) == "low")
    }

    @Test("reasoning_effort absent or blank yields nil")
    func reasoningEffortAbsentOrBlank() {
        #expect(effort(#"{"model":"m","messages":[]}"#) == nil)
        #expect(effort(#"{"model":"m","messages":[],"reasoning_effort":""}"#) == nil)
        #expect(effort(#"{"model":"m","messages":[],"reasoning_effort":"  "}"#) == nil)
    }

    @Test("reasoning_effort is trimmed")
    func reasoningEffortTrimmed() {
        #expect(effort(#"{"model":"m","messages":[],"reasoning_effort":"  medium  "}"#) == "medium")
    }

    @Test("non-string reasoning_effort is ignored")
    func reasoningEffortNonString() {
        #expect(effort(#"{"model":"m","messages":[],"reasoning_effort":3}"#) == nil)
    }

    @Test("Qwen template controls are extracted independently")
    func qwenTemplateControlsExtracted() {
        let json = #"{"model":"m","messages":[],"reasoning_effort":" xhigh ","enable_thinking":false,"preserve_thinking":true}"#
        let controls = ProviderLoop.extractChatTemplateControls(from: Data(json.utf8))
        #expect(controls.reasoningEffort == "xhigh")
        #expect(controls.enableThinking == false)
        #expect(controls.preserveThinking == true)
    }

    @Test("a positive reasoning.max_tokens budget is recovered from the raw body")
    func reasoningBudgetExtracted() {
        func budget(_ reasoning: String) -> Int? {
            let json = #"{"model":"m","messages":[],"enable_thinking":true,"reasoning":"# + reasoning + "}"
            let controls = ProviderLoop.extractChatTemplateControls(from: Data(json.utf8))
            #expect(controls.enableThinking == true, "a malformed budget must not discard siblings")
            return controls.reasoningBudgetTokens
        }
        #expect(budget(#"{"max_tokens":2048}"#) == 2048)
        #expect(budget(#"{"effort":"high","max_tokens":1}"#) == 1)
        // JSONDecoder reads Int from integral floats; the prompt sidecar mirrors this.
        #expect(budget(#"{"max_tokens":2048.0}"#) == 2048)
        #expect(budget(#"{"max_tokens":1e3}"#) == 1000)
        for ignored in [#"{"max_tokens":0}"#, #"{"max_tokens":-5}"#, #"{"max_tokens":"2048"}"#,
                        #"{"max_tokens":2.5}"#, #"{"max_tokens":true}"#, #"{"max_tokens":1.0e19}"#,
                        #"{"enabled":true}"#, #""high""#, "null"] {
            #expect(budget(ignored) == nil, "\(ignored)")
        }
        // Rendering first resolves an unpinned prompt date; the budget must survive it.
        let body = Data(#"{"model":"m","messages":[],"reasoning":{"max_tokens":2048}}"#.utf8)
        let resolved = ProviderLoop.extractChatTemplateControls(from: body).resolvingPromptDate()
        #expect(resolved.reasoningBudgetTokens == 2048)
    }

    @Test("one malformed template control does not discard the others")
    func malformedQwenTemplateControlIsIsolated() {
        let json = #"{"model":"m","messages":[],"reasoning_effort":3,"enable_thinking":true,"preserve_thinking":false}"#
        let controls = ProviderLoop.extractChatTemplateControls(from: Data(json.utf8))
        #expect(controls.reasoningEffort == nil)
        #expect(controls.enableThinking == true)
        #expect(controls.preserveThinking == false)
    }

    @Test("top-level enable_thinking wins over chat_template_kwargs")
    func qwenThinkingAliasPrecedence() {
        let kwargsOnly = ProviderLoop.extractChatTemplateControls(
            from: Data(
                #"{"model":"m","messages":[],"chat_template_kwargs":{"enable_thinking":true}}"#
                    .utf8))
        #expect(kwargsOnly.enableThinking == true)

        let both = ProviderLoop.extractChatTemplateControls(
            from: Data(
                #"{"model":"m","messages":[],"enable_thinking":false,"chat_template_kwargs":{"enable_thinking":true}}"#
                    .utf8))
        #expect(both.enableThinking == false)
    }

    @Test("malformed top-level thinking does not discard a valid kwargs alias")
    func malformedTopLevelThinkingFallsThroughToKwargs() {
        let controls = ProviderLoop.extractChatTemplateControls(
            from: Data(
                #"{"model":"m","messages":[],"enable_thinking":"yes","chat_template_kwargs":{"enable_thinking":true},"preserve_thinking":false}"#
                    .utf8))
        #expect(controls.enableThinking == true)
        #expect(controls.preserveThinking == false)
    }

    // MARK: - logprobs / top_logprobs extraction

    private func logprobsSpec(_ json: String) -> (topLogprobs: Int?, requested: Bool)? {
        ProviderLoop.extractLogprobsSpec(from: Data(json.utf8))
    }

    @Test("logprobs:true is extracted, with and without top_logprobs")
    func logprobsSpecExtracted() {
        let bare = logprobsSpec(#"{"model":"m","messages":[],"logprobs":true}"#)
        #expect(bare != nil)
        #expect(bare?.topLogprobs == nil)
        let withTop = logprobsSpec(
            #"{"model":"m","messages":[],"logprobs":true,"top_logprobs":5}"#)
        #expect(withTop?.topLogprobs == 5)
    }

    @Test("logprobs absent/false/non-bool yields nil (top_logprobs alone is not a request)")
    func logprobsSpecAbsent() {
        #expect(logprobsSpec(#"{"model":"m","messages":[]}"#) == nil)
        #expect(logprobsSpec(#"{"model":"m","messages":[],"logprobs":false}"#) == nil)
        #expect(logprobsSpec(#"{"model":"m","messages":[],"logprobs":"yes"}"#) == nil)
        // Per the OpenAI contract, top_logprobs is only meaningful when
        // logprobs is true.
        #expect(logprobsSpec(#"{"model":"m","messages":[],"top_logprobs":5}"#) == nil)
    }

    // MARK: - logit_bias / seed extraction (v2 sampling overrides)

    private func sampling(_ json: String) -> EngineV2SamplingOverrides? {
        ProviderLoop.extractSamplingOverrides(from: Data(json.utf8))
    }

    @Test("logit_bias and seed are extracted from the sealed body")
    func samplingOverridesExtracted() {
        let both = sampling(
            #"{"model":"m","messages":[],"logit_bias":{"50256":-100,"42":1.5},"seed":7}"#)
        #expect(both?.logitBias == ["50256": -100, "42": 1.5])
        #expect(both?.seed == 7)
        let biasOnly = sampling(#"{"model":"m","messages":[],"logit_bias":{"1":2}}"#)
        #expect(biasOnly?.logitBias == ["1": 2])
        #expect(biasOnly?.seed == nil)
        let seedOnly = sampling(#"{"model":"m","messages":[],"seed":42}"#)
        #expect(seedOnly?.logitBias == nil)
        #expect(seedOnly?.seed == 42)
    }

    @Test("absent/empty logit_bias and absent seed yield nil (no allocation downstream)")
    func samplingOverridesAbsent() {
        #expect(sampling(#"{"model":"m","messages":[]}"#) == nil)
        #expect(sampling(#"{"model":"m","messages":[],"logit_bias":{}}"#) == nil)
    }

    @Test("a malformed value for one field never discards the other")
    func samplingOverridesFieldIndependence() {
        // A seed that is not an integer can't decode — logit_bias must survive.
        let badSeed = sampling(
            #"{"model":"m","messages":[],"logit_bias":{"9":-5},"seed":1.5}"#)
        #expect(badSeed?.logitBias == ["9": -5])
        #expect(badSeed?.seed == nil)
        // Any integer seed (`SeedAnyInteger`): a negative one is its bit pattern.
        SeedAnyInteger.$override.withValue(true) {
            let negativeSeed = sampling(
                #"{"model":"m","messages":[],"logit_bias":{"9":-5},"seed":-1}"#)
            #expect(negativeSeed?.logitBias == ["9": -5])
            #expect(negativeSeed?.seed == UInt64(bitPattern: -1))
        }
        // Non-object logit_bias — seed must survive.
        let badBias = sampling(
            #"{"model":"m","messages":[],"logit_bias":"junk","seed":3}"#)
        #expect(badBias?.logitBias == nil)
        #expect(badBias?.seed == 3)
    }

    @Test("decodeInboundChatRequest nestingAlreadyChecked matches default decode on typed tool requests")
    func decodeInboundChatRequestNestingAlreadyCheckedMatchesDefault() throws {
        let body = Data(#"""
        {
          "model": "gemma-4-26b",
          "messages": [{"role": "user", "content": "check weather"}],
          "tools": [{"type": "function", "function": {
            "name": "get_weather",
            "parameters": {"type": "object", "properties": {"city": {"type": "string"}}}
          }}],
          "seed": 17
        }
        """#.utf8)
        let standard = try ProviderLoop.decodeInboundChatRequest(body)
        let prechecked = try ProviderLoop.decodeInboundChatRequest(body, nestingAlreadyChecked: true)
        #expect(prechecked.request.model == standard.request.model)
        #expect(prechecked.request.tools?.count == 1)
        #expect(prechecked.extensions.samplingOverrides?.seed == 17)
    }
}
