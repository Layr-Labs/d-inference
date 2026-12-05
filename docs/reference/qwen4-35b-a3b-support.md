# Qwen4-35B-A3B native support reference

> Last updated: 2026-12-04

Reference for serving Qwen4-35B-A3B (`qwen4_moe`) on one Mac through the native Qwen4 stack that also serves [Flash-Next](qwen4-next-support.md). These source defaults do not publish a model, approve a catalog entry or qualify a hardware tier.

## Identity and serving policy

| Concern | Contract | Source |
|---|---|---|
| Architecture | `qwen4_moe` (full checkpoint) and `qwen4_moe_text` load the SDK's native Qwen4 text model and VLM wrapper (QSA, GDN, hyper-connections, 256-expert MoE, the n-gram PLE table, embedded MTP) | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2SupportedModels.swift` (`isSupported`); `libs/mlx-swift-lm/Libraries/MLXLLM/LLMModelFactory.swift` (`LLMTypeRegistry`) |
| Qualified identifiers | Registry ID `qwen4-35b-a3b`, the served artifact `EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp` and, as an alias, the upstream `mlx-community/Qwen4-35B-A3B-oQ4e-mtp`. Matching is exact and case-sensitive | `provider-swift/Sources/ProviderCoreFoundation/Qwen4ModelIdentity.swift` (`build(for:)`, `Build.qwen4MoE35BA3B`) |
| Paging, prefix cache, batching | Qualified IDs select paged KV under `auto` and complete SSD prefix checkpoints, and serve through continuous batching like Flash-Next; `DARKBLOOM_CBV2_PAGED_KV` and `DARKBLOOM_PREFIX_CACHE` keep their meaning | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2KVBackendPolicy.swift` (`preferredBackend`); `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+Activation.swift` (`isEnabled`) |
| Embedded MTP | The checkpoint's `mtp_num_hidden_layers: 1` head under `mtp.` drafts automatically; acceptance is exact | `provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift` (`MTPMode.automaticEmbeddedModelTypes`); `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAcceptancePolicy.swift` (`resolve`) |
| Context | The native window, `1_048_576` tokens, with no cap; the listing quotes it before a load. `DARKBLOOM_QWEN4_LISTING_CONTEXT` can only lower it | `provider-swift/Sources/ProviderCore/Inference/Qwen4SupportPolicy.swift` (`contextLimit`); `Qwen4ModelIdentity.Build.nativeContextTokens` |
| Sampling defaults | Omitted knobs take `generation_config.json`: temperature `1.0`, top-p `0.95`, top-k `20` (the card's thinking-mode values; no presence penalty, so MTP rows keep drafting). Request values win | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2SamplingDefaults.swift` (`honorsArtifactDefaults`) |
| Tools | Qwen's XML call format (`ToolCallFormat.qwen35`); required and named choices keep the trained template and frame the call in the sampler (`Qwen4NativeToolConstraint`) for a qualified ID with type `qwen4_moe` | `provider-swift/Sources/ProviderCore/Inference/Prompting/ToolChoicePromptPolicy.swift` (`prepareToolChoice`); `provider-swift/Sources/ProviderCore/Inference/Tools/ToolConstraintFactory.swift` |

## Reasoning efforts

The template takes `xhigh`, `high` (its default), `low` and `off`, and raises for anything else, for `off` with thinking on and for any other effort with thinking off. `ReasoningEffort.qwen4MoELevel` maps every client effort by model type (`ReasoningEffortPolicy.qwen4MoETemplateTypes`); `fixtures/prompt-contract/v1/reasoning_effort_vectors.json` holds the cases.

| Client effort | Template context |
|---|---|
| none sent | nothing: the template's `high` |
| `none`, `off`, `0`, or `enable_thinking: false` | `enable_thinking: false`, `reasoning_effort: off` |
| `minimal`, `low` (or `none` with thinking switched on) | `low` |
| `medium`, `high` | `high` |
| `xhigh`, `max` | `xhigh` |

## Tokenizer and template

Qwen publishes the model's tokenizer and chat encoder as remote Python code (`tiktoken.model`, `tokenization_qwen4.py`, `encoding_qwen4.py`). The served artifact also carries Qwen's `tokenizer-compat` files at its root.

| Concern | Contract | Source |
|---|---|---|
| Required files | `tokenizer.json` and `chat_template.jinja`. Without them discovery skips the snapshot with a warning and a load refuses it (`Qwen4CompatTokenizer.Failure.missingCompatFiles`), so a bare oQ4e snapshot never reports a render check | `provider-swift/Sources/ProviderCore/Inference/Prompting/Qwen4CompatTokenizer.swift`; `provider-swift/Sources/ProviderCore/Models/ModelScanner+Discovery.swift` (`parseModelInfo`) |
| Tokenizer class | `tokenizer_config.json` names `Qwen4Tokenizer`; the loader reads it as the byte-level BPE model `tokenizer.json` holds, in memory only | `provider-swift/Sources/ProviderCore/Inference/Prompting/LocalTokenizerLoader.swift` (`load`) |
| Tool JSON | Every request renders tool declarations and arguments as the encoder writes them: Transformers' `tojson` (members in the order sent, `", "` and `": "`, no escaping) and the caller's JSON, arguments parsed from their JSON strings in order, asked or not | `provider-swift/Sources/ProviderCoreFoundation/HFTemplateFilters.swift` (`transformersOnlyModelTypes`); `provider-swift/Sources/ProviderCore/Inference/Prompting/TemplateJSONOrder.swift` (`callerArgumentModelTypes`) |
| Template | Qwen's compat template, as served: its loop variable `call`, which swift-jinja reserves, renamed. It renders the strings `encoding_qwen4.py` renders for system, user, assistant and tool turns, earlier reasoning, tool calls, reordered tool results, media placeholders, every effort and both thinking switches | `provider-swift/Tests/ProviderCoreTests/Fixtures/Qwen4MoE/README.md`; `scripts/generate-qwen4-moe-template-vectors.py`; `provider-swift/Tests/ProviderCoreTests/Inference/Prompting/Qwen4MoETemplateParityTests.swift` |

Known limits of the template route: prompts are rendered as one string and tokenized once, while the encoder tokenizes each segment on its own, so token IDs can differ from the encoder's (mostly in tool-heavy conversations), and special-token text inside message data becomes control tokens. The 243 reserved IDs 248077-248319 are absent from `tokenizer.json` and are not masked during sampling.

## Media

| Concern | Contract | Source |
|---|---|---|
| Gate | A qualified ID with `model_type` `qwen4_moe`, explicit `language_model_only: false`, text 2,048 x 40 layers and a `qwen4_moe_vision` tower of 27 blocks, 1,152 wide, 16 heads, out 2,048, 16 px patches, 2x2 merge, temporal pairs, tanh GELU and no DeepStack serves images and video; anything else stays text-only | `provider-swift/Sources/ProviderCoreFoundation/ModelMediaPolicy.swift` (`advertisesMedia`, `Qwen4NativeVisionGeometry`) |
| Images | Up to 16 per request (`DARKBLOOM_MAX_IMAGES_PER_REQUEST`), each sized within the checkpoint's bounds (65,536 to 16,777,216 px) by the SDK's `Qwen4ExpProcessor`; no per-request image budget | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift` (`imageCap`) |
| Video | The SDK's Qwen4 video sampler (2 fps from `video_preprocessor_config.json`); the Qwen 3.5-family frame and token caps (`DARKBLOOM_QWEN_VIDEO_MAX_FRAMES`, `_MAX_TOKENS`) do not apply, because `Qwen4ExpProcessor` does not read them | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest+VideoBudget.swift` (`modelVideoBudget`) |

## N-gram table residency and memory

The 128-part n-gram table (12,800,286,720 bytes) is resident by default; SSD rows are an option. The SDK reads `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD` at each load; `[backend] qwen4_ngram_residency_by_model` is projected into it before a scan ([configuration](configuration.md#native-qwen4-n-gram-residency)).

| Mode | Weights in memory | Scanner quote (`estimated_memory_gb`) | Heartbeat fields | Source |
|---|---|---|---|---|
| Memory (default) | 35,215,477,491 bytes | every weight with the ordinary 1.2 allowance (39.36 GiB) | no `ssd_offloaded_weight_bytes`, no `native_load_transient_bytes` | `provider-swift/Sources/ProviderCore/Models/Qwen4ExpMmapFootprint.swift` (`excludedBytes`) |
| SSD | 22,415,190,771 bytes | resident weights plus the native load transient (largest shard + 1 GiB = 6,207,584,304 bytes): 26.66 GiB | `ssd_offloaded_weight_bytes` 12,800,286,720; `native_load_transient_bytes` 6,207,584,304 | `provider-swift/Sources/ProviderCore/Models/Qwen4ExpLoadFootprint.swift` (`estimate`) |

KV cache and runtime buffers come on top of both. `provider-swift/Tests/ProviderCoreTests/Qwen4MoEFootprintTests.swift` checks both quotes on a sparse stand-in with the published shard layout.

## Benchmarks

`darkbloom benchmark` drives the model through the native Qwen4 path (`provider-swift/Sources/ProviderBenchmark/ModelBenchmarkNativeQwen4.swift`, `usesNativeGeneration`, keyed on the SDK's `Qwen4ExpPLEResidency.qwen4ExpModelTypes`), including `--scheduler-prefill`, `--sweep` and `--runtime-generation --runtime-mtp --kv-backend paged`.

## Related

- [Flash-Next support reference](qwen4-next-support.md)
- [Configuration](configuration.md#native-qwen4-n-gram-residency)
- [Hardware requirements](../provider/hardware-requirements.md)
