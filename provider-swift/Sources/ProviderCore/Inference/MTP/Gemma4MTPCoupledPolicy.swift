// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLLM
import MLXLMCommon

/// `DARKBLOOM_GEMMA4_MTP_COUPLED`: coupled drafting
/// (`CBv2MTPConfig.coupledProposals`) for Gemma 4's MTP drafter
/// (`Gemma4CBv2MTPDrafter`, a `CBv2MTPCoupledStepDrafter`). A sampled row under
/// exact acceptance proposes the keyed race its verify draw runs at each output
/// index, instead of the draft's argmax. Output is unchanged; only acceptance
/// can move.
public enum Gemma4MTPCoupledPolicy {
    public static let coupledKey = "DARKBLOOM_GEMMA4_MTP_COUPLED"
    /// The default when the switch is unset. Changes only on measured data.
    public static let coupledByDefault = false

    /// On for `1`, `true`, `yes` or `on`; off for `0`, `false`, `no` or `off`
    /// (trimmed, any letter case); unset or anything else keeps the default.
    /// Never on for a drafter other than Gemma 4's.
    public static func coupledProposals(
        drafter: (any CBv2MTPDrafter)?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard drafter is Gemma4CBv2MTPDrafter else { return false }
        let raw = environment[coupledKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch raw {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default: return coupledByDefault
        }
    }
}
