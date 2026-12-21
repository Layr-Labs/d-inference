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

    private static func fixture() -> URL {
        let bundle = Bundle(for: RequestJSONRewriteFixtureAnchor.self).bundleURL
        let products = bundle.pathExtension == "xctest" ? bundle.deletingLastPathComponent() : bundle
        return products.appendingPathComponent("request-json-rewrite-fixture")
    }

    /// The child's one-word answer; records an issue when it does not exit normally.
    private static func run(_ rewrite: String, _ body: String) throws -> String {
        let process = Process()
        process.executableURL = fixture()
        process.arguments = [rewrite]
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
                "\(rewrite) ended by \(process.terminationReason == .uncaughtSignal ? "signal" : "exit") \(process.terminationStatus)")
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class RequestJSONRewriteFixtureAnchor {}
