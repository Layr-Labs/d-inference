import Foundation
import Testing

/// The provider's request-body rewrites, and the SDK's JSON tool-call parser on generated text, each run by the
/// `request-json-rewrite-fixture` helper in a child process on bytes that hold a negative number literal past
/// the double range. Foundation's parser reads
/// that literal as -infinity, and its JSON writer raises an Objective-C exception for it, which Swift cannot
/// catch: a rewrite that writes the value ends the child (and this test fails) instead of the test run. Each
/// rewrite must exit normally and refuse the body or leave it as sent; with a large finite number in the same
/// place, it still rewrites or decodes the body.
@Suite("Request-body rewrites with a number past the double range")
struct RequestJSONRewriteFixtureTests {
    private static let tools = #""tools":[{"type":"function","function":{"name":"f","parameters":"#
        + #"{"type":"object","properties":{"x":{"type":"number","minimum":NUMBER},"y":{}}}}}]"#
    private static let refTools = #""tools":[{"type":"function","function":{"name":"f","parameters":"#
        + ##"{"type":"object","properties":{"x":{"$ref":"#/$defs/n"}},"$defs":{"n":{"type":"number","minimum":NUMBER}}}}}]"##

    /// A chat body with tools, a `developer` message (so the strict decode needs the repair) and NUMBER in a
    /// tool schema.
    private static let chat = #"{"model":"m","messages":[{"role":"developer","content":"d"},{"role":"user","content":"hi"}],"#
        + tools + "}"
    private static let legacyCall = #"{"model":"m","messages":[{"role":"user","content":"hi"},"#
        + #"{"role":"assistant","function_call":{"name":"f","arguments":"{}"}},{"role":"function","name":"f","content":"ok"}],"#
        + tools + "}"
    private static let refChat = #"{"model":"m","messages":[{"role":"user","content":"hi"}],"# + refTools + "}"
    private static let responses = #"{"model":"m","input":[{"type":"message","role":"user","content":"hi","x":NUMBER}]}"#
    /// Generated text: a JSON tool call whose arguments hold NUMBER.
    private static let generatedCall = #"<tool_call>{"name":"f","arguments":{"x":NUMBER}}</tool_call>"#

    private static let overflow = "-1e400"
    private static let finite = "-1.7976931348623157e308"

    @Test("each rewrite refuses or keeps the body, and still rewrites one with a finite number", arguments: [
        ("ensure-parameter-types", chat, "unchanged", "rewritten"),
        ("normalize", chat, "refused", "rewritten"),
        ("legacy-function-calls", legacyCall, "refused", "rewritten"),
        ("resolve-refs", refChat, "unchanged", "rewritten"),
        ("resolve-local-batch-refs", "[" + refChat + "]", "unchanged", "rewritten"),
        ("decode-chat", chat, "refused", "decoded"),
        ("response-conversation", responses, "opaque", "prepared"),
        ("parse-json-tool-call", generatedCall, "none", "call"),
    ])
    func rewrite(name: String, template: String, withOverflow: String, withFinite: String) throws {
        #expect(try Self.run(name, template.replacingOccurrences(of: "NUMBER", with: Self.overflow)) == withOverflow)
        #expect(try Self.run(name, template.replacingOccurrences(of: "NUMBER", with: Self.finite)) == withFinite)
    }

    /// A call of `f` with `x` = NUMBER as each SDK tool-call format writes it. GPT-OSS's calls are Harmony frames.
    private static let generatedCalls: [(format: String, text: String)] = [
        ("json", generatedCall),
        ("lfm2", "<|tool_call_start|>[f(x=NUMBER)]<|tool_call_end|>"),
        ("dsml", "<｜DSML｜tool_calls>\n<｜DSML｜invoke name=\"f\">\n<｜DSML｜parameter name=\"x\" string=\"false\">NUMBER"
            + "</｜DSML｜parameter>\n</｜DSML｜invoke>\n</｜DSML｜tool_calls>"),
        ("xml_function", xmlCall), ("nemotron", xmlCall), ("qwen3_5", xmlCall), ("mimo_v2", xmlCall),
        ("qwen3_5", generatedCall),
        ("glm4", keyValueCall), ("glm5", keyValueCall), ("flint", keyValueCall),
        ("gemma", "<|tool_call>call:f{x:NUMBER}<tool_call|>"), ("gemma4", "<|tool_call>call:f{x:NUMBER}<tool_call|>"),
        ("kimi_k2", "<|tool_calls_section_begin|><|tool_call_begin|>functions.f:0<|tool_call_argument_begin|>"
            + #"{"x":NUMBER}<|tool_call_end|><|tool_calls_section_end|>"#),
        ("minimax_m2", #"<minimax:tool_call><invoke name="f"><parameter name="x">NUMBER</parameter></invoke></minimax:tool_call>"#),
        ("atem", "<atem:function_calls>\n<atem:invoke name=\"f\">\n<atem:parameter name=\"x\">NUMBER</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls>"),
        ("mistral", #"[TOOL_CALLS]f [ARGS]{"x":NUMBER}"#),
        ("llama3", #"<|python_tag|>{"name":"f","parameters":{"x":NUMBER}}"#),
        ("harmony", #"<|start|>assistant to=functions.f<|channel|>commentary json<|message|>{"x":NUMBER}<|call|>"#),
    ]
    private static let xmlCall = "<tool_call>\n<function=f>\n<parameter=x>\nNUMBER\n</parameter>\n</function>\n</tool_call>"
    private static let keyValueCall = "<tool_call>f<arg_key>x</arg_key><arg_value>NUMBER</arg_value></tool_call>"

    /// The provider reads each model's calls in that model's format, so every format must survive any number.
    @Test("every tool-call format reads a generated call with any number and exits normally", arguments: generatedCalls)
    func generatedToolCall(format: String, text: String) throws {
        #expect(try Self.run("parse-tool-call", format: format, text.replacingOccurrences(of: "NUMBER", with: "-1.5")) == "call")
        for number in [Self.overflow, "1e400", "[-1e400]", #"{"y":-1e400}"#, Self.finite, "1e30", "-9223372036854775809",
                       "NaN", "-inf", "Infinity"] {
            let answer = try Self.run("parse-tool-call", format: format, text.replacingOccurrences(of: "NUMBER", with: number))
            #expect(["call", "none"].contains(answer), "\(format) \(number)")
        }
    }

    private static func fixture() -> URL {
        let bundle = Bundle(for: RequestJSONRewriteFixtureAnchor.self).bundleURL
        let products = bundle.pathExtension == "xctest" ? bundle.deletingLastPathComponent() : bundle
        return products.appendingPathComponent("request-json-rewrite-fixture")
    }

    /// The child's one-word answer; records an issue when it does not exit normally.
    private static func run(_ rewrite: String, format: String? = nil, _ body: String) throws -> String {
        let process = Process()
        process.executableURL = fixture()
        process.arguments = [rewrite] + (format.map { [$0] } ?? [])
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data(body.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationReason == .exit && process.terminationStatus == 0,
                "\(rewrite) \(format ?? "") ended by \(process.terminationReason == .uncaughtSignal ? "signal" : "exit") \(process.terminationStatus)")
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class RequestJSONRewriteFixtureAnchor {}
