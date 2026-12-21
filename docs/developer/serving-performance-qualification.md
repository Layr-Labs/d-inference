# Qualify a serving performance profile

> Last updated: 2026-12-20

This procedure prepares an exact model/runtime/hardware profile for code review.
It never installs a profile or changes a running provider. The deadline catalog
is empty; enabling a profile requires independent qualification with continuous
power observations. Historical reports and raw runs are kept in a local archive.
The separate concurrency/chunk catalogs remain empty. On M5 Pro, Max and Ultra,
models on the native `auto` paged allowlist start at the unqualified legacy
ceiling of 8 without a profile; any width above 8, including the M5 Ultra B16
target, still requires a reviewed profile. Six qualified prompt-count fallback records
cover bounded Qwen3.8 text/tool shapes and grant no hardware scheduling authority.
The ordinary admission path uses its resolved rates without the former fixed
50% reduction; this change needs no timing-catalog entry. Neither do its
estimator corrections ([deadlines](../architecture/inference.md#deadlines),
`DARKBLOOM_TTFT_ADMISSION_FIXES`): a request carrying a reviewed calibration
keeps the per-row decode charge, at the configured MTP width, in both its
calibrated conversion and its fallback, so `calibratedPathProven` still
separates exactly two conversions. The idle age of the heartbeat's decode rate
(`DARKBLOOM_DECODE_RATE_IDLE_MAX_AGE_SECONDS`, see
[deadlines](../architecture/inference.md#deadlines)) needs none either: it
changes only the `observed_decode_tps` an idle slot advertises to routing, not
admission, measurements or any profile.
The deadline decision's `prefill_rate_source` (since 0.10.25) needs none either:
it records which rule priced the prefill rate and changes no rate, admission or
measurement.
The contended fallback's floor (`DARKBLOOM_TTFT_RATE_FLOOR`, since 0.10.25)
needs none either: it applies only before a slot has an isolated rate of its own
and never with a reviewed calibration, and it changes no measurement. Its
shipped per-chip references come from a named fleet read of isolated rates
(per-Mac median, then the 10th percentile across at least 5 Macs per chip).
The Mac's own reference file is never read through or written over a symbolic
link or another non-file, checked afresh at each read and write; that changes
no measurement either.
The rate's age on the heartbeat (`observed_decode_tps_age_ms`) needs none
either: it is informational and changes no rate, admission or profile. Nor does
the decode rate a slot uses before its first completed request (the slowest
delivered cadence of requests decoding on it, charged per row; see
[deadlines](../architecture/inference.md#deadlines)): a request carrying a
reviewed calibration never takes it. Nor does the coordinator's
`decode_rate_age_decay` advertisement (`trust_status.coordinator_features`;
shared wire cases in
`provider-swift/Tests/ProviderCoreTests/Fixtures/Protocol/coordinator_features_wire.json`,
checked by `CoordinatorDecodeRateDecayTests` and
`provider-swift/Tests/test_protocol_fixture_resources.py`): it decides only
whether an idle slot keeps advertising its rate to routing.
Profile qualification is separate work required to introduce a measured
prediction-error envelope.

## Verify local evidence

For a startup-warmup comparison, match the initial shader cache, model and
serving width. Record listener-ready time, completed warmup cells and the first
long request's TTFT. The excluded shape cells use repeated IDs from a short
encoding; any measured calibration rate still uses complete templated prompts.

Keep [automatic startup calibration](../architecture/inference.md#model-startup-calibration)
separate from profile qualification. `ModelCalibrationPolicy.startup` collects
bounded, uncached solo measurements on the loaded engine without requiring customer work;
`EngineMeasurementPurpose.startupWarmup` excludes the one-token health check
from throughput learning. These observations refresh ordinary rate estimates,
but do not qualify a timing envelope, increase concurrency or lower memory
reserves. Continue to require the independent full-context evidence below before
publishing a reviewed profile, including for engines with fresh startup rates.

Normal CI checks the committed prompt-count coefficients, runtime guards,
synthetic qualification regressions, and the provider deadline catalog.
It does not replay the separately archived 9,000-body prompt-count corpus or
the withdrawn historical hardware cohort. To run those additional checks,
point the test-only environment variable at the archive directory containing
the original receipt, projection and review files:

```bash
export DARKBLOOM_QUALIFICATION_EVIDENCE_ROOT=/absolute/path/to/evidence
python3 -m unittest discover -s scripts/serving_performance -t scripts -p 'test_*.py'
```

Without that variable, only the three archive replay tests skip. A missing
top-level receipt or mismatched prompt-corpus digest fails instead of skipping.
Corpus replay still checks the original receipt/projection digest, fitted coefficients,
independent populations and actual coverage. The historical timing check
confirms that endpoint-only power evidence remains ineligible. Neither test
collects new GPU measurements or changes runtime behavior.

## Prerequisites

- Before promoting a deadline profile, qualify the actual execution environment
  and its resolver identity together. The strict runtime guard rejects
  unqualified performance overrides, including CLI-projected MLX controls.
  The supervised fixture passes an explicit cache-isolation context through the
  production factory, validating its owned root and exact ephemeral-key setting
  before cache construction. Only that validated pair is exempted for fixture
  resolution; ordinary production callers receive no exemption from environment
  settings alone. All other runtime overrides remain ineligible, except the
  reviewed native Qwen4 kernel and fusion kill switches at their restoring
  value or default (`Qwen4KillSwitches.keepsServingProfile`, listed in the
  [configuration reference](../reference/configuration.md#native-qwen4-kill-switches-in-the-service)):
  they restore launches that produce the same tokens at the same widths. The
  switches that change how many rows batch or speculate stay ineligible.
  Leave `DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE` unset when qualifying A3B.
  `ServingPerformanceProfiles.runtimeOverridesAreAbsent` rejects a reviewed
  stripe value even if it matches the default, but only for a loaded
  `qwen4_moe` or `qwen4_moe_text` target. The global foreground stripe and
  `DARKBLOOM_QWEN4_PAGED_SEGMENT_MIB` change scheduler or allocation geometry
  and invalidate reviewed profiles process-wide. Gemma 4 switches follow the
  same rule as `Qwen4KillSwitches` through `Gemma4KillSwitches`: kernel,
  fusion, scheduling and default-off switches at their restoring or default
  value keep a profile, while on values, geometry/capacity overrides and
  unknown `DARKBLOOM_GEMMA4_*` / `DARKBLOOM_GEMMA_*` keys drop it. Release
  defaults injected by `SDKFeatureDefaults` are ignored rather than treated as
  operator overrides, as are provider-config projections such as
  `DARKBLOOM_GEMMA4_PREFILL_CHUNK_EVAL`. `DARKBLOOM_CERTIFIED_TOKENS=0`
  changes the decode path and drops a profile; `DARKBLOOM_CBV2_*` and
  `DARKBLOOM_QWEN4_*` keep their existing classification.
- Include SSD prefix staging in any future cooled-profile qualification. A
  request's own staging advances the whole-Mac activity epoch and invalidates
  its earlier quiescence proof; current admission then uses ordinary rates.
  Retain this invalidation until reviewed evidence and ownership rules cover
  the staging interval.
- A dedicated test Mac, verified model artifact, source-matched provider build
  and Metal libraries; follow [build](build.md) and [test](test.md).
- Record the provider version, `cbv2-first-content-v2` runtime revision, resolved
  KV backend, chip name, GPU cores, RAM and the engine's entire configured context
  limit. An MTP profile also binds the verified assistant and every effective
  draft/verification setting. Plain-target evidence never certifies MTP. A
  mixed-prefill candidate may use only its exact global cap override described
  below; unrelated runtime overrides do not qualify.
- Automatic power mode and nominal thermal posture. Current deadline-only
  qualification additionally requires Automatic AC power throughout preparation,
  every cooldown and every measured trial; the runtime cannot reuse these bounds
  on Battery Automatic. Archive the 500-ms observation stream with exact
  endpoints, no drops or gaps above one second, and fresh cached power-policy
  reads (under three seconds). Endpoint-only receipts cannot qualify. High-power-only results do
  not certify ordinary service. Keep production traffic off the test machine.

## Steps

1. Measure supported actual prompts 1,024/4,096/16,384/32,768 and outputs
   128/1,024/4,096 at widths 1/2/4/6/8 for Max and 1/2/4/8/12/16 for Ultra.
   Include fixed/staggered arrivals, cold/reused prefixes and isolated/competing
   serving sets. Also measure the configured boundary for each supported output
   length (`context_tokens_max - output_tokens` prompt tokens). Shapes that exceed the
   configured total context are excluded; the resolver never silently reduces
   a model's advertised context to match a profile.
2. Use production-engine benchmark modes for numeric measurements. For example:

   ```bash
   darkbloom benchmark --model MODEL --arrival-invariance --arrival-width 8 \
     --arrival-prompt-tokens 4096 --arrival-decode-tokens 1024 \
     --arrival-iterations 20 --kv-backend contiguous
   ```

   Arrival invariance measures host delivery and greedy output agreement. It has
   no prefix cache and does not alone certify reused-prefix, isolation,
   cancellation, accounting or competing-model cases. Collect those receipts
   with the real cache/HTTP/lifecycle suites described in [test](test.md).
   Benchmark factories explicitly preserve candidate widths before a profile
   exists, while retaining native architecture and memory gates. Arrival/sweep
   reports record `effectiveMaxConcurrentRequests` and refuse a requested width
   that the architecture cannot construct. Ordinary serving still uses reviewed
   profile limits. Engine timing records actual batch rows; a constructed
   scheduler cap alone is insufficient evidence of an actual forward width.

   For an inline Qwen target with active production MTP, commit the candidate,
   acquire an exclusive test-machine lease, create a clean release build record,
   then run the supervised collector:

   ```bash
   python3 scripts/build-serving-qualification.py --output /tmp/qualification-build
   python3 scripts/run-serving-qualification.py \
     --build-receipt /tmp/qualification-build/build-receipt.json \
     --model-path /path/to/verified/snapshot --model-id EXACT_CATALOG_ID \
     --artifact-sha256 VERIFIED_WEIGHT_HASH --exclusive-gpu-lease LEASE_REFERENCE \
     --prompt-lengths 4096,16384,32768 --width 1 --iterations 20 \
     --output-tokens 128 --partition baseline
   ```

   The builder first runs `swift package clean`, then builds the isolated release
   tests, stages the matching metallib and runs the executable-identity test.
   Its record binds the unchanged committed source, SDK, toolchain, command log
   and resulting binary/metallib hashes. The source digest covers the paths that
   `scripts/serving_performance/source_provenance.py` lists, including the
   vendored TOMLKit in `libs/TOMLKit`, which no `Package.resolved` pin
   identifies. Reuse that record across cohorts only
   while those exact bytes and identities remain unchanged. A stale test bundle
   cannot acquire the identity of a newer checkout through the runner.

   The collector uses those verified prebuilt tests, never downloads weights, and writes a
   private temporary run directory containing receipts, logs, hashes and a
   summary. Its hard timeout terminates only its own process group. Add
   `--tool-history`, `--reused`, `--stagger-ms`, and each
   `--mixed-prefill-token-cap 128|256|512` in separate recorded cells. Requested
   lengths are measured after the actual template; a shorter resulting length
   cannot certify an unmeasured context boundary. Actual MTP rounds and prefix
   savings must be positive in cells claiming those paths.

   The supervisor checks actual `pmset` policy before and after the run;
   low-power-disabled alone cannot exclude High Power. It also checks process
   inventories before launch and once per second for unrelated CI workers,
   compilers and known inference/test runners. Detection terminates only its
   own workload and preserves an ineligible receipt. Idle CI listeners are
   allowed; unrelated work is never stopped.
   Each trial also samples thermal and Low Power state before, during and after
   execution. The nominal-only cohort declares a minimum 20-second cooldown,
   five seconds of stable nominal state, and a bounded 180-second recovery wait.
   A posture failure invalidates the cohort; samples are never dropped to repair
   its coverage. Cooldown policy and actual observations remain in the receipt.

   The explicit qualification build selects only `ServingQualificationTests`;
   production targets and release optimization remain unchanged. The
   `-enable-testing` flag exposes internal production APIs to this isolated
   harness. Do not add `-DDEBUG`: unrelated correctness tests intentionally use
   debug-only seams and are excluded from the qualification build graph.
   The executing test image reports its compile-time `DEBUG` condition, debug
   assertion mode and own binary SHA-256. The supervisor checks that hash against
   the staged binary; qualification rejects missing identity or debug behavior,
   even if the command-line build label says `release`.

   The collector records actual OpenAI content-frame arrivals and opt-in
   engine forward shapes. Its summaries label delivered throughput and frame
   gaps explicitly; a frame can contain several MTP tokens, so these are not
   individual token-gap measurements. The engine observer separately records
   committed-token counts at each existing readback, including accepted MTP
   bursts. Observation-local numeric row ordinals and relative timestamps
   produce engine decode rates and individual confirmed-token gaps (zero
   between tokens confirmed in the same burst). No request IDs, token IDs,
   draft proposals or text enter these receipts. Storage is bounded to 65,536
   receipts and 256 rows; any dropped receipt disqualifies the observation.
   It also records
   completed step launch-to-readback wall durations, classified as prefill,
   decode or mixed. It stores at most 8,192 timings per observation scope;
   dropped or unobserved timings disqualify a full-run percentile. No extra GPU
   evaluation or timing clock is introduced. Collector output is always
   `qualified: false` until the complete release evaluation below passes.
3. Assemble the raw JSON receipt below from preserved artifacts. Every cell needs
   at least 20 independent repetitions. Record numeric measurements and hashes
   of the raw artifacts; do not turn missing checks into passing booleans.
4. Evaluate without changing runtime defaults:

   ```bash
   python3 scripts/qualify-serving-performance.py receipt.json --output review.json
   make benchmark-wrapper-test
   ```

   A failed width remains in the review report with its reasons. The derived
   curve ends before the first missing or failed required width: a larger
   scheduler can still execute that smaller batch shape, so passing B4 cannot
   bypass a failed B2. Every required width through the proposed cap must pass.
5. Review the raw receipts and derived report, then add the same reviewed record
   to Swift `ServingPerformanceProfiles.reviewed` and Go
   `reviewedServingPerformanceProfiles` in one signed change. Preserve the raw
   receipt whose exact bytes hash to `qualification_report_sha256`. The hash
   excludes the derived profile, avoiding a self-referential digest.

## Receipt contract

The executable contract is `scripts/serving_performance/matrix.py` and
`scripts/serving_performance/evaluate.py`; synthetic unit fixtures in
`scripts/serving_performance/test_qualification.py` illustrate the schema and
are **not hardware evidence**.

| Object | Required fields |
|---|---|
| Root | `schema_version: 1`, `identity`, `serving_sets` (includes `[]` and explicit competing model IDs distinct from `identity.model_id`), `qualification_cells`, candidate `build` identity; optional `mixed_prefill_token_cap`. Deadline calibration uses the separate deadline-only qualifier below |
| Identity | `id`, `model_id`, `artifact_sha256`, `provider_version`, `runtime_revision`, `kv_backend`, `chip_name`, `gpu_cores`, `memory_gb`, `context_tokens_max`; optional exact `mtp` configuration |
| MTP identity | `enabled: true`, verified `artifact_sha256`, `max_draft_tokens`, optional `fixed_draft_tokens`, `max_speculative_batch`, `verification_mode`, `max_automatic_rectangular_tokens`; omitted for plain-target execution. `artifact_sha256` is the catalog manifest digest, the inline index digest, or for a local assistant (local server only) the digest of its config and every weight file, whose prefix is also its `local-…` label (`SpecDecStore.localIdentityDigest`, `ServingMTPConfiguration.artifactDigest`) |
| Cell | `width`, `prompt_tokens`, `output_tokens`, `arrival_pattern` (`fixed`/`staggered`), `cache_state` (`cold`/`reused`), `competing_models`, `failures`, `raw_measurements_sha256`, `absolute_first_content_budget_ms`, `resolved_activation_floor_bytes`, `checks`, `samples` |
| Checks | Each of `correctness`, `constraints`, `isolation`, `cancellation`, `accounting`, `retirement` references actual `receipt_path` and `receipt_sha256`; live checks also require `provenance_path` and `provenance_sha256` |
| Sample | Unique `run_id`, `decode_p10_tps`, `aggregate_decode_tps`, `prefill_tps`, `first_content_p95_ms`, `token_gap_p95_ms`, actual `forward_widths`, `competing_model_active_requests` (positive measured count for every competing model), `power_mode: "automatic"`, `thermal_state: "nominal"`, `mtp_active` matching the identity, matching `mtp` and positive `mtp_rounds`/`mtp_proposed_tokens` when active, `effective_mixed_prefill_token_cap` (explicit integer engine cap; `null` selects the existing runtime/model default), `runtime_policy_overrides` (empty, or only the exact candidate global override), `activation_peak_bytes`, `kv_peak_bytes`, `resident_bytes`, `activation_reserve_bytes`, `memory_budget_bytes` |
| Chunk comparison | Each mixed staggered cell also carries `mixed_prefill_work_p95_ms` and `mixed_prefill_baseline` (the five rate/latency metrics, `receipt_sha256`, and explicit `effective_mixed_prefill_token_cap`: `null` for the runtime/model default or a nonnegative integer different from the candidate) |

The identity object accepts only the fields listed above; extra fields reject
the receipt. Put a candidate `mixed_prefill_token_cap` at the root. The evaluator
derives concurrency limits, `batch_curve`, and `qualification_report_sha256`
from the evidence and copies only the allowed identity fields into the profile.
An identity field cannot attach a runtime policy or qualification result.

`deadline_calibration` uses `version: 1`, the verified `prompt_contract_id`,
and bounded cells from `scripts/serving_performance/calibration.py`. Each cell
declares prompt/context intervals, cold/reused cache state, isolated/same-model/
other-model contention, exact competing profile IDs, measured phase rates and
maximum scheduler work/request/service-fraction bounds. Its numeric samples
include actual first-content duration, the same workload fields, receipt and
workload hashes, `tool_history`, unique request/run IDs and a partition fixed
before collection (`calibration` or `validation`). Measure each declared
interval endpoint and maximum work bound; the evaluator refuses extrapolation.

Training fits the smallest mean upper envelope `base_ms * error_ratio +
error_additive_ms` that covers every calibration observation, with ratio at
least one and nonnegative additive error. Validation never changes those fitted
terms. Both partitions need at least 20 observations, distinct prompts/runs,
and tool/history cases. A run or identical prompt in both partitions rejects
the receipt. Censored or refused observations remain failures, preventing a
successful-request-only sample from certifying the tail.

The default tail target is 95% coverage, with its exact one-sided 95%
Clopper-Pearson lower confidence bound also at least 95%. With no misses, this
requires at least 59 independent validation trials; 20/20 supplies only an
86.1% lower bound. The report includes empirical coverage, confidence bound
and signed validation error p50/p95/max. These bounds assume independent,
representative trials; changing only an ID does not make a repeated prompt an
independent workload. Explicit relaxed-confidence receipts remain evidence
only and cannot produce a profile. Serving-policy receipts do not attach
deadline calibration; only the separate deadline-only qualifier can certify
that evidence, after reconstructing the raw measured requests. Go and Swift
independently recheck the one-sided 95% confidence criterion from each compiled
cell's validation counts and tail target. Empirical coverage alone is
insufficient, even when catalog and evidence-index hashes agree. Runtime
validation accepts at most 10,000 total calibration and validation samples per
cell and requires a tail target below 1; larger cohorts require a reviewed
validator change.

### Verify prerequisite files

Preserve the actual prerequisite JSON files beside the assembled receipt, or
supply `--evidence-root /path/to/reviewed/evidence` to either qualification
command. Relative references resolve under that root; references outside it,
missing files, changed bytes, and files over 8 MiB fail closed. A caller-supplied
`passed` flag and a digest-shaped string cannot replace execution evidence.

Use these two receipt kinds:

- `deterministic_regression` may cover only explicit `scopes` of `constraints`
  and/or `isolation`. It must record the candidate's exact `sdk_commit`, a zero
  test exit status, positive passed-test counts and its test-log digest. These
  SDK unit fixtures do not claim a hardware/model match or certify live
  cancellation/accounting. Rerun them when the SDK commit changes.
- `serving_lifecycle` covers `correctness`, `cancellation`, `accounting` and
  `retirement`. Retain both the supervised raw receipt and provenance. The
  verifier binds model, artifact, provider version, runtime revision, KV backend,
  actual scheduler configuration, MTP identity, source commit/tree, SDK, binary
  and metallib to the candidate. Both real cancellation phases must be present,
  with authoritative `engineFinishReason: "cancelled"`, actual work accounting,
  native retirement and post-cancellation greedy parity. A task's cancellation
  flag alone cannot prove the engine was cancelled.

The reviewed lifecycle-observer correction has a narrow source-equivalence
path in `scripts/serving_performance/lifecycle_source.py`. It accepts only the
three explicitly allowlisted qualification-test files changing. Both complete
file manifests must reconstruct their supervised source-tree digests; every
production, dependency, package and supervisor file remains byte-identical.
The exact SDK/MLX revisions, compiler, build flags, model/runtime configuration
and metallib must also agree. Each new executable still needs its own clean
build and real lifecycle receipt. A version label, partial manifest or an
unrelated test change cannot substitute for this proof.

The `build` object supplies `source_commit`, `sdk_commit`,
`source_tree_sha256`, `test_binary_sha256` and `metallib_sha256`; deadline-only
receipts additionally require their existing clean optimized build fields.
The live prerequisite's embedded clean-build record is verified by the same
build-identity validator as performance observations. One raw receipt may cover
several applicable checks; each reference retains its exact file hash. See
[`check_receipts.py`](../../scripts/serving_performance/check_receipts.py) for
the closed scope and identity rules. Review the referenced test receipts as
well as the numeric performance report before promoting any record.

### Narrow deadline-only qualification

Use `--serving-policy --scheduler-max-concurrency 4 --width 1` when the verified
ordinary configuration is four running slots but the observed cell is isolated.
The receipt records the factory's actual effective width, prefill chunk,
partial-prefill cap, solo stripe, mixed cap and full configured context; a
requested value alone is insufficient. Both compiled validators enforce the
current qualifier's serial partial prefill and absent-or-128/256/512 mixed cap.
Every cell must fit the runtime's effective width and bind the same report
digest as its containing profile. At most 128 cells are accepted, and a cell's
prompt maximum cannot exceed its context maximum.
`--prompt-band 4096:12288 --iterations
40 --partition calibration --tool-history` declares varied bodies across that
band, including its endpoints. Collect a separate `validation` job with new
bodies and enough independent samples for the confidence gate.

Add a supervised `--lifecycle-checks` job for real prefill/post-MTP-content
cancellation, native retirement, partial-work accounting and subsequent greedy
output parity. This enables only
`ServingQualificationLifecycleTests.cancellationRetiresActualWorkAndPreservesGreedyOutput`
through its explicit `DARKBLOOM_SERVING_QUALIFICATION_LIFECYCLE=supervised-v1`
gate. Correctness/lifecycle receipts and performance receipts remain distinct.

```bash
python3 scripts/assemble-deadline-receipts.py /tmp/training-run /tmp/heldout-run \
  --profile-id deadline-EXACT_ID --prompt-min 4096 --prompt-max 12288 \
  --checks /tmp/reviewed-lifecycle-checks.json --output /tmp/deadline-receipt.json \
  --evidence-root /tmp
python3 scripts/qualify-deadline-performance.py /tmp/deadline-receipt.json \
  --output /tmp/deadline-review.json
```

The initial assembler supports isolated cold work and refuses to infer a
contended scheduler's work. Training alone selects measured phase rates;
held-out data never refit them. First-content context is the incoming prompt
plus `min(requested_output_tokens, 33)` for an isolated request; its full requested output remains an independent
memory/context check and does not inflate the first-content work vector.
The bounded incoming decode allowance remains in that vector.
The aggregate retains bounded archive-relative `source_runs` receipt/provenance
paths and actual SHA-256 digests. Qualification opens those files and
reconstructs every sample, partition, phase rate and identity; changing a
latency, dropping an observation or retaining only a digest-shaped string fails.

The cooled collector's conditions also constrain the promoted profile. Its
`applicability` object requires `minimum_whole_mac_quiescence_ms: 20000`,
`minimum_nominal_stability_ms: 5000`, and `power_mode: "automatic"`. The evaluator
preserves these fields in the compiled candidate, and both compiled validators
require these exact values. Other applicability policies require separate
qualification and a reviewed validator change. Nominal state at admission
alone does not reproduce a cooled workload; a live-rate ceiling cannot predict
a later thermal slowdown. Qualification must not discard those prerequisites
when moving measurements into release data.

A deadline-only candidate binds the clean release build, exact factory
configuration and measured cell domain. It has no batch curve or service limit
and cannot change concurrency, mixed-prefill policy, activation reserve or
configured context. Out-of-cell work retains the existing conservative path.
Universal serving-profile gates above remain mandatory for actual policy
promotion. Review and add passing deadline-only entries to the corresponding
provider deadline catalog using
`python3 -m serving_performance.catalog_codegen` from `scripts/`. Add the
archived assembled receipt, prerequisite files and intact training/validation
run paths to `scripts/serving_performance/catalog/deadline_evidence.json`.
The offline CI test reassembles every observation and reruns qualification;
the resulting profile must exactly equal the compiled entry.

### Prompt-count fallback evidence

Generate independent synthetic text/tool/history bodies with
`scripts/generate-prompt-count-corpus.py`. The JSON input carries temporary
base64 bodies; do not commit those inputs. Its `--body-output` file contains
JSONL corpus entries retaining each original ID and base64 request together.
The private platform qualification owner projects that exact file through its real estimator and shape extractor at an explicitly reviewed revision. Retain the returned numeric receipt and original corpus digest; do not substitute a public golden-vector pass for that independent execution.

Run `ServingPromptCountQualificationTests.collectTemplateCounts` with
`DARKBLOOM_PROMPT_COUNT_QUALIFICATION=1` and the explicit
`DARKBLOOM_PROMPT_COUNT_MODEL_PATH`, `DARKBLOOM_PROMPT_COUNT_MODEL_ID`,
`DARKBLOOM_PROMPT_COUNT_ARTIFACT_SHA256`, `DARKBLOOM_PROMPT_COUNT_INPUT`, and
`DARKBLOOM_PROMPT_COUNT_OUTPUT` environment variables. This path loads only the
actual tokenizer and template. It does not construct a model or invoke Metal.
Then join the numeric receipts:

```bash
python3 scripts/qualify-prompt-counts.py /tmp/provider-counts.json \
  /tmp/corpus-shapes.jsonl --output /tmp/prompt-count-review.json
```

The canonical projection binds each complete corpus ID (partition, tools group,
size band and row index) to the hash of its original decoded request bytes.
The evaluator rejects missing/duplicate IDs and any provider observation whose
ID-to-hash mapping differs; changing a label after counting cannot move a
request into another group. Preserve the canonical input before collecting
counts, rather than reconstructing labels from a provider receipt.

The evaluator freezes grouping before collection, fits the median and upper
count bound using training observations, and measures held-out coverage with
the same confidence requirement. Serialized body/messages/tools/tool-call/
tool-result sizes and role/count domains are mandatory, including zero bounds
for absent features. Held-out observations outside the training domain count
as uncovered; they never expand the domain or disappear from the denominator.
Only passing exact-artifact/template cells are candidates for reviewed fallback
defaults. Numeric size bounds do not certify other rendering modes: the
fallback parser requires the measured `reasoning: {"enabled": false}` setting
and rejects unmeasured prompt-rendering controls. Omitted reasoning can select a
different provider default and is not equivalent. The exact runtime
tokenizer planner remains the primary path.

## Verify

The evaluator uses the lowest rate and highest latency across independent
repetitions, checks each shape against its own B1 and previous required width,
requires decode p10 ≥30 tokens/s and ≥10% aggregate gain, and enforces both the
absolute first-content budget and `max(3000 ms, 1.5 × B1)`.

Every sample must record the engine's explicit mixed-prefill cap configuration.
An explicit `null` selects the existing runtime/model default; it does not mean
that mixed prefill is unlimited. For a candidate such as `128`, the field must
be the integer `128` in every sample. An empty override map is valid when the
benchmark sets the cap directly; otherwise the only permitted map is
`{"DARKBLOOM_CBV2_MIXED_PREFILL_CAP": "128"}`. A changed root candidate cannot
reuse measurements of a different applied cap. Other overrides remain rejected,
and a runtime-default profile requires an empty map. The baseline comparison must
identify a different explicit cap (or `null` for the runtime/model default); a missing policy or the
same candidate policy is not a qualifying baseline.

Mixed-prefill promotion requires ≤100 ms incremental work, ≥25% lower mixed
token-gap p95, ≤5% first-content regression, ≤5% aggregate throughput loss and
no failures. A B1-only result cannot certify or attach a mixed-prefill cap.
The 5% first-content bound is the evaluator's explicit definition
of the design's “no material regression.” Existing activation floors, hard
memory cap and serving-set KV fit remain mandatory; these measurements do not
lower the Swift/Go floor tables.

The evaluator validates receipts' shape and claims, not their authenticity.
Reviewers must inspect the referenced source artifacts and rerun measurements
before adding release data. A passing report is a review candidate, never an
automatic runtime promotion.

## Injected defaults and model-type scope

Reviewed-profile admission checks switches through
`ServingPerformanceProfiles.runtimeOverridesAreAbsent`, whose production call
passes `SDKFeatureDefaults.injectedKeys` so release defaults applied by
`SDKFeatureDefaults.apply()` are not treated as operator overrides. The gate
also accepts an explicit injected set for read-only diagnostics: the
`darkbloom switch-matrix` matrix probes with an empty set so operator values
are evaluated independently of the calling process's applied defaults. Reviewed
`DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE` widths (`0`, `2048`, `4096`, `8192`)
keep a reviewed profile for non-Qwen4 model types but drop it for the
Qwen4-35B-A3B model types (`qwen4_moe`, `qwen4_moe_text`), because
`EngineV2Factory.qwen4A3BStripeOverride` returns the reviewed width for those
types. See the
[activation matrix reference](../reference/provider-switch-activation-matrix.md)
for the per-switch result.

## Related

- [Provider inference](../architecture/inference.md)
- [Scheduling and warm pools](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/scheduling.md)
- [First-content design](https://github.com/Layr-Labs/d-inference/blob/4230fa03ddbc84e34e2de150c89431744d6f1c55/docs/design/first-content-performance.md)
