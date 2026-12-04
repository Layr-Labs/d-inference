// Copyright © 2026 Eigen Labs.
import Foundation
import Hummingbird
import MLXLMCommon
import MLXLMServer
import Testing
@testable import ProviderCore

/// F26: an empty conversation, a temperature outside [0, 2] and a
/// `json_schema` that is not a JSON Schema are refused with 400 and their own
/// reason; `DARKBLOOM_STRICT_REQUEST_VALIDATION=0` serves them as before.
@Suite struct RequestValidationTests {
    static func request(_ fields: String, messages: String = #"[{"role":"user","content":"hi"}]"#) throws
        -> OpenAIChatCompletionRequest {
        try ProviderLoop.decodeOpenAIRequest(Data((#"{"model":"m","messages":"# + messages + fields + "}").utf8))
    }

    static func schema(_ schema: String) -> String {
        #","response_format":{"type":"json_schema","json_schema":{"name":"s","strict":true,"schema":"# + schema + "}}"
    }

    @Test func eachRefusalHasItsReason() throws {
        #expect(RequestValidation.refusal(for: try Self.request("", messages: "[]")) == .emptyMessages)
        // The coordinator refuses an empty conversation before a provider sees it.
        #expect(RequestValidation.refusal(for: try Self.request("", messages: "[]"), requiresMessages: false) == nil)
        for temperature in ["7", "-1", "2.01"] {
            #expect(RequestValidation.refusal(for: try Self.request(#","temperature":"# + temperature))
                == .samplingOutOfRange, "\(temperature)")
        }
        for temperature in ["0", "2", "0.7"] {
            #expect(RequestValidation.refusal(for: try Self.request(#","temperature":"# + temperature)) == nil)
        }
        let invalid = try Self.request(Self.schema(#"{"type":"object","properties":{"a":{"type":"no-such-type"}}}"#))
        #expect(RequestValidation.refusal(for: invalid) == .invalidResponseSchema)
        #expect(RequestValidation.refusal(for: try Self.request("")) == nil)
        #expect(RequestValidation.refusal(for: try Self.request(#","response_format":{"type":"json_object"}"#)) == nil)
    }

    @Test func theSwitchServesThemAsBefore() throws {
        #expect(RequestValidation.environmentKey == "DARKBLOOM_STRICT_REQUEST_VALIDATION")
        #expect(RequestValidation.enabled(in: [:]))
        for off in ["0", "false", " OFF ", "no"] {
            #expect(!RequestValidation.enabled(in: [RequestValidation.environmentKey: off]))
        }
        // Built outside the closure: a `try` inside `#expect` there is not
        // seen when the closure's throwing is inferred.
        let empty = try Self.request("", messages: "[]")
        let hot = try Self.request(#","temperature":7"#)
        RequestValidation.$override.withValue(false) {
            #expect(RequestValidation.refusal(for: empty) == nil)
            #expect(RequestValidation.refusal(for: hot) == nil)
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(RequestValidation.environmentKey))
    }

    /// Schemas as clients write them pass; a keyword of the wrong shape fails.
    @Test func wellFormedSchemas() throws {
        func check(_ text: String) throws -> Bool {
            RequestValidation.isWellFormed(try JSONDecoder().decode(MLXLMCommon.JSONValue.self, from: Data(text.utf8)))
        }
        for valid in [
            #"{}"#, #"true"#,
            #"{"type":"object","properties":{"a":{"type":["string","null"],"minLength":1,"pattern":"^[a-z]+$"},"#
                + #""b":{"anyOf":[{"type":"integer","minimum":0},{"type":"null"}]}},"required":["a"],"#
                + #""additionalProperties":false,"$defs":{"X":{"type":"number","multipleOf":0.5}}}"#,
            #"{"type":"array","items":[{"type":"string"},{"enum":[1,"a",null]}],"maxItems":3}"#,
            ##"{"oneOf":[{"$ref":"#/$defs/A"}],"$defs":{"A":{"const":"x"}},"title":"t","x-extra":1}"##,
            #"{"type":"number","exclusiveMinimum":true,"minimum":0}"#,
        ] {
            #expect(try check(valid), "\(valid)")
        }
        for invalid in [
            #"{"type":"no-such-type"}"#, #"{"type":["string","string"]}"#, #"{"type":[]}"#, #"{"type":3}"#,
            #"{"properties":[]}"#, #"{"properties":{"a":5}}"#, #"{"anyOf":[]}"#, #"{"items":7}"#,
            #"{"required":"a"}"#, #"{"required":[1]}"#, #"{"minLength":-1}"#, #"{"maxItems":1.5}"#,
            #"{"minimum":"0"}"#, #"{"multipleOf":0}"#, #"{"enum":"a"}"#, #"{"pattern":"("}"#, #"5"#,
            #"{"type":"object","properties":{"a":{"properties":{"b":{"type":"strng"}}}}}"#,
        ] {
            #expect(try !check(invalid), "\(invalid)")
        }
    }

    /// The local chat API answers 400 with the reason's fixed message and its
    /// reason as the code, before the request reaches a service.
    @Test func theLocalAPIRefusesWithTheReason() {
        for refusal in [InferenceRefusalReason.emptyMessages, .samplingOutOfRange, .invalidResponseSchema] {
            let response = LocalChatUploadResponder<RouterResponder<BasicRequestContext>>.validationRefusal(refusal)
            #expect(response.status == .badRequest)
        }
        #expect(InferenceRefusalReason.invalidResponseSchema.clientMessage
            == "response_format json_schema is not a valid JSON Schema.")
    }
}
