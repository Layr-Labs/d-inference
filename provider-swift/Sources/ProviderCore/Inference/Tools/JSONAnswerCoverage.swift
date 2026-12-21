// Copyright © 2026 Eigen Labs.

import ProviderCoreFoundation

/// How each served family answers a JSON `response_format` (`json_schema` or
/// `json_object`), so that a newly served family cannot silently stream
/// non-JSON structured answers (TESTAUDIT's structured-output audit, F34).
///
/// - `grammar`: a token constraint holds the answer, so a streamed answer is
///   JSON by construction (`JSONAnswerPolicy`, `GemmaJSONAnswerPolicy`,
///   `GPTOSSJSONAnswers`, `FlintResponseFormat`). That holds on a single Mac
///   whose engine accepts token constraints; `modelID` is an id the policy
///   admits the type for (nil: any id).
/// - `withheld`: the answer is held until generation ends, then normalized
///   and validated before any of it leaves, so the stream and the collected
///   response agree.
/// - `exempt`: neither. The collected response is normalized and checked after
///   generation (`OpenAIResponseFormatSupport.normalizedContent`), but a stream
///   returns the raw text, which can be a fenced block or not JSON at all.
///
/// A family admitted by its policy can still decline a request and serve it
/// prompt-only: a rendered tool, a client stop sequence, a cluster pair, an
/// unrecognized prompt boundary, and so on. Profiles that admit the answer alone
/// (`constrainsReasoning: false`, Bonsai 2 and Nemotron 3.5 Lightning)
/// decline a prompt that opens a thought, Lightning's default.
///
/// Not read at run time. `JSONAnswerCoverageGuardTests` holds every served
/// `model_type` (`EngineV2SupportedModels`) to one entry here, and every
/// `grammar` entry to its policy's own admission.
enum JSONAnswerCoverage {
    enum Path: Equatable, Sendable {
        case grammar(modelID: String?)
        case withheld
        case exempt(reason: String)
    }

    static let entries: [(modelType: String, path: Path)] = [
        // Qwen 3.5, 3.6 and 3.8.
        ("qwen3_5", .grammar(modelID: nil)),
        ("qwen3_5_moe", .grammar(modelID: nil)),
        // PrismML Bonsai 2, the listed 27B (the 9B behind DARKBLOOM_BONSAI9B_JSON_ANSWERS).
        ("prism_hadamard_qwen35", .grammar(modelID: EngineV2SupportedModels.bonsai2ModelID)),
        // Nemotron 3.5 Lightning, the listed build.
        ("nemotron_h", .grammar(modelID: EngineV2SupportedModels.nemotron35LightningModelID)),
        // GLM-5.3-Flash: the grammar where the engine accepts token constraints,
        // and the answer is always withheld until it validates.
        ("glm5_next", .grammar(modelID: GLM5NextCoordinatorServing.catalogModelID)),
        // Gemma 4.
        ("gemma4", .grammar(modelID: nil)),
        ("gemma4_text", .grammar(modelID: nil)),
        // GPT-OSS (Harmony).
        (GPTOSSForcedToolCalls.modelType, .grammar(modelID: GPTOSSForcedToolCalls.catalogModelID)),
        // Flint's native constraint.
        ("flint", .grammar(modelID: nil)),
        // Qwen4-35B-A3B (F34).
        ("qwen4_moe", .grammar(modelID: nil)),
        ("qwen4_moe_text", .grammar(modelID: nil)),
        // Nemotron 3.5 Super: content held and normalized (NemotronSuperLocalOutput).
        (NemotronSuperServingPolicy.modelType, .withheld),
        ("qwen4_exp", .exempt(reason: Self.flashNext)),
        ("qwen4_exp_text", .exempt(reason: Self.flashNext)),
        ("qwen3_vl_moe", .exempt(reason: "Qwen3-VL MoE: no JSON-answer profile; streams return the raw text")),
        ("mimo_v2", .exempt(reason: "MiMo: no JSON-answer profile; streams return the raw text")),
        (Inkling2ModelIdentity.modelType,
         .exempt(reason: "Inkling 2: no JSON-answer profile (its tool constraint steps aside for response_format); "
                     + "streams return the raw text")),
        ("diffusion_gemma",
         .exempt(reason: "Diffusion Gemma: its native block engine runs no token constraint; streams return the raw text")),
        (MuseGlimmerModelPolicy.modelType,
         .exempt(reason: "Muse Glimmer 30B: no JSON-answer grammar yet (uses prompt instruction); streams return the raw text")),
    ]

    private static let flashNext =
        "Flash-Next: no JSON-answer profile unless DARKBLOOM_QWEN4_JSON_ANSWERS is an on word; streams return the raw text"
}
