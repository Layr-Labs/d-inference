// Test-only: runs one of the provider's request-body rewrites, named by its argument, on the body read from
// standard input, and prints what it did: `unchanged`, `rewritten`, `decoded`, `prepared`, `refused` or `opaque`
// (`RequestJSONRewriteFixtureTests`). Each rewrite parses the body with Foundation and writes it back out; a
// value Foundation's writer cannot write raises an Objective-C exception that ends this process, not the test
// run. Release builds name their products, so none builds or ships it.
import Foundation
@testable import ProviderCore

let body = FileHandle.standardInput.readDataToEndOfFile()

func changed(_ output: Data) -> String { output == body ? "unchanged" : "rewritten" }

func outcome(_ rewrite: () throws -> Data) -> String {
    do { return changed(try rewrite()) } catch { return "refused" }
}

let result: String
switch CommandLine.arguments.dropFirst().first {
case "ensure-parameter-types":
    result = changed(ToolSchemaNormalization.ensureParameterTypes(in: body))
case "normalize":
    result = outcome { try InboundChatNormalization.normalize(body) }
case "legacy-function-calls":
    result = outcome { try InboundChatNormalization.normalizeLegacyFunctionCalls(in: body) }
case "resolve-refs":
    result = changed(ToolSchemaRefResolution.resolveBody(body, mode: .inline))
case "resolve-local-batch-refs":
    result = changed(await ToolSchemaRefResolution.resolveLocalBody(body, batch: true) { _ in .inline })
case "decode-chat":
    result = (try? ProviderLoop.decodeInboundChatRequest(body)) == nil ? "refused" : "decoded"
case "response-conversation":
    switch LocalResponseConversation.prepare(body: body, conversation: { _ in nil }) {
    case .opaque: result = "opaque"
    case .prepared: result = "prepared"
    case .previousResponseNotFound: result = "refused"
    }
default:
    FileHandle.standardError.write(Data("usage: request-json-rewrite-fixture <rewrite> < body.json\n".utf8))
    exit(2)
}
print(result)
