// Copyright © 2026 Eigen Labs.
import CoreFoundation
import Foundation
import Jinja
import Testing

@testable import ProviderCore

/// `DARKBLOOM_GEMMA4_NATIVE_ENCODER_FAST_RENDER` selects the fast native
/// renderer path. The parent path stays the default; when the opt-in is on,
/// every shape renders the exact bytes (and errors) of the parent renderer.
@Suite("Gemma4 native chat fast renderer parity")
struct Gemma4NativeChatEncodingFastRenderTests {
    private static func renderPair(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]? = nil,
        additionalContext: [String: any Sendable]? = nil,
        bosToken: String? = "<bos>"
    ) throws -> (parent: String, fast: String) {
        let sanitizedMessages = messages.map {
            sanitizeMessageForJinja($0) as? [String: any Sendable] ?? $0
        }
        let sanitizedTools = tools?.map { tool in
            sanitizeForJinja(tool) as? [String: any Sendable] ?? tool
        }
        let parent = try Gemma4NativeChatEncoder.render(
            messages: sanitizedMessages, tools: sanitizedTools,
            additionalContext: additionalContext, bosToken: bosToken, fastRender: false)
        let fast = try Gemma4NativeChatEncoder.render(
            messages: sanitizedMessages, tools: sanitizedTools,
            additionalContext: additionalContext, bosToken: bosToken, fastRender: true)
        return (parent, fast)
    }

    @Test func edgeShapesMatchParentByteForByte() throws {
        let messages: [[String: any Sendable]] = [
            ["role": "system", "content": "  You are a helpful assistant.\n"],
            ["role": "user", "content": [
                ["type": "text", "text": "  Describe this.  "],
                ["type": "image"],
                ["type": "audio"],
                ["type": "video"],
            ] as [any Sendable]],
            [
                "role": "assistant", "content": "Calling <|channel>hidden<channel|>now.",
                "reasoning": "Reason <channel|>kept <|channel>dropped",
                "tool_calls": [[
                    "id": "call_1", "type": "function",
                    "function": [
                        "name": "lookup",
                        "arguments": [
                            "a": 1, "A": "upper", "b": true, "field_001": "one",
                            "field_000": "zero", "x-y": "dash", "é": "accent",
                            "_a": [1, 2.5, "x"] as [any Sendable],
                        ] as [String: any Sendable],
                    ] as [String: any Sendable],
                ] as [String: any Sendable]],
            ],
            [
                "role": "tool", "tool_call_id": "call_1", "name": "lookup",
                "content": [
                    ["type": "text", "text": "part a "],
                    ["type": "text", "text": "part b <channel|>tail<|channel>hidden"],
                ] as [any Sendable],
            ],
            [
                "role": "assistant", "content": "  ",
                "tool_responses": [[
                    "name": "lookup",
                    "response": [
                        "z": NSNull(), "a": ["b": "c", "A": "upper"] as [String: any Sendable],
                    ] as [String: any Sendable],
                ] as [String: any Sendable]] as [any Sendable],
            ],
            ["role": "assistant", "content": "Final."],
            ["role": "user", "content": "Thanks."],
        ]
        let tool: [String: any Sendable] = [
            "type": "function",
            "function": [
                "name": "lookup",
                "description": "Look a value up.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "field_001": ["type": "string", "description": "One."] as [String: any Sendable],
                        "field_000": ["type": "string", "nullable": true] as [String: any Sendable],
                        "A": ["type": "string", "enum": ["a", "b"]] as [String: any Sendable],
                        "a": [
                            "type": "object",
                            "properties": ["b": ["type": "number"] as [String: any Sendable]] as [String: any Sendable],
                            "required": ["b"],
                        ] as [String: any Sendable],
                        "x-y": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "properties": ["_a": ["type": "boolean"] as [String: any Sendable]] as [String: any Sendable],
                                "required": ["_a"],
                            ] as [String: any Sendable],
                        ] as [String: any Sendable],
                        "é": ["type": "string"] as [String: any Sendable],
                    ] as [String: any Sendable],
                    "required": ["field_000", "a"],
                ] as [String: any Sendable],
                "response": ["description": "Result.", "type": "object"] as [String: any Sendable],
            ] as [String: any Sendable],
        ]
        for enableThinking in [true, false] {
            let context: [String: any Sendable] = [
                "bos_token": "<bos>", "enable_thinking": enableThinking,
            ]
            let rendered = try Self.renderPair(
                messages: messages, tools: [tool], additionalContext: context)
            #expect(rendered.parent == rendered.fast)
            #expect(rendered.fast.utf8.count == rendered.parent.utf8.count)
        }
    }

    @Test func combiningMarkBesideAMarkerIsNotSplit() throws {
        // `components(separatedBy:)` matches Characters: `|>` + combining acute
        // is one Character, so the parent keeps the marker; the fast path must
        // agree and only byte-scan ASCII text.
        for value in ["x<channel|>\u{0301}y", "x<|channel>\u{0301}y", "\u{0301}<channel|>"] {
            let messages: [[String: any Sendable]] = [
                ["role": "assistant", "content": value],
                ["role": "user", "content": value],
            ]
            let rendered = try Self.renderPair(
                messages: messages,
                additionalContext: ["bos_token": "<bos>", "enable_thinking": false])
            #expect(rendered.parent == rendered.fast, "\(value.debugDescription)")
            #expect(rendered.fast.contains(value), "\(value.debugDescription)")
        }
    }

    @Test func whitespaceAndEmptyContentMatchParent() throws {
        let whitespace = ["", " ", "\t\n", "\u{00A0}", "\u{2028}", " \u{0301} ", "\u{FEFF}", "a \u{0301}"]
        for text in whitespace {
            let messages: [[String: any Sendable]] = [
                ["role": "system", "content": text],
                ["role": "user", "content": text],
                ["role": "assistant", "content": text, "reasoning": text],
                ["role": "assistant", "content": text, "tool_calls": [[
                    "id": "c", "function": ["name": "n", "arguments": "raw"],
                ] as [String: any Sendable]] as [any Sendable]],
                ["role": "tool", "tool_call_id": "c", "content": text],
            ]
            let rendered = try Self.renderPair(
                messages: messages, additionalContext: ["enable_thinking": true])
            #expect(rendered.parent == rendered.fast, "\(text.debugDescription)")
        }
    }

    @Test func optionalBOSAndJinjaValueOverridesMatchParent() throws {
        let messages: [[String: any Sendable]] = [
            ["role": "user", "content": "hi"],
        ]
        let variants: [(context: [String: any Sendable]?, bos: String?)] = [
            (nil, nil),
            (["bos_token": "<alt>"], nil),
            (["bos_token": "<alt>"], "<override>"),
            (["bos_token": ""], nil),
        ]
        for (context, bos) in variants {
            let rendered = try Self.renderPair(
                messages: messages, additionalContext: context, bosToken: bos)
            #expect(rendered.parent == rendered.fast)
        }
        let context: [String: any Sendable] = [
            "messages": [
                ["role": "user", "content": "override"],
                ["role": "assistant", "content": "order"],
            ] as [any Sendable],
            "unused_value": Value.string("v"),
        ]
        let rendered = try Self.renderPair(messages: messages, tools: [["type": "function"]], additionalContext: context)
        #expect(rendered.parent == rendered.fast)
        #expect(rendered.fast.contains("override"))
    }

    @Test func productionDynamicTypesAndErrorsMatchParent() throws {
        let raw = #"{"zero":0,"one":1,"half":0.5,"truth":true,"false":false,"nested":[0,1,1.0,true]}"#
        let decoded = try #require(
            JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed]) as? [String: Any])
        func convert(_ value: Any) -> any Sendable {
            if value is NSNull { return NSNull() }
            if let string = value as? String { return string }
            if let number = value as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
                return number
            }
            if let array = value as? [Any] { return array.map(convert) as [any Sendable] }
            if let dictionary = value as? [String: Any] {
                var output: [String: any Sendable] = [:]
                for (key, entry) in dictionary { output[key] = convert(entry) }
                return output
            }
            return String(describing: value)
        }
        let arguments = convert(decoded) as? [String: any Sendable] ?? [:]
        let messages: [[String: any Sendable]] = [
            ["role": "user", "content": "Repeat."],
            ["role": "assistant", "content": "", "tool_calls": [[
                "id": "call_numbers", "type": "function",
                "function": ["name": "lookup", "arguments": arguments] as [String: any Sendable],
            ] as [String: any Sendable]] as [any Sendable]],
        ]
        let rendered = try Self.renderPair(messages: messages)
        #expect(rendered.parent == rendered.fast)
        #expect(rendered.fast.contains("one:1"))
        #expect(rendered.fast.contains("zero:0"))
        #expect(rendered.fast.contains("truth:true"))

        let unsupportedMessages: [[String: any Sendable]] = [
            ["role": "user", "content": NSNull()],
        ]
        #expect(throws: Gemma4NativeChatEncoderError.self) {
            _ = try Gemma4NativeChatEncoder.render(
                messages: unsupportedMessages, tools: nil, additionalContext: nil,
                bosToken: "<bos>", fastRender: false)
        }
        #expect(throws: Gemma4NativeChatEncoderError.self) {
            _ = try Gemma4NativeChatEncoder.render(
                messages: unsupportedMessages, tools: nil, additionalContext: nil,
                bosToken: "<bos>", fastRender: true)
        }
    }
}
