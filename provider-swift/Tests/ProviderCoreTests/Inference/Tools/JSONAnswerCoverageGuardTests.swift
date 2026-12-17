// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// F34: Qwen4-35B-A3B was served with no JSON-answer profile, so its streamed
/// `json_schema` answers were the raw text (fenced or not JSON on 26/60) while
/// the collected ones were unfenced and checked. This guard holds every served
/// `model_type` to an entry in `JSONAnswerCoverage`: a grammar its policy
/// really admits, an answer withheld until it validates, or an explicit
/// exemption with its reason. A newly served family with none fails here
/// instead of reaching clients.
@Suite("Structured outputs: every served family has a grammar, a withheld answer or an exemption")
struct JSONAnswerCoverageGuardTests {
    /// `provider-swift`, from this file.
    static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Tools
        .deletingLastPathComponent()  // Inference
        .deletingLastPathComponent()  // ProviderCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // provider-swift

    /// Types `EngineV2SupportedModels.isSupported(model:)` serves only for a
    /// listed id, each with one such id. `isSupported(modelType:)` refuses them.
    static let idGated: [(modelType: String, modelID: String)] = [
        ("nemotron_h", EngineV2SupportedModels.nemotron35LightningModelID),
        (NemotronSuperServingPolicy.modelType, NemotronSuperServingPolicy.modelID),
        ("glm5_next", GLM5NextCoordinatorServing.catalogModelID),
        (MuseGlimmerModelPolicy.modelType, MuseGlimmerModelPolicy.catalogModelID),
    ]

    /// Every served `model_type`. A type is served when `isSupported(modelType:)`
    /// accepts it; every such type is spelled as a string literal somewhere in
    /// the provider's sources (its identity), so all of them are probed. Plus
    /// the id-gated ones.
    static func servedTypes() throws -> Set<String> {
        let sources = packageRoot.appendingPathComponent("Sources")
        let literal = try NSRegularExpression(pattern: #""([a-z][a-z0-9_]*)""#)
        var candidates = Set<String>()
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            // A source tree can hold dangling symlinks (fixtures resolved elsewhere).
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for match in literal.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let range = Range(match.range(at: 1), in: text) { candidates.insert(String(text[range])) }
            }
        }
        var served = Set(candidates.filter { EngineV2SupportedModels.isSupported(modelType: $0) })
        for gated in idGated { served.insert(gated.modelType) }
        return served
    }

    /// A tool-free `json_object` request, as each policy's pre-check reads it.
    static func jsonRequest() throws -> OpenAIChatCompletionRequest {
        let body = #"{"model":"m","messages":[{"role":"user","content":"hi"}],"response_format":{"type":"json_object"}}"#
        return try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(body.utf8))
    }

    /// Whether a policy holds `modelType`'s JSON answers to a grammar, on a
    /// single Mac whose engine accepts token constraints, every switch at its default.
    static func admitted(_ modelType: String, modelID: String?) throws -> Bool {
        if JSONAnswerPolicy.profile(modelID: modelID, modelType: modelType, families: .all,
                                    servesDistributedPair: false, acceptsTokenConstraints: true,
                                    glm: true, bonsai9B: true, qwen4: .defaultTypes) != nil {
            return true
        }
        if GemmaJSONAnswerPolicy.admits(modelType: modelType) { return true }
        var harmony = try jsonRequest()
        harmony.reasoningParser = .harmony
        if GPTOSSJSONAnswers.isCandidate(request: harmony, modelType: modelType, enabled: true) { return true }
        let flint = try FlintResponseFormat.resolve(try jsonRequest(), modelType: modelType)
        return flint != nil
    }

    static func missing(_ modelType: String) -> String {
        "\(modelType) is served (EngineV2SupportedModels) but has no JSON-answer path. Without one, its streamed "
            + "json_schema answers are the raw text and can be non-JSON (F34). Add its profile "
            + "(JSONAnswerPolicy.profile, or its family's policy) and list it as .grammar in JSONAnswerCoverage, "
            + "or list it there as .exempt with the reason."
    }

    @Test func everyServedFamilyHasOneEntryAndNoEntryIsStale() throws {
        let served = try Self.servedTypes()
        let listed = JSONAnswerCoverage.entries.map(\.modelType)
        #expect(Set(listed).count == listed.count, "JSONAnswerCoverage lists a model type twice")
        for modelType in served.sorted() where !listed.contains(modelType) {
            Issue.record(Comment(rawValue: Self.missing(modelType)))
        }
        for modelType in listed.sorted() where !served.contains(modelType) {
            Issue.record("JSONAnswerCoverage lists \(modelType), which EngineV2SupportedModels does not serve: remove the row")
        }
    }

    @Test func grammarEntriesAreAdmittedAndExemptionsAreNot() throws {
        for entry in JSONAnswerCoverage.entries {
            switch entry.path {
            case .grammar(let modelID):
                let admitted = try Self.admitted(entry.modelType, modelID: modelID)
                #expect(admitted, "\(entry.modelType) is listed as .grammar but no JSON-answer policy admits it")
            case .withheld:
                continue
            case .exempt(let reason):
                let admitted = try Self.admitted(entry.modelType, modelID: nil)
                #expect(!reason.trimmingCharacters(in: .whitespaces).isEmpty, "\(entry.modelType): an exemption needs its reason")
                #expect(!admitted, "\(entry.modelType) is exempt but a JSON-answer policy admits it now: list it as .grammar")
            }
        }
    }

    /// `GemmaJSONAnswerPolicy.admits(modelType:)` is the type check its
    /// `constraint` made inline before (`modelTypes.contains(modelType)`):
    /// exact, case-sensitive, the two Gemma 4 target types only.
    @Test func gemmaAdmitsIsItsFormerTypeCheck() {
        #expect(GemmaJSONAnswerPolicy.admits(modelType: "gemma4"))
        #expect(GemmaJSONAnswerPolicy.admits(modelType: "gemma4_text"))
        for other in ["Gemma4", " gemma4", "gemma4_assistant", "gemma3", "diffusion_gemma", ""] {
            #expect(!GemmaJSONAnswerPolicy.admits(modelType: other), "\(other.debugDescription)")
        }
        #expect(!GemmaJSONAnswerPolicy.admits(modelType: nil))
    }

    /// The scan is not vacuous, and the id-gated list matches `isSupported(model:)`.
    @Test func theServedTypesAreFoundAndTheIdGatedListIsComplete() throws {
        let served = try Self.servedTypes()
        for known in ["qwen3_5_moe", "qwen4_moe", "gemma4", "gpt_oss", "flint", "mimo_v2", Inkling2ModelIdentity.modelType] {
            #expect(served.contains(known), "\(known) not found among the served types")
        }
        for gated in Self.idGated {
            var model = ModelInfo(id: gated.modelID, sizeBytes: 1, estimatedMemoryGb: 1)
            model.modelType = gated.modelType
            #expect(EngineV2SupportedModels.isSupported(model: model), "\(gated.modelType) with \(gated.modelID)")
            #expect(!EngineV2SupportedModels.isSupported(modelType: gated.modelType), "\(gated.modelType) is not id-gated")
        }
        // Each id-gated arm of isSupported(model:) (`case …:` or `modelType == …`) has a row in idGated.
        let file = Self.packageRoot.appendingPathComponent(
            "Sources/ProviderCore/Inference/Engine/EngineV2SupportedModels.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let start = try #require(source.range(of: "public static func isSupported(model: ModelInfo) -> Bool {"))
        let end = try #require(source.range(of: "\n    }\n", range: start.upperBound ..< source.endIndex))
        let body = String(source[start.upperBound ..< end.lowerBound])
        let arms = body.components(separatedBy: "\n").filter {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return (line.hasPrefix("case ") && !line.hasPrefix("case let")) || line.contains("modelType == \"")
        }
        #expect(arms.count == Self.idGated.count, "isSupported(model:) has \(arms.count) id-gated arms, idGated \(Self.idGated.count)")
    }
}
