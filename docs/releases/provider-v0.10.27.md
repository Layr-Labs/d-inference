<!--
> Last updated: 2026-12-17

The GitHub release notes of provider v0.10.27 (scripts/provider_release_notes.py publishes this file).
-->

Qwen4-35B-A3B can once again draft tokens for up to four replies at once on M5 Max and M5 Ultra.
Long prompts use larger chunks, and repeat requests can reuse more of the work already done.
The first request after an upgrade may need to rebuild its cache.

## What changed

- **Concurrent replies.** Multi-token prediction (MTP) guesses several tokens and checks them
  against the main model. Qwen4 now prepares the kernels when loading, batches draft and verification
  work across replies, and reuses the first verification step. When all drafts are copied, it skips
  scoring them again. Otherwise it can score a shared prefix of the vocabulary (prefix-tiered logits)
  and split work into evenly sized tiles that divide batches of up to 16 rows exactly.
  Fixes cover rejected drafts, history
  after a cache restore, sparse index bounds and positions for a single text or media request.
  When estimating the wait for a first token, the scheduler now counts only other replies that could
  still be generating. This avoids unnecessary refusals while keeping the deadline check.
- **Answers cut at the token limit.** If a streamed Chat answer runs out of tokens partway through
  JSON, you keep the text already sent, `finish_reason: "length"` and any requested usage. The cutoff
  no longer turns into a format error. Completed answers still have to match the requested format.
- **Long prompts.** A3B processes 4,096 tokens per chunk by default. It reuses page maps, reads
  cached data without extra copies where possible, and keeps reusable buffers when a draft is rejected.
  Plain text needs less position processing. These changes do not raise the number of request slots.
- **Repeat conversations.** Qwen4 and Inkling can reuse prompts with null tool arguments. The provider
  reuses tokenized pieces, avoids a separate render thread for native Qwen4 segments, and hashes each
  prefix once per submission. Qwen4 keeps answer-first defaults for short answers and log probabilities
  even with a plan. Local streaming and ordinary responses report reused prompt tokens.
- **Memory and disk.** On M5, eligible A3B requests with active dual-tier lookup compare RAM and SSD
  candidates before choosing which to restore. Disk reads may already be underway. Ordinary paged A3B
  has no hybrid RAM tier.
  Qwen4 and Gemma can save just the changed parts of more checkpoints. Restores reuse open files,
  writes scan the cache less often, and completed writes skip unnecessary reads. The disk allowance
  defaults to half the sum of free space and tracked cache bytes. Restores protect live entries from
  eviction. Memory checks include the configured reserve and entries still being released. A different
  kernel setting or incompatible checkpoint layout triggers a fresh computation.
- **Tools and streaming.** Gemma briefly holds reasoning to check a possible tool call. Unchanged tool
  schemas pass through only when numbers can be preserved safely. Scoped Gemma and GPT-OSS templates
  use a bounded worker pool; Gemma reuses constraints in two 64-entry caches within the same scope.
  Replies reuse the request's encryption key, skip unrequested log-probability parsing, and flush first
  content promptly. The SDK reuses one JSON encoder per thread for server-sent events instead of
  creating one per streamed token. Cancellation and power management do less work. Invalid structured output can
  produce HTTP 422 on a completed answer. Eligible images with 72- or 96-wide attention heads use a lower memory estimate.
- **Nemotron Super.** Larger Metal command buffers now also cover single-token rounds where only
  the target model runs (draft depth zero). Prompt processing and multi-token verification keep their limits.
- **Cache visibility.** Isolated RAM for eligible memory-only requests stays automatic, separate from
  shared RAM. Readiness is tracked by tier. SSD observations refresh every 15 seconds; capacity events
  are spaced at least 500 ms apart by default (`DARKBLOOM_CAPACITY_HEARTBEAT_MS=150` to `2000`).

## Security, updates and diagnostics

- **Saved credentials and app identity.** Token files are private from the moment they are created.
  The provider checks that the installed app has the expected signer and hardened runtime.
- **App Attest.** The provider rejects malformed enrollment data and unsafe connections to its
  optional identity-checking worker. That worker remains off by default.
- **Signed requests.** The provider rejects nonstandard encodings of signed requests, even when
  they decode to the same bytes. Correctly encoded requests need no changes.
- **Update recovery.** An interrupted rollback now records the restored installation consistently.
  A stale update record cannot roll back a different app installed by hand. Update notices distinguish
  prereleases from stable releases and ignore build-only changes.
- **Cache quality checks.** `darkbloom benchmark` can compare two saved reports with
  `--kv-quality-gate-reference` and `--kv-quality-gate-candidate` to spot quality changes from
  lower-precision caches. This offline check does not change how live requests run.

## Which Macs get the faster paths?

These are provider defaults for supported models and shapes. Hardware checks still apply. Network
serving of Qwen4-35B-A3B remains limited to eligible M5 Max and Ultra Macs.

| Mac | Qwen4-35B-A3B | Gemma 4 |
| --- | --- | --- |
| M5 Ultra | Sparse row and selection batching, selector and gather V2, bounded mirror growth and pooled index capacity V2. Multi-column sparse verification stays **off**. | Full fused decode: fused norms and early layer submission. |
| M5 Max | Sparse row and selection batching, selector and gather V2, bounded mirror growth and multi-column sparse verification **on**. Index capacity V2 stays Ultra-only. | Fused norms **on**. Add `DARKBLOOM_GEMMA_LAYER_SUBMIT=1` to opt into the full combination. |
| M5 Pro and other M5 | Eligible M5 paths below, without the Max or Ultra additions. | On Pro, opt in with `DARKBLOOM_GEMMA4_FUSED_NORMS=1` and `DARKBLOOM_GEMMA_LAYER_SUBMIT=1`. |
| Earlier chips | Common request, cache and scheduling improvements; no M5-specific kernels. | Reference path for these two features. |

Selector V2 includes the wide scorer for a **single** row on both Ultra and Max.
On eligible M5 Macs, A3B uses accelerated prompt attention and indexing, pipelined recurrent layers,
balanced scoring, restored draft history and leaf-first eviction. It checks checkpoint boundaries,
starts the draft model with 512 recent pairs instead of 4,096, and trims old history as it runs.
Eligible pools avoid copying empty pages and estimate checkpoint metadata size before encoding it.
Nemotron 3.5 can check multiple draft positions together using paged attention. Unquantized A3B pools with at least
32,768 tokens of context and a 512 MiB grant use 512 MiB segments instead of 64 MiB. They can retain
up to a quarter of the initial grant, capped at 2 GiB per pool. Gemma keeps its 100-operation command
buffers, compiled feed-forward path and MTP command buffers.

## Operator controls

Restart after changing settings. In the lists below, **prefix each short name with `DARKBLOOM_`**.
Use only controls supported by the model and chip. Removing an override restores its default.

- Restore solo drafting with `QWEN4_MTP_COHORT_MAX_ROWS=2` (process-wide); use
  `QWEN4_PREPARE_MTP_KERNELS=0` for lazy compilation, `QWEN4_A3B_PREFILL_STRIPE=2048` for smaller
  chunks or `QWEN4_PAGED_SEGMENT_MIB=64` for smaller segments.
- To disable individual Qwen4 paths, set the corresponding name to `0`: `QWEN4_SPARSE_ROWS_BATCH`,
  `QWEN4_SPARSE_ROWS_SELECT_BATCH`, `QWEN4_QSA_SELECTOR_V2`, `QWEN4_QSA_GATHER_V2`,
  `QWEN4_MIRROR_BOUNDED`, `QWEN4_SPARSE_VERIFY_BATCH`, `QWEN4_INDEX_CAPACITY_V2`, `QWEN4_QSA_NAX`,
  `QWEN4_QSA_INDEXER_NAX`, `QWEN4_GDN_PIPELINED`, `QWEN4_QSA_SCORE_BALANCE`, `QWEN4_MTP_RESTORE_HOST`,
  `QWEN4_DECODE_TEXT_POSITIONS`, `QWEN4_PREFILL_GATHER_VIEWS`, `QWEN4_RETAIN_SEGMENT_MIB`,
  `QWEN4_CHECKPOINT_GRID`, `QWEN4_CHECKPOINT_DUAL_TIER`, `QWEN4_MTP_SHORT_PRIME`, `QWEN4_MTP_TAIL_V2`,
  `QWEN4_MTP_TRIM_BACKLOG`, `CBV2_AUX_VM_PAGES`, `CBV2_MANIFEST_BOUNDS` or `CBV2_LEAF_FIRST`.
  `PREFIX_CHECKPOINT_STRIDE=all` restores all checkpoint boundaries. `NEMOTRON35_MTP_BATCHED_ATTENTION=0`
  or the shared `PAGED_MTP_MULTI_QUERY=0` restores per-column attention.
- Set `GEMMA4_FUSED_NORMS`, `GEMMA_LAYER_SUBMIT`, `GEMMA_TOOL_REASONING_HOLD`, `GEMMA_CONSTRAINT_CACHE`,
  `TOOL_SCHEMA_PASSTHROUGH`, `TTFT_TEMPLATE_LOOPS` or `ZDR_PREFIX_CACHE_RAM` to `0` to turn each off.
  Exact `TOOL_SCHEMA_PASSTHROUGH=1` selects alternate change tracking with the same numeric check.

## Off by default

- **Prompt slicing:** `DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS=2` lets other replies run between pairs
  of layers. Unset or `0` keeps whole chunks. Fixed-grid finishing is `CBV2_FINISHING_PROMPT_LANE_ON_GRID=1`.
- **Wide batched selection:** M5 Ultra only, with selector V2 and batched selection enabled.
  Set `DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE=1` in the foreground. The installed service forwards
  only disable values for this switch, so it cannot enable this path.
- **Tools and Gemma:** `GEMMA_AUTO_TOOL_GRAMMAR=1`, `TTFT_UNSCOPED_TEMPLATE_LOOPS=1` and
  `GEMMA4_IDLE_WAKE=1` are opt-ins. Parallel argmax and rectangular attention are **OFF at this pin**;
  opt in via `DARKBLOOM_GEMMA4_PARALLEL_ARGMAX=1` and `DARKBLOOM_GEMMA4_RECT_ATTENTION=1`
  (rectangular attention requires eligible M5 Ultra hardware).
  Leave `GEMMA4_MTP_RECT_VERIFY` unset for individual controls; `1` requests all three Gemma engine
  options including idle wake, `0` disables them. `GEMMA4_CB_OPS=400` selects larger command buffers.
- **Caching:** shared RAM L1 `DARKBLOOM_PREFIX_CACHE_MEMORY=1`, idle prefix retention
  `CBV2_RETAIN_CACHED_PREFIX=1`, near-end cuts `QWEN4_NEAR_END_CHECKPOINT=1`,
  generated-token checkpoints `PREFIX_CHECKPOINT_GENERATED=1`, reuse of duplicate file checks
  `PREFIX_CACHE_SSD_DUPLICATE_IDENTITY_CACHE=1`, and a 16 GiB staging limit on Macs with at least
  128 GiB `PREFIX_CACHE_SSD_ELEVATED_STAGE=1`. Pair cache reporting `PAIR_CACHE_ADVERTISEMENT=1`
  requires coordinator support. Generated tokens do not earn prompt-cache credit. When generated-token
  checkpoints are enabled, back-to-back decode steps now respect the same prompt chunk limit as the
  first step, so they can capture the intended checkpoint boundary. This option stays off by default.
- **Scheduling:** `COALESCE_ADMIT_CAPACITY=1` and `COALESCE_TERMINAL_CAPACITY=1` reduce waits for
  capacity updates on one Mac. `GPTOSS_DECODE_STEPS_BETWEEN_CHUNKS=1` through `64` spaces prompt chunks.
- **Qwen 3.6:** set individual names to `1` for `QWEN36_MTP_STOP_STRINGS`, `QWEN36_MTP_CONSTRAINT_SPANS`,
  `QWEN36_MTP_GRAMMAR`, `QWEN36_DEMANDED_SHORT_CHECKPOINT` or `QWEN36_DEMANDED_LATEST_CHECKPOINT`.
  Grammar requires constraint spans: set `DARKBLOOM_QWEN36_MTP_CONSTRAINT_SPANS=1` as well as
  `DARKBLOOM_QWEN36_MTP_GRAMMAR=1`. The grammar switch alone does not enable spans.
- **Optional SDK kernels:** set the relevant name to `1` for `QWEN35_A3B_ROW_OWNED_ROUTER`,
  `QWEN4_MOE_NAX_GATEUP_BM128`, `QWEN3VL_FUSED_SDPA_72`, `GLM5NEXT_ABSORBED_VALUE_BF16`,
  `DEEPSEEK_V4_SPARSE_GATHER_1D`, `DEEPSEEK_INDEXER_NAX`, `RESIDUAL_RMS_NORM_M4`,
  `GEMMA4_MTP_BATCHED_ATTENTION`, `QWEN_MTP_BATCHED_ATTENTION`, `CBV2_PAGED_ROWS_SDPA_PARTITION`,
  `QWEN4_QSA_DECODE_QK_DC32` or `QWEN4_QSA_INDEXER_NAX_SKIP_MASKED`. The last three require exact `1`
  and their parent features. Installed services accept rollback values only for some SDK controls.
