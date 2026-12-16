// Copyright © 2026 Eigen Labs.
//
// Exact prompt token carry: the coordinator's prompt sidecar tokenizes the
// rendered prompt with the contract's tokenizer and seals the exact token IDs
// plus the SHA-256 of the rendered prompt UTF-8 into the request body
// (`_darkbloom_prompt_tokens`). The provider still renders the prompt the way
// it serves it, hashes that render, and uses the carried IDs only when the hash
// and length match; otherwise it tokenizes locally exactly as before. No prompt
// tokenization runs on a verified carry.
//
// Default-off: `DARKBLOOM_PROMPT_TOKEN_CARRY=1` (or true/yes/on) enables
// consumption; unset or any other value ignores the sealed member byte for byte
// like a provider that predates it. The coordinator's matching switch is also
// default-off, so rollback is either side's switch.

import CryptoKit
import Foundation

/// The sealed `_darkbloom_prompt_tokens` member of a request body.
struct SealedPromptTokenCarry: Sendable, Equatable {
    static let protocolVersion = 1
    static let maxTokenID = 1 << 24
    static let memberKey = "_darkbloom_prompt_tokens"

    let promptTokenSHA256: String
    let tokenIDs: [Int]

    struct BodyProbe: Decodable {
        let value: SealedPromptTokenCarry?

        private enum CodingKeys: String, CodingKey {
            case member = "_darkbloom_prompt_tokens"
        }

        private struct Member: Decodable {
            let version: Int
            let count: Int
            let promptTokenSHA256: String
            let tokenIDs: [Int]

            enum CodingKeys: String, CodingKey {
                case version, count
                case promptTokenSHA256 = "prompt_token_sha256"
                case tokenIDs = "token_ids"
            }
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard let member = try? container.decode(Member.self, forKey: .member),
                member.version == SealedPromptTokenCarry.protocolVersion,
                member.count > 0, member.count == member.tokenIDs.count,
                SealedPromptTokenCarry.validSHA256(member.promptTokenSHA256),
                member.tokenIDs.allSatisfy({
                    $0 >= 0 && $0 < SealedPromptTokenCarry.maxTokenID
                })
            else {
                value = nil
                return
            }
            value = SealedPromptTokenCarry(
                promptTokenSHA256: member.promptTokenSHA256, tokenIDs: member.tokenIDs)
        }
    }

    static func validSHA256(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 64 else { return false }
        return bytes.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether the carried IDs tokenize exactly this rendered prompt text.
    func verifies(renderedPrompt: String) -> Bool {
        validTokenIDs && promptTokenSHA256 == Self.sha256Hex(renderedPrompt)
    }

    var validTokenIDs: Bool {
        !tokenIDs.isEmpty && tokenIDs.allSatisfy { $0 >= 0 && $0 < Self.maxTokenID }
    }
}

enum PromptTokenCarryPolicy {
    static let environmentKey = "DARKBLOOM_PROMPT_TOKEN_CARRY"
    static let enabledInProcess = enabled(environment: ProcessInfo.processInfo.environment)

    static func enabled(environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["1", "true", "yes", "on"].contains(raw ?? "")
    }
}

/// The one decision point for a carried token array: use it only when it
/// verifies the rendered prompt; otherwise encode locally.
enum PromptTokenCarryResolution {
    static func resolve(
        renderedPrompt: String, carried: SealedPromptTokenCarry?, encode: () -> [Int]
    ) -> (tokens: [Int], servedCarried: Bool) {
        if let carried, carried.verifies(renderedPrompt: renderedPrompt) {
            return (carried.tokenIDs, true)
        }
        return (encode(), false)
    }
}
