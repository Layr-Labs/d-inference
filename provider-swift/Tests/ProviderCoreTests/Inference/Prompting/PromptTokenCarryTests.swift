import Foundation
import Testing

@testable import ProviderCore

struct PromptTokenCarryTests {
    private struct Box: Decodable {
        let probe: SealedPromptTokenCarry.BodyProbe
        init(from decoder: any Decoder) throws {
            probe = try SealedPromptTokenCarry.BodyProbe(from: decoder)
        }
    }

    private func decode(_ json: String) -> SealedPromptTokenCarry? {
        guard let data = json.data(using: .utf8),
            let box = try? JSONDecoder().decode(Box.self, from: data)
        else { return nil }
        return box.probe.value
    }

    @Test func digestContractAndVocabularyVerifyBeforeServing() {
        let prompt = "user::hello world abc <|s|> xyz"
        let digest = SealedPromptTokenCarry.sha256Hex(prompt)
        let contract = String(repeating: "c", count: 64)
        let known: Set<Int> = [1, 2, 3]
        let carried = SealedPromptTokenCarry(
            promptContractID: contract, promptTokenSHA256: digest, tokenIDs: [1, 2, 3])
        #expect(carried.matchesPromptContractID(contract))
        #expect(!carried.matchesPromptContractID(String(repeating: "d", count: 64)))
        #expect(carried.verifies(renderedPrompt: prompt) { known.contains($0) })
        #expect(!carried.verifies(renderedPrompt: prompt + "!") { known.contains($0) })
        // Digest-matched arbitrary IDs outside the loaded vocabulary are rejected.
        let arbitrary = SealedPromptTokenCarry(
            promptContractID: contract, promptTokenSHA256: digest, tokenIDs: [7, 8, 9])
        #expect(!arbitrary.verifies(renderedPrompt: prompt) { known.contains($0) })
        // Digest-matched arbitrary in-vocab wrong IDs are caught by the
        // first-request local tokenization check in PromptTokenCache.
        let served = PromptTokenCarryResolution.resolve(
            renderedPrompt: prompt, carried: carried, isKnownTokenID: { known.contains($0) }) { [9] }
        #expect(served.tokens == [1, 2, 3] && served.servedCarried)
        let fallback = PromptTokenCarryResolution.resolve(
            renderedPrompt: prompt + "!", carried: carried, isKnownTokenID: { known.contains($0) }) { [9] }
        #expect(fallback.tokens == [9] && !fallback.servedCarried)
        let badVocab = PromptTokenCarryResolution.resolve(
            renderedPrompt: prompt, carried: arbitrary, isKnownTokenID: { known.contains($0) }) { [9] }
        #expect(badVocab.tokens == [9] && !badVocab.servedCarried)
        let absent = PromptTokenCarryResolution.resolve(
            renderedPrompt: prompt, carried: nil, isKnownTokenID: { known.contains($0) }) { [7] }
        #expect(absent.tokens == [7] && !absent.servedCarried)
        #expect(SealedPromptTokenCarry.sha256Hex("abc")
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func bodyProbeAcceptsValidMemberAndRejectsMalformedOnes() {
        let digest = SealedPromptTokenCarry.sha256Hex("prompt")
        let contract = String(repeating: "c", count: 64)
        let valid = """
            {"model":"m","_darkbloom_prompt_tokens":{"version":1,"count":3,"prompt_contract_id":"\(contract)","prompt_token_sha256":"\(digest)","token_ids":[1,2,3]},"messages":[]}
            """
        #expect(decode(valid)?.tokenIDs == [1, 2, 3])
        #expect(decode(valid)?.promptContractID == contract)
        let invalid: [String] = [
            valid.replacingOccurrences(of: "\"version\":1", with: "\"version\":2"),
            valid.replacingOccurrences(of: "\"count\":3", with: "\"count\":2"),
            valid.replacingOccurrences(of: digest, with: String(repeating: "A", count: 64)),
            valid.replacingOccurrences(of: contract, with: String(repeating: "C", count: 64)),
            valid.replacingOccurrences(of: "[1,2,3]", with: "[\(SealedPromptTokenCarry.maxTokenID),2,3]"),
            valid.replacingOccurrences(of: "[1,2,3]", with: "[-1,2,3]"),
            """
            {"model":"m","_darkbloom_prompt_tokens":{"version":1,"count":0,"prompt_contract_id":"\(contract)","prompt_token_sha256":"\(digest)","token_ids":[]}}
            """,
            """
            {"model":"m","_darkbloom_prompt_tokens":"not-an-object"}
            """,
        ]
        for json in invalid {
            #expect(decode(json) == nil)
        }
        #expect(decode("{\"model\":\"m\",\"messages\":[]}") == nil)
    }

    @Test func policyIsDefaultOnWithRollbackAndForwardedByLaunchAgent() {
        #expect(PromptTokenCarryPolicy.enabled(environment: [:]))
        #expect(PromptTokenCarryPolicy.enabled(environment: ["DARKBLOOM_PROMPT_TOKEN_CARRY": "1"]))
        #expect(PromptTokenCarryPolicy.enabled(environment: ["DARKBLOOM_PROMPT_TOKEN_CARRY": " TRUE "]))
        #expect(!PromptTokenCarryPolicy.enabled(environment: ["DARKBLOOM_PROMPT_TOKEN_CARRY": "0"]))
        #expect(!PromptTokenCarryPolicy.enabled(environment: ["DARKBLOOM_PROMPT_TOKEN_CARRY": "off"]))
        #expect(!PromptTokenCarryPolicy.enabled(environment: ["DARKBLOOM_PROMPT_TOKEN_CARRY": "false"]))
        #expect(!PromptTokenCarryPolicy.enabled(environment: ["DARKBLOOM_PROMPT_TOKEN_CARRY": "no"]))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(PromptTokenCarryPolicy.environmentKey))
    }
}
