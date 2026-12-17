// Copyright © 2026 Eigen Labs.

import Foundation
import Jinja
import Testing

@testable import ProviderCore

/// Adversarial Gemma 4 tool-call `arguments` input: empty/whitespace, malformed
/// JSON, non-object JSON, seeded byte-level junk, and valid object strings with
/// unicode/surrogate escapes and null leaves.
@Suite("T5 fuzz: Gemma 4 tool-call argument repair")
struct ToolCallFuzzArgumentsTests {

    private static func messages(_ arguments: String) -> [[String: any Sendable]] {
        [
            [
                "role": "assistant", "content": "",
                "tool_calls": [
                    [
                        "id": "call_1", "type": "function",
                        "function": ["name": "record", "arguments": arguments] as [String: any Sendable],
                    ] as [String: any Sendable]
                ] as [any Sendable],
            ],
            ["role": "tool", "tool_call_id": "call_1", "content": "ok"],
        ]
    }

    private static func normalized(_ arguments: String) throws -> [String: any Sendable]? {
        let out = try Gemma4TemplateFix.normalizeMessages(messages(arguments))
        let calls = out.first?["tool_calls"] as? [any Sendable]
        let call = calls?.first as? [String: any Sendable]
        let function = call?["function"] as? [String: any Sendable]
        return function?["arguments"] as? [String: any Sendable]
    }

    @Test func seededMalformedArgumentsEitherBecomeMappingsOrThrowTyped400() {
        var rng = FuzzRNG(seed: 0xA11_0001)
        let alphabet: [Character] = Array("{}[]\":,01239abc \\tnull-")
        for iteration in 0..<400 {
            var raw = ""
            if iteration % 7 == 0 {
                raw = ["", " ", "\n\t", "{}", #"{"a":1}"#, #"{"emoji":"\uD83D\uDE00"}"#,
                       #"{"n":null,"arr":[1,true,"x"]}"#, #"{"a":"}{[]"}"#][rng.int(0...7)]
            } else {
                let count = rng.int(0...18)
                raw = String((0..<count).map { _ in alphabet[rng.int(0...alphabet.count - 1)] })
            }
            do {
                let args = try Self.normalized(raw)
                #expect(args != nil, "iteration \(iteration): \(raw.debugDescription) did not become a mapping")
                let stripped = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if stripped.isEmpty {
                    #expect(args?.isEmpty == true, "iteration \(iteration)")
                } else if let args,
                          let parsed = (try? JSONSerialization.jsonObject(
                              with: Data(stripped.utf8), options: [.fragmentsAllowed])) as? [String: Any]
                {
                    #expect(args.count == parsed.count, "iteration \(iteration): \(raw.debugDescription)")
                }
            } catch let error as MultiModelBatchSchedulerEngineError {
                guard case .invalidToolPayload = error else {
                    Issue.record("iteration \(iteration): wrong typed refusal \(error) for \(raw.debugDescription)")
                    continue
                }
            } catch {
                Issue.record("iteration \(iteration): unexpected error \(error) for \(raw.debugDescription)")
            }
        }
    }

    @Test func validObjectStringsWithEscapesAndNullLeavesSurvive() throws {
        let args = try Self.normalized(
            ##"{"emoji":"\uD83D\uDE00","slash":"a\/b","quote":"a\"b","nul":null,"nested":{"k":[1,2]}}"##)
        #expect(args?["nested"] != nil)
        #expect(args?["nul"] as? Jinja.Value == .null)
        #expect(args?.count == 5)
    }

    @Test func nonObjectAndMalformedStringsAreTypedRefusals() {
        for raw in ["{bad", "null", "[1,2]", "42", "\"str\"", "true", "{}{}"] {
            do {
                _ = try Self.normalized(raw)
                Issue.record("\(raw.debugDescription): expected invalidToolPayload")
            } catch let error as MultiModelBatchSchedulerEngineError {
                guard case .invalidToolPayload = error else {
                    Issue.record("\(raw.debugDescription): wrong case \(error)")
                    continue
                }
            } catch {
                Issue.record("\(raw.debugDescription): unexpected error \(error)")
            }
        }
    }
}
