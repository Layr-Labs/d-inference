// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer
import Testing

@testable import ProviderCore

#if DEBUG
@Suite("Inkling exact declared property names at ingress")
struct InklingDeclaredPropertyIngressTests {
    static let inkling = "inkling2_loop"
    static let conjunct = #"{"type":"string","anyOf":[{"type":"string"},{"type":"integer"}],"allOf":[{"type":"string"}]}"#

    static func body(_ properties: String, choice: String = #""auto""#) -> Data {
        Data(#"{"model":"fixture","messages":[{"role":"user","content":"test"}],"tool_choice":\#(choice),"tools":[{"type":"function","function":{"name":"f","parameters":{"type":"object","properties":{\#(properties)}}}}]}"#.utf8)
    }

    @Test(arguments: [
        #""K":%,"\u212a":{"type":"integer"}"#,
        #""K":{"type":"integer"},"K":%"#,
        #""é":%,"e\u0301":{"type":"integer"}"#,
        #""é":{"type":"integer"},"\u00e9":%"#,
    ])
    func preservesTheDistinctionOrRefusesBeforeRendering(properties: String) throws {
        let data = Self.body(properties.replacingOccurrences(of: "%", with: Self.conjunct))
        let inbound = try ProviderLoop.decodeInboundChatRequest(data)
        #expect(InboundChatRequest.inklingPropertyRefusal(body: data, request: inbound.request,
            modelType: Self.inkling) == .invalidToolSchema)
        for modelType: String? in ["qwen3_5_moe", nil] {
            #expect(InboundChatRequest.inklingPropertyRefusal(body: data, request: inbound.request, modelType: modelType) == nil)
        }
    }

    @Test func ordinaryNamesAndUnusedToolsKeepTheirMeaning() throws {
        let controls = [
            Self.body(#""K":{"type":"string"},"k":{"type":"integer"}"#),
            Self.body(#""\u004b":{"type":"string"},"K":{"type":"string"}"#),
            Self.body(#""é":{"type":"integer"}"#),
            Self.body(#""note":{"default":{"K":1,"K":2}}"#),
            Self.body(#""K":{},"K":{}"#, choice: #""none""#),
            Self.body(#""K":{},"K":{}"#, choice: #"{"type":"none"}"#),
            Self.body(#""K":{},"K":{}"#, choice: #""required""#),
            Self.body(#""K":{},"K":{}"#, choice: #"{"type":"function","function":{"name":"f"}}"#),
            Self.body(#""nest":{"properties":{"K":{},"K":{}}}"#),
        ]
        for data in controls {
            try Self.check(data, refuses: false)
        }
    }

    @Test func repeatedSchemaMembersAndLargeDefaults() throws {
        let ordinary = #"{"ordinary":{}}"#
        let colliding = #"{"K":{},"\u212a":{}}"#
        func tool(_ parameters: String) -> String {
            #"{"type":"function","function":{"name":"f","parameters":\#(parameters)}}"#
        }
        func body(_ members: String) -> Data {
            Data(#"{"model":"fixture","messages":[{"role":"user","content":"test"}],\#(members)}"#.utf8)
        }
        for (a, b) in [(ordinary, colliding), (colliding, ordinary)] {
            let p = #"{"properties":\#(a)}"#
            let q = #"{"properties":\#(b)}"#
            let members = [
                #""tools":[\#(tool(#"{"properties":\#(a),"proper\u0074ies":\#(b)}"#))]"#,
                #""tools":[{"type":"function","function":{"name":"f","parameters":\#(p),"paramet\u0065rs":\#(q)}}]"#,
                #""tools":[{"type":"function","function":{"name":"f","parameters":\#(p)},"functi\u006fn":{"name":"f","parameters":\#(q)}}]"#,
                #""tools":[\#(tool(p))],"to\u006fls":[\#(tool(q))]"#,
            ]
            for member in members {
                try Self.check(body(member), refuses: true)
            }
        }
        let tools = #""tools":[\#(tool(#"{"properties":\#(colliding),"default":9223372036854775808}"#))]"#
        try Self.check(body(tools), refuses: true)
        try Self.check(Data([0xef, 0xbb, 0xbf]) + body(tools), refuses: true)
        for (a, b) in [("auto","none"), ("none","auto")] {
            let data = body(#"\#(tools),"tool_choice":"\#(a)","tool_choic\u0065":"\#(b)""#)
            let effective = try ProviderLoop.decodeInboundChatRequest(data).request.toolChoice
            try Self.check(data, refuses: effective == .mode(.auto))
        }
        try Self.check(body(#""tools":[\#(tool(#"{"properties":\#(colliding)}"#)),\#(tool("{}"))]"#), refuses: false)
    }

    @Test func acceptedTrailingCommasAndByteLimit() throws {
        let data = Self.body(#""K":{},"K":{}"#)
        let text = String(decoding: data, as: UTF8.self)
        for (old, new) in [("K\":{}", "K\":{}, "), ("]}", ", ]}")] {
            let permissive = Data(text.replacingOccurrences(of: old, with: new, options: .literal).utf8)
            #expect(permissive != data)
            try Self.check(permissive, refuses: true)
        }
        let padding = Data(repeating: 0x20, count: ToolSchemaNormalization.maxNormalizationBytes - data.count)
        let atLimit = data + padding
        #expect(NemotronSuperOrderedJSON.hasSingleFunctionPropertyCollision(in: atLimit))
        #expect(!NemotronSuperOrderedJSON.hasSingleFunctionPropertyCollision(in: atLimit + Data([0x20])))
    }

    private static func check(_ body: Data, refuses: Bool) throws {
        let inbound = try ProviderLoop.decodeInboundChatRequest(body)
        let result = InboundChatRequest.inklingPropertyRefusal(body: body, request: inbound.request, modelType: inkling)
        #expect(result == (refuses ? .invalidToolSchema : nil))
    }

    @Test(arguments: [false, true])
    func encryptedCollisionGetsOneFailureAndReleasesReservation(planned: Bool) async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let info = ModelLoadingFixtures.model("fixture", modelType: Self.inkling)
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox, models: [info])
        let recorder = RefusalMessageRecorder()
        let sender = NodeKeyPair.generate()
        let data = Self.body(#""K":\#(Self.conjunct),"\u212a":{"type":"integer"}"#)
        let encrypted = try sender.encrypt(recipientPublicKey: await loop.keyPair.publicKeyBytes, plaintext: data)
        let profile = RequestProfileBuilder()
        let reservation = UUID().uuidString.lowercased()
        await loop.handleInferenceRequest(requestId: "exact-name-test", ciphertext: encrypted,
            senderPublicKey: sender.publicKeyBytes, cacheReceiptNonce: planned ? "test" : nil, authenticatedCacheScope: planned ? "test" : nil,
            profile: profile, serviceReservationID: reservation, send: SendHandle(recorder.record))
        var frames = recorder.snapshot
        if planned {
            guard case .prefixCacheLookup("exact-name-test", "test", .skippedPolicy, _, _, _, _) = frames.first
            else { Issue.record("Missing planned cache receipt"); return }
            frames.removeFirst()
        }
        guard frames.count == 2,
            case .inferenceError(_, let failure, _) = frames[0],
            case .serviceReservationReleased(let id) = frames[1]
        else { Issue.record("Expected one lookup receipt, one refusal and one reservation release"); return }
        #expect(failure.statusCode == 400)
        #expect(failure.refusal == .invalidToolSchema)
        #expect(failure.code == .invalidRequest)
        #expect(id == reservation)
        let timing = profile.wireObject()
        #expect(timing.acceptedSentUs == nil && timing.loadWaitStartUs == nil)
        #expect(await loop.acceptedLifecycleRequests.isEmpty)
    }
}
#endif
