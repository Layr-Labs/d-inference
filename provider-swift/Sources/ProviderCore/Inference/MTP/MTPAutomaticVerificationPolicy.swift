import Foundation
import MLXLLM
import MLXLMCommon

public enum MTPAutomaticVerificationPolicy {
    public static let initialDraftTokens = 1

    /// How exact Muse Glimmer picks its draft depth.
    public enum MuseGlimmerDraftDepth: String, Sendable, CaseIterable {
        /// Every round drafts the model's cap (7): one block forward proposes
        /// them all at the same cost.
        case fixed
        /// The engine's controller picks a depth up to the cap each round.
        case adaptive
    }

    /// Selects Muse Glimmer's depth policy; unset is `fixed`. The variable's
    /// prefix puts it in the complete-checkpoint fingerprint, and the policy
    /// itself is there as `mtp.fixedDraftTokens`, so the two never share
    /// checkpoints.
    public static let museGlimmerDraftDepthEnvironmentKey = "DARKBLOOM_MTP_MUSE_GLIMMER_DEPTH"

    /// The selected policy and the value it could not read, if any. An
    /// unreadable value keeps the default.
    public static func museGlimmerDraftDepth(
        environment: [String: String]
    ) -> (depth: MuseGlimmerDraftDepth, unrecognized: String?) {
        guard let raw = environment[museGlimmerDraftDepthEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty
        else { return (.fixed, nil) }
        guard let depth = MuseGlimmerDraftDepth(rawValue: raw) else { return (.fixed, raw) }
        return (depth, nil)
    }

    /// How many decoding requests one exact Muse Glimmer round may hold.
    public struct MuseGlimmerSpeculativeRows: Sendable, Equatable {
        /// The drafter's speculative batch and the engine's batch gate.
        public let rows: Int
        /// Fixed depth by planned decode rows, applied only under a fixed
        /// depth; nil keeps one depth for every width.
        public let depthByDecodeRows: [Int]?

        /// One request per round (`1` override): more than one decoding row
        /// drafts nothing.
        public static let single = MuseGlimmerSpeculativeRows(rows: 1, depthByDecodeRows: nil)
        /// Two requests per round (`2` override): one row alone keeps the cap,
        /// two draft `pairedRoundDraftTokens` each, so a paired round verifies
        /// the same 8 target rows as one row at depth 7. Three or more decoding
        /// rows exceed the gate and decode plainly.
        public static let paired = MuseGlimmerSpeculativeRows(
            rows: 2,
            depthByDecodeRows: [
                MuseGlimmerModelPolicy.maximumDraftTokens, MuseGlimmerModelPolicy.pairedRoundDraftTokens,
            ])
        /// Up to four requests per round (`wide`, the default): one row keeps
        /// the cap, two draft `pairedRoundDraftTokens`, three or four draft
        /// `wideRoundDraftTokens` each (at most 12 target rows).
        public static let wide = MuseGlimmerSpeculativeRows(
            rows: 4,
            depthByDecodeRows: [
                MuseGlimmerModelPolicy.maximumDraftTokens, MuseGlimmerModelPolicy.pairedRoundDraftTokens,
                MuseGlimmerModelPolicy.wideRoundDraftTokens, MuseGlimmerModelPolicy.wideRoundDraftTokens,
            ])
    }

    /// Unset, empty or `wide` is the default: up to four decoding requests per
    /// round. `1` (single) and `2` (paired) are overrides. The prefix puts the
    /// variable in the complete-checkpoint fingerprint, and the batch is there
    /// as `mtp.maxSpeculativeBatch`.
    public static let museGlimmerSpeculativeRowsEnvironmentKey = "DARKBLOOM_MTP_MUSE_GLIMMER_ROWS"

    /// The row policy with nothing set, and for an unreadable value.
    public static let museGlimmerDefaultSpeculativeRows = MuseGlimmerSpeculativeRows.wide

    /// The selected row policy and the value it could not read, if any. An
    /// unreadable value keeps the default.
    public static func museGlimmerSpeculativeRows(
        environment: [String: String]
    ) -> (rows: MuseGlimmerSpeculativeRows, unrecognized: String?) {
        guard let raw = environment[museGlimmerSpeculativeRowsEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty
        else { return (museGlimmerDefaultSpeculativeRows, nil) }
        switch raw {
        case "1": return (.single, nil)
        case "2": return (.paired, nil)
        case "wide": return (.wide, nil)
        default: return (museGlimmerDefaultSpeculativeRows, raw)
        }
    }

    /// Gives an enabled Muse Glimmer configuration its row policy: the batch
    /// gate, and under a fixed depth the width table. The single-row override
    /// (`1`) leaves the configuration as it is, the drafter's one-row binding
    /// being the gate. Every other model and a disabled configuration are
    /// untouched. Returns the unreadable variable value, if any.
    /// Applies `DARKBLOOM_MTP_MUSE_GLIMMER_ROWS` (`wide` default up to four rows,
    /// `2` paired, `1` single-row override).
    /// Note: `MuseGlimmerTextModel` does not yet adopt `CBv2MTPRequestScopedMediaFallback`;
    /// under `wide` (default) or `2`, an active image row temporarily disables drafting
    /// for its co-scheduled neighbour rows (`1` has no neighbour effect).
    @discardableResult
    static func applyMuseGlimmerSpeculativeRows(
        to config: inout CBv2MTPConfig, modelID: String?, environment: [String: String]
    ) -> String? {
        guard MuseGlimmerModelPolicy.matchesModelID(modelID), config.enabled else { return nil }
        let (policy, unrecognized) = museGlimmerSpeculativeRows(environment: environment)
        guard policy != .single else { return unrecognized }
        config.maxSpeculativeBatch = policy.rows
        if let fixed = config.fixedDraftTokens, let table = policy.depthByDecodeRows {
            config.fixedDraftTokensByDecodeRows = table.map { min($0, fixed) }
        }
        return unrecognized
    }

    /// Qwen retains its request-stateful controller and drafter-owned cap.
    /// Exact Muse Glimmer drafts its cap every round by default, or adapts up
    /// to it when `DARKBLOOM_MTP_MUSE_GLIMMER_DEPTH=adaptive`, with or without
    /// an offline verification control.
    /// Exact Gemma QAT drafts two tokens at fixed depth on a measured chip
    /// (`gemmaTwoDrafts(chipName:m5UltraLoneRow:)`, with `fixedDraftTokensByDecodeRows`), and
    /// elsewhere or with its switch off alternates ordinary decode with one
    /// draft token;
    /// all other stateless assistants retain fixed depth one. Explicit offline
    /// verification controls retain fixed depth one for comparable measurements.
    static func draftDepthPolicy(
        usesRequestStatefulDrafter: Bool,
        modelID: String? = nil,
        hasBenchmarkVerificationOverride: Bool = false,
        chipName: String? = nil,
        gemmaTwoDrafts: Bool? = nil,
        environment: [String: String] = [:]
    ) -> (maximum: Int, fixed: Int?) {
        if MuseGlimmerModelPolicy.matchesModelID(modelID) {
            // Its block drafter proposes several tokens a round; the cap never
            // exceeds the engine's tested window.
            let cap = min(MuseGlimmerModelPolicy.maximumDraftTokens, CBv2MTPConfig.testedMaxDraftTokens)
            switch museGlimmerDraftDepth(environment: environment).depth {
            case .fixed: return (cap, cap)
            case .adaptive: return (cap, nil)
            }
        }
        if usesRequestStatefulDrafter {
            if Bonsai9BModelPolicy.matchesModelID(modelID) {
                // Publisher's private 9B reference depth; retain a bounded
                // fixed comparison until this separate head is qualified.
                return (2, 2)
            }
            return (CBv2MTPConfig.testedMaxDraftTokens, nil)
        }
        if modelID == MTPAcceptancePolicy.gemmaQATModelID, !hasBenchmarkVerificationOverride {
            let twoDrafts = (gemmaTwoDrafts ?? gemmaTwoDraftsEnabled)
                ? Self.gemmaTwoDrafts(chipName: resolvedChipName(chipName)) : nil
            return twoDrafts == nil ? (1, nil) : (2, 2)
        }
        return (CBv2MTPConfig.testedMaxDraftTokens, initialDraftTokens)
    }

    /// `DARKBLOOM_GEMMA_MTP_TWO_DRAFTS`: on (unset, empty, `1`, `true`, `yes`,
    /// `on`; trimmed, any case) the catalog Gemma 4 26B QAT drafts two tokens
    /// a round at fixed depth on the chips listed in `gemmaTwoDrafts(chipName:m5UltraLoneRow:)`;
    /// other chips keep the adaptive one-draft lone-row policy below. Any other
    /// value restores that policy everywhere. Read once per process.
    public static let gemmaTwoDraftsEnvironmentKey = "DARKBLOOM_GEMMA_MTP_TWO_DRAFTS"
    static let gemmaTwoDraftsEnabled = gemmaLoneRowEnabled(
        ProcessInfo.processInfo.environment[gemmaTwoDraftsEnvironmentKey])

    /// The two-draft policy per measured chip: the fixed depth by planned
    /// decode rows and the envelope that admits its widest verification.
    /// On M5 Ultra, M3 Ultra and M5 Max only a lone row drafts two (`[1, 3]`);
    /// envelope 3 gives two rows depth 0, ordinary chained decode (two rows
    /// drafting two did not beat plain decode on these chips). With
    /// `m5UltraLoneRow` off, M5 Ultra keeps its earlier table: one or two rows
    /// draft two (`[2, 3]`, envelope 6). With `groupDrafts` on, that chip takes
    /// `gemmaGroupTable`.
    /// Every other chip returns nil and keeps the lone-row policy.
    static func gemmaTwoDrafts(
        chipName: String, m5UltraLoneRow: Bool? = nil, m5UltraLoneDrafts: Int = gemmaM5UltraLoneDrafts,
        groupDrafts: Bool = gemmaGroupDraftsEnabled
    ) -> (byDecodeRows: [Int], tokens: Int)? {
        let m5UltraLoneRow = m5UltraLoneRow ?? gemmaM5UltraLoneRowEnabled
        switch parseChipIdentity(chipName) {
        case (.m5, .ultra) where groupDrafts: return gemmaGroupTable()
        case (.m5, .ultra) where !m5UltraLoneRow: return ([2, 2, 0], 6)
        case (.m5, .ultra): return ([m5UltraLoneDrafts, 0], 3)
        case (.m3, .ultra), (.m5, .max): return ([2, 0], 3)
        default: return nil
        }
    }

    /// The depths in company with `groupDrafts` on: two for two rows, one for
    /// three or four. Three need the next drafts behind the round: without it
    /// the wait between rounds costs what the drafts bring. Four, eight rows a
    /// window, need the small-step programs as well: without them their answers
    /// part from those of plain steps. Both come with the switch
    /// (`Gemma4GroupRounds`) unless an operator takes one out.
    static func gemmaGroupTable(
        _ rounds: Gemma4GroupRounds = Gemma4GroupRounds(environment: ProcessInfo.processInfo.environment)
    ) -> (byDecodeRows: [Int], tokens: Int) {
        guard rounds.draftsAhead else { return ([2, 2, 0], 6) }
        return rounds.wideWindows ? ([2, 2, 1, 1, 0], 8) : ([2, 2, 1, 0], 6)
    }

    /// What the drafter of `modelID`'s engine gets for rounds of several requests
    /// (`Gemma4CBv2MTPDrafter.groupRounds`); nil where Gemma rows draft alone.
    static func gemmaGroupRounds(
        modelID: String?, chipName: String? = nil, groupDrafts: Bool = gemmaGroupDraftsEnabled,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Gemma4GroupRounds? {
        mixedCarryRounds(modelID: modelID, chipName: chipName, groupDrafts: groupDrafts) == nil
            ? nil : Gemma4GroupRounds(environment: environment)
    }

    /// Tokens a lone Gemma row drafts every round on M5 Ultra: 2, or 0 for
    /// ordinary decode without drafts.
    static let gemmaM5UltraLoneDrafts = 2

    /// `DARKBLOOM_GEMMA_MTP_M5_ULTRA_LONE_ROW`: on (unset, empty, `1`, `true`,
    /// `yes`, `on`; trimmed, any case) M5 Ultra drafts two tokens only for a
    /// lone row; any other value (e.g. `0`) restores its earlier table, one or
    /// two rows drafting two. Read once per process.
    public static let gemmaM5UltraLoneRowEnvironmentKey = "DARKBLOOM_GEMMA_MTP_M5_ULTRA_LONE_ROW"
    static let gemmaM5UltraLoneRowEnabled = gemmaLoneRowEnabled(
        ProcessInfo.processInfo.environment[gemmaM5UltraLoneRowEnvironmentKey])

    /// `DARKBLOOM_GEMMA_MTP_GROUP_DRAFTS`: exactly `1` lets Gemma 4 26B QAT rows
    /// on M5 Ultra draft in company, at a fixed depth by decode rows
    /// (`gemmaGroupTable`), with all that such rounds need. A lone row keeps the request probe
    /// (`probedDraftTokensByDecodeRows`). Read once per process.
    public static let gemmaGroupDraftsEnvironmentKey = "DARKBLOOM_GEMMA_MTP_GROUP_DRAFTS"
    static let gemmaGroupDraftsEnabled =
        ProcessInfo.processInfo.environment[gemmaGroupDraftsEnvironmentKey]?
        .trimmingCharacters(in: .whitespaces) == "1"

    /// `CBv2EngineLoopConfig.mtpMixedCarryRounds` for `modelID`'s engine: false
    /// where Gemma rows draft in company. A row that joins then takes its first
    /// step together with the others, as it does without drafts: a step of its
    /// own rounds differently and its answer could part from that one's. nil
    /// leaves the SDK's setting, which counts for the whole process.
    static func mixedCarryRounds(
        modelID: String?, chipName: String? = nil, groupDrafts: Bool = gemmaGroupDraftsEnabled
    ) -> Bool? {
        guard groupDrafts, modelID == gemmaQATModelID, gemmaTwoDraftsEnabled,
            case (.m5, .ultra) = parseChipIdentity(resolvedChipName(chipName))
        else { return nil }
        return false
    }

    static func resolvedChipName(_ chipName: String?) -> String {
        chipName ?? (try? sysctlString("machdep.cpu.brand_string")) ?? "Unknown"
    }

    /// The operator's Gemma draft prompt-length setting
    /// (`DARKBLOOM_GEMMA_MTP_MAX_PROMPT_TOKENS`).
    enum GemmaDraftPromptLimit: Equatable {
        /// Unset, empty or not a positive integer: the chip's measured limit.
        case chipDefault
        /// `0`, `off`, `false` or `no`: no limit; every prompt drafts.
        case off
        /// A positive integer: that limit on the chips that have one.
        case tokens(Int)

        init(_ raw: String?) {
            let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if ["0", "off", "false", "no"].contains(value) {
                self = .off
            } else if let tokens = Int(value), tokens > 0 {
                self = .tokens(tokens)
            } else {
                self = .chipDefault
            }
        }
    }

    /// `DARKBLOOM_GEMMA_MTP_MAX_PROMPT_TOKENS`: under the two-draft policy on
    /// M5 Ultra, a Gemma 4 26B QAT decode step whose speculation-eligible rows
    /// all have prompts over the limit runs without drafts
    /// (`CBv2MTPConfig.maxDraftPromptTokens`); a row under the limit keeps the
    /// chip's table. Unset: `gemmaM5UltraMaxDraftPromptTokens`;
    /// `0` (or `off`, `false`, `no`): no limit, the earlier behaviour; a
    /// positive integer: that limit. Other chips never get one. Read once per
    /// process.
    public static let gemmaMaxDraftPromptTokensEnvironmentKey =
        "DARKBLOOM_GEMMA_MTP_MAX_PROMPT_TOKENS"
    static let gemmaDraftPromptLimit = GemmaDraftPromptLimit(
        ProcessInfo.processInfo.environment[gemmaMaxDraftPromptTokensEnvironmentKey])
    /// On a quiet M5 Ultra a lone row's two-draft rounds lose to plain decode
    /// above this prompt length.
    static let gemmaM5UltraMaxDraftPromptTokens = 16384
    /// Whether an unset `DARKBLOOM_GEMMA_MTP_MAX_PROMPT_TOKENS` applies the
    /// chip's limit. False gives every chip no limit unless the operator sets
    /// a positive value.
    static let gemmaPromptLimitOnByDefault = true

    /// The prompt-length limit for drafting for `modelID` on this chip, or nil
    /// for no limit.
    static func maxDraftPromptTokens(
        modelID: String?, chipName: String? = nil, hasBenchmarkVerificationOverride: Bool = false,
        twoDrafts: Bool? = nil, limit: GemmaDraftPromptLimit? = nil,
        onByDefault: Bool = gemmaPromptLimitOnByDefault
    ) -> Int? {
        guard modelID == MTPAcceptancePolicy.gemmaQATModelID, !hasBenchmarkVerificationOverride,
            twoDrafts ?? gemmaTwoDraftsEnabled,
            case (.m5, .ultra) = parseChipIdentity(resolvedChipName(chipName))
        else { return nil }
        switch limit ?? gemmaDraftPromptLimit {
        case .chipDefault: return onByDefault ? gemmaM5UltraMaxDraftPromptTokens : nil
        case .off: return nil
        case .tokens(let tokens): return tokens
        }
    }

    /// The per-row depth table for `modelID` on this chip, or nil.
    static func fixedDraftTokensByDecodeRows(
        modelID: String?, chipName: String? = nil, hasBenchmarkVerificationOverride: Bool = false,
        twoDrafts: Bool? = nil, m5UltraLoneRow: Bool? = nil, groupDrafts: Bool = gemmaGroupDraftsEnabled
    ) -> [Int]? {
        guard modelID == MTPAcceptancePolicy.gemmaQATModelID, !hasBenchmarkVerificationOverride,
            twoDrafts ?? gemmaTwoDraftsEnabled
        else { return nil }
        return gemmaTwoDrafts(
            chipName: resolvedChipName(chipName), m5UltraLoneRow: m5UltraLoneRow,
            groupDrafts: groupDrafts)?.byDecodeRows
    }

    /// `DARKBLOOM_GEMMA_MTP_LONE_ROW`: on (unset, empty, `1`, `true`, `yes`,
    /// `on`; trimmed, any case) the catalog Gemma 4 26B QAT speculates only
    /// while one row decodes; any other value restores the chip's envelope.
    /// Read once from the process environment, not from a slot's `environment`.
    public static let gemmaLoneRowEnvironmentKey = "DARKBLOOM_GEMMA_MTP_LONE_ROW"
    static let gemmaLoneRowEnabled = gemmaLoneRowEnabled(
        ProcessInfo.processInfo.environment[gemmaLoneRowEnvironmentKey])

    static func gemmaLoneRowEnabled(_ raw: String?) -> Bool {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !value.isEmpty
        else { return true }
        return ["1", "true", "yes", "on"].contains(value)
    }

    /// A lone row verifies `[1, 2]`. Two or more decode rows then get depth 0
    /// and run ordinary chained decode: Gemma's rounds at two to four rows were
    /// slower than plain decode on an M5 Ultra.
    static let gemmaLoneRowTokens = 2

    static let gemmaQATModelID = "gemma-4-26b-qat-4bit"
    /// Gemma QAT's deepest round. Whether a request uses it is the adaptive
    /// controller's measurement on this Mac (`requestProbeDepth`); the
    /// automatic verification envelope (`maxRectangularTokens`) still clamps a
    /// batch's depth. Exactness was measured for B1/L2...L8 on M5
    /// (`docs/design/gemma4-cbv2-mtp.md`).
    static let gemmaQATMaximumDepth = 4

    /// The adaptive controller's request-probe depth (`CBv2MTPConfig.requestProbeDepth`):
    /// Gemma QAT opens each request with a depth-2 window, then follows the
    /// request's own acceptance against this engine's measured cost of a round
    /// at each depth, so chat stays near ordinary decode while tools and code
    /// go deep. nil keeps `draftDepthPolicy` (every other model, explicit
    /// offline verification controls and quantized live KV).
    ///
    /// `setting` is `DARKBLOOM_GEMMA4_REQUEST_PROBE`: `0` never probes. On
    /// M5 Ultra a lone request then drafts two tokens every round
    /// (`gemmaTwoDrafts`), which wrote faster there.
    static func requestProbeDepth(
        usesRequestStatefulDrafter: Bool, modelID: String?, hasBenchmarkVerificationOverride: Bool = false,
        quantizedLiveKV: Bool = false, setting: String? = nil
    ) -> Int? {
        guard !usesRequestStatefulDrafter, modelID == gemmaQATModelID, !hasBenchmarkVerificationOverride,
            !quantizedLiveKV, setting != "0"
        else {
            return nil
        }
        return 2
    }

    /// `CBv2MTPConfig.probedDraftTokensByDecodeRows` for `modelID`: the depth
    /// table of `gemmaTwoDrafts` where Gemma rows draft in company. A lone
    /// request keeps its probe, at most as deep as without the switch; nil
    /// elsewhere.
    static func probedDraftTokensByDecodeRows(
        modelID: String?, chipName: String? = nil, groupDrafts: Bool = gemmaGroupDraftsEnabled
    ) -> [Int]? {
        guard groupDrafts, case (.m5, .ultra) = parseChipIdentity(resolvedChipName(chipName))
        else { return nil }
        return fixedDraftTokensByDecodeRows(modelID: modelID, chipName: chipName, groupDrafts: true)
    }

    static let gemmaRequestProbeEnvironmentKey = "DARKBLOOM_GEMMA4_REQUEST_PROBE"

    public static func maxRectangularTokens(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        chipName: String? = nil,
        modelID: String? = nil,
        gemmaLoneRow: Bool? = nil,
        gemmaTwoDrafts: Bool? = nil,
        gemmaM5UltraLoneRow: Bool? = nil,
        gemmaGroupDrafts: Bool? = nil
    ) -> Int {
        let chip = Self.resolvedChipName(chipName)
        var certifiedMaximum = maxRectangularTokens(chipName: chip)
        if modelID == MTPAcceptancePolicy.gemmaQATModelID {
            if gemmaTwoDrafts ?? gemmaTwoDraftsEnabled,
                let twoDrafts = Self.gemmaTwoDrafts(
                    chipName: chip, m5UltraLoneRow: gemmaM5UltraLoneRow,
                    groupDrafts: gemmaGroupDrafts ?? gemmaGroupDraftsEnabled)
            {
                certifiedMaximum = min(certifiedMaximum, twoDrafts.tokens)
            } else if gemmaLoneRow ?? gemmaLoneRowEnabled {
                certifiedMaximum = min(certifiedMaximum, gemmaLoneRowTokens)
            }
        }
        if let value = environment["DARKBLOOM_MTP_MAX_RECTANGULAR_TOKENS"].flatMap(Int.init) {
            return min(max(value, 0), certifiedMaximum)
        }
        return certifiedMaximum
    }

    public static func maxRectangularTokens(chipName: String) -> Int {
        switch parseChipIdentity(chipName).0 {
        case .m3, .m4, .m5:
            return 8
        case .m1, .m2, .m6, .unknown:
            return 4
        }
    }
}
