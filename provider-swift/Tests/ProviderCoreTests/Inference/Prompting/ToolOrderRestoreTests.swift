// Copyright © 2026 Eigen Labs.
import Foundation
import Jinja
import MLXLMServer
import Testing

@testable import ProviderCore

/// F28: Qwen4-35B-A3B renders a coordinator-sorted body's tool declarations in
/// a restored member order (`ToolOrderRestore`): each schema's `properties` in
/// its `required` array's order, then the others sorted, and the conventional
/// declaration and schema member order. A body whose order its client set
/// renders as sent.
@Suite("Qwen4 tool declarations: the order a sorted body restores")
struct ToolOrderRestoreTests {
    static let modelType = "qwen4_moe"

    /// As a client writes it: `required` lists every key but `breakfast`, in the properties' order.
    static let asSent = #"""
    {"model":"qwen4","messages":[{"role":"user","content":"Book a hotel in Rome."}],"tools":[{"type":"function",
    "function":{"name":"book_hotel","description":"Book a hotel.","parameters":{"type":"object","properties":{
    "city":{"type":"string","description":"City."},"check_in":{"type":"string"},"nights":{"type":"integer"},
    "breakfast":{"type":"boolean"}},"required":["city","check_in","nights"]},"strict":true}}]}
    """#
    /// The same body as the coordinator forwards it after a repair: every object's members sorted.
    static let sorted = #"""
    {"messages":[{"content":"Book a hotel in Rome.","role":"user"}],"model":"qwen4","tools":[{"function":{
    "description":"Book a hotel.","name":"book_hotel","parameters":{"properties":{"breakfast":{"type":"boolean"},
    "check_in":{"type":"string"},"city":{"description":"City.","type":"string"},"nights":{"type":"integer"}},
    "required":["city","check_in","nights"],"type":"object"},"strict":true},"type":"function"}]}
    """#

    /// The Qwen4 prompt of `body` on the coordinator route (`planned`, the
    /// switch as `restores`) or on the local API.
    static func prompt(_ body: String, coordinator: Bool = true, planned: Bool = false,
                       restores: Bool = true) throws -> String {
        let data = Data(body.utf8)
        let request: OpenAIChatCompletionRequest
        let controls: ChatTemplateControls
        if coordinator {
            let inbound = try ProviderLoop.decodeInboundChatRequest(data)
            request = inbound.request
            controls = inbound.extensions.templateControls
                .servingCoordinatorRequest(planned: planned, restoresToolOrder: restores).resolvingPromptDate()
        } else {
            request = try ProviderLoop.decodeOpenAIRequest(data, modelType: modelType)
            controls = ProviderLoop.extractChatTemplateControls(from: data).resolvingPromptDate()
        }
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
        let input = try ProviderPromptContractPipeline.templateInput(
            prepared: prepared, request: request, modelType: modelType, templateControls: controls)
        return try Qwen4ToolDeclarationOrderTests.encoded(input)
    }

    static func position(_ text: String, in prompt: String) throws -> String.Index {
        try #require(prompt.range(of: text)).lowerBound
    }

    @Test func aSortedCoordinatorBodyRendersItsDeclarationsAsSent() throws {
        let restored = try Self.prompt(Self.sorted)
        let asSent = try Self.prompt(Self.asSent)
        #expect(restored == asSent)
        #expect(try Self.position(#""city""#, in: restored) < Self.position(#""breakfast""#, in: restored))
        // Off, as before: the sorted declarations.
        let off = try Self.prompt(Self.sorted, restores: false)
        #expect(off != asSent)
        #expect(try Self.position(#""breakfast""#, in: off) < Self.position(#""city""#, in: off))
    }

    /// Where the coordinator did not sort, the restore never applies: as sent
    /// equals restored, the switch on or off.
    @Test func asSentEqualsRestoredWhereTheCoordinatorDidNotSort() throws {
        let inbound = try ProviderLoop.decodeInboundChatRequest(Data(Self.asSent.utf8))
        #expect(inbound.extensions.templateControls.templateJSON.declarations?.count == 1)
        #expect(!inbound.extensions.templateControls.templateJSON.declarationsKeySorted)
        let on = try Self.prompt(Self.asSent)
        let off = try Self.prompt(Self.asSent, restores: false)
        #expect(on == off)
    }

    /// Only the coordinator route restores, and only a request it did not plan.
    @Test func theLocalAPIAndAPlannedRequestRenderAsReceived() throws {
        let sortedAsReceived = try Self.prompt(Self.sorted, restores: false)
        let local = try Self.prompt(Self.sorted, coordinator: false)
        #expect(local == sortedAsReceived)
        let planned = try Self.prompt(Self.sorted, planned: true)
        #expect(planned == sortedAsReceived)
    }

    @Test func onlyQwen4RestoresTheOrder() throws {
        let tools = try #require(try NemotronSuperOrderedJSON.member("tools", of: Data(Self.sorted.utf8)))
        guard case .array(let declarations) = tools else { Issue.record("tools"); return }
        var evidence = TemplateJSONOrder.Evidence(declarations: declarations)
        evidence.restoresDeclarationOrder = true
        for type in ["qwen4_moe", " QWEN4_MOE_TEXT "] {
            #expect(ToolOrderRestore.restoring(evidence, modelType: type).declarations != declarations, "\(type)")
        }
        for type in [nil, "qwen3_5_moe", "inkling2_loop", "qwen4_exp"] {
            #expect(ToolOrderRestore.restoring(evidence, modelType: type).declarations == declarations, "\(type ?? "nil")")
        }
        evidence.restoresDeclarationOrder = false
        #expect(ToolOrderRestore.restoring(evidence, modelType: "qwen4_moe").declarations == declarations)
    }

    /// What the sort leaves no trace of stays sorted: optional properties, and
    /// members of objects that are not schemas.
    @Test func theRestoreKeepsWhatTheSortCannotTell() throws {
        let sortedSchema = try NemotronSuperOrderedJSON.parse(#"""
        {"default":{"b":1,"a":2},"properties":{"a":{"type":"string"},"items":{"items":{"properties":{"x":{"type":"integer"},
        "y":{"type":"integer"}},"required":["y","x"],"type":"object"},"type":"array"},"m":{"anyOf":[{"properties":{"p":{},
        "q":{}},"required":["q","nope","q"],"type":"object"},{"type":"null"}]},"z":{"type":"string"}},"required":["z","items"],
        "title":"T","type":"object"}
        """#)
        let expected = try NemotronSuperOrderedJSON.parse(#"""
        {"type":"object","properties":{"z":{"type":"string"},"items":{"type":"array","items":{"type":"object","properties":{
        "y":{"type":"integer"},"x":{"type":"integer"}},"required":["y","x"]}},"a":{"type":"string"},"m":{"anyOf":[{
        "type":"object","properties":{"q":{},"p":{}},"required":["q","nope","q"]},{"type":"null"}]}},"required":["z","items"],
        "default":{"b":1,"a":2},"title":"T"}
        """#)
        #expect(ToolOrderRestore.restoreSchema(sortedSchema) == expected)
    }

    @Test func isKeySortedReadsTheCoordinatorsEncoding() throws {
        func sorted(_ body: String) throws -> Bool {
            let data = Data(body.utf8)
            guard case .array(let tools)? = try NemotronSuperOrderedJSON.member("tools", of: data) else { return false }
            return ToolOrderRestore.isKeySorted(tools: tools, body: data)
        }
        #expect(try sorted(Self.sorted))
        #expect(try !sorted(Self.asSent))
        // Sorted tools under a top level the client ordered.
        #expect(try !sorted(#"{"model":"qwen4","messages":[],"tools":[{"function":{"name":"f"},"type":"function"}]}"#))
        // No object with two members: nothing tells the order.
        #expect(try !sorted(#"{"messages":[],"tools":[{"function":{"name":"f"}}]}"#))
        // Go's order is by bytes: `B` (0x42) before `a` (0x61).
        #expect(try sorted(#"{"messages":[],"tools":[{"function":{"name":"f","parameters":{"properties":{"B":{},"a":{}}}},"type":"function"}]}"#))
        #expect(try !sorted(#"{"messages":[],"tools":[{"function":{"name":"f","parameters":{"properties":{"a":{},"B":{}}}},"type":"function"}]}"#))
    }

    @Test func theSwitchIsOnUnlessSetOffAndIsForwarded() {
        let key = ToolOrderRestore.environmentKey
        #expect(key == "DARKBLOOM_TOOL_ORDER_RESTORE")
        #expect(ToolOrderRestore.isEnabled([:]))
        for off in ["0", "false", " OFF ", "no"] {
            #expect(!ToolOrderRestore.isEnabled([key: off]), "\(off)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }
}
