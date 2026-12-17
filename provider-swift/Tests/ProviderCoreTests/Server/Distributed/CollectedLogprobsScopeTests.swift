// Copyright © 2026 Eigen Labs.

import Foundation
import Testing
@testable import ProviderCore

/// SDK-L1 on the local API (`CollectedLogprobsScope`): Qwen4-35B-A3B only.
/// Model-free (`ClusterAPIParityHarness.swift`).
@Suite(.timeLimit(.minutes(3)))
struct CollectedLogprobsScopeTests {
    @Test func onlyQwen4_35B_A3BTakesTheStreamedEntries() {
        for type in ["qwen4_moe", "qwen4_moe_text", " Qwen4_MoE_Text "] {
            #expect(CollectedLogprobsScope.applies(toModelType: type), "\(type)")
        }
        for type in ["qwen4_exp", "qwen4_exp_text", "qwen3_5", "qwen3_5_moe", "prism_hadamard_qwen35",
                     "nemotron_h", "nemotron_h_omni", "gemma4", "gpt_oss", ""] {
            #expect(!CollectedLogprobsScope.applies(toModelType: type), "\(type)")
        }
        #expect(!CollectedLogprobsScope.applies(toModelType: nil))
    }

    /// A collected chat of a model outside the scope keeps the final end
    /// token's entry (`<|im_end|>`, which no visible content follows), on a
    /// single Mac and on a cluster, whatever the process setting.
    @Test func aNonQwen4CollectedChatKeepsItsEndTokenEntry() async throws {
        let family = try #require(ParityFamily.all.first { $0.name == "qwen3.5-35b-a3b" })
        #expect(!CollectedLogprobsScope.applies(toModelType: family.modelType))
        let pieces = family.plain.map { family.tokenizer.decode(tokenIds: [$0], skipSpecialTokens: false) }
        #expect(pieces.last == "<|im_end|>")
        let answers = try await parityCapturedResponses(family, contentOnly: false, stream: false)
        #expect(!answers.isEmpty)
        for answer in answers {
            #expect(answer.status == 200)
            #expect(try Self.tokens(answer) == pieces, "\(answer)")
        }
    }

    static func tokens(_ answer: ParityAnswer) throws -> [String] {
        var tokens: [String] = []
        for frame in answer.body where frame != "data: [DONE]" {
            let text = frame.hasPrefix("data: ") ? String(frame.dropFirst(6)) : frame
            let object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            for choice in object["choices"] as? [[String: Any]] ?? [] {
                guard let logprobs = choice["logprobs"] as? [String: Any] else { continue }
                tokens += try #require(logprobs["content"] as? [[String: Any]]).compactMap { $0["token"] as? String }
            }
        }
        return tokens
    }
}
