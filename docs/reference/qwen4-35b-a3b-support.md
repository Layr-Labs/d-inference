# Qwen4-35B-A3B native support reference

> Last updated: 2026-12-08

Reference for serving Qwen4-35B-A3B (`qwen4_moe`) on one Mac through the native Qwen4 stack that also serves [Flash-Next](qwen4-next-support.md). These source defaults do not publish a model, approve a catalog entry or qualify a hardware tier.

## Identity and serving policy

| Concern | Contract | Source |
|---|---|---|
| Architecture | `qwen4_moe` (full checkpoint) and `qwen4_moe_text` load the SDK's native Qwen4 text model and VLM wrapper (QSA, GDN, hyper-connections, 256-expert MoE, the n-gram PLE table, embedded MTP) | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2SupportedModels.swift` (`isSupported`); `libs/mlx-swift-lm/Libraries/MLXLLM/LLMModelFactory.swift` (`LLMTypeRegistry`) |
| Qualified identifiers | Registry ID `qwen4-35b-a3b`, the served artifact `EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp` and, as an alias, the upstream `mlx-community/Qwen4-35B-A3B-oQ4e-mtp`. Matching is exact and case-sensitive | `provider-swift/Sources/ProviderCoreFoundation/Qwen4ModelIdentity.swift` (`build(for:)`, `Build.qwen4MoE35BA3B`) |
| Paging, prefix cache, batching | Qualified IDs select paged KV under `auto` and complete SSD prefix checkpoints, and serve through continuous batching like Flash-Next; `DARKBLOOM_CBV2_PAGED_KV` and `DARKBLOOM_PREFIX_CACHE` keep their meaning | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2KVBackendPolicy.swift` (`preferredBackend`); `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+Activation.swift` (`isEnabled`) |
| Prompt chunks beside decode | While other requests decode, each prompt chunk is followed by one decode-only step (two before this change). On a bench Mac, beside three decoding requests, one held step brought about 7K- and 15K-token prompts their first token 4.2 % and 5.3 % sooner; modeled from measured rates, a reply streamed in 500 pieces ran 1.7 % slower beside the about 7K-token prompt and at least as fast beside the about 15K-token one. With two held steps, measured: beside a 441K-token prompt, 20.5 tokens/s with MTP (8.7 plain) instead of about 3, and the long prompt's first token comes 8.0 % later (5.7 % plain; about 7 % with four rows decoding). Beside a 129K-token prompt: 21.2 tokens/s with MTP (10.3 plain), 9.2 % later (6.7 %). Measured with the SDK keeping the prompt mirror across decode steps (`DARKBLOOM_QWEN4_PREFILL_MIRROR_KEEP`, its default). With one held step, beside a very long prompt: untested (tested prompts were about 7K-15K tokens). Chunk geometry and tokens are unchanged, and a request served alone prefills as before. `DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS=0` restores a chunk in every step; `1` to `64` sets the count, for Flash-Next too | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`qwen4DecodeStepsBetweenChunks`) |
| Standing wired residency | Off by default. `DARKBLOOM_QWEN4_WIRED_RESIDENCY=1` (or `on`, `true`, `yes`) keeps the slot's memory in MLX's residency sets from load to unload, as GLM-5.3-Flash and MiMo do, up to the safe ceiling (physical memory minus max(16 GiB, 10 %), within the recommended working set and the load cap); without it MLX wires nothing on this path. While held, the engine submits one tiny command buffer after each second without GPU work (`DARKBLOOM_QWEN4_WIRED_HEARTBEAT_MS`, `0` off), since the driver otherwise drops an idle process's residency after about 2 s. It is never an admission input: token budgets and the load quote are unchanged. Opt-in while measured against first-token time after idle | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Qwen4WiredResidency.swift` (`Qwen4WiredResidency`); `provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/GLM5NextWiredResidency.swift` (`prepare`) |
| Embedded MTP | The checkpoint's `mtp_num_hidden_layers: 1` head under `mtp.` drafts automatically; acceptance is exact | `provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift` (`MTPMode.automaticEmbeddedModelTypes`); `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAcceptancePolicy.swift` (`resolve`) |
| Context | The native window, `1_048_576` tokens, with no cap; the listing quotes it before a load. `DARKBLOOM_QWEN4_LISTING_CONTEXT` can only lower it | `provider-swift/Sources/ProviderCore/Inference/Qwen4SupportPolicy.swift` (`contextLimit`); `Qwen4ModelIdentity.Build.nativeContextTokens` |
| Sampling defaults | Omitted knobs take `generation_config.json`: temperature `1.0`, top-p `0.95`, top-k `20` (the card's thinking-mode values; no presence penalty, so MTP rows keep drafting). Request values win | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2SamplingDefaults.swift` (`honorsArtifactDefaults`) |
| Tools | Qwen's XML call format (`ToolCallFormat.qwen35`); required and named choices keep the trained template and frame the call in the sampler (`Qwen4NativeToolConstraint`) for a qualified ID with type `qwen4_moe`. By default every `auto` and forced call frame is held to its declaration (the argument grammar, `DARKBLOOM_TOOL_ARGUMENT_GRAMMAR`, on for `qwen4_moe` and `qwen4_moe_text` only): the function a declared tool, its parameters declared ones with the required ones present, each value one the parser reads as an argument of the widened declaration. Reasoning and text stay unmasked and draft (constraint spans); a call frame drafts too, and each verified position is sampled under the grammar (grammar-aware MTP, `SDKFeatureDefaults.qwen4GrammarMTPModelTypes`). It is on only while neither `DARKBLOOM_QWEN4_MTP_GRAMMAR` nor the shared `DARKBLOOM_CBV2_MTP_GRAMMAR` is `0`; either at `0` keeps call frames target-only, as before. While the argument grammar holds a call frame, returned logprobs (chosen and top) are the model's values before the grammar's mask, as vLLM reports them, so a token the grammar admits in place of the model's choice can show a very low logprob (a forced blank at about −15, for example). `DARKBLOOM_TOOL_ARGUMENT_GRAMMAR=0` restores calls as generated | `provider-swift/Sources/ProviderCore/Inference/Prompting/ToolChoicePromptPolicy.swift` (`prepareToolChoice`); `provider-swift/Sources/ProviderCore/Inference/Tools/ToolConstraintFactory.swift` |
| Structured outputs | JSON `response_format` answers (`json_object`, `json_schema`, tool-free) are sampled under the grammar on a single Mac (`JSONAnswerPolicy`, Qwen 3.5's contract): the thought runs free (and drafts) until `</think>`, then the answer is one JSON value from its first byte to `<|im_end|>`, which drafts too under grammar-aware MTP (`DARKBLOOM_QWEN4_MTP_GRAMMAR`), so a stream never carries a code fence and returns the same text as the plain response. A schema outside the constrained subset is widened and served best-effort, as on Qwen 3.5; `format` and `pattern` are checked after generation only. `DARKBLOOM_QWEN4_JSON_ANSWERS=0` restores prompt-only answers | `provider-swift/Sources/ProviderCore/Inference/Tools/JSONAnswerPolicy.swift`; `provider-swift/Sources/ProviderCore/Inference/JSONAnswerConstraint.swift` |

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

Known limits of the template route (`DARKBLOOM_QWEN4_NATIVE_ENCODER=0`): prompts are rendered as one string and tokenized once, while the encoder tokenizes each segment on its own, so token IDs can differ from the encoder's (mostly in tool-heavy conversations), and special-token text inside message data becomes control tokens.

| Concern | Contract | Source |
|---|---|---|
| Native encoder | By default every `qwen4_moe` prompt the tokenizer bridge builds comes from the SDK's `Qwen4ChatEncoder`, a port of `encoding_qwen4.py` (`DARKBLOOM_QWEN4_NATIVE_ENCODER=0` restores the template route below) (text, media through the SDK processor, counts): segments are tokenized on their own, message data never becomes control tokens, tools and earlier calls keep the request's member order, and the effort controls come from the template context. Instead of the template route's prompt token cache, the encoder reuses the token IDs of long segments it tokenized before in the same prompt-cache scope (`Qwen4SegmentTokenCache`, `DARKBLOOM_QWEN4_ENCODER_TOKEN_CACHE=0` turns it off), so a re-sent conversation is not tokenized again. Token IDs are as exact as the resolved BPE: swift-transformers 1.3.3 gives the reference IDs for 568 of the 672 golden cases (its own `ignore_merges` and grapheme-split differences, which the template route shares), 1.4.0's Tokenizers for all | `provider-swift/Sources/ProviderCore/Inference/Prompting/Qwen4NativeChatEncoding.swift`; `provider-swift/Sources/ProviderCore/Inference/Prompting/LocalTokenizerLoader.swift` (`renderedTokens`) |
| Prompt contract | Its own renderer component, `qwen4-native-encoder-v1` (`qwen4-moe-template-transformers-json-v1` with the encoder off), so the coordinator prompt sidecar, which renders neither, never plans it or counts its prompts exactly; listing it for cache planning first needs the platform to mirror `encoding_qwen4.py` with segment tokenization and a cross-repo parity test ([prompt contract](../architecture/prefix-cache.md)) | `provider-swift/Sources/ProviderCoreFoundation/PromptContractIdentity.swift` (`renderer(modelType:environment:)`) |
| Reserved IDs | The 243 reserved IDs 248077-248319, absent from `tokenizer.json`, are set to `-inf` in the `qwen4_moe` target and MTP draft heads, so no sampler can choose one; every other logit is unchanged. `DARKBLOOM_QWEN4_RESERVED_TOKEN_MASK=0` turns the mask off | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen4ExpReservedTokenMask.swift` |

## Media

| Concern | Contract | Source |
|---|---|---|
| Gate | A qualified ID with `model_type` `qwen4_moe`, explicit `language_model_only: false`, text 2,048 x 40 layers and a `qwen4_moe_vision` tower of 27 blocks, 1,152 wide, 16 heads, out 2,048, 16 px patches, 2x2 merge, temporal pairs, tanh GELU and no DeepStack serves images and video; anything else stays text-only | `provider-swift/Sources/ProviderCoreFoundation/ModelMediaPolicy.swift` (`advertisesMedia`, `Qwen4NativeVisionGeometry`) |
| Images | Up to 16 per request (`DARKBLOOM_MAX_IMAGES_PER_REQUEST`), each sized within the checkpoint's bounds (65,536 to 16,777,216 px, so up to 16,384 visual tokens) by the SDK's `Qwen4ExpProcessor`; no per-request image budget, as for Flash-Next | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift` (`imageCap`) |
| Image memory | The media gate reserves each inline image's own visual tokens (its header size through the processor's resize, `Qwen4ExpProcessor.imageVisualTokens`) plus two delimiters, not a flat 1,024; an image whose size can't be read keeps the flat charge. `DARKBLOOM_QWEN4_IMAGE_GEOMETRY_RESERVATION=0` keeps it for every request | `provider-swift/Sources/ProviderCore/Inference/Vision/Qwen4ImageReservation.swift` |
| Video | The Qwen 3.5-family caps: 32 frames a clip and 4,096 visual tokens shared by a request's clips (`DARKBLOOM_QWEN_VIDEO_MAX_FRAMES`, `_MAX_TOKENS` tune them), which `Qwen4ExpProcessor` reads from `processing.video`. `DARKBLOOM_QWEN4_VIDEO_BUDGET=0` keeps the checkpoint's own sampling (2 fps, up to 768 frames and 12,288 visual tokens a clip) | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest+VideoBudget.swift` (`baseVideoBudget`); `libs/mlx-swift-lm/Libraries/MLXVLM/Models/Qwen4ExpProcessor.swift` (`videoCaps`) |
| Media sources | The Mac decodes inline `data:` media only: images (PNG, JPEG, GIF and WebP are the tested formats) and base64 MP4 or QuickTime video, each part at most 25 MiB decoded (`DARKBLOOM_MAX_MEDIA_MIB`). It never fetches a URL: an `http(s)://` or `file://` image or video part is a 400 that asks for a `data:` URI. Once the catalog lists the model with image or video input, the coordinator's media fetch downloads a network Chat Completions request's `http(s)` `image_url` and `video_url` parts, inlines them as `data:` URIs and only then seals the request, so those parts reach the Mac inline. The coordinator's own size limits apply first (about 8 MiB a fetched file and 16 MiB for the request body with its media inlined). A request its sender sealed, and the Mac's local API, take `data:` media only | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift` (`parts`, `decodeVideo`, `MediaError.invalidURL`) |

## N-gram table residency and memory

The 128-part n-gram table (12,800,286,720 bytes) is resident by default; SSD rows are an option. The SDK reads `DARKBLOOM_QWEN4_PLE_RESIDENCY` (`memory` or `ssd`), then `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD`, at each load; `[backend] qwen4_ngram_residency_by_model` is projected into the latter before a scan, and either operator switch wins over it ([configuration](configuration.md#native-qwen4-n-gram-residency)). A loaded model logs the residency it reports beside the one its memory was quoted for. Both residencies give identical outputs.

| Mode | Weights in memory | Scanner quote (`estimated_memory_gb`) | Heartbeat fields | Source |
|---|---|---|---|---|
| Memory (default) | 35,215,477,491 bytes | every weight with the ordinary 1.2 allowance (39.36 GiB) | no `ssd_offloaded_weight_bytes`, no `native_load_transient_bytes` | `provider-swift/Sources/ProviderCore/Models/Qwen4ExpMmapFootprint.swift` (`excludedBytes`) |
| SSD | 22,415,190,771 bytes | resident weights plus the native load transient (largest shard + 1 GiB = 6,207,584,304 bytes): 26.66 GiB | `ssd_offloaded_weight_bytes` 12,800,286,720; `native_load_transient_bytes` 6,207,584,304 | `provider-swift/Sources/ProviderCore/Models/Qwen4ExpLoadFootprint.swift` (`estimate`) |

KV cache and runtime buffers come on top of both. Under the default resident PLE mode (`DARKBLOOM_QWEN4_PLE_RESIDENCY` unset / `memory`), the 39.36 GiB quote sits under the 96 GB unified-memory minimum (coordinated with catalog `min_ram_gb = 96`, `max_output_length = 65536`, and target minimum provider release `0.10.23` in `darkbloom-platform`). `provider-swift/Tests/ProviderCoreTests/Qwen4MoEFootprintTests.swift` checks both quotes on a sparse stand-in with the published shard layout.

What admission charges a request is more than K/V. Besides its 20,480 bytes per token of K/V and the fixed GDN generations, the engine's admission charges two envelopes through one allocation projection (`CBv2TargetAuxiliaryAdmission`):
- the QSA indexer's target auxiliary buffers (`Qwen4ExpAuxiliaryAllocation`): float32 raw keys, positions and pooled keys, priced at their real growth bound, 4 copies of the length plus 16,384 tokens (`DARKBLOOM_QWEN4_QSA_DECLARE_TIGHT`, on by default).
- with MTP on, the inline drafter's request state, its hidden backlog declared at 20,480 bytes a token (`DARKBLOOM_QWEN4_MTP_BACKLOG_TIGHT`, on by default).

With MTP on that comes to 61,620 bytes per token in all (`kv_bytes_per_token`). On a 96 GB Mac the reported budget is 718,882 tokens, and one request of up to 768,034 tokens was admitted and served alone. By the same figure, a Mac with 128 GB or more covers the full 1,048,576-token window.

The heartbeat's token budget (`active_token_budget_max`, `kv_bytes_per_token`) prices both envelopes (`TruthfulAuxBudget`, `DARKBLOOM_TRUTHFUL_AUX_BUDGET`, on by default), so the coordinator's budget gate sees what admission admits:
- for an idle slot the reported budget never exceeds the admit/refuse boundary of one request;
- with one free row it falls short of that boundary by less than one allocation block. Each other free row holds back its fixed state, as before: about 10K tokens with eight rows (`TruthfulCapacityTests`).

A request that still exceeds what the slot holds with nothing else running is refused as `request_exceeds_node` (`ExceedsNodeReason`, `DARKBLOOM_EXCEEDS_NODE_REASON`): a bigger Mac may serve it. A busy refusal stays `request_exceeds_node_budget`.

A Mac advertises Qwen4 to the coordinator only when it can load it (`Qwen4TruthfulListing`, `DARKBLOOM_QWEN4_TRUTHFUL_LISTING`, on by default). At each registration the model must be loaded already, or its quote must fit the free-for-load the heartbeat reports. The load gate needs the quote (39.36 GiB with the n-gram table resident, every weight × 1.2) plus the activation reserve and 1 GiB of minimum KV under the cap, net of what the system already uses. A Mac that falls short of that, for instance with apps open, would still have been listed by the scanner's own filter (quote against available memory). Such a Mac now does not list Qwen4 rather than refusing every Qwen4 request routed to it. Each decision is logged on stderr with its figures.

## Network serving and local use

From 0.10.23 the provider offers Qwen4-35B-A3B to the Darkbloom network only from M5 Max and M5 Ultra Macs with 96 GB or more, and limits how many network requests for it a Mac serves at once (`provider-swift/Sources/ProviderCore/Coordinator/Qwen4NetworkPolicy.swift`). The limit is per chip tier and per Mac across every Qwen4-type build it serves. No Qwen4 row of the heartbeat advertises more than the limit, and a network request past the Mac's limit is refused at the Mac's coordinator edge before any work. Local use is never limited: requests from this Mac, and from your own devices reaching your key-protected local API (`--bind`), are local and never counted.

| Mac | Network serving | Local use |
| --- | --- | --- |
| M5 Ultra, 96 GB or more | Offered, up to the M5 Ultra limit at once | Not limited |
| M5 Max, 96 GB or more | Offered, up to the M5 Max limit at once (lower than the M5 Ultra's) | Not limited |
| Any other Mac, or less than 96 GB | Not offered, even when the model is loaded | Not limited (memory permitting) |

The policy keys on the model type (`qwen4_moe`, `qwen4_moe_text`), never on a model id. `DARKBLOOM_QWEN4_CHIP_TIERS` can only narrow the tiers and `DARKBLOOM_QWEN4_TIER_CONCURRENCY` can only lower the limit ([configuration reference](configuration.md)). The coordinator enforces the same tiers and limits once its own change is deployed; until then the provider's checks bind unmodified providers only.

## Benchmarks

`darkbloom benchmark` drives the model through the native Qwen4 path (`provider-swift/Sources/ProviderBenchmark/ModelBenchmarkNativeQwen4.swift`, `usesNativeGeneration`, keyed on the SDK's `Qwen4ExpPLEResidency.qwen4ExpModelTypes`), including `--scheduler-prefill`, `--sweep` and `--runtime-generation --runtime-mtp --kv-backend paged`.

## Related

- [Flash-Next support reference](qwen4-next-support.md)
- [Configuration](configuration.md#native-qwen4-n-gram-residency)
- [Hardware requirements](../provider/hardware-requirements.md)
