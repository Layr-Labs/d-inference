import Foundation
import MLXLMServer

/// `DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES` (on by default since 0.10.20; `0`
/// turns it off): a remote
/// request whose next turn will very likely extend its prompt still writes its
/// fleet-novel complete checkpoints.
///
/// The coordinator's `cache_repeated_prefix_tokens` is 0 for the first request
/// of a prefix no other plan shared within its routing TTL (10 minutes by
/// default), and again for any turn that follows the last plan sharing it by
/// more than that. The store then settles every checkpoint of that request
/// `skipped_novel` (`SSDCheckpointDemand.admitsWrite`): the conversation's next
/// turn finds nothing to restore and prefills its whole prompt, and only the
/// turn after that can hit.
///
/// A request that declares tools, or whose messages already hold an assistant
/// or tool turn, is a conversation: its next request carries this prompt as its
/// prefix. With the switch on, such a request's checkpoints pass the demand
/// gate (`SSDCheckpointDonationDemand.expectsFollowUp`). They still spend the
/// novel share of the write budget, not the repeat reserve (`write_priority_limited`
/// once it is spent), and every other admission rule applies. A first plain
/// chat message (no tools, no earlier assistant turn) stays gated.
enum FollowUpCheckpointAdmission {
    static let environmentKey = "DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES"

    /// `0`, `false`, `no` or `off` (any case, surrounding space ignored) turn
    /// it off; on for anything else, unset included.
    static func isOn(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        switch environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "0", "false", "no", "off": false
        default: true
        }
    }

    /// Whether `request` is a conversation whose next turn extends its prompt,
    /// with the switch on: it declares at least one tool, or its messages hold
    /// an assistant or tool message.
    static func expectsFollowUp(
        _ request: OpenAIChatCompletionRequest,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard isOn(environment: environment) else { return false }
        if let tools = request.tools, !tools.isEmpty { return true }
        return request.messages.contains { $0.role == .assistant || $0.role == .tool }
    }
}
