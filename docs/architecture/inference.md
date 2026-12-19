# Provider inference engine

> Last updated: 2026-12-19

How a chat-completion request is served inside the `darkbloom` provider
process: one in-process engine (`mlx-swift-lm`
ContinuousBatchingV2, "CBv2"), one `EngineV2Bridge` per resident model, no
legacy engine and no subprocess. For the memory model see
[`hardware-support.md`](hardware-support.md); for KV/prefix caching see
[`prefix-cache.md`](prefix-cache.md).
The [native block adapter](native-block-inference.md) reuses this bridge boundary
for committed diffusion output and explicit native-container slot ownership.

CBv2 samples a nonzero-temperature row with an exponential race: the token with
the largest `probability / e`, where `e = max(-log1p(-max(u, 2⁻³³)), 2⁻³³)` for
a keyed Float32 uniform draw `u`: a zero draw counts as 2⁻³³ (the middle of the
32-bit generator's zero bucket). The plain `-log(1 - u)` loses draws below about
3·10⁻⁸: Float32 rounds `1 - u` to one, so the noise rounds to zero, a floor of
10⁻²⁰ replaces it, and a token of almost no probability wins the race.
`log1p` keeps those draws. With an accurate `log1p` the outer 2⁻³³ floor never
binds (`-log1p(-v) ≥ v`), so it changes no bits; it keeps the noise positive if
the Metal fast-math `log` behind MLX's `log1p` rounds a small draw's noise to
zero, which would otherwise give an infinite or NaN score. Ordinary decoding,
MTP verification and coupled MTP proposals share this transform and the
per-request keys, so a verify position draws exactly what ordinary decoding
would. Seeded sampled output is repeatable
for one build, GPU and set of logits. Greedy decoding (temperature 0) is an
argmax and never draws noise.
Source: `SamplerV2.exponentialNoise(fromUniform:)`, called by
`SamplerV2.exponentialNoise(vocab:key:)`, in
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/SamplerV2.swift`.

For a coordinator-blind request, the engine pump records native terminal
counts before `EngineV2Bridge.recordFinish` reconciles them with progress.
The provider compares those counts with delivered stream usage before signing
a [blind billing statement](../reference/protocol-messages.md#blind-requests).
A partial stream can therefore end with a nonbillable error.

Standalone and cluster chat HTTP use the same scalar-stop normalization,
request-owned logprob plumbing and reasoning-token usage decoration for JSON
and SSE responses. `EngineV2Bridge.submitTokenized` forwards an explicit
`min_p` on both paths; existing engine validation still applies. Stream lifetime
and distributed retirement remain separate from these API fields. A model-free
parity fixture can supply captured logprobs, but does not establish that a
native family or generation mode implements capture. Sources:
`provider-swift/Sources/ProviderCore/Server/LocalInferenceHTTP.swift`,
`provider-swift/Sources/ProviderCore/Server/LocalChatUploadResponder.swift`, and
`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Submission.swift`.

Token ids are bounded before anything narrows them to `Int32` or indexes a
table with them. Each time a single-Mac engine is built, for a new or a cached
revision, `EngineV2TokenIDBounds.validateLoadedModel` reads the model's directly
indexed tables (`CBv2TokenTables.of`: the input embedding rows and the output
head width; Gemma 4 states its own) and the ids the loaded tokenizer states
(`EngineV2AssignedTokenIDs`). `LocalTokenizerLoader` reads them from the same
parsed `Config` objects it builds the tokenizer from, with the same lookups
(`Config` resolves a camelCase key such as `addedTokens` before its snake_case
spelling): the vocabulary, a unigram `unk_id`, the added tokens and the
`added_tokens_decoder` keys. It also reads `config.json` (the verified bytes
when the load is verified) and `generation_config.json` as the catalog's
registration check does: every key ending `token_id`, `token_ids` or
`token_index`, at any depth, must hold null, a non-negative `Int32` integer or
an array of them. The load fails on any other value, if an id is negative or
reaches the smallest table, or if the logits width is zero or wider than that
table. A tokenizer that states no ids, such as a test double, leaves only the
tables to check. A unigram tokenizer, which swift-transformers indexes without
a check, decodes an id past its pieces as nothing; logits wider than its
vocabulary can sample one. Nemotron Super runs the same check from its bridge
builder with its loaded tokenizer. A cluster pair bounds ids by its registered
vocabulary: the Mac that serves the pair checks the ids its loaded pinned
tokenizer states against it (`DistributedInstalledModel.requireTokenizerFits`,
which refuses a tokenizer that states none), each rank's worker refuses a load
whose token embeddings have fewer rows, or whose output head is wider
(`LayerStageTokenTables`), and the pair's bridge, engine and workers refuse a
prompt id outside it.
`EngineV2Bridge.submitTokenized` then refuses a prompt with an id outside
`0..<tokenIDLimit` with `CBv2TokenIDOutOfRange` before the prefix cache sees
it, and `EngineV2.submit` checks again at engine admission. The error names
the position, never the id. Gemma 4 maps a per-layer lookup id outside the
per-layer table to row 0, and the repetition-penalty window keeps an
out-of-vocabulary id as an empty slot, so it never changes another row's
counts. Sources:
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2TokenIDBounds.swift`,
`provider-swift/Sources/ProviderCore/Inference/Prompting/LocalTokenizerLoader.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/Engine/DistributedInstalledModel+TokenizerFit.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/LayerStageTokenTables.swift`
and `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/CBv2TokenTables.swift`.

Captured metadata travels with `GenerationEvent.logprobs` and
`MLXServerGenerationEvent.logprobs` through the same ordered stream as text.
`MLXOpenAIService` attaches only already-consumed entries when encoding a content
frame; local and coordinator relay code preserve that canonical frame. A producer
running ahead cannot put a future token's logprob on an earlier text delta.
`OpenAIChatLogprobs` also carries captured entries on collected JSON responses.
The request-local pending buffer retains at most 4096 entries, dropping the oldest
on overflow. This does not classify parser source spans: reasoning/tool entries
still attach to the next visible content, and trailing entries without visible
content are discarded on stream termination. No token metadata enters telemetry.
A logprob that is not a finite number is written as -9999.0 where entries are
built (`LogprobFiniteClamp`, `DARKBLOOM_LOGPROB_FINITE_CLAMP`), so every
response stays valid JSON.
The scheduler limits entries to the requested alternatives and drops those of
withheld reasoning (`WithheldReasoningLogprobsFilter` for `<think>` spans)
before either encoder sees them; with `DARKBLOOM_LOGPROBS_RETURNED_THOUGHT_FILTER` on
(the default) it drops a RETURNED `<think>` thought's entries too, on the text route
of Qwen4-35B-A3B (`ReturnedThoughtLogprobs.modelTypes`). A Qwen4-35B-A3B chat request that asks
for `logprobs` (a JSON `true`) and carries no thinking control renders the
no-thinking prompt, so a small `max_tokens` is not spent on reasoning before the
answer (`Qwen4LogprobsThinkingDefault`, `DARKBLOOM_QWEN4_LOGPROBS_THINKING_OFF`, on by
default); any explicit thinking control keeps its meaning. The same
no-thinking prompt also serves a Qwen4-35B-A3B request whose output limit is at
most 1,024 tokens and that carries no thinking control, so a small limit is not
spent on reasoning before any answer (`Qwen4SmallLimitThinkingDefault`,
`DARKBLOOM_QWEN4_SMALL_LIMIT_THINKING_OFF`, on by default; `0` keeps the
model's default thinking).
Inkling 2 keeps only its answer's and calls'
entries on every request with logprobs, whether its reasoning is returned or
withheld (`InklingWithheldReasoningLogprobsFilter`, which classifies each entry
by the message its token lands in, as `Inkling2OutputChannels` reads the
output, and drops the frame markers), so its entries join to `content`. An Inkling 2 thinking-off request that answers at once
(`Inkling2AnswerPrefill`, when the coordinator's `answer_prefill` or this Mac's override asks) has no logprobs: the prefill applies only
without them, so this filter always reads the output from its first frame. Since 0.10.20 two more cases answer at once by default:
a thinking-off request with a forced call, whose prompt ends with an empty closed thought
(`DARKBLOOM_INKLING_THINKING_OFF_FORCED_CALL_PREFILL`; first token −45 % on an M5 Ultra, calls as valid and correct), and a
request that declined its reasoning, served as thinking off (`DARKBLOOM_INKLING_DECLINED_REASONING_ANSWER_PREFILL`; first
content −77 %, no loss of validity or correctness); `0` turns each off. One exception keeps the vLLM-style contract on the coordinator relay: for
GLM5-Next and the Nemotron Super owner (`ProviderLoop.logprobsCoverReasoning`)
the scheduler or the owner appends entries to an `EngineV2LogprobsChannel` before
the text they precede, and the frames loop splices them into reasoning and content
frames ([Super's contract](#nemotron-super-logprobs)), so a response that ends
while reasoning still returns them. Sources:
`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Events.swift`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Scheduler/MultiModelBatchSchedulerEngine.swift`
(`makeEventStream`),
`provider-swift/Sources/ProviderCore/Inference/Streaming/EngineV2Logprobs.swift`, and
`libs/mlx-swift-lm/Libraries/MLXLMServer/Runtime/MLXOpenAIService.swift`.

A logprob entry's `bytes` are the token's own bytes, so a client can rebuild
the text when a character spans tokens, as OpenAI's contract describes
(`LogprobRawBytes`, `DARKBLOOM_LOGPROB_RAW_BYTES`, on by default). The bridge
reads them from the token's vocabulary piece, spelled in byte-level BPE
(`ByteLevelBPE.bytes` of `convertIdToToken`, the pieces Flint's vocabulary
uses), and uses them when they decode to exactly the token's text. `token`
stays that decoded text, which is lossy for a partial character, as OpenAI's
is. A byte-level BPE token that cuts a multi-byte character (CJK, emoji,
accents) decodes to U+FFFD, as its own bytes do, so it reports its own bytes;
before, it reported U+FFFD's three, and "日本語" cut into one token per byte
gave 27 bytes of U+FFFD instead of its 9. A SentencePiece byte-fallback piece
(`<0xNN>`, exactly two hex digits: Gemma's spelling of a byte its vocabulary
has no piece for, as swift-transformers' `ByteFallbackDecoder` reads it) is
that byte (`DARKBLOOM_LOGPROB_BYTE_FALLBACK`, on by default): such a token
also decodes to U+FFFD on its own, and before, it too reported U+FFFD's bytes.
Any other piece that is not a byte-level spelling of its text keeps the text's
bytes: a SentencePiece word piece (`▁` for a space) and an added token written
literally, `<0xNN>` included. `top_logprobs` alternatives follow the same
rule. `DARKBLOOM_LOGPROB_RAW_BYTES` `0`, `false`, `no` or `off` restores the
text's bytes for every token; `DARKBLOOM_LOGPROB_BYTE_FALLBACK` off restores
them for byte-fallback pieces only. The LaunchAgent forwards both. Sources:
`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Translation.swift`
(`EngineV2Translation.sseTokenLogprobs`, `vocabularyPiece`, `pieceBytes`) and
`EngineV2Bridge+Events.swift`.

Cluster logprob admission follows the selected resident runtime. Both installed
and member-pair serving construct `DistributedResidentExecutionProfile` from the
verified adapter and selected generation mode; only GLM tensor parallel currently
captures token logprobs. Other modes return `logprob_capture_unsupported` as HTTP
400 before either worker reserves the request. Numeric `top_logprobs` limits
remain separate, and an ordinary request remains admissible after the refusal.
Sources: `provider-swift/Sources/ProviderCore/Inference/Distributed/DistributedResidentExecution.swift`
(`DistributedResidentExecutionProfile.refusal`),
`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledSession.swift`,
and `provider-swift/Sources/ProviderCore/Inference/Distributed/Membership/ClusterMemberPreparation+PairServing.swift`.

The cluster request engine owns one serial queue. Every stream `yield` and its
retirement latch resume their tasks from it, and resuming a task needs that
task's status lock. Task cancellation holds the same lock while its handlers
run. So the engine never waits for its queue from a cancellation path: a
request stream's `onTermination` and the admission cancellation hop onto the
queue without waiting, or run in place when already on it. The retirement task
never blocks a cooperative thread. Waiting there deadlocked a pair slot's
retirement: `EngineV2Bridge.shutdown` cancelled a pump while the queue
published that request's peer loss. Lease events, the owner's invalidation,
submissions and shutdown keep their synchronous queue order.

A reservation waits until both ranks answer at their next step boundary, up to
the lane admission wait (30 s), one reservation after another on the engine's
`admissionQueue`, never on the engine queue. Rank 0 waits a bounded time each
step for the owner's answer to every running lane's token, and that answer is
given on the engine queue; a reservation that held the queue stalled every
lane, and the step at which the reservation itself is answered. A submission
holds a lane from the moment it is accepted (`holdLane`, the engine's
`admitting` count): the lane check counts it, and `capacity()` reports it as a
waiting request, so the heartbeat's `num_waiting` covers requests the pair is
reserving or about to reserve. `cancel` hops onto the queue without waiting; a
request whose reservation is in flight, or still waiting, is stopped as soon as
it is admitted. A submission whose caller went away while it waited
(`DistributedAdmissionCancellation`) is refused before it asks the ranks, and a
shutdown waits for the reservation in flight and stops its request. The
first-token and request deadline timers hop the same way. `capacity()` called
off the queue answers at once from the snapshot the queue publishes after every
change, with the owner's readiness read live, and queues one refresh that runs
the readiness and accounting checks once the queue is free. A pair measures no
prefill rate, so the bridge submits its requests without a projected admission
and awaits that admission (`submitAwaitingQueue`), so its actor stays free for
cancels and capacity reads. Sources:
`provider-swift/Sources/ProviderCore/Inference/Distributed/Engine/DistributedCBv2Engine.swift`
(`onQueueWithoutWaiting`, `cancel`),
`provider-swift/Sources/ProviderCore/Inference/Distributed/Engine/DistributedCBv2Engine+Capacity.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/Engine/DistributedCBv2Engine+Admission.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/Engine/DistributedCBv2Engine+Submission.swift`
(`submitAwaitingQueue`) and
`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Submission.swift`.

A pair request's admission deadline (the first-content budget left when it
arrived, `DistributedRequestDeadlineContext`) is that request's alone. It bounds
how long the pair's reservation waits for the ranks' answers, never how long a
reservation may take to reach a rank: each rank's owner fences a worker whose
reservation is unanswered past its delivery deadline
(`ClusterWorkerOwnerService`), so every reservation is delivered within the
pair's admission wait, at least `ClusterWorkerRequest.laneAdmissionWaitNanoseconds`
(30 s) with lanes, or by the request's generation deadline if that comes
first. A busy rank answers at its next step boundary. When the request's own
deadline passes first, the pair throws
`ClusterWorkerOwnerError.deadline` for that request only: no further rank is
asked, an answer still on its way is read, every admission is given back
(`retired(cancelled)`) within `ClusterWorkerRequest.laneRetirementWaitNanoseconds`
(30 s), and the other lanes run on. A rank never asked is never fenced for a
request, whatever ended it: a failing pair's owner shuts it down. A relayed
reservation that reaches the follower past its delivery deadline is that
request's refusal (`commandRefused`, `deadline`), not a fence of the follower's
session. A closed link, a lost rank, a rank that does not answer within the
pair's admission wait, or one that does not give a reservation back in time
still ends the pair. So does a rank that still holds a request when the
request's generation deadline passes: each rank's owner holds every request to
that deadline (`ClusterOwnerLeaseState`). The generation deadline is the setup's
request deadline counted from the request's arrival
(`DistributedCBv2Engine.deadlineContext`); the coordinator's
`first_content_budget_ms` sets only the admission deadline, and nothing the
coordinator sends sets the generation deadline. Before, the admission deadline
ended the whole pair: every lane in flight failed and the follower logged
`leader fenced: the request was cancelled before it started`. Sources:
`libs/darkbloom-cluster/Sources/DarkbloomClusterProcess/ClusterWorkerPair.swift`
(`reserve`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterProcess/ClusterWorkerRequest.swift`
(`admit`, `cleanup`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRemote/ClusterLinkWorkerEndpoint.swift`
(`ClusterLinkWorkerWire.requestRefusal`) and
`libs/darkbloom-cluster/Sources/DarkbloomClusterRemote/ClusterOwnerLeaseState.swift`
(`clock`).

When the follower's session ends because its own endpoint closed, its fence
says what first made that endpoint invalid
(`ClusterRemoteWorkerEndpoint.failureReason`): its worker reported `failed` or
`unavailable` with its reason, its owner ended or closed its pipe, a record
from its owner was refused, its lifetime grant ended, or its cleanup was asked
for. The follower's `rank.log` line and its `peer_lost` incident then read
`session fenced: follower endpoint closed: <cause>`; before, they said only
`follower endpoint closed`, which named no cause. Source:
`libs/darkbloom-cluster/Sources/DarkbloomClusterRemote/ClusterLinkWorkerEndpoint.swift`
(the follower's session pump).

A follower's "leader lost" fence also says which of its two cases it was:
`leader lost: the leader's process restarted` when the link reports the
leader's new incarnation (`ClusterLinkControlEvent.peerRestarted`), or
`leader lost: this Mac's committed session ended: <reason>` when the
follower's own coordinator session ends the start it serves
(`DistributedMemberLinkFollower.stopServingCommittedStart(epoch:reason:)`,
`ClusterLinkWorkerServer.sessionEnded`). The session names its reason
(`NativePairMemberSession.cancel(notify:reason:)`): the coordinator cancelled
it, the coordinator's grant expired, its connection to the coordinator closed
or stayed closed past the grace, this Mac could not serve it, its owner ended
early or was invalidated before the prelude completed, this Mac's member is
stopping, or its owner ended cleanly. Both used to read `leader lost` alone.

A coordinator-formed pair whose start did not become ready is recorded by the
leading Mac with rank 1's own words when the follower gave them
(`ClusterPairServingContext.notReadyReason`: `…; rank 1 said: <reason>`, the
follower's invalidation over the link), so the incident classifies by them. The
leading Mac says the follower's clean exit as "its owner ended cleanly" there
(`cleanEndWords`), so the incident rules don't read it as a crash. A follower
whose load gate refused its share then makes the leading Mac's pair line read
`Pair: stopped (memory_gate_refused: rank 1 needs 73.57 GiB, has 68.20 GiB)`
(`ClusterOnboardingPairReport.stoppedWords`, `memoryRefusal`), and both Macs'
status reads "The other Mac doesn't have enough free memory for its share (needs
73.6 GiB, has 68.2 GiB)" (or "This Mac", on the Mac that follows;
`ClusterOnboardingNotServing.words(reason:mac:viewerRank:)`, the rank of the Mac
whose screen the words reach: the leading Mac answers the other Mac's status and
`darkbloom cluster`, `OnboardingLive.viewerRank`). Before, the leading Mac
recorded only that rank 1's owner exited, its guidance stayed `unknown_failure`,
and the status read "The coordinator didn't accept the pair (unknown_failure)",
though the coordinator had committed the start. Any other stopped start now
reads "The pair stopped (<guidance>)".

A pair request whose consumer goes away (a client that closes its connection,
or a coordinator cancel) ends with the clean client-stop handshake at its next
committed token, which keeps both ranks retired and the pair serving
(`DistributedCBv2Engine.stop`, `.cancelled`). On a pair whose lanes retire
alone, a request that has produced no token yet takes no clean stop
(`ClusterWorkerRequest.requestCleanStop` returns false) and is cancelled
instead: a clean stop would first finish its whole prompt, and a
tensor-parallel pair prefills one prompt at a time, oldest first
(`QwenTensorParallelBatchDriver`), so every newer request would wait behind it
and fail at its own first-token deadline. The cancel ends only that lane, at
both ranks' next step boundary, and the next request is served at once. The
pair's own shutdown (`ClusterWorkerPair.shutdown`) likewise cancels such a lane
without waiting for a clean stop. A pair without such lanes keeps the clean
stop, since a cancel there ends the pair. So on a one-lane pair (a pipeline that
serves one request at a time, and a tensor-parallel setup whose batch width is
not priced: Gemma 4 today, which has no tensor-parallel batch quote, so its
saved setup keeps `DistributedInstalledPlan.defaultBatchLanes`) a cancel during
the prompt keeps the lane until the whole prompt is read: about 68 s for a
15.8K-token prompt on an M3 Ultra + M5 Max Gemma pair (2026-11-05). This is a
known limitation, the same as on a GLM-5.3-Flash pipeline. Before, a client that closed its
connection 15 s into a 60K-token prompt on a Qwen 3.8 27B tensor-parallel pair
kept both Macs prefilling it for about 4 minutes, and every other request
failed meanwhile. Sources:
`libs/darkbloom-cluster/Sources/DarkbloomClusterProcess/ClusterWorkerRequest.swift`
(`requestCleanStop`) and
`provider-swift/Sources/ProviderCore/Inference/Distributed/Engine/DistributedCBv2Engine+Events.swift`
(`stop`).

The cluster setup liveness probe uses the same request validation as ordinary
chat completions. `ClusterSetupProbeRequest` sends no family-specific thinking
override, so each model’s prompt policy remains authoritative.
`ClusterSetupWizardLiveOperations.prompt` recognizes reasoning-stream chunks
even when the short probe ends before answer text. This does not relax GLM
validation or qualify answer quality. Source:
`provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterSetupProbeRequest.swift`.

Native DiffusionGemma also retains image/video assets on tool-result turns.
`EngineV2VisionPrefill.prepareDiffusionUserInput` validates tool history and
orders typed results by their actual call IDs before media decoding, using
`Gemma4TurnStructure.orderTypedToolResults`. `MediaIngest.buildUserInput` keeps
decoded assets and symbolic template parts aligned in that order. System and
assistant media remain unsupported; legacy model ingestion is unchanged. Sources:
`provider-swift/Sources/ProviderCore/Inference/Vision/EngineV2DiffusionVisionPrefill.swift`,
`provider-swift/Sources/ProviderCore/Inference/Prompting/Gemma4TurnStructure.swift`,
`provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift`.

Inkling 2 Mini retains tool-result images the same way (it takes no video, so a
tool-result video is refused): each keeps its place among the result's parts
and runs through the tower on the same causal span path as a user image. An
image in an assistant or system message is refused before decode. With
`DARKBLOOM_MEDIA_ON_EVERY_ROLE` enabled (the default), the response is HTTP 400
`invalid_request` with refusal `media_role_not_rendered`. With the switch off,
the response is HTTP 400 `invalid_media`. Inkling and Diffusion Gemma retain
their native tool-result media handling in both modes. Other eligible families
pass tool-result media to their chat template when the switch is on
(see [media in every role](#media-in-system-assistant-and-tool-messages)).

## Automatic local cluster batching

`DistributedAutomaticBatchFactory` keeps the initial placement and its saved
width; a Qwen TP placement already saves the widest width both Macs admit
([saved width](#qwen-tensor-parallel-saved-width)), so it proposes only a
wider one (`DistributedAutomaticBatchFactory.replacementWidths`). A
managed cluster API with queued demand may propose a wider plain pipeline for
Qwen dense/routed experts, Bonsai, Nemotron Lightning, Gemma, GPT-OSS or the
MiMo text plain-pipeline owner. Every Qwen TP row (the 9B and 27B dense rows,
the Qwen3.5 and Qwen3.6 35B A3B routed-expert rows) admits its native TP batch
owner through the feature-preserving mode filter, retaining ordinary measured
rates, keyed-link evidence and qualification shape gates.
It uses the full
listener request envelope because acquisition precedes tokenization; raw body
size never reduces the memory charge. `ClusterPlacementBatchScope` prices
independent state on both ranks, trying widths 8, 4 and 2 in that order once
real concurrent pressure exists (8, 6, 4 and 2 for a request-owned Qwen TP row,
whose owner prices any width from its own geometry;
`ClusterPlacementBatchScope.tensorParallelWidths`). Each width retains the full listener envelope;
the largest separately priced fit avoids repeated reloads as a burst grows.
For a Qwen TP row, the read-only preview requires that both ranks fit their current
memory observations, including the simultaneous LOAD reservation described in
[hardware support](hardware-support.md#automatic-qwen27-tp-width-quotation).
A higher width that fits only idle hardware does not displace a smaller width
that fits now. The preview credits back one thing only: when the replacement
keeps the running owner's exact tensor-parallel shares, a rank that does not fit
now is still proposed if its need fits once the running owner's resident
weights on that Mac are free, as they are before the replacement loads (the same
split, so the candidate's own `weightsBytes`). The owner's unallocated request
reservation is never credited and no hardware bound moves
(`DistributedAutomaticBatchPlanner.acceptsCreditingIncumbentWeights`). After
release, the planner rechecks the exact proposed width with fresh profiles and
nothing credited; it cannot silently adopt a different width from the
listener's retained intent. A credited width that this recheck refuses is
previewed without credit for 10 minutes for that setup
(`DistributedAutomaticBatchCreditRefusals`), so steady demand cannot cycle
release and restore.

A replacement is proposed only when it serves the running generation's
endpoint contract: the local server swaps in only a session with the same
profile (`DistributedLocalSessionBinding.permitsPlacementChange`), and the mode
decides whether committed-token logprobs are captured
(`ClusterModelFeaturePolicy.capturesLogprobs`). Gemma 4 has no tensor-parallel
batch quote, so its batch scope prices only the pipeline; a tensor-parallel
Gemma pair is therefore never offered a pipeline replacement, which would fail
after the drain (`DistributedAutomaticBatchPlanner.keepsEndpointFeatures`).
A replacement that fails after release (the host restores the previous setup)
is remembered for that setup and width: it is not proposed again until a hold
passes, 2 minutes doubling on each repeat up to 30 minutes, while a different
setup is tried at once (`DistributedAutomaticBatchFailures`).

Every refused width logs one line, `cluster.batch_replan refused lanes=N`, in
the preview and in the post-release recheck
(`DistributedAutomaticBatchPlanner.refusalFields`). Its fields are `phase`
(`preview` or `post_release`), `reason` (`not_now`, `not_possible`,
`outside_gpu_working_set`, `not_accepted`, `no_setup`, `no_placement` or
`endpoint_features`, which also names `running_mode`),
`requested_lanes`, `previous_lanes`, `require_now`, `credits_incumbent_weights`,
`mode`, `tensor_shares` and, for each rank N, `rankN_need_bytes`,
`rankN_load_need_bytes`, `rankN_request_need_bytes`,
`rankN_admissible_now_bytes`, `rankN_short_bytes` (need minus admissible-now,
never negative), `rankN_weights_bytes`, `rankN_fit` and `rankN_device`.
Existing per-request
admission and LOAD safeguards remain authoritative. GLM, private-image and
coordinator-installed native-member sessions do not use this
automatic policy. A Gemma 4 pipeline, coordinator-installed or local, starts at
the width its setup saved with serial prefill, else at one lane: a guided
setup keeps the one-chunk lookahead and saves none
([Gemma pipeline lanes](#gemma-pipeline-lanes)). On a local pair this policy
can still widen it. Explicit diagnostic mode or lane settings retain their
choice.

A stage's resident prefix tier takes half the room that LOAD measures beside
its quote, in 256 MiB steps, up to a ceiling of a thirty-second of the Mac's
memory (`QwenStagePrefixCache.budget(roomBytes:maximumBytes:)`, and the idle
refresh `refreshBudget`). The ceiling is the Mac's own: `maximumBytes`
defaults to it.

Automatic replacement reads the installed plan helper's device profile and the
current pair's recorded keyed-link costs and served-request history. It uses
the same measurement readers as initial placement, so a supported TP batch
candidate can compete on measured costs instead of being dropped as unmeasured.
Every reader of this Mac's profile (`ClusterLocalDeviceProfile`: the setup's own
report, which answers the other Mac's update check and plans, a plan made here,
and this replacement) reads memory now but measures the model-free speed index
(`darkbloom-cluster-plan device --json --index`, about a second of GPU work)
only while no model is loaded on the Mac: no cluster worker runs there, and the
cluster service runs neither its part nor its solo server
(`ClusterService.modelLoaded`). Otherwise the index the Mac last measured stands
in, for the chip and OS build it was measured on (`ClusterDeviceIndexRecord`,
owner-only `~/.darkbloom/cluster/device-index.json`), or none. The control
leader's update check reached a serving member every 60 s
(`ClusterService.checkForUpdate`), and that member's report ran the benchmark on
its GPU each time, beside its model; a replacement is always previewed while the
running owner serves. The re-plan after an update stops both parts first, so its
profiles measure the index again.
Absent, stale, malformed or non-private link history keeps the existing
unmeasured fallback. Link records bind the unordered member pair, keyed probe
and existing 30-day freshness limit; the pair's last eight are kept and planned
on as their median ([link probe history](#link-probe-history-and-tensor-parallel-visibility)).
Served records bind the model, mode, cut,
member order and each rank's worker build, and exclude cached or concurrent
requests; a replacement uses only the records its pinned worker builds served
([served speed records](#served-speed-records-and-worker-builds)). They do not
carry artifact or backend pins. This restores the ordinary planning
contract, not stronger performance provenance. It does not force TP, assume
a batching speedup, or replace full-profile and live LOAD memory checks.

GPT-OSS and MiMo use a separate `ClusterPlacementBatchQuote` from the native
`batch-scope` metadata helper. It binds the exact width, original chunk and full
listener prompt/output limits. `ClusterPlacementBatchBudget` retains each
lane's whole request allowance; GPT-OSS includes page/COW/gather and selected
prefill charges, while MiMo adds its page supplement and host histories to the
whole existing state budget. Shared native and host decode workspace is charged
once beside all lanes. The quote takes conservative maxima across admitted
nonempty stage cuts and covers the whole-model layer-state floor; it never
changes singleton layout/request-scope results or discounts LOAD/transient
reserves. A changed or derived chunk cannot reuse it. Native arithmetic,
paged-path qualification and useful throughput remain independent gates.

A Qwen TP row's `ClusterPlacementTensorBatchQuote` comes from `tensor-batch-scope`,
priced by that row's own geometry (per-rank KV heads, recurrent state and, for a
routed-expert row, the packed MoE payload's source partials).
`ClusterPlacementArtifact.requestedTensorBatchQuote` validates the canonical
stored tensor headers and reuses `QwenTensorParallelBatchBudget.derive` at the
memory plan's full LOAD context and maximum frame, even for a short reference
request. For Qwen3.8 27B that is the standard request, not its advertised
262,144-token context ([native context](#qwen27-tensor-parallel-native-context)).
The TP floor includes all lanes, retained and temporary projection constants,
shared fusion/prefill/decode work, page-pool slack and eight separately bounded
sealed collective frames. The quote also carries `rankQuotes`: what each rank of
every supported split reserves at LOAD (see the rank ledger below). Under a split
it quotes, the planner charges each rank its own figure and that rank's share of
every lane's state, not the whole-model every-rank charge. Otherwise it takes the
maximum of the whole-model reservation and its existing estimate. Either way it
adds loading headroom once. Vision
residency stays additive; per-request media work retains its own native gates.
Pipeline pricing stays independent. Missing or incompatible TP quotes never
make TP eligible for batch placement, and no width multiplies a rate estimate.

Sources: `libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterPlacementTensorBatchQuote.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Placement/ClusterPlacementTensorBatchBudget.swift`,
and `provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/DistributedAutomaticBatchPlanner.swift`.

Planning changes no setup. If the queue empties before a valid proposal returns,
`DistributedLocalServer` keeps that metadata-only intent eligible for at most
30 seconds on the same serving generation. The next real queued pressure may
consume it once, before the planner cooldown; idle requests never trigger its
factory. Expired, stale-generation or unhelpful proposals are discarded before
use, and teardown clears them. Cancellation and every queue ticket retain their
original behavior. No native owner or HTTP response is retained by the proposal.

The HTTP host first drains acquired work and proves
both native owners and its bridge released. The deferred factory resamples
memory, adopts compatible immutable setups over the authenticated pair control
link, waits for the follower's exact launched setup digest, and prepares a fresh
session. The supervisor keeps the same leader listener only after checking its
process incarnation, both setup identities and empty device journal. A bounded
handoff record defers a setup-publication or compensation race for at most 60
seconds; it grants no worker ownership. A failed candidate is fully retired
before exact previous-setup rollback can prepare another session. Unrelated
operator changes are never overwritten.

Queued requests retain their original absolute deadlines and may expire during
planning or loading. The policy grows capacity without idle scale-down; it does
not infer batch throughput by multiplying a singleton prediction. Initial-mode
cost calibration and full-artifact throughput qualification remain separate
from this lifecycle and memory policy. Sources:
`provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/DistributedAutomaticBatchFactory.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/DistributedAutomaticBatchPlanner.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterAutomaticSetupHandoff.swift`,
and `libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterPlacementBatchScope.swift`.

## Cluster setup presentation

`ClusterOnboardingDriver` presents connection, pairing, model choice and
startup (with its test response) as four steps. Its pairing step shows the
code and its question but not the other Mac's hardware and boot posture
(`ClusterOnboardingPairing.handle`); `darkbloom cluster pair` shows that
posture as the other Mac's own report (`ClusterPairingTerminal.reportedPosture`):
its attestation proves possession of the key it pairs with, not where the key
lives ([pairing](security/encryption.md#two-mac-cluster-experimental)).
Completion requires the test response to
succeed; a failed response retains the saved setup for a later retry. After
the test response succeeds, the control leader registers the pair with the
coordinator when the coordinator serves a cluster approval for this pair
(`ClusterOnboardingDriver.register`, control operation `register`). Both parts
then run as coordinator-paired members
(`ClusterService.Settings.memberArguments`), which have no local API. Both
members registered (`ClusterOnboardingReady.offered`,
`OnboardingLive.offeredReadiness`) is not serving: the driver then waits
(`ClusterOnboardingDriver.awaitPairServing`, operation `pairServing`) until the
plan's rank 0 part reports its pair slot published, which needs both ranks
loaded and the warm-up request answered. That part writes its pair's progress
to its log (`ClusterOnboardingPairReport`, written by
`ProviderLoop.reportPair`); its cluster service publishes the latest line with
the member's App Attest authorization and this Mac's Darkbloom login
(`ClusterServiceStatus.Child.pair`, `Child.appAttest`, `loggedIn`). In a release
build, a member part serves Darkbloom traffic only under the cluster service that
launchd runs (`ServiceLaunchCheck`): a service kept only for the setup window's
session, when launchd could not take the login agent, says so in its log
(`OnboardingLive.sessionServiceReason`). A start that
does not serve, the restart after the registration included, ends on its reason
(`ClusterOnboardingNotServing`, `OnboardingLive.pairLook`) and the driver's
choices (`ClusterOnboardingDriver.finishStart`); it never says Done. A Mac
without a login is named before the Start step
(`ClusterOnboardingDriver.checkLogins`). The Start step opens with
`ClusterOnboardingDriver.startNotice`; the waits draw one live row per Mac
(`ClusterOnboardingLoadRows`, `ClusterOnboardingConsole.workingRows`), and the
setup ends with the outcome block (`ClusterOnboardingConsole.result`,
`ClusterOnboardingReady.outcome`). The other Mac's `darkbloom cluster` shows the
same block from the status line (`ClusterOnboardingNotServing.statusLine`,
`ClusterOnboardingDriver.showOutcome`). A member without App Attest is what the
pair waits for while its part is new: the coordinator's first trust status for
a part carries none, and the authorization lands about a minute after the part
registers. Until a Mac's part has run `ClusterOnboardingAppleCheck.slowSeconds`
(2 minutes) without one, the status line's reason is the wait's own words,
"checking both Macs with Apple" or the one Mac
(`ClusterOnboardingAppleCheck.look`, `ClusterOnboardingPairWait.words`), which
every reader takes as progress (`ClusterOnboardingPairWait.isProgress`): loading
in `cluster status` on both Macs, and "Checking …" on the Mac that joined
(`ClusterOnboardingDriver.offeredWaitingWords`). Only the leading Mac's look
decides it. The warning `ClusterOnboardingNotServing.notVerified` names a Mac
once that wait is over, at once when its local key-generation safeguard holds
it back, with that safeguard's end
(`ClusterServiceStatus.Child.appAttestRetryAt`, read from the daemon state's
`AppAttestKeyState.generationBlockedUntil`), and for a part whose age isn't
known (`ClusterOnboardingAppleCheck.Mac.warns`). While the pair serves Both, me
first, the leading Mac's status adds the owner's pause under its serving line,
read once per status from the state file of its part when that part runs rank 0
(`OnboardingLive.pauseLines`, words from `MeFirstWords.pairLines`, said from now
in that Mac's clock): the Mac that follows shows it from that status, with
nothing more on the link or the heartbeat, and nothing per request.
How the approval is fetched, matched,
checked on each Mac and saved:
[coordinator-paired member](../reference/configuration.md#coordinator-paired-member).
The control leader checks the approval again under the command lock
(`ClusterService.checkApproval`) and checks a save against its own files
before any part stops (`ClusterApprovalSync.apply`). It compares the other
Mac's approval only when that Mac reports one
(`ClusterApprovalCheck.peerApprovalID`). A check that could not act (the
command lock busy, or a change that would stop a serving pair while the other
Mac doesn't answer) is tried again a minute on and is not the service run's
check yet, so a pair that isn't offered asks the coordinator again then
(`checkApproval`'s `skipped`). It counts the quick ends of a part
only from that part's own rank-log lines (`ClusterService.lastError(in:from:)`).
A refusal because the saved setup no longer matches the approval names each
pin that differs, with both values (`ClusterNativeMemberAttachment.differences`).
The leader keeps the refused approval beside its note (`approvalRefused`), and
the other Mac clears a refusal note of its own once it saves the leader's
approval (`ClusterApprovalSync.clearRefusalNote`).
`OnboardingLive` uses fresh peer display facts only while their authenticated
member identity matches the current pairing. These labels do not rewrite saved
serving intent or change model eligibility and placement. See the
[guided two-Mac setup](../provider/two-mac-cluster.md) for operator steps.

Lines name the two Macs for the screen that shows them
(`ClusterOnboardingMacName`): "this Mac" and "the other Mac", with the hardware
name ("the other Mac (<hardware name>)") where a line must tell them apart,
because two Macs of one kind share it; only this Mac's own screen adds the name
System Settings gives it ("This Mac (Studio A) leads",
`ClusterOnboardingDriver.thisMac`). The leader words an
answer to a command the other Mac forwarded for that Mac's screen
(`OnboardingLive.answeringForwarded`, `here`, `there`), and the cluster
service names members the same way in its control lines and refusals
(`ClusterOnboardingMacName.names`). The deployment line, recorded for both Macs
with hardware names, is no longer on the screens, which say one serving line
(`ClusterOnboardingReady.summary`, `ClusterOnboardingDriver.servesWords`). The Mac that joins asks
nothing more once paired, also for `darkbloom cluster local`
(`ClusterOnboardingDriver.joinedLocalLine`): it follows the leader's start from the cluster status
over the cable and ends with the same ✓/✗ block, bounded like the leader's start
(`ClusterOnboardingDriver.followStart`, `ClusterOnboardingFollowTiming`).

- **What it waits on.** The leading Mac's screen records each step it waits on in its setup record
  (`OnboardingLive.publishStep`, `ClusterSetupRecord.onboardingStep`, `ClusterOnboardingLeaderStepMark`). Its status
  reply carries that step (`ClusterControlReply.step`, `ClusterOnboardingLeaderStep`). A step counts only while that
  screen's process runs; a refusal counts for 30 minutes after it was set, because the screen ends with it. A reply
  from an older build has no step, and the Mac that joins keeps the general words.
- **The live line.** The Mac that joins says each step once and shows a live line fitted to the window's current
  width (`ClusterOnboardingDriver.followWaitingLine`). The terminal reads that width at each redraw and climbs back
  over the rows a reflowed window shows (`ClusterOnboardingTerminal.climb`), so a redraw never leaves a wrapped copy
  behind.
- **The mode question's lines.** Each mode's line is asked for its text again at every draw, for the room a row has
  then (`ClusterOnboardingDriver.modeLine(_:recommended:room:)`, `ClusterOnboardingTerminal.chooseFitting`), and the
  list draws again within about 100 ms of a resize. Too wide, a line drops the split, then what each Mac does, then
  the long words. The mode's name and how many requests it serves at once are never cut; at 40 columns they take two
  rows. Plain output prints each whole line.
- **How the wait ends.** A refusal ends the wait at once with the leader's ✗ (`followRefused`; different builds:
  `differentBuildsLines`). Running out of time ends it with a ✗ and next steps (`notStartedReason`,
  `notStartedLines`). A stop someone asked for ends it at once with the leading Mac's line (`ClusterOnboardingStopped`):
  `darkbloom cluster stop` on either Mac, and `darkbloom stop` or `restart` once the pair runs (before that, `darkbloom
  stop` stops only what runs on its own Mac). The leading Mac runs each such stop (`OnboardingLive.stop`) and counts it
  in its setup record, in the same write as the stopped intent (`ClusterSetupRecord.stopsAsked`,
  `OnboardingLive.recordStop`); the start's own stops (a model change, the registration's restart) and the cluster
  service's don't count. Its status reply carries the count (`ClusterControlReply.stopsAsked`, 0 before the first; nil
  from an older build, which an older Mac ignores). The start begins at its first step on the leading Mac, the model's
  transfer or the start itself (`ClusterOnboardingLeaderStep.startBegun`); that step carries the count read then
  (`ClusterOnboardingLeaderStep.stopsBefore`), so both Macs compare with the same number. The Mac that joins ends once
  it grew (`ClusterOnboardingFollowedStop`; a look that read no count tells nothing), and so does the leading Mac: in
  the model's download or copy (what arrived stays, and the next start goes on from there), in its waits for the
  parts and for the coordinator (`ClusterOnboardingDriver.endsOnStopAsked`, asked about once a second off the console's
  thread, `ClusterOnboardingLooker`), at its test, and before both Macs start (`startBothMacs`, also when the same start
  goes on after the single-Mac or version question). The leading Mac compares the count again under the command lock
  its start takes (`OnboardingLive.localServe(unlessStoppedSince:)`, `ClusterControlRequest.stopsBefore`), so a stop
  that took the lock first is never undone, and its registration neither registers nor starts again a pair stopped
  since its start (`OnboardingLive.localRegister`). Retry after a ✗ is a new start. The status' words never tell
  a stop: it reads "Stopped" until both parts start, so through a whole download or copy of the model, and again while
  the registration restarts them. 0.10.9 to 0.10.12 took "Stopped" held 20 s for a stop on the Mac that joins (an
  external pair's said it 20 s into a download, 2026-11-12), and the saved start turned off for one in the leading
  Mac's coordinator wait, which the cluster service's own restarts turn off too.
- **The leader's own Local Network wait** has a bound too (`ClusterOnboardingOperations.localNetworkWaitSeconds`,
  `localNetworkOffLines`).

Serving through Darkbloom, the
leader's start asks the coordinator after its test whether to offer the pair; until it has, the setup record
says so (`ClusterSetupRecord.registrationPendingPID` and `registrationPendingStarted`, set only by the screen's
start, `OnboardingLive.markRegistrationPending`, never by `serve` alone as `darkbloom start` and `restart` run
it; cleared by `localRegister`, a failed test or a stop; honoured only while that start's process runs, the same
process by its start time) and the leader's status says a start line, "checking with Darkbloom before it offers
the pair" (`ClusterOnboardingReady.offerPendingLine`), which the Mac that joins follows as a start not yet over
and no screen shows as ✓. Every screen start, Only me too, marks itself
the same way until its test is answered (locally the status says `ClusterOnboardingReady.testingLine`, never
"checking with Darkbloom") and publishes that test's outcome, compare-and-set on the mark's pid and start time
(`OnboardingLive.settleTest`): a pass as `ClusterSetupRecord.startTestPassed`, the time under the serving line
(`ClusterOnboardingReady.startTestPassedLine`); a failure as `startTestFailure`, under the not-serving line
(`testFailedNote`, or `localTestFailedNote` locally). The Mac that joins ends with that outcome and sends no test
of its own (`ClusterOnboardingDriver.followServed`, `followTestFailed`). Tests that aren't a start's (the serving
model's test, its Retry, the scope switch's, a re-test) publish too, through the record's normal update and never
while a start's mark is live: a pass as `startTestPassed`, a failure as `ClusterSetupRecord.lastTestFailure` under
`ClusterOnboardingReady.lastTestFailedNote`, so the status shows the leading Mac's latest test
(`OnboardingLive.outcomeLines`). The next start or serve, a scope switch (`OnboardingLive.savingScope`) and a stop
clear all three, and a pass clears a failure. Each stage of the start has the whole bound
(`ClusterOnboardingDriver.followStage`). So with both Macs on this build a late offer never gives it an early ✓:
offered, it waits on the pair as the leader does (`pairServing`). With a leader on an older build, the joining Mac
may show ✓ before Darkbloom accepts the pair, and it tests the pair itself. The model list keeps one line per
artifact and name (`OnboardingLive.presentedChoices`): a choice that cannot be
served is left out when another offers the same digests under the same name,
and an artifact this build serves is never called unsupported for a copy the
worker does not take (`ClusterSetupPlanning.copyNotTaken`).

Every choice goes through one console call (`ClusterOnboardingConsole.choose`):
on a color terminal a list moved with ↑↓ and taken with enter that folds to the
chosen line (`ClusterOnboardingTerminal.pick`), elsewhere numbered lines and one
key read the same way on every console (`ClusterOnboardingChoice.match`), so the
plain transcript stays byte for byte the same on a terminal and a pipe. q or a
lone escape cancels any list, and a key that sends a sequence (an arrow) reads
as no key, so it never stops a wait (`ClusterOnboardingTerminal.key`). The
setup's list holds only models the owner approved for clusters
(`ClusterOnboardingModelChoice.validated`, `listed`; `OnboardingLive.approved`
against `ClusterPublicModels.declared`); an older leader's choices carry no
such field and are listed as they come. A member's `darkbloom cluster` shows
the status and where to manage the cluster, with a list only to set up a cable
port that is not set up yet (`ClusterOnboardingDriver.member`, `fixPortItem`);
the leader's is the pair's model list, as `darkbloom start`'s picker, with a line to switch how it serves and one to start over (`ClusterOnboardingDriver.pairScreen`).
A model's list line is its name, its size and the split's marker ("tensor
parallel" or "pipeline", `ClusterOnboardingDeployment.splitMarker`), then
"copy" or "download" when it must reach a Mac first
(`ClusterOnboardingModelChoice.listLine`); its shares, speed and
tensor-parallel note are planned and carried but not said. The serving lines
mark the running plan's split the same way after the model ("Serving … (pipeline)
at …", `ClusterOnboardingReady.summary`, from the setup each Mac saved). Every copy
of a missing model is a list as well, a short one with its predicted time
(`ClusterOnboardingDriver.provision`). The public-traffic line
(`ClusterOnboardingModelChoice.publicTraffic`) is said only for a private image
candidate; a serving line on the leader's API ends "(local only)"
(`ClusterOnboardingDriver.servesWords`): such a pair is never offered, so no line
says it earns through Darkbloom, and one set to serve through Darkbloom says
`not offered to Darkbloom (<why>)` instead (`OnboardingLive.notOfferedLines`). When the other Mac does not
answer over the cable, the leader asks **Try again** or **Cancel**
(`chooseAndServe`).

The Mac the cluster was set up on leads. `LiveContext.plan` makes that Mac every
plan's rank 0, whichever Mac plans (`ClusterControlDerivation.planLeader`, from
the pairing's leader pin), the cluster service's re-plans on the control leader
included (after an update or a memory refusal), so a pair the joined Mac led
moves back at its next plan and the derived leadership (rank 0 of the adopted
plan) stays on the set-up Mac; when that Mac is not one of the plan's members
(no record, or one of an earlier pairing), the Mac planning takes rank 0, as
before. Before a plan exists derivation
prefers it among the members present (`ClusterControlDerivation.derive`,
`preferred`; `ClusterControlNode.preferredLeader`, from the pairing's leader
pin). A Mac that is away never leads, so failover is unchanged.

macOS's permissions are asked at stated moments
(`ClusterOnboardingDriver.allowLocalNetwork`), and Connect's first line asks for
both ("Allow macOS permissions.",
`ClusterOnboardingDriver.approvalsLine`). The command probes Local Network
access in the Connect step (`ClusterLocalNetworkAccess.probe`: one datagram to
the cable's subnet broadcast, refused with `EHOSTUNREACH` until allowed). macOS
lets a command run from a terminal or over SSH through by itself (TN3179), so
macOS asks only where the probe finds the cable blocked, naming the terminal app
or `sshd-keygen-wrapper` (`ClusterLocalNetworkAccess.commandApp`). The cluster
service, a launchd agent, probes as it starts, right after pairing, keeping each
outcome for the onboarding (`ClusterLocalNetworkAccess.startServiceProbe`,
`serviceState`). The onboarding waits for Allow until it comes or q, with no
time limit, and a service that reports nothing within `serviceReportSeconds`
(10 s) gets the prompt's line as an "if" (`localNetworkMaybeLine`); over SSH
(`ClusterLocalNetworkAccess.overSSH`) the lines put the prompt on the Mac's own
screen. Where macOS shows no approval window for the cable's port, the
link setup's owner-only script runs with sudo in the same terminal
(`ClusterOnboardingLinkResult.manualScript`,
`ClusterLocalNetworkAccess.runLinkScriptWithSudo`), with the terminal in its
ordinary mode while sudo reads the password (`ClusterOnboardingConsole.suspended`).

A DevNet build is installed as `Darkbloom Dev.app`, and its CLI is
`darkbloom-dev`; a pen-test build is installed as `Darkbloom Pentest.app`, and
its CLI is `darkbloom-pentest`. Only a dev or staging build opens an SSH route
to the other Mac of a pair, and only in a process started with
`DARKBLOOM_CLUSTER_DEVELOPER_SSH=1` (the developer harness); a production or
pen-test build never does (`DistributedInstalledDeveloperSSH`,
`BuildEnvironment.keepsProductionServingRules`). A saved setup accepts a space in its installed paths
(`ClusterConfigurationSyntax.installedPath`). The orphan sweep, the teardown
check and `cancel-all` know an owner by the CLI name of each build environment
(`ClusterOrphanReaper.ownerExecutableNames`). The cluster service stop knows
the service by this build's CLI name (`ClusterService.isClusterService`).
Every command a build prints for a pair names its CLI: the name starts as this
build's (`ClusterOnboardingCommand.name`, from `BuildEnvironment.current.cliName`;
checks that compile the screens without the package set theirs with `use`), the
pair commands and the live operations read it (`ClusterPairSummary.cli`,
`OnboardingLive.cli`), and ProviderCore's texts are named with it
(`ClusterOnboardingCommand.named`). Every line that names the app as macOS
lists it under Local Network or in its firewall reads `ClusterService.appName`
(`BuildEnvironment.current.appDisplayName`): the screens (through
`ClusterOnboardingCommand.app`, including the pairing hint's firewall line and
the line that asks to pair again after a reinstall) and the link follower's
refusal.

Each build keeps its own cluster state, in its own folders (`ClusterUserPaths`,
from `BuildEnvironment.installDirectory` and `configDirectory`): the pairing
store, the setup and service folder (the service's lock, pid, status, update
request and logs, the screens' transcripts), the device folder (lease, journal,
link records, the prefix cache's key), the observability files and the saved
setups. Production's stay in `~/.darkbloom` and `~/.config/darkbloom`; DevNet's
are in `~/.darkbloom-dev` and `~/.config/darkbloom-dev`. The cluster service's
login job carries the build's prefix (`BuildEnvironment.clusterServiceLabelPrefix`),
and a build lists, replaces and removes only its own jobs
(`ClusterServiceAgentPlan.isOwnAgent`: a production-shaped job an older DevNet
build wrote is DevNet's by its program). The per-user locks are named after the
build's CLI (`ClusterConsoleInstanceLock.lockFileName`), the pair's prefix cache
is in the build's cache namespace (`ClusterPrefixCacheSettings.rootDirectoryName`),
and every port on the cable adds the build's `BuildEnvironment.clusterPortOffset`
(`ClusterCablePorts`). Two builds' pairs on the same Macs therefore never read,
stop or answer each other. A new local API that `darkbloom start` creates never
takes 8000 or the cable ports pairs pair and talk on, production's and this
build's own (`ClusterLocalServing.neverChosenPorts`,
`LocalSettings.neverChosenPorts`); its refusal names production's, 47420–47423,
as the owner's rule does (`ClusterLocalServing.pairPortsWords`). Their device leases and journals are separate, but
every build's device scope (a pair's owner session, a member's preparation, a
GLM calibration) also takes one lock all builds share
(`ClusterMachineDeviceLock`: `~/Library/Application Support/io.darkbloom.cluster/native-device.lock`,
flock only, in a folder no app or build owns; `ClusterUserPaths.machineDeviceLock`),
after its own lease. So one build's native session never runs on the GPU beside
another's, and the refusal names the other app. A build other than production's
also refuses while production serves here, so production wins by default
(`ClusterMachineDeviceLock.productionServingHere`, read only, never
production's locks): a serving process of production's own app runs
(`productionServing`: `darkbloom start`, `cluster link-follower`, its worker
owner or its worker, run from production's folder, from the process table),
which covers production before 0.10.11 (it takes no lock), or production's
cluster service published within two minutes that its pair serves here
(`productionPairStatus`: its `service-status.json`, `serving` and `pairRunning`),
which covers the seconds production's part restarts (an update, a crash). A
fresh status it can't read or decode counts as serving (fail safe, said in the
refusal); no status, an old one, or one dated ahead of the clock doesn't. That
build's cluster service also steps a running part aside when production starts
serving (both start at login, say): it fences the part's GPU work at once
(SIGUSR1 to the worker owners the part started, `ClusterService.fenceOwners`,
whose force-cancel hook ends each worker's requests and unloads it), then stops
the part. No model of such a build loads for single-Mac serving while
production serves here either (`ClusterGPUHold.productionServesHere`): both
slot owners (`ProviderLoop.ensureModelLoaded`, `StandaloneServer.ensureModelLoaded`)
refuse a cold load at its start, before any eviction, weight hash or load
reservation, as a transient 503, and `ModelContainerLoading.loadServingContainer`
refuses too, for any other caller; a model already loaded keeps serving. A
cluster member whose start is refused that way prints the refusal's `Error:`
line (which its cluster service waits on) and exits with
`ClusterMemberRunEnd.gpuHeldExitCode` (76, reserved for that alone: a source
check keeps every other path off it), so the developer `--always-on` supervisor
waits for the hold (`ClusterGPUHold.now`) instead of spending its restart
budget. The cluster service never starts its part
into a hold: `ClusterMachineDeviceLock.heldByAnotherBuild`
probes the lock shared and lets it go at once (a start at that moment retries
for up to 100 ms, `ClusterDeviceExclusion.machineLockTries`), and the part
waits (`ClusterOtherAppHold`), named in the status's `heldBack`. A part that
ended on the refusal never counts toward the local-only fallback
(`ClusterApprovalCheck.memberQuickEnds`), and the part starts on the first tick
after the hold ends, with its backoff and any approval set aside as failing
cleared (`blockerCleared`). Each
build's model copies stage under its own name in the store both share
(`ClusterModelStore.stagingPrefix`: production's `.darkbloom-incoming-<digest>`,
DevNet's `.darkbloom-incoming-dev-<digest>`), and a copy short of disk reclaims
only its own build's abandoned staging. They share the models, and the cable
port setup, which `darkbloom uninstall` keeps while the other build is
installed; `cluster link --remove` names another build whose link record still
holds the port and asks at a terminal (`ClusterLinkRepair.otherInstallsUsingCable`).
A port the other build set up is adopted with what its link record
says that setup changed (its bridge slot and the services it turned off), read
from that record and never written there
(`ClusterLinkRepair.Environment.otherInstallsIsolationEntries`), so the build
uninstalled last can still undo it all. Each
keeps its own cluster incident log, owned by `DarkbloomClusterRemote`
(`ClusterIncidentLog.defaultFile(installDirectory:install:)`): production's is
`~/.darkbloom/cluster/incidents.json`, DevNet's `~/.darkbloom-dev/cluster/incidents.dev.json`;
a corrupt one is kept beside it under its own name (`incidents.corrupt.json`,
`incidents.dev.corrupt.json`). Every
reader and writer opens this build's with
`ClusterIncidentLog.forThisInstall`. Each record also names the install that
wrote it (`ClusterIncident.install`), and a build reads only its own, counting
records without one as production's (`ClusterIncidentLog.install`). A
follower sends its status to the leader on the link edge once per interval
(`ClusterLinkStatusPublisher.defaultInterval = .seconds(2)`) while the edge is
connected, and none while it is down
(`libs/darkbloom-cluster/Sources/DarkbloomClusterRemote/ClusterLinkStatusExchange.swift`,
`ClusterLinkStatusPublisher`). A send may come up to a tenth of the interval
late, 100 ms at most (`min(nanoseconds / 10, 100_000_000)`), so a late send
never merges with the next one. The
leader's service log notes a following window's `status` requests once a minute
(`ClusterService.logsControl`). Each Mac's cluster service tells the other
whether it starts at login (`ClusterServiceStatus.startsAtLogin`: it runs under
its login agent's supervisor and that agent is installed,
`ClusterServiceAgent.startsAtLogin`). This Mac's own lines read it from its
running service when they are said, else from this run's service setup.

## Context

The unregistered `NemotronSuperLocalBridgeBuilder` assembles an installed Super
language tower through the native CBv2 factory after rechecking a pending LOAD
lease. `NemotronSuperLocalBinding` owns acquisition through engine retirement and
drains its own requests; the owner mints one `localTextBinding` and drains it in
`closeAfterDrain` before the image binding and bridge. It accepts pretokenized text only; media, tools, schemas
and client prompt-cache keys are rejected, and text prefix reuse runs only when the owner has a
checkpoint bank (below). The builder uses serial segmented paged KV (Super has
no contiguous storage), bounded calibrated prefill, and no MTP unless the
explicit opt-in below installs text speculation. The provider installs this owner only through the
[managed Super slot](#managed-nemotron-super-slot). `NemotronSuperLocalLoad` owns
the one-shot load transaction, checks the pinned config, reserves the
conservative SDK quote and preserves charges on native completion faults. `NemotronSuperPromptContract` renders the
pinned template with reference `apply_chat_template` semantics: request-order tool
schemas and tool-call arguments, Python `str`/`strip`/`json.dumps` filters, and the
processor's `<img>`, one `<image>` per feature, `</img>` expansion. It rejects
conflicting reasoning controls; `NemotronSuperRequestPlan` resolves those controls,
the shared tool-choice policy and the response-format instruction once per
request. A generated golden corpus pins rendered text and token IDs.
`NemotronSuperVisionSubmission` preserves causal attention and absent position
state when translating admitted SDK features. `NemotronSuperLocalOutput` applies the
reference `ultra_v3` reasoning split in `NemotronSuperReasoningChannel`, streams
reasoning and plain content, and withholds tool calls and JSON content until the
shared tool and response-format validators pass; output stays bounded. The
unregistered `runValidatedText` binding connects rendered tool/schema prompts
to withheld output validation after native retirement. It rejects truncation and
missing/error terminals. Causal vision submission is exercised by a synthetic
fixture through the real bridge, including RADIO/projector preparation, generation
and retirement; public media dispatch remains unwired. SDK fixtures compare
full-position and narrowed image logits, split prefill inside an image span and
exercise recurrent rollback with request isolation. These checks do not establish
full-checkpoint quality or speculative MTP support. Synthetic loopback HTTP tests exercise authentication, model listing, SSE, malformed input and restart through the actual Hummingbird server and native bridge; their weights and tokenizer are fixtures. The local builder wraps the
composite in `NemotronSuperRecurrentAdapter`, a serial causal adapter with explicit
scalar-cache-offset positioning. It rejects explicit position tensors, packed rows
and mismatched state/cache counts; the generic Nemotron type is not widened. Sources:
`provider-swift/Sources/ProviderCore/Inference/Vision/NemotronSuperVisionSubmission.swift`,
`provider-swift/Sources/ProviderCore/Inference/Streaming/NemotronSuperLocalOutput.swift`,
`provider-swift/Sources/ProviderCore/Inference/Streaming/NemotronSuperReasoningChannel.swift`,
`provider-swift/Sources/ProviderCore/Inference/Prompting/NemotronSuperRequestPlan.swift`.
Sources:
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalLoad.swift`,
`provider-swift/Sources/ProviderCore/Inference/Prompting/NemotronSuperPromptContract.swift`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalBridgeBuilder.swift`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/NemotronSuperLocalBinding.swift`.

The dedicated `NemotronSuperLocalImageBinding` is minted by that exact load
owner, holds its own media reservations (its prompt's KV pages are charged
like text's, by the engine's process-memory owner), and cancels/drains
through terminal retirement. Synthetic tests exercise image cancellation, reuse
and close. It does not manufacture a shared native lease; the managed slot's
chat route is its only production caller. The CPU `NemotronSuperImageDecode` sniffs PNG, JPEG, WebP, GIF or BMP content and
reproduces the reference loader's RGB8 conversion: PNG of every colour type and
bit depth is decoded in-process and matches Pillow exactly, while JPEG samples
come from ImageIO within test-enforced bounds. WebP, GIF (frame 0) and BMP
come from ImageIO (`NemotronSuperImageIORaster`), read without colour
management with alpha dropped. Container limits are checked
before any raster buffer exists, and the SDK resize is bitwise equal to CPU
PyTorch on the golden fixtures; see the
[image format reference](../reference/nemotron-super-image-formats.md).
Its quote alone is not admission. The exact-owner `runEncoded` boundary charges
ingress before JSON/base64/header inspection and media before decode. The media
charge adds the SDK's shape-derived tower and projector working-memory bound for
the largest image, which preparation evaluates one at a time; the global
activation reserve is unchanged. It only accepts inline base64 URIs under an
image media type, `data:image/<subtype>[;attribute=value]...;base64,` in any
case (`isInlineBase64Image`; `image/jpg` included), whose content selects the
format, and uses the owned tokenizer. Native input arrays are constructed in a separate retained,
fenced epoch before tower preparation. Synthetic RGB tests cover generation,
cancellation, busy rejection and release after task completion; loopback HTTP
tests serve PNG, JPEG, WebP, GIF and BMP variants through the tiny synthetic owner. Actual
tokenizer parity, RADIO peak workspace and full-checkpoint image qualification
remain required.

By default (`DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_IMAGES`; an off word turns
it off), an owner that serves at least three requests may admit two image
requests concurrently. Images
prepare one at a time through the evaluated native fence, then enter the same
engine for concurrent decode. Each image retains its full ingress, decoded
media, feature and tower-workspace reservation through native terminal
settlement; this switch supplies no extra memory credit or wider engine grant.
Two media rows leave at least one configured owner slot for text. A second
image whose full quote does not fit is still refused. An off word restores
0.10.12's single-media behavior below. A request whose only media is one
video takes one of the same two rows (`DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_VIDEO`,
on by default; an off word keeps a video exclusive with other media): its frames decode and its
tower runs on the serial preparation lane, and its full charge is reserved
before any frame decodes and held through settlement. A cancelled video keeps
the lane until the frame read still decoding on its reader's queue returns, so
the next preparation never starts a reader beside it. An admitted row that
waited for the lane rechecks its first-content budget before preparing.
A row waiting behind a lane that only such a read keeps is refused (`busy`)
after `NemotronSuperServingPolicy.videoReaderDrainWait`, with its charges back;
the lane stays with the read. A row that starts waiting for the lane is no
evidence of the owner's isolated pace from then on, even if it is cancelled
in the wait (`noteMediaLaneWait`), though the time counts in
`expectedMediaFirstChunk`, the stacked-wait history. Draining closes
admission, cancels every tracked image and video and waits for every cleanup.
A retained native fault quarantines the installation and fences its bridge.
Publishing the quarantine closes the bridge's submission commit in the same
step (`EngineV2RetainedFaultFence`, read by `canSubmitWithNativeOwner`), so a
row not yet committed, such as one prepared beside the faulting one, is
refused before the engine sees it.
`EngineV2Bridge.fenceAfterRetainedFault` then cancels every row committed
before, text included. The engine drops each at the first step boundary after
its cancellation is recorded; neither the hop to the bridge nor the sweep is
atomic with a boundary, so a committed row keeps stepping until its
cancellation lands (there is no fixed step bound from the fault). Stopping
every row at one boundary without retiring the installation needs an engine
operation the SDK does not have yet. The charges of each request whose
preparation had started stay with the quarantine; a request still waiting for
the lane gets its charges back.

The same binding serves one inline video as the only media of a request
(`data:video/mp4;base64,` or `data:video/quicktime;base64,`; by default two
media rows, images or one video each, on an owner serving three or more, else one
media request at a time). A request that arrives while the
owner's request, or
the binding's media request, has finished its answer and only its settlement
remains (native retirement, the media charge's release) waits up to
`NemotronSuperServingPolicy.finishingWait` (1 s) for it instead of a 429
`queue_full` (`NemotronSuperLocalBridgeBuilder.Owner.admitLocalRequest(waitingUpTo:stackedUntil:cancelled:)`,
`NemotronSuperLocalImageBinding.admit(sharesRows:stackedUntil:)`). The managed slot's owner
admits up to eight requests at once (`loadPlan`, halved by the load fit), so its
media requests meet the binding's two media rows (one for an exclusive media
request) before the owner's request limit. A media request that
arrives while the media request ahead of it is already streaming its answer
(its first chunk has passed; images end about 2 s later), at the binding, or at
a full single-request owner whose request is such an answer (a wider owner
leaves this wait to the binding), also waits, until
`NemotronSuperServingPolicy.stackedMediaWaitEnd`: at most `stackedMediaWait`
(3 s), and for a coordinator request only while its forwarded first-content
deadline still covers the owner's expected media first-chunk time (the longest
of its last `mediaFirstChunkSamples` (64), each measured from the image binding's
admission, so earlier waits do not inflate it, and never below
`minimumExpectedMediaFirstChunk` (6 s), so fast recent ones cannot shorten the
wait a slow image needs; `Owner.expectedMediaFirstChunk`) and
`stackedMediaWaitMargin`. A local request forwards no deadline and may wait the
whole bound. At the binding it waits only while the owner keeps a request
slot free besides its own (`Owner.hasFreeLocalAdmission`), so a waiting image
never takes the slot a text request would get. One request waits at a time and
takes the next admission before any newcomer; any other request, text
mid-answer included, is still refused at once. A waiting request reserves nothing, so the previous request's media
charge is released before it reserves, unless a frame read of that request's
video outlasts `NemotronSuperServingPolicy.videoReaderDrainWait` (below);
cancellation (a coordinator cancel or a local disconnect) ends the wait.

A coordinator request whose first content the owner's own measured pace
cannot deliver before its forwarded `first_content_budget_ms` is refused at
once with the typed pre-content refusal `deadline_unreachable`
(`PreContentDeadlineFailure`), which the coordinator re-routes to another Mac
within the same budget instead of this Mac spending the whole budget and the
request ending at its first-content timeout. The owner checks it once the
prompt is rendered, visual tokens included, before the media reservation,
tower or prefill (an image or video request's ingress quote, taken to read the
body, is released at once) (`Owner.admitFirstContent`,
`NemotronSuperFirstContentPace`). Its evidence comes only from coordinator
requests that ran alone (nothing else admitted from their admission to their
first chunk or end) with at least 8,192 prompt tokens, kept 15 minutes per
kind (text, images or a video): an answer's time to first chunk per prompt
token, and a miss's (a request the coordinator cancelled for its first-content
timeout, the cancel reason `first_chunk_timeout` or `late_content`, before any
first chunk) time from its admission to its forwarded deadline per prompt
token: a lower bound of its pace to within the network delay, since the
coordinator's timer runs on the same request-absolute deadline the forwarded
budget is cut from. Any other end is no evidence. For a request of one kind it
projects the fastest recent answer's
pace, raised to the lower bound of the two most recent misses once there are
two; a miss that a later, faster answer beat no longer counts, and a recent
answer at least as long that came within the time the request has left admits
it. Without evidence, and for every request that carries no forwarded budget
(local, own-machine and `cluster local` requests), nothing is refused, and such
requests are no evidence. An off word in
`DARKBLOOM_NEMOTRON_SUPER_FIRST_CONTENT_REFUSAL` (forwarded to the LaunchAgent)
starts every request, as 0.10.14 did. Under the ingress reservation `NemotronSuperVideoDecode.inspect`
runs the shared `MediaIngest.decodeVideo` checks (decoded bytes,
container, duration, coded frame size up to
`NemotronSuperServingPolicy.maximumVideoFramePixels` pixels in any shape),
admits only an H.264 or HEVC track (`NemotronSuperVideoDecode.admittedCodecs`),
then reads the compressed samples of the one video track as vLLM's OpenCV
loader reads FFmpeg's metadata: the sample count (at most
`NemotronSuperVideoDecode.maximumSourceFrames`, 36,000: ten minutes at 60 fps),
and the rate as that count over the summed sample durations; as in FFmpeg, the
last sample may have zero duration (no other may). The SDK's
`NemotronSuperVideoPreprocessing` samples 2 frames per second (at most 256,
`np.linspace` truncation), formats each tubelet's label and fixes one frame
grid of about 1,024 patches; grids above
`NemotronSuperServingPolicy.maximumVideoGridPatches` are refused. Every frame
up to the last sampled one is decoded, so a plan whose decoded frames hold
more than `NemotronSuperVideoDecode.maximumDecodedPixels` pixels (ten minutes
of 30 fps 1080p) is refused as well.
`NemotronSuperPromptContract.videoPrompt` renders the video in the template's
single media slot (the template renders a lone video exactly as a lone image,
but as plain `<video>` text) and tokenizes each label alone, later ones behind
their `\n`, as vLLM's `get_video_repl`; every tubelet then contributes its label,
`<img>`, one `<image>` per kept feature and `</img>`. EVS fixes the kept count,
`max(N, int(T * N * (1 - q)))` (`NemotronSuperVideoFeatures.retainedRows`), so
the prompt is admitted at its final length before any frame decodes. The whole
charge (`NemotronSuperLocalImageBinding.videoChargeBytes`: two encoded copies,
the decoder working set at the coded frame size, one batch of four tubelets'
frames and tower activation, its five-tubelet EVS scoring window at
`NemotronSuperServingPolicy.videoScoringBytesPerRow`, and three Float32 copies
of every projected row) is then reserved; its maximum,
`NemotronSuperServingPolicy.videoMediaChargeBytes`, stays below one largest
image's charge. As for images, a body over
`NemotronSuperServingPolicy.maximumEncodedBodyBytes` (40 MiB, which holds one
part at the shared 25 MiB inline-media cap as base64 and every body the
provider's transports deliver) returns `media_too_large`, a video prompt over
the context returns `invalid_request` (400, `promptExceedsContext`), and a
charge the shared budget cannot hold returns the media-memory 503. The owner lock covers
only the admission check while the video prompt is decoded and rendered.
`NemotronSuperVideoDecode.Frames` decodes the movie in order as the batch needs
frames: AVFoundation decodes every frame up to the last sampled one to BGRA,
each decoded frame must have the inspected size and row bytes within the
charge (`NemotronSuperVideoDecode.validateDecodedFrame`), and only the sampled
ones are copied to RGB8 (presentation order, the track's rotation applied) and
normalized with the image resize; an odd last frame repeats. Every read, and
the reader's one cancellation, runs in order on the reader's own serial queue
while the pulling thread waits for the sample, so the reader is never
cancelled during a read. Waiting on the decoder is bounded by
`NemotronSuperVideoDecode.decodeAllowance` (5 s, then 2 ms a frame and 4 ns a
coded pixel, at most `maximumDecodeAllowance`, 120 s). The per-frame and
per-pixel terms are 10 times what an idle M3 Ultra measured, but the 120 s cap
lowers the margin for the largest movies: 18,000 frames of 1,920 x 1,088 need
about 18.6 s on an idle M3 Ultra, so the cap is about 6.4 times that. When the
allowance is spent the
wait ends and the video is refused with `decodeAllowanceSpent`. The allowance
is wall time, so a loaded machine spends it faster than the decoder's work
alone. A spent allowance stops the reader; it is not a reader failure and is
not decoded again. Because the movie's work is already bounded by the plan's
decoded pixels, a spent allowance is this provider's fault: it refuses as a
retryable 503 (failure code `capacity`, error reason
`media_memory_unavailable`), so the coordinator can send the request to
another provider without a capacity strike or a budget clamp.
Cancelling the request, as the binding's `drain` does, ends the wait
at once. Either way the reader is cancelled once the read in progress
returns, and that read's sample is dropped. That read may still be decoding
a frame, so the request's ingress and media charges return only after it and
the cancellation have run on the reader's queue
(`NemotronSuperVideoDecode.ReaderQueue.afterQueuedReads`). The request's
cleanup, and so `drain`, waits for them at most
`NemotronSuperServingPolicy.videoReaderDrainWait` (1 s); a read still decoding
after that returns the charges when it ends, so the ledger keeps counting its
memory meanwhile, and the provider log says so in one fixed public warning
(`ProviderOperationalMessage.superVideoChargesHeldPastDrainWait`).
`NemotronSuperVideoFeatures.prepare` runs
`videoFeatures(normalizedFrames:)` over batches of `tubeletBatch` tubelets in
the installation's native setup, checking every evaluation with
`throwIfMLXFaulted`, and keeps only projected rows. When
`DARKBLOOM_NEMOTRON_SUPER_VIDEO_PRUNING` (default `0.5`, `0` keeps every row; a
malformed value fails the load before its LOAD claim) prunes anything, each
batch is scored with `NemotronSuperEVS.dissimilarity` behind the previous
batch's last tubelet, since a token scores only against the same position of
the previous tubelet; the host scores then select the kept rows, the same rows
EVS selects over the whole video. Each tubelet's kept rows are substituted
at its `<image>` run as a causal span with `mediaKind` `video`. A tubelet whose
rows were all pruned keeps its label and wrappers and has no span. A codec or
frame layout the route does not serve maps to `unsupported_media`, a video
above a frame, frame-count or decoded-pixel limit to `media_too_large`, and an
unreadable movie to `invalid_media`; a spent decode allowance maps to the
retryable 503. AVFoundation's
BGRA conversion differs from FFmpeg's at chroma edges, so frames are close to,
not equal to, the reference loader's.

Image and video requests take the same request plan as text
(`NemotronSuperRequestPlan`): the prompt renders the plan's messages, with the
tool-choice and response-format instructions, its declared tools and its
controls (`imagePromptTokens`, `videoPrompt`), the bridge runs the plan's
`bridgeRequest`, and `NemotronSuperLocalOutput` withholds and validates tool
calls and JSON answers as for text. So `response_format` (`json_object`,
`json_schema`), `tools`, `tool_choice` (auto, none, required, a named
function), `parallel_tool_calls` and `min_p: 0` are served with media, and
every control the text route refuses is refused with media in the same way
(`invalid_request`). Super therefore advertises `native_media_tools`
(`ToolChoiceEnforcementPolicy.advertisesNativeMediaTools`), and the coordinator
routes forced tool choice with media, and media in tool results, to it. It also
advertises `native_media_controls` (`advertisesNativeMediaControls`): a
coordinator with platform
[#729](https://github.com/Layr-Labs/darkbloom-platform/pull/729) (on platform
`dev`, not yet in production) sends a Super request with image or video and a
JSON response format or tools only to a Mac that advertises it
([`BuildNeedsNativeMediaControls`](https://github.com/Layr-Labs/darkbloom-platform/blob/820c2755a85b9a9e7b033ea488d2f8d53a0d57a6/coordinator/registry/native_media_tools.go)).
Without #729 such requests reach any Super Mac, and a Mac without this build
refuses them.
`NemotronSuperLocalImageBinding.encodedBody` keeps only the media rules. Each
refusal names its cause by its failure code (`SuperHTTPErrors.map`):

| Cause | Failure code |
|---|---|
| A request control, tool or prompt fault, a prompt with its visual tokens beyond the context, or rendered text (message, tool declaration, response-format instruction) that names `<image>` or `<video>` | `invalid_request` |
| A media label or source the route does not take, audio, a content part that is not text, image or video, more than 16 images, images with a video, a second video, an image encoding or geometry the decoder does not serve, a video codec, frame layout or frame geometry it does not serve | `unsupported_media` (`MediaIngest.MediaError.unsupportedMedia`) |
| An image above the byte, pixel or resize-workspace limit, a body above the owner's bound, a video above a frame, frame-count or decoded-pixel limit | `media_too_large` |
| Corrupt or truncated media | `invalid_media` |

SDK installation now holds resident plus bounded staging reservations across
sequential exclusive construction epochs. Completed fences release temporary
roots, while failed completion retains resident objects and charges. Header-derived
projection/expert-bank/image staging bounds and explicit backend allowance must
still be checked against full-model measured peak memory. Bundling the upstream
MTP tensors does not qualify execution.
The optional `NemotronSuperLocalImageHTTP` hook reuses the authenticated local
application and standard JSON/SSE framing and defaults to absent. It serves text
through the owner's `localTextBinding` and images through its image binding, admits
the owner's configured number of requests before it decodes the body or renders
the prompt, and refuses another with `queueFull` (429) before any response
starts. A response starts at the first generated chunk the output parser accepts,
even one it withholds, so a held answer's failed validation ends the stream with
an error. `NemotronSuperLocalLoad.localImageHTTP(templateBytes:)` builds
it over the transaction's own owner. Only the qualification runner installs it as
a hook; the managed slot serves the same route through `engine(body:hasMedia:cacheScope:)`.
`DARKBLOOM_NEMOTRON_SUPER_MAX_CONCURRENT` (default `1`) sets how many requests
the owner serves: `1` to `64` plain, `1` to `8` with rectangular speculation, one
with serial speculation. Above one the plain builder serves
`NemotronSuperRecurrentAdapter(_:maximumDecodeRows:decodeProducts:)` with
`.rowExact`, so concurrent requests decode in one `[B, 1]` step bit-identical to
their one-token decode. The hook admits that many requests and refuses the next
with 429.
`NemotronSuperLocalPrefill` fixes prompt scheduling: chunks of
`DARKBLOOM_NEMOTRON_SUPER_PREFILL_CHUNK` tokens (default 2,048, at most the
calibrated prefill limit), at most one prompt chunk per step beside every decode
or verify row, a step budget that holds a whole chunk plus those rows, and
four decode-only steps after each chunk while requests decode
(`NemotronSuperLocalPrefill.defaultDecodeStepsBetweenChunks`;
`DARKBLOOM_NEMOTRON_SUPER_DECODE_STEPS_BETWEEN_CHUNKS` sets 0 to 64 and is
forwarded to the launchd provider job). On an M5 Ultra four held steps raised a
decoder's rate during an 8K prefill from 5.8 to 16.3 tok/s and delayed the
prefilling request's first token by 15 to 26%; eight gave 24.7 tok/s for 33 to
52%. A step without decode rows is never held. A request's chunks are
therefore the same whether or not it is served alone. Because one chunk runs per
step, the prefill activation is one owner-wide lane in the shared budget,
reserved before the first request and released only after native retirement:
`NemotronHModel.prefillActivationBoundBytes(tokens:)` (the SDK's whole-chunk bound
measured on the full checkpoint) for the pinned checkpoint, the ModelOpt
workspace quote for synthetic fixtures. A lane that does not fit fails the load;
the pinned checkpoint's LOAD claim already holds it (below).
Each request's fixed bytes count, beyond the engine's recurrent generations
and any speculation charge, `requestWorkspaceBytes`: one
`NemotronSuperDecodeCharge` decode row, which the owner reserves for every
configured request (below). The builder refuses a KV grant that
cannot hold every configured request's fixed bytes plus the minimum KV with
`UnserviceableGrant`, which names the grant, the smallest serviceable grant and
the fixed bytes per request.
`NemotronSuperLocalPrefixCache` gives either owner exact text prefix reuse. By
default the managed slot keeps it as complete encrypted SSD checkpoints (see
below); `DARKBLOOM_PREFIX_CACHE_MEMORY=1` selects the resident bank instead.
For the pinned checkpoint
`NemotronSuperServingPolicy.defaultPrefixBankBytes` sizes the SDK's resident
recurrent checkpoint bank from the KV grant and the machine:
`serving = grant - admissionKVBytes(requests, speculates) - lane bound(chunk) - one image's media charge`,
`load = memory cap - activation reserve - LOAD bytes (installation, any head) - admissionKVBytes - lane bound`,
`bank = min(16 GiB, grant / 4, serving / 2, load / 2)` rounded down to 256 MiB,
and no bank below 1 GiB. The lane and media charges come from the same ledger
the grant describes, so half of what is left beside them stays free; the single
LOAD claim holds the installation, any head, the lane, the bank and the
requests' KV, so half of what the machine's cap leaves beside it stays free.
`grant / 4` is the engine's own bank ceiling when a re-slice shrinks the grant.
A lone slot (grant = fleet KV budget) gets 16 GiB for either owner on 192, 256
and 512 GiB; on 192 GiB the speculating owner's whole claim (110.0 GiB) and
activation reserve leave 60.8 GiB of the cap for other memory, on 128 GiB
(a 5.25 GiB bank) 13.9 GiB. `DARKBLOOM_CBV2_HYBRID_PREFIX_BYTES` overrides it, other checkpoints
keep `PrefixCachePolicy.hybridConfig`'s `min(1 GiB, grant / 8)`, and the bank
holds up to one entry per 256 MiB (at least 32). The managed slot's
`loadPlan` sizes the same bank from the same grant, requests and keys, turns
the switch on only when it is non-zero and adds it to the LOAD claim's KV
headroom. The backend clamps the KV grant to the physical memory of the
machine the load is sized for (the builder's `physicalBytes`, this Mac's by
default, which it passes to `prepareProductionBackend`) and carves the bank
from that grant before the grant check. The bank's whole budget is reserved in
the shared budget from before the first request until native retirement, like
the lane; a bank that does not fit fails the load and a retained native fault
keeps it charged. The adapter is built with `exactPrefixCheckpoints`, so checkpoints sit
only at multiples of the prefill chunk, where a restore continues a cold prefill
bit for bit; prompts shorter than one chunk restore nothing. Text requests are
then submitted with prefix caching on, partitioned by the request's cache scope
(the hook's single local scope, or the managed slot's authenticated tenant
scope). An image request with a cache scope is bound to an identity of its
evaluated features and spans (`EngineV2VisionPrefill.PreparedSubmission.hybridPrefixIdentity`),
hashed while its media charge still covers the copy, and reuses only within
that identity: the same images at the same positions in a later turn. Without
a scope it stays cold and never publishes. On the speculating owner
the target is built with `exactPrefixCheckpoints` too and each checkpoint also
holds the assistant's queued prompt history, so a restored request drafts from
the same history as a cold one.
`UnserviceableGrant.minimumGrantBytes` and the slot's re-slice floor include
the bank, so a larger bank also keeps a co-resident load from shrinking the
grant below it. A re-slice does not give the bank up: the engine only lowers
the bank's own limit to a quarter of the new grant and keeps entries pinned by
in-flight restores and captures, and the shared ledger holds the bank's whole
reservation until native retirement, so a floor without the bank would hand a
newcomer memory the bank still holds. Sources:
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalPrefixCache.swift`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalAdmission.swift`.

Super serves paged attention KV only: `NemotronSuperLocalKVBackend` always
selects the segmented native paged backend (the adapter declares
`supportsPagedKV` and `requiresNativePagedKV`; the pool takes the eight
attention layers' observed BF16 types). `DARKBLOOM_NEMOTRON_SUPER_KV_BACKEND`
unset or `paged` serves it; `contiguous` fails the load as no longer supported
(`contiguousUnsupported`) and any other value as malformed (`invalidBackend`).
The load transaction refuses either, and `DARKBLOOM_CBV2_PAGED_KV` disabling
paged KV (`pagedDisabled`; the fleet kill switch would otherwise degrade the
paged selection to contiguous), before its LOAD claim and installation. A paged
construction failure fails the load, and the builder retires a built bridge
whose storage is not paged and fails the load instead of serving it
(`storageNotPaged`). The
engine's process-memory owner charges pages and recurrent rows to the shared
budget as they materialize and the bridge reserves no request bytes, so the
owner reserves `requestWorkspaceBytes` for every configured request (the
decode rows) from before the first request until native retirement, like the
lane. The text prefix bank (`CBv2HybridPrefixCacheConfig.permitsPagedStorage`)
is carved from the paged grant, a donor's prompt KV is gathered into the
bank's own buffers on the engine queue before its pages return to the pool,
and an adopter writes that prefix into fresh pages with a `.direct` plan. A
paged backend with step-owned attention, a native binding or a page-sharing
index builds no bank, and the builder then fails the load
(`NemotronSuperLocalPrefixCache.Failure.unavailable`). Within paged storage,
batched rows, captured speculation windows and rollback stay exact; the gated
`NemotronSuperPagedLiveTests` hold paged logits to a contiguous reference arm,
which reduces differently, within a stated tolerance.
`NemotronSuperLocalMTP` installs text speculation only when
`DARKBLOOM_NEMOTRON_SUPER_MTP` is exactly `1` (the hook's default is off; the
managed slot's policy sets it). The load transaction
adds the embedded head's header-derived payload and loader construction allowance
to its single LOAD claim, loads the head in its own fenced construction epoch, and
the builder serves the SDK `NemotronSuperMTPAssistant`: greedy, up to the
configured requests per round, fixed depth (`DARKBLOOM_NEMOTRON_SUPER_MTP_DEPTH`,
`1` to `3`), a depth by the requests decoding in the step (a comma list; SDK
`CBv2MTPConfig.fixedDraftTokensByDecodeRows`) or `auto` (the engine's marginal
policy picks each step's depth). Verification
(`DARKBLOOM_NEMOTRON_SUPER_MTP_VERIFICATION`) defaults to `rectangular`:
`NemotronSuperMTPCaptureTarget` verifies the seed and drafts in one captured
target window, bit-identical per position to plain decode, and the engine commits
the Mamba state after the last accepted token and trims attention KV. `serial`
serves `NemotronSuperMTPTextTarget` with one ordinary target step per draft. The
shared production factory recognizes both targets like `NemotronSuperRecurrentAdapter`
(layer kinds, caches and the calibrated prefill bound).
The engine admits the assistant's bounded per-request charge (FP8 history, backlog,
every draft step's dense FP8 output head, the rectangular verify window and an
unmeasured 256 MiB backend scratch allowance) plus captured recurrent states before
allocation and holds them until retirement. On an owner with speculation each
image request runs target-only (SDK `CBv2RecurrentMTPRequestScopedMediaFallback`):
no draft, carry or assistant state, while text keeps speculating. Synthetic fixtures show
token-exact greedy output against the ordinary owner in both modes, forced
rejection rollback and cancellation; serial verification cannot beat plain
decode. On the full checkpoint (`scripts/nemotron-qualification/bench_serving.py`,
16 natural prompts, greedy, every output byte-identical to the plain owner's)
71–91% of drafts were accepted; aggregate tok/s against the plain owner was
57.0 / 32.5 at one client (depth 3), 65.0 / 50.7 at two and 78.4 / 67.2 at four
(depth 2) and 86.9 / 82.8 at eight (depth 1), hence the managed default
`3,2,2,2,1`. The M5 Ultra measured differently (384-token greedy and sampled
requests; per-request tok/s against target-only decode): +20% to +24% alone at
depth 3, a tie at two (depth 2: greedy +3%, sampled -4%), at four depth 1 within
2% where depth 2 costs 7% to 9%, and at eight depth 1 costs 13% to 15% of
aggregate. An M5 therefore defaults to `3,2,1,1,0`: five or more decoding
requests run target-only. Sources:
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalMTP.swift`.

### Nemotron Super logprobs

Super serves OpenAI `logprobs` and `top_logprobs` on text, image and video
requests. `NemotronSuperRequestPlan.topLogprobs` reads both from the raw body
(`EngineV2Translation.topLogprobs`: `logprobs: true` captures at least one
alternative) and the plan refuses `top_logprobs` outside 0 to 20. Entries leave
on an `EngineV2LogprobsChannel` the caller passes to the owner's chat route
(`NemotronSuperLocalImageHTTP.engine`, `NemotronSuperSlotOwner.chatEngine`);
both bindings refuse a logprobs request without one. The coordinator relay
passes the channel its frames loop splices. For a local `logprobs` body,
`LocalChatUploadResponder` creates one and splices entries into reasoning and
content frames with `ProviderLoop.injectLogprobs`. The owner chooses the
entries where its output is produced (`NemotronSuperCarriedLogprobs`): the
bindings append each token's entry to the owner's own channel, and the owner
hands the entries gathered so far to the caller's channel only when a chunk
shows reasoning or content, before that chunk's events leave. A stream's own
events decide; a complete response passes each chunk through a streaming split
of the request, so it carries the entries its stream would. The frames loop can
read the caller's channel at any time and still find only entries that a frame
showing text follows, so the entries a response carries never depend on the
frames loop's timing.

The contract matches vLLM and SGLang: `logprobs.content` has one entry per
generated token, in generation order, covering reasoning, answer and tool-call
tokens. Joined, the entry tokens spell the reasoning text and then the answer
text, not the answer alone; they also include the `</think>` marker that ends
the reasoning, which neither `reasoning_content` nor `content` shows. A
stream's reasoning chunks carry their tokens' entries and its content chunks
theirs. An entry rides the chunk that carries its token or a neighbouring one:
a token that renders nothing, such as the marker or a tool call's tokens, rides
the next chunk that shows text, and the frames loop drains whatever the owner
has handed over. Order and exactly-once are exact, so clients accumulate entries
across chunks. A complete response carries the same entries as one list. A
response that ends while reasoning (its `max_tokens` spent) carries an entry
for every token. Tokens that no shown text follows carry none, such as the stop
token that ends a `stop` finish. Super's tool-call tokens therefore lack
entries only in the rare case that nothing follows the call: its own call turns
end with a newline after `</tool_call>`, whose chunk carries the call's
entries. A held JSON answer, which shows only at the end, carries every entry
before it, the stop token's included. On the coordinator relay
`ProviderLoop.logprobsCoverReasoning` selects this contract for the Super owner
and GLM5-Next; other models attach entries to content chunks only.

A logprob row never drafts or verifies (`EngineLoopV2.mtpBasicEligible`). On a
target with the request-scoped fallback, `EngineLoopV2.mtpDraftBatchRows`
removes it from the draft cohort as it removes an image request, so the other
rows keep speculating while it decodes one ordinary target token per step; the
row-exact decode keeps every output exact. Synthetic fixtures check its tokens
and logprobs against the plain owner's and that a text row beside it still
speculates (`NemotronSuperMTPMediaFallbackTests`). On Super's row-exact
recurrent target every other row the engine cannot draft for (a `stop` string,
a repetition, frequency or presence penalty, `logit_bias`) leaves the draft
cohort the same way, so one such request no longer turns speculation off for
the whole step (`NemotronSuperMTPRequestControlsTests`). Sampled Super rows
speculate: the assistant's greedy proposals are accepted only where they equal
the token pre-sampled with the request's own sampler and seed (exact
target-prefix acceptance), so sampled output equals target-only sampling.
`NemotronSuperLocalMTPTests` checks both through the provider's local binding
and bridge against the plain owner's tokens.
Sources:
`provider-swift/Sources/ProviderCore/Server/LocalChatUploadResponder.swift`,
`provider-swift/Sources/ProviderCore/Inference/Streaming/NemotronSuperCarriedLogprobs.swift`,
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/EngineLoopV2+MTPPlanning.swift`.

### Managed Nemotron Super slot

The distribution is one manifest and one model installation: all 88 shards
include the embedded MTP head, alongside the tokenizer, processor and template
assets. There is no separate MTP download or manual assistant binding. The
Super manifest scanner also retains root `LICENSE.txt` and
`UPSTREAM_README.md` notices in the download and integrity aggregate; adding
these notices requires a new immutable artifact revision. Other model families'
integrity inventories are unchanged. Managed `auto` enables text speculation;
image and video requests automatically use the target-only path on that same owner.

The provider serves exactly one Super artifact, `NemotronSuperServingPolicy.modelID`
(`nvidia-nemotron-3.5-super`): the complete pinned NVIDIA NVFP4 checkpoint, embedded
MTP head included, discovered as described in the
[model registry](model-registry.md#nemotron-super-discovery). It has no
`ModelContainer`: its slot holds `ProviderModelContainer.nemotronSuper`, a
`NemotronSuperSlotOwner` over the load transaction and its chat route. Generic
factories (`ModelContainerLoading`, `EngineV2SlotFactory`), warm liveness
rebuilds, the MTP upgrade and the standalone server refuse it.

```mermaid
flowchart LR
    A["ensureModelLoaded<br/>gates + eviction"] --> B["re-slice gate<br/>grant for Super"]
    B --> C["NemotronSuperLocalLoad<br/>LOAD claim, pinned shards"]
    C --> D["owner: bridge, lane,<br/>grant check"]
    D --> E["slot installed<br/>survivors regrown"]
    F["coordinator / local<br/>chat request"] --> G["owner chat route<br/>pinned prompt, parsers"]
    G --> D
```

`ensureModelLoaded` runs its ordinary selection and Super's own eviction and
load gate (below), then hands the load to `ProviderLoop.loadNemotronSuperSlot`.
Under the re-slice gate, held until installation, `resliceShrinkingForNewcomer`
shrinks survivors and returns Super's grant; `NemotronSuperSlotLoader.pinnedCheckpoint`
opens every shard against its pin (`NemotronSuperCheckpoint`) and runs the
transaction. Its LOAD claim holds the installation's and (with speculation) the
head's resident payloads, and
`NemotronSuperServingPolicy.admissionKVBytes` of KV headroom: every configured
request's measured fixed bytes, rounded up (576 MiB with speculation, 512 MiB
plain, at any context), 2 GiB and any prefix bank, which the grant holds and
which never exceed it (`grantKVBytes`), and a speculating owner's round work
once (`speculativeOwnerBoundBytes`, below), which is reserved beside the grant
whatever its size. The grant itself must still hold every configured
request's fixed bytes and the minimum KV: a smaller co-resident grant serves
fewer requests, and one that cannot serve a single request fails the load
at publication (below). For the pinned checkpoint the same claim also holds
the prefill lane at its measured bound (`NemotronSuperLocalBridgeBuilder.pinnedOwnerShares`),
so one admission before any allocation covers everything the loaded owner keeps
and a load that cannot hold it is refused before a shard is read into memory.
A refused claim first returns MLX's cached buffers (once per load) and asks
again for the same configuration; a refusal alone only schedules the
reclaimer's flush. Before refusing, the transaction tries narrower
configurations in order
(`NemotronSuperLoadFit`): the same policy without the prefix bank, then half
the concurrent requests at a time down to one, then that request with
1,024-token prompt chunks (a 4.75 GiB lane instead of 8.5 GiB), each with
every measured bound (installation, head, the lane of its chunk, per-request
bytes, the round at the whole context). It builds the first one the gate
admits with `NemotronSuperLoadFit.admissionSlackBytes` (3 GiB) to spare
beside the claim: while the claim is held the process grows up to 2.6 GB past
the installation's quote, and a configuration admitted with 1.9 GB to spare
lost its admission after its weights were installed. If memory still drops
by more than the slack while the weights install (other applications
swapping), the owner build's memory refusal (`loadAdmissionLost`, or a refused
lane, decode rows, round or bank) does not retire the load: the transaction
keeps the installed weights and head, finishes that claim (its attempt is
marked `lostAfterInstallation`) and asks the gate for each next narrower
configuration's owner shares, KV floor and slack
(`NemotronSuperLoadFit.Claim.installedAskedWeightBytes`), failing with the
builder's last refusal when none fits. Super's claims keep no
OS reserve beyond that slack and the activation reserve
(`NemotronSuperLoadFit.systemReserveBytes`, in place of the provider's 10%
load reserve) unless the operator raised `memory_reserve_gb` above its 4 GiB
default, which then stays free whole. So the narrowest configuration loads
with `NemotronSuperLoadFit.minimumAvailableBytes` (85.6 GiB) available: its
80.6 GiB claim, the slack and the 2 GiB activation reserve. The default (eight
requests and a bank, about 99 GiB) needs about 104 GiB. Every attempt is
recorded (`fitAttempts`; the provider logs an owner narrower than planned,
the qualification runner's `load.fit` event lists each claim beside the
gate's terms).
Pre-accept (`fastAdmissionReject`), eviction and startup preload decide on
the same terms (`ProviderLoop+NemotronSuperAdmission`): the room the claim
would be admitted with (`GlobalKVCacheBudget.HeadroomSnapshot.loadClaimRemainingBytes`,
the ledger's own admission with Super's system reserve) against what each
configuration requires (`NemotronSuperLoadFit.Claim.requiredBytes`; for the
pinned checkpoint `pinnedRequirements`, the plan sized for a lone slot
first). On memory, pre-accept refuses only when evicting every idle model
cannot make room for the narrowest configuration. Eviction removes idle
models, least recently used first, until the room holds the widest
configuration such eviction can reach, so an idle model yields to the
planned owner rather than to a narrower one, and refuses without evicting
when not even the narrowest is reachable. A victim that takes work while its
unload suspends declines it, and eviction plans again from the models still
idle; the third decline refuses the load. Like the ordinary gate, eviction
first releases retained free KV segments and drops MLX's buffer cache once
(`releaseReclaimableMemoryForLoad`), before its first eviction or a refusal
with nothing idle, and counts those segments as reachable only until then:
segments still parked after the release never justify an eviction.
Pre-accept performs the same release and judges the room it leaves when
nothing is idle or only those segments could close the gap.
Startup preload, which never evicts, admits Super by the same room and
orders it by its planned requirement. The discovery footprint
(`estimated_memory_gb`) is the narrowest configuration's requirement itself,
89,750,767,136 bytes (83.6 GiB) on every Mac. Cold capacity quotes and the
coordinator's cold-load routing compare it and the load headroom with free
memory less the provider's load reserve (`free_for_load_gb`), so they stay
stricter than the provider's 85.6 GiB minimum (about 99.4 GiB available on
128 GB) until the platform adopts a Super-specific rule.
The bridge reports the width it was built with, so capacity quotes route no
more concurrent work to it. A resident slot's image or video probe is quoted
against the ledger room its media reservation is admitted by
(`process_memory.remaining_bytes`), not the load gate's room.
The load's transient (`NemotronSuperLoadClaim`) is the larger of the
installation's staging with its 2 GiB backend allowance and the head's
construction allowance, and the claim adds only the part beyond that serving
room: the transaction returns each phase's freed buffers from MLX's cache
(synchronize, `clearCache`) before the head loads and before the builder
reserves the lane and bank, under the same rule as the shared budget's
reclaimer. When a retained or closing native owner forbids reclamation the
claim holds both transients beside the room, and a load whose reclamation turns
unsafe after installation fails.
Once the installation and head are resident (MLX usage), their share of the claim
is handed over to that live view, as the ordinary managed load does
(`reducePendingLoad`), and the builder hands the lane, round and bank shares to
their own reservations right before taking them, so no byte is counted twice.
The grant itself stays the engine's admission ceiling, re-sliced like every slot's; the
builder still refuses a grant that cannot serve every configured request with
`UnserviceableGrant`. After the post-build headroom guard the bridge is
registered and the slot installed. The lane, the decode rows and the
round sit in the shared budget beside the grant (only the bank is carved from
it), so the re-slice (`fleetKVBudgetBytes`) and the heartbeat clamp count them
as resident, like weights (`NemotronSuperSlotOwner.reservedBesideGrantBytes`):
the newcomer's re-slice counts the planned lane and round, and publication
re-slices every grant with the actual reservations, so Super's engine ceiling
and advertised token budget stay within what the ledger holds beside them.
The builder checked its configured requests against the grant with the
planned lane and round, so beside other models the published grant alone
can be too small for one request (`superGrantRefusal`); publication then
logs the refusal, unpublishes the slot, retires the owner and restores every
survivor's grant instead of keeping a loaded slot that serves nothing.

`NemotronSuperServingPolicy.loadPlan` sets the runtime policy: `mtp_mode` `auto`
or `on` installs rectangular speculation at depth `3,2,2,2,1` by decoding
requests, `3,2,1,1,0` on an M5 (`off` or `DARKBLOOM_CBV2_MTP=0`
serves the plain owner); eight requests unless `engine_v2_max_concurrent` or its
per-model entry is explicit, which then bounds it (at most eight with
speculation). The depth, verification, prefill chunk and decode-step keys above
keep an operator's value. Either owner's exact text prefix reuse is complete SSD
checkpoints, which take no grant; the resident bank is reserved only when the
operator sets `DARKBLOOM_PREFIX_CACHE_MEMORY=1`, and a cache kill switch turns
both off.

On NAX GPUs (M5 and later) prompt processing runs the routed NVFP4 experts
on dedicated NAX kernels behind one fused expert route
(`ModelOptNVFP4NAXExperts`) instead of the simdgroup grouped GEMM, and the
dense FP8 and NVFP4 projections decode their weights inside the NAX GEMM
(`ModelOptNAXDenseLinear`): the expert summation order differs from the
grouped GEMM, the teacher-forced accuracy does not
(`libs/mlx-swift-lm/docs/nemotron-super.md`).
Speculative rounds submit the verify window to the GPU every 12 blocks
(`DARKBLOOM_NEMOTRON_SUPER_MTP_WINDOW_SUBMIT`, `0` builds it whole) and run it
and the MTP head on Super's fused decode kernels row by row
(`DARKBLOOM_NEMOTRON_SUPER_MTP_FUSION=0` restores the op chains); neither
changes a token.

The slot serves and advertises its whole verified context, 262,144 tokens,
prompt plus output (`NemotronSuperServingPolicy.contextTokens`, equal to
`maximumContextTokens`, the most the builder and the image binding accept); the
qualification runner's `--max-context` can select less. The checkpoint's attention has no positional
encoding and its eight attention layers keep 8 KiB of BF16 KV per token,
which the engine's admission ledger reserves for each request by its own
length. Recurrent state, the decode row and the
prefill lane do not grow with the context: on the full checkpoint each
2,048-token chunk peaked 7.7 to 8.7 GB above the state held before it through
131,056 tokens, with finite logits throughout; the larger figures are first
chunks, which also allocate the whole prompt's KV slots (charged to the
request). The chunk's own transient, peak minus what it retains, measured
7.50 to 7.67 GB at every chunk of a 32,768-token prompt on contiguous and paged
KV, inside the 8.5 GiB lane (`NemotronHModel.prefillActivationBoundBytes`). The speculating
owner's assistant keeps state that grows with each request: its FP8 history
and decoded mirror, allocated once for the request's prompt plus `max_tokens`
and written in place. The SDK declares it as a per-token buffer
(`CBv2MTPSequenceScaledAllocationProviding`): EngineV2 prices it for each
request's reserved tokens through its auxiliary ledger, 1,536 bytes per token
beside the 8,192 of KV, with the projection's rounding slack in its fixed
bytes. The fixed per-request bytes are
533,401,365 whatever the configured context (measured; 2,450,016,143 while the
round work was charged to every request, 4.43 GB at 65,536 while the window
was charged up front); the plain owner's stay 516,253,712. Work of one round
exists once per owner, whatever the number of requests, and the builder
reserves it once as `mtp_round` before the first request: the draft steps the
depth table allows at its widest round, one prompt-history chunk, the backend
scratch, the verify window, the captured windows' recurrent generations and
the whole-history copies MLX may hold at once when a write cannot donate its
buffer (each speculating row once per draft step plus once, every other
request once, each at the configured sequence bound). For the default table,
eight requests and 65,536 tokens that is 4,935,449,637 bytes (measured);
`speculativeOwnerBoundBytes` estimates it for the LOAD claim from the engine's
own counts for the depth table in effect (5.03 GB here; less when the table
drafts less at a width) and the builder refuses the build when the exact
reservation does not fit. At the served 262,144 tokens only the history
copies grow (16 for the default table and eight requests, 1,536 bytes per
token each), to 9,865,003,008 bytes (estimate; the engine reserved 9,767,287,845
on the full checkpoint). With the round reserved once, eight speculating requests need a 6.7 GB
minimum grant with a 1 GiB bank (22.8 GB before), and the full checkpoint's
decode-window peak above idle at 131,041 prompt tokens fell from 3.80 to
2.36 GB. Long prompts are slow and recall degrades with length: a
130,058-token prompt takes 5.4 minutes to its first token, and whole-document
recall degrades beyond about 32K tokens. The slot still serves the whole
window; whether a long prompt's prefill time suits a request is the
coordinator's routing decision, not a provider cap. On the default owner (paged KV,
prefix bank, MTP) a 258,036-token needle through the managed local API
returned its passphrase exactly in 888.8 s (2026-10-21, M3 Ultra).

Coordinator requests on the slot (`ProviderLoop+InferenceHandler`) and unified
local-endpoint chat completions (`NemotronSuperLocalEndpointEngine`) run on the
owner's chat route, not the generic engine: the pinned prompt contract, reasoning
channel, tool and structured-output validation, cancellation and usage are the
hook's. A JSON response format may come with tools: a turn that calls tools
returns its calls, and only an answer without calls is validated as JSON.
Coordinator text prefix reuse is partitioned by the authenticated cache
scope and off without one. The managed load binds the owner's checkpoints to
the aggregate it published for the checkpoint and the checkpoint's
`PromptContractIdentity` (`NemotronSuperLocalPrefixCache.RoutingIdentity`).
Without a bank (the default) the builder keeps them in an
`SSDHybridCheckpointStore` (`NemotronSuperLocalPrefixCache.durableIdentity`):
the SDK's complete codec writes each chunk checkpoint's KV, conv/SSM state and
the assistant's prompt history encrypted under the provider's cache root, at
Super's checkpoint precision (`NemotronSuperLocalPrefixCache.checkpointPrecision`).
That is native unless Super's own `engine_v2_kv_checkpoint_quantization_by_model`
entry or `DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION` selects a profile; the global
`engine_v2_kv_checkpoint_quantization` does not apply to Super. A native restore
continues a cold prefill bit for bit. Under a profile such as `balanced`, older
attention rows are coded while the conv/SSM state and the assistant's history
stay exact
([checkpoint precision](kv-cache-quantization.md#native-execution-with-quantized-checkpoints)),
and on the pinned checkpoint that moved restored reasoning answers off the cold
ones. A native checkpoint of 8,192 tokens is about 249 MB, against about 204 MB
under `balanced`. The
slot then advertises a durable capability (`prefix_cache_v2_models`), its
checkpoints survive restarts within the store's TTL, and the coordinator's
repeat hint gates their writes as for every other model. A durable checkpoint
outlives the process, so its identity rests on this load: every shard was
staged against its pinned SHA-256, and the prompt contract hashes the prompt
files the load read. A load whose post-load artifact hash differs from the
published one is refused. With the bank the slot advertises a resident
capability (`prefix_cache_memory_models`), and such a load advertises nothing.
Either way the coordinator can send the slot a cache scope, in the frame or in
the sealed body's `_darkbloom_cache`
([protocol](../reference/protocol-messages.md#inference_request)); a release
build uses only the sealed one
([sealed cache scope](../reference/protocol-messages.md#sealed-cache-scope)), and a request
reports its lookup and ready receipts, `prompt_tokens_details.cached_tokens`
and its cache usage through the request's own usage signal, as on the generic
engine. Image checkpoints have no durable layout, so only the bank reuses
image turns. A cancelled stream bills delivered output and the reference
prompt length, and reports cache usage only when the native terminal already
recorded it. Inline JPEG and PNG images (`data:` URIs, within the
[image format reference](../reference/nemotron-super-image-formats.md) limits)
run on the owner's image binding. On the default speculating owner every image
request is target-only for its whole lifetime: the engine prefills and decodes
it on the target with no draft, carry or assistant state, while text requests
keep speculating in the same steps. The image's media reservation (decode,
normalization, features and the largest image's tower and projector bound) is
taken from the shared budget before decoding and held until the request
retires; one that does not fit is refused with 503 before anything is
allocated. A body over 40 MiB (`media_too_large`), visual tokens beyond the
context or a prompt that overflows it is the request's own fault: 400, never a
retryable 503.
One image request runs at a time per owner, beside text requests; a
second concurrent one gets 429 before any response starts. The Super model
quantizes activations with deployment (SATFINITE) overflow semantics: an image
embedding beyond a layer's text-calibrated activation scale saturates as on
TensorRT-LLM and vLLM, where ModelOpt's eager cast rule would turn it into NaN
(see `libs/mlx-swift-lm/docs/nemotron-super.md`). Non-finite tower or projector
features still fail the request; that check, like every image evaluation, runs
under `MLX.withError`. The owner's lock covers only each image step's admission
check, so text admission never waits on image preparation.
The generic local engine refuses Super; only chat completions serve it.

`retireNemotronSuperSlot` unregisters the bridge, drains and closes the owner
(bindings, bridge, prefill lane, any bank, installation), then regrows
survivors. A wedged slot is retired, never rebuilt: no wedged row ever drains,
so `retireWedgedNemotronSuperSlot` takes it out of serving at once and, off the
capacity tick, shuts the bridge down before the same drain and close, within
`nemotronSuperWedgeRetirementBound` (twice `CBv2EngineLoopConfig.shutdownTimeout`);
the model reloads only after `engineV2RecoveryCooldown`. An owner whose native
work did not retire, or whose wedged retirement outlives that bound, keeps its
weights, reservations and bank in the fleet KV budget
(`nemotronSuperRetainedWeightBytes`; a load that faults keeps its installation's
size and the lane, round and bank its plan reserves) and refuses later Super
loads until restart, except that a wedged retirement completing after its
bound releases its charge and reopens the memory retirement window.
`ensureModelLoaded` asks both refusals (`refuseNemotronSuperReload`) before it
evicts anything for Super, and pre-accept refuses Super requests on them
(`nemotronSuperRefusesRequest`), also while the wedged slot, still resident,
retires. Sources:
`provider-swift/Sources/ProviderCore/NemotronSuper/ProviderLoop+NemotronSuper.swift`,
`provider-swift/Sources/ProviderCore/NemotronSuper/ProviderLoop+NemotronSuperAdmission.swift`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLoadFit.swift`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperServingPolicy.swift`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperSlotOwner.swift`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperCheckpoint.swift`,
`provider-swift/Sources/ProviderCore/Server/NemotronSuperLocalEndpointEngine.swift`.

The `prism_hadamard_qwen35` adapter reuses the native dense Qwen text backbone
and retains its vision wrapper. The SDK validates signed-Hadamard metadata and
packed weights before returning the model. Packed scales and embeddings are
FP16, but the published FP32 normalizers promote native KV and recurrent
convolution state to FP32; checkpoint declarations preserve that actual dtype.
Packed recurrent prefill retains a compact convolution carry rather than an
alias of the complete chunk allocation; the SDK copies those state bits without
changing the recurrence or other model families.
`EngineV2SupportedModels.bonsai2ModelID` selects paged KV automatically for
the 27B artifact, which has no MTP assistant tensors. The 9B candidate's
separate local sidecar requires the explicit validation and opt-in described
below; it does not extend the 27B qualification cohort.

Native Qwen3.5 vision blocks honor explicit checkpoint activation declarations.
For the three supported nested vision types, tanh and exact GELU are selected
from `hidden_act`; absent or unknown declarations preserve the existing fast
approximation. The SDK's `Qwen3VLConfiguration.VisionConfiguration`
(`visionMLPApproximationForConstruction`) owns this choice in
`libs/mlx-swift-lm/Libraries/MLXVLM/Models/Qwen3VL.swift`.
See `libs/mlx-swift-lm/docs/bonsai2.md` for the exact activation mapping,
checkpoint contract and qualification scope. This implementation does not
activate a catalog entry.

Gated DeltaNet prompt windows of `qwen3_5`, `qwen3_5_moe` and
`prism_hadamard_qwen35` models with at least `minT = 16` unmasked positions run
a four-row recurrence kernel
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/GatedDelta.swift`, `GatedDeltaPrefill`).
In each process, the first such window of each kernel instantiation (input
dtype and head geometry) tries the `packed` and then the `rows` kernel on a
fixed probe window and keeps the first that reproduces `gated_delta_step` bit
for bit on the GPU, or else the stock kernel.
Decode, MTP verification, masked updates and shorter windows always run the
stock kernel; because a selected kernel matches it bit for bit, mixing kernels
across chunks cannot change the recurrent state that
[checkpoint capture](prefix-cache.md#streamed-complete-checkpoints) relies on.
`qwen4_exp` and `qwen4_exp_text` keep their blocked-seq path.
`DARKBLOOM_TTFT_GDN_BLOCKED`
([configuration](../reference/configuration.md#engine-and-scheduler)) keeps the
stock kernel or forces `packed` or `rows` for A/B measurement.

Every advertised model is served through CBv2; a `model_type` without a CBv2
adapter is dropped from the advertised set at scan time and never loads
(`provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2SupportedModels.swift`,
`isSupported`). The path is HTTP/WebSocket → `ProviderLoop` /
`StandaloneServer` → `MultiModelBatchSchedulerEngine` → `EngineV2Bridge` →
`EngineV2` → Metal.

| Component | Role | Code |
|---|---|---|
| `ProviderLoop` / `StandaloneServer` | Coordinator WebSocket and local HTTP ingress; model load/unload; heartbeat | `provider-swift/Sources/ProviderCore/ProviderLoop.swift`, `provider-swift/Sources/ProviderCore/Server/StandaloneServer.swift` |
| `MultiModelBatchSchedulerEngine` | Implements the upstream `MLXServerEngine` contract: OpenAI translation, chat-template render, tool-parser and tool-choice resolution, model acquire, dispatch by `request.model` | `provider-swift/Sources/ProviderCore/Inference/Engine/Scheduler/MultiModelBatchSchedulerEngine.swift` |
| `EngineV2Bridge` (one per model) | Provider↔CBv2 boundary: request-id normalisation, `CBv2Request` translation, resident/SSD selection, cache evidence, shared-KV reservation, deadline projection, `engine.submit`, event pump, telemetry | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge.swift` with `+Submission`, `+Admission`, `+Lifecycle`, `+Resizing`, `+Identity`, `+Events`, `+Accounting`, `+Translation`, `+Profile`, `+Liveness`, `+MTP`, `+PrefixCache`, and `+PrefixCacheTelemetry`; `EngineV2RequestUsageSignal` owns per-request terminal and cache outcome reconciliation |
| `EngineV2SlotFactory` | Builds one slot: model prep, MTP assistant, KV-backend selection and vetoes, paged preflight, resident and SSD prefix-cache construction gates (resident tiers only for engines that host them, so GLM keeps its SSD store under the memory opt-in; a refused SSD store's typed reason rides on the heartbeat status as `detail`; production defaults use `SSDPrefixCacheFactory.sanitizedProcessEnvironment()` so release builds strip ambient test-only SSD cache variables while explicit benchmark/qualification dictionaries remain supported); refuses an ordinary fixed-workspace bridge with zero serving width before publication | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2SlotFactory.swift` and `EngineV2SlotFactory+AttentionPrefixCache.swift` |
| `EngineV2Factory` (production) | `prepareProductionBackend`, `productionSchedulerConfig`, engine assembly | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Production.swift` with `+Configuration`, `+BackendPreparation`, and `+ModelAdapter` |
| `EngineV2Runtime` | Process-wide registry of bridges; capacity summary for heartbeats; cancellation fan-out | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2Runtime.swift` |
| CBv2 engine loop | Admission, KV allocation, chunked prefill, batched decode, detokenisation, leases | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/EngineLoopV2.swift`, `SchedulerV2.swift` |
| promptsidecar boundary | Coordinator-side Rust process that computes the same `prompt_contract_id` and block chain ([prefix-cache.md#block-hashing](prefix-cache.md#block-hashing)) the provider derives with `PromptContractIdentity.compute(modelDirectory:)`; the provider never calls it | [coordinator/promptsidecar/](https://github.com/Layr-Labs/darkbloom-platform/tree/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/promptsidecar/), `provider-swift/Sources/ProviderCoreFoundation/PromptContractIdentity.swift` — see [prompt-contract-sidecar.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/prompt-contract-sidecar.md) |

Slot construction carries the engine's immutable admission watermark into the
bridge so future load and reserve-raise checks can preserve a serviceable total
grant. These [workspace-aware floors](hardware-support.md#kv-slot-grants) do not
lower the activation reserve or replace actual per-request byte admission. Every
load-time re-slice funds those floors first when the proportional
split alone would leave a slot below one, so the re-slice refuses a load only
when the floors together exceed the fleet KV budget. A newcomer counts only the
base floor until its engine is assembled. Regrowth after an unload runs its own
plan, which keeps each survivor at or above min(floor, previous grant) whenever
those minimums fit the budget, and can unload an idle survivor only with
`[backend] regrow_idle_unload` on ([KV slot grants](hardware-support.md#kv-slot-grants)).

### GLM5Next implementation boundary

`glm5_next` is in the production supported set only as the exact catalog build
`glm-5.3-flash` (`EngineV2SupportedModels`, `GLM5NextCoordinatorServing`). The native SDK has an
unregistered `GLM5NextTextModel`, trained `GLM5NextMTP`, vision tower and
`GLM5NextModel` wrapper. `GLM5NextArtifactLoader` validates the pinned file
inventory and reads bounded tensor ranges instead of materializing a second
whole-model dictionary. Provider integration uses a model-bound
`GLM5NextNativeOperationOwner` for protected MTP bridge admission; it does not
borrow a MiMo transaction or bypass its checks. Shutdown consumes the actual
native engine/contract receipt before releasing the root or growing survivor
grants. Missing ownership or unproven completion refuses work and retains the
affected owners. Standing wired residency checks platform support before
creating a ticket. Once a backend start or end has been attempted, a fault
retains the ticket, policy registration and actual native owner until process
restart. Factory publication requires a settled successful start; shutdown joins
pending ticket work and requires successful end before releasing the owner's
model/resources. The bridge also retains its engine, nonzero KV claim and activity
guards until that settlement succeeds; a failed end keeps the unpublished
retirement charge instead of reporting zero capacity. A native quiescence receipt alone cannot settle a failed
residency operation (`GLM5NextWiredResidency`, `GLM5NextNativeOperationOwner`).
Synthetic tests do not establish full-model output parity or
full-artifact qualification. Source lives under
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/` and
`libs/mlx-swift-lm/Libraries/MLXVLM/Models/`. See the
[in-progress integration contract](../design/glm53-flash-native.md) for the
required paged, complete-prefix and trained-MTP gates.

The target also declares the activation dtype that the latent keys, the
`[index keys, pool gates, validity]` values row and the KDA convolution history
only widen to FP32 (`GLM5NextTextModel.glm5NextPagedPayloadStorage`, derived
from the loaded weights' dtypes with the forward's own promotion). The paged
binding passes it to the complete-checkpoint codec, which stores those roles at
that dtype and widens them back exactly on import
([SSD reference](../reference/ssd-kv-cache.md#complete-checkpoint-payload)).

An explicit [local qualification selection](../reference/configuration.md#local-glm-qualification)
can admit the exact pinned local artifact into standalone discovery without
changing coordinator advertisement. The local selection cannot bypass managed
loading, native ownership, memory admission or backend requirements.

Coordinator-connected mode serves only catalog model `glm-5.3-flash`, delivered
through the ordinary model-revision download, through the same managed load
(`ProviderLoop.coordinatorGLM5NextPlan`, `GLM5NextCoordinatorServing.resolvePlan`).
Before any reservation it requires Apple M5 Max or M5 Ultra with at least
256 GiB (`GLM5NextHardwareRequirement`; the provider reports `glm5_next_v1`
only then), the embedded `apple_m5`, `mlx_nax` and `glm5_next_v1` requirement
(`ModelRuntimeRequirements`), the native step-scratch price
(`GLM5NextStepScratch`), and an identity chain: the cached catalog entry pins
version and aggregate, the revision receipt must match it and hash to that
aggregate, and the admitted load hashes every file against the same manifest.
That verification is the published weight hash: once every manifest file has
matched and no file identity changed through construction, the load reports the
manifest aggregate (`GLM5NextManagedLoad.verifiedArtifactSHA256`), which both
modes publish instead of separate pre-load and post-load `WeightHasher` passes
(`ProviderLoop.verifiedGLM5NextWeightHash`). The next coordinator-mode start
registers that hash without reading the weights while every file keeps its
device, inode, size and modification and status-change times
(`VerifiedWeightHashStore`); the load verifies again before serving.
An R2-only revision names its native identity by catalog id and the first 40 hex digits of its aggregate. The
reviewed shipped template remains mandatory. The enforced context is 262,144
tokens (`GLM5NextCoordinatorServing.maximumContextLength`); a smaller catalog
`max_context_length` lowers it and a larger one refuses the load. A revision
swap borrows the activation's writer lease
(`GLM5NextArtifactOwnership.borrowingCallerLease`). GLM MTP is on under the default `mtp_mode = "auto"`;
local startup skips GLM only when `mtp_mode = "off"` or the `DARKBLOOM_CBV2_MTP`
kill switch disables MTP (`GLM5NextLocalServing`).
A GLM slot is published only when its bundle and engine report
MTP active and the bridge carries the native operation owner; disabled MTP, the
kill switch, the assistant re-slice floor, post-build headroom fallback and
wedge recovery never rebuild GLM target-only, because target-only GLM has no
checked completion receipt. `prepareProductionBackend` also refuses a
target-only GLM engine for serving construction; only benchmarks build one.

Every GLM load fixes `GLM5NextExecutionPolicy.serving` on the target and its
embedded MTP layer (`GLM5NextManagedLoad.executionPolicy`); the reference
per-token KDA and selection graphs exceed MLX's Metal resource limit at real
prompt lengths. Routed-expert prefill on Neural-Accelerator GPUs runs the NAX
expert kernel for affine 4-bit and NVFP4 banks (`RoutedExperts.fusedDecodeNAXPrefill`;
other GPUs keep MLX's sorted gather), and prefill chunks past position 2,048 run the
native sparse-attention prefill kernel (`SparsePrefill.nativeKernel`). A prefill
chunk's KDA recurrence runs the pipelined value-row ranges
(`GLM5NextKDAPrefillKernel.Launch.pipelined`): on an 80-core M5 Ultra the model's
64 heads take a 56/56/32/56/56 cut per head pair, two ranges per GPU core, with
every row's FP32 steps in the same order as the even per-core split, so the
bits are unchanged. The policy is part of the encrypted checkpoint storage identity
(`storage.executionPolicy`, `CompleteCheckpointStorageIdentity`). The native
engine prices one worst-case step at setup and stays inactive when it exceeds
the post-load envelope (about 56.8 GB of admission on a 256 GiB host, shared
with KV). Decode and MTP verification rows (at most 8 sparse queries) read one
selection row per query, retained until the step fence (about 46 MB per query
across 11 DSA layers). Each paged read launch binds up to 17 of the 64 MiB
segments that hold the row's pages (`PagedSegmentDispatchPlan.maximumBindings`):
index metadata and latent-history reads cover only those segments' pages, one
threadgroup per page, with no zero fill, and a selection read copies each row
with one SIMD-group (`GLM5NextPagedTransfers`). Plain decode steps (every row
one token) and MTP rounds whose rows are all decode or verification rows (at
most 8 tokens) commit a Metal command buffer every 100 operations with no
input-size bound, as Nemotron Super, Flint and Gemma 4 do for plain decode
(`GLM5NextDecodeCommandBuffers`); prefill chunks keep MLX's defaults. A longer
row whose selection rows would read at least
its history instead reads its whole latent plane once per layer through
the page table and runs the contiguous arithmetic over it
(`GLM5NextPagedPayload.latentHistory`, `GLM5NextPagedModelBinding.readsLatentHistory`),
so its retained reads are bounded by the history, not the chunk. The GLM
scheduler installs 2,048-token prefill chunks and steps, bounded by the context,
and disables solo stripes (`EngineV2Factory.glm5NextMaximumStepTokens`,
`glm5NextServingScheduler`). Decode rows share that step budget and push every
prefill range off the 256-token checkpoint grid, so with the GLM complete store
the scheduler also ends a cacheable request's range on its checkpoint
boundaries (`EngineV2Factory.demandedCaptureBoundaryMinimumTokens`; see
[streamed complete checkpoints](prefix-cache.md#streamed-complete-checkpoints)).
While other requests decode, each prompt chunk is
followed by eight decode-only steps
(`EngineV2Factory.glm5NextDefaultDecodeStepsBetweenChunks`,
`CBv2SchedulerConfig.decodeStepsBetweenPrefillChunks`;
`DARKBLOOM_GLM_DECODE_STEPS_BETWEEN_CHUNKS` sets 0 to 64, and any other value
refuses the load). A chunk step takes about a second on an M5 Ultra, so without
them a decoding request got about one token per chunk while another request
prefilled: 2.8 tok/s beside an 8K prefill and 1.2 to 1.5 with two decoders.
Eight steps measured 19.5 and 7.1 to 7.2 tok/s, and the prefilling request's
first token 6 to 20% later (5.3 to 5.6 s at 8K beside one decoder, 18.6 to
21.2 s at 32K beside two). A step without decode rows is never held, so a
request served alone prefills as before, and the
[deadline projection](#deadlines) charges every held step. The price splits into setup bytes for the step
geometry and a rate per context token of each request, which covers the
request's index metadata reads, pooled index planes, latent reads and page
tables in both its step and the chained decode successor
(`GLM5NextStepScratch`, `PagedKVBackend.glm5NextStepScratch`). The setup check
charges that rate for the most history the step's rows can hold: every row at
the context limit, or the pool's whole token capacity when smaller
(`GLM5NextPagedModelBinding.validateStepEnvelope`), or the all-rows-at-context
price when that is smaller. Reads, writes and tables the step owner retains
count for every DSA layer; a layer's temporaries (scores, pooled index planes,
selections, gather blocks) count once, twice for overlap with a neighbour
(`GLM5NextStepBytes`). With FP32 sparse KV that price stays at least 1.5
times every peak measured on the real artifact (1 to 4 rows, 512- and
2,048-token steps, 32K to 261K context, MTP verification; smallest 1.57x). For 2,048-token
steps at a 262,144-token context the setup is about 5.6, 7.4 and 11.0 GB for
1, 2 and 4 rows, and the rate about 55 KB per context token
(`GLM5NextStepPriceTests`). A refused activation names the native reason (for example
`capacityExhausted(needed:available:)`) and the step geometry in the load error
(`EngineV2Factory.glm5NextActivationRefusal`).

Automatic KV selection resolves paged for every GLM target; an explicit
contiguous selection, the paged kill switch or the crash-loop guard refuses the
GLM load rather than degrading (`EngineV2Factory.prepareProductionBackend`).
GLM request memory is per reserved token (prompt + max output) plus fixed
request charges. Target KV is 33,836 bytes per token: each of the 11 DSA layers
stores one FP32 row of the 512-wide latent (no rotary part) plus 128 index-key,
128 pool-gate and one validity column; a full 262,144-token request stores
8,869,904,384 bytes. The 34 KDA layers carry fixed recurrent state
(155,975,680 bytes per generation, three live generations). The embedded MTP
layer stores 3,074 bytes of history per token; its serving plan charges
33,900 bytes per reserved token across its resident, working and host copies
plus a fixed part (`GLM5NextMTPExecution.memoryPlan`,
`EngineV2.resolvedAuxiliaryBytesPerToken`). Native step scratch splits into a
setup envelope and a price per context token (`PagedKVBackend.glm5NextStepScratch`).
The bridge prices and reports `kv_bytes_per_token` = target KV + step scratch
+ MTP per token (`EngineV2SlotFactory`, `EngineV2MTPAdmissionCharges`) beside the
engine's fixed request bytes; that rate drives `active_token_budget_max`, the
oversized-request refusal and the publication check. It is not a second
reservation, so step scratch is never charged twice: a paged GLM bridge makes no
shared-budget claim of its own (`EngineV2Bridge.submitTokenized` reserves only
for contiguous slots). One ledger, the engine's `AdmissionV2` bound to the GLM
process-memory owner, charges each request's target KV, MTP state and fixed
bytes at admission, and charges each step's scratch as a transient reservation
when the step is built (`PagedKVBackend` step work, `AdmissionV2.reserveTransient`).
Admission does not yet pre-reserve the per-token scratch, so a full ledger
refuses the step rather than the request; that native change is deferred. Coordinator publication requires the slot pool to
hold one full-bound request (`GLM5NextCoordinatorServing.fullContextRefusal`).
The bridge refuses a request whose reservation exceeds the whole pool
(`request_exceeds_slot_capacity`) or would not fit beside held requests
(`slot_capacity_committed`) instead of queueing it: `EngineV2Bridge.submitTokenized`
throws `MultiModelBatchSchedulerEngineError.tokenBudgetExhausted`
(`EngineV2Bridge.glm5NextSlotRefusal`) before any stream exists. Local HTTP
answers 503 with the fixed capacity message before response headers
(`CORSResponder`), and the coordinator receives a pre-stream `inference_error`
503 with `failure_code` `capacity` and `error_reason` `token_budget_exhausted`.
The gate charges each request once, at its prompt plus `max_tokens` beside its
fixed bytes (`EngineV2Bridge.glm5NextCommittedBytes`). A request is in `active`
from the engine's acceptance but keeps its gate reservation until
`submitTokenized` returns, which a streamed local request does once the engine
starts it, so the larger of its two figures counts. Counting it twice left a
256 GB M5 Ultra two 57k/16k requests instead of three (M5U window 3, 11-10). The
engine ledger and the process-memory owner still refuse what does not fit.
The heartbeat's `active_token_budget_used` reports what that gate charges, the
held requests and gate reservations (`EngineV2Bridge.heartbeatCommittedBytes`).
The engine's reserved bytes also keep the paged pool's retained segments after
every request retires, which the engine reuses, so reporting them read an idle
GLM slot as 90–99 % full and the coordinator turned its requests away.
Those retained segments were charged as well. The issued pool kept every
segment it ever committed until it retired (`PagedKVPool.trimFreeSegments`
skips native pools), and each complete-checkpoint restore attached the staged
checkpoint's segments, so on a 256 GB M5 Ultra the committed floor ratcheted to
the slot's grant (idle MLX active memory 169 → 214 GiB, never back). A lone
request on an idle engine then could not reserve its fixed bytes and its first
step's scratch beside that floor: the refused step finished it
`kv_capacity_exhausted` (`capacity_busy` to the coordinator, which cooled the
Mac). The engine now returns the pool's whole free segments, and refunds their
floor, before retrying such a lone row, and once it has been idle
`DARKBLOOM_NATIVE_SEGMENT_RELEASE` seconds (default 30, the idle sweep other
pools' retained segments use); the row waits up to 10 s while another
request's checkpoint publication or retirement keeps the pool busy, and is
retried once after a release (`PagedKVPool.releaseIssuedNativeFreeSegments`,
`EngineLoopV2.keepLoneRowForNativeSegmentRelease`). The release drains the
streams and trims in `retireIssuedNativePool`'s order, outside the native
commit, with no other native work live. Any value that is not a positive
number of seconds keeps the former behavior.
The engine's activation check prices step scratch for every row at the full
context against the same capacity, so the protected scheduler's running-row
cap is the largest value that check admits
(`EngineV2Factory.glm5NextActivatableRows`, `glm5NextActivationAdmits`). With
2048-token steps at 262,144 context the calibrated price is 55,057 bytes per
context token plus 5.59, 7.40 and 11.02 GB of setup for one, two and four rows,
so a 56.8 GB grant runs two or three rows; four need about 72.4 GB, because pool
tokens and the admissible ceiling derive from the same capacity. Publication
also charges one step's setup and the admission watermark
(`GLM5NextCoordinatorServing.fullContextRefusal`).

Request concurrency follows `engine_v2_max_concurrent` (default 4, at most 8
without a reviewed profile); GLM adds no width-1 pin, and native step pricing
and per-request admission bound what runs together. The protected profile is
rectangular MTP verification: each round drafts up to three proposals with the
trained MTP layer (proposals after the first reuse step 0's sparse selection) and
verifies them in one captured target forward over the window, whose KDA layers
stage every position's recurrent state so any accepted prefix commits without a
repair forward. An adaptive controller picks the depth (0 to 3) from measured
cost and acceptance; sampled requests speculate through exact target-prefix
acceptance. Each draft step is submitted to the GPU as soon as it is built
(`GLM5NextMTPAdapter.submitsEveryDraftStepEarly`), so the proposals draft while
the engine still builds the verification forward; the graphs are the same. The window runs the batched multi-token kernels, so greedy output is
not token-identical to target-only decode (near-ties can flip). The speculative
batch is 2 (`GLM5NextProtectedModel.rectangularSpeculativeBatch`): while one or
two requests decode, every decoding row drafts and one captured forward verifies
all windows; with three or more decoding rows the step decodes target-only. On
an M5 Ultra two concurrent requests decode at about 46 tok/s each instead of 38
target-only, while speculating three or four rows cost about 5% of aggregate
throughput. The paged backend's gathered-attention batch holds at least the
speculative batch. The profile composes with the complete-prefix store
(`glm5_next_native_paged_full_state_rectangular_mtp_v1`). A restore's MTP
assistant state is charged to its checkpoint stage until publication moves it
to the request. When a deadline admission's restore is refused, releasing the
request leaves that charge on the stage, which refunds it once the restore's
native work retires (`AdmissionV2.retireMTPBindingLocked`). An ordinary request
whose restore is refused prefills cold with its own assistant binding; the
refused restore's binding is unlinked at issuance and keeps its stage charge
(`AdmissionV2.issueMTPBinding`).
`DARKBLOOM_GLM_RECTANGULAR_VERIFY=0` (also `false`, `no`, `off`) selects the
serial-target single-proposal profile
(`GLM5NextProtectedModel.resolvedMTPConfiguration`). Prefill interleave keeps the global
one-partial-prefill default. The bridge advertises the enforced
context, so an over-length request is refused with 400 before native admission,
and an omitted `max_tokens` defaults to the smaller of the model's default output budget (4,096 for this artifact) and half the bound (`GLM5NextCoordinatorServing.boundedSizing`). Omitted sampling fields
use the artifact's `generation_config.json` (`EngineV2SamplingDefaults`).

GLM images use ordinary causal token positions: the text tower has no
positional encoding, so a submission carries causal spans and no position
state (`EngineV2VisionPrefill.prepareGLM5NextMedia`, `buildGLM5NextSubmission`).
The original request is normalized by the GLM prompt policy exactly as text is,
with symbolic image and video parts, and the processor expands each `<|image|>`
to its feature count (16 to 8000 per image). A video's single MP4 or QuickTime
track is read frame by frame in presentation order. As in the reference loader,
frame i is timed at i / the track's average frame rate (`nominalFrameRate`), so a
variable-frame-rate track is indexed, not refused. Only its 2 FPS official
sample is converted to RGB8 and kept, within the processor's decoded-frame cap
(`maximumDecodedBytes`, 512 MiB; `GLM5NextProcessor.decodeAsset`); each
pair of sampled frames becomes one image-token span between
`<|begin_of_image|>` and `<|end_of_image|>`, followed by its timestamp text
(`GLM5NextProcessor.expandPrompt`). Every placement is validated before tower
work; the tower then runs one image or frame pair at a time with MLX fused attention on the
GPU (`GLM5NextVisionAttentionKernel.automatic`; query-tiled elsewhere), so no
frame-square score tensor is allocated, and every evaluation checks the scoped
MLX fault box. The reservation below still prices the tiled working set. The
scheduler's `VisionMemoryGate` reservation for a GLM request comes whole from
`GLM5NextVisionBudget.mediaReservation`, which prices each image from its
header and each video from its container (`MediaProcessing.metadata` on the
in-memory asset: frame sizes and duration) through the processor's own
`GLM5NextMediaGeometry.resizePlan`, before any decode (`GLM5NextMediaQuote`,
`GLM5NextMediaShapes`). A video is priced as the coordinator's `glmVideoTokens`
prices it: the 2 FPS sample may keep any even frame count up to one second past
the duration (at most 2048), in either orientation of the track's coded or
natural size, and the largest rendering wins, since the 16-token minimum
enlarges a small frame more when fewer frames share it. A count whose features
pass the prepared cap is one the processor refuses before any tower work, so it
is skipped (with the long-video fit below, no count passes it). The decoder
renders a track through its display matrix (`preferredTransform`), which can
scale it past every stated size, so a video is priced only when the movie and
video track matrices (`mvhd`, `tkhd`) turn or flip it by quarter turns at unit
scale and a whole-pixel offset (`ISOBMFFDisplayMatrices.onlyQuarterTurns`), its
track states at most four coded sizes and the processor samples at its official
2 FPS. A clip condensed
to K keyframes at 1 FPS keeps K frames, so K/2 frame pairs: each pair merges
two keyframes. The bytes are the image decode the generic projection charges,
every image's and video's encoded bytes, the larger video decode (its kept RGB8
sample, twice for a second reader pass, plus 24 transient RGBA frames), three
copies of the prepared patches (host values, per-item arrays and their
concatenation), the largest frame's tower working set, a fixed 128 MiB working
allowance (measured: a 256 x 256 image's preparation peaked 79 MB of MLX memory
against a 68 MB quote without it) and every feature at FP32; the tokens are the
text contents and the tools' JSON at 3 bytes a token plus a chat-template
allowance of 64 tokens and 16 a message (assistant tool calls and reasoning are
not counted) (the bridge admits the real prompt again at submission), plus each
item's rendered tokens (features, begin/end tokens and, per video pair, its
timestamp), within the context, plus output.
A 1280 x 720 image reserves about 3.0 GiB, a video condensed to 8 keyframes at
720p about 4.1 GiB; with OpenRouter's 65,536 output tokens most of either is
KV. A request with any part this can't read (not an inline image or
single-track video, an unreadable header or container, a scaling, shearing or
fractionally offset display matrix, past the duration cap, or no frame count
within the prepared cap), and every request when
`DARKBLOOM_GLM_MEDIA_GEOMETRY_RESERVATION` is `0`, `false`, `no` or `off`,
keeps the previous charge: the generic projection (header-priced image decode,
a 384-megapixel video decode) plus the processor's prepared-pixel cap, the
tower working set of a full 32,000-patch frame, every image at its token cap,
every video at its token ceiling and, because videos decode one at a time, one
decoded-frame cap when any video is present
(`GLM5NextVisionBudget.reservation`, `videoTokenCeiling`): about 7.3 GiB an
image and 14.5 GiB a video. All media in one request share the processor's
prepared-pixel cap of 28,532 visual tokens.
The artifact's video budget (240,000 tokens) never binds before that cap, so a
clip whose 2 FPS sample at its own size passed the cap (720p past about 24
seconds, 1080p past about 11) was refused with 400 `Invalid media input`. A GLM
Mac (`GLM5NextArtifactPlan.processorConfiguration`) and a GLM pair's leader
(`DistributedGLMMediaIngress.processorConfiguration`, whose budgets rank 0
prepares with) load the video budget lowered to the cap
(`GLM5NextVisionBudget.fittingLongVideos`), so the official resize shrinks every
frame of such a clip to fit, as it shrinks any frame past the budget: a
26-second 720p clip renders 26 pairs at 1204 x 700 (27,950 features). A clip
within the cap renders as before, and the quote prices the shrunk frames. A
long clip beside other media can still pass the shared cap. The coordinator
prices a clip past the cap at the per-video ceiling, which bounds what renders.
`DARKBLOOM_GLM_LONG_VIDEO_FIT` `0`, `false`, `no` or `off` (read when the model
loads) keeps the artifact's budget and the refusal; on a pair only the leader's
setting counts, so mixed-version pairs agree.
The decoder keeps every sampled frame as RGB8 at the clip's own size within
the 512 MiB decoded-frame cap, rendering each as RGBA first, so a clip whose
2 FPS sample passes it (720p past about 97 seconds, 1080p past about 43) was
refused. A GLM Mac also loads the SDK's `fitsVideoSampleToDecodedBytes`
(`GLM5NextVisionBudget.samplingLongVideos`): a clip whose official sample has
more distinct frames than the cap holds (`maximumSampledVideoFrames`: 193 of
720p, 85 of 1080p, the last one as its RGBA render) keeps that many, spread over
the whole clip as the sampler spreads its frame limit (`sampledVideoIndices`),
and the long-video fit shrinks them to the prepared cap; the processor learns
the frame size from the first frame, decoded alone. Any other clip keeps the
official sample. Past the cap a second reader pass is more likely (the spread
depends on the exact decoded frame count); the quote charges two. The quote
prices every frame count up to the full 2 FPS sample and the coordinator its
per-video ceiling, so both stay upper bounds. A pair's leader does not sample down (rank 0 prepares the clip with the
leader's wire budgets, which carry no sampling option), so a pair still refuses
such a clip. `DARKBLOOM_GLM_LONG_VIDEO_SAMPLING` `0`, `false`, `no` or `off`
(read when the model loads) keeps the full sample and the refusal.
Processor refusals are deterministic 400s; tower and MLX faults keep the
retriable refusal. A frame pair past the tower's native 32,000 patches
(`GLM5NextVisionBudget.maximumFramePatches`: a clip of three pairs or fewer,
about 3 seconds, of 4K-class frames, even shrunk to the prepared cap) is refused
on every Mac, so it is a 400 `invalid_media` too
(`VisionTowerBudget.glm5FrameLimits`, before any tower work, on a Mac and a
pair's leader); a lower operator limit (`DARKBLOOM_VISION_MAX_TOWER_PATCHES`)
stays retriable. Media requests are excluded from prefix lookup and capture
(`CBv2Request.permitsHybridCheckpoint`), so no KV is reused across images or videos, and
they decode without MTP speculation. A GLM slot serves media only when its
engine accepts prepared causal media (`EngineV2Bridge.servesGLM5NextMedia`); the
embedded-MTP native engine issues that permission, so media rows prefill and
decode target-only next to speculating text rows.

An unproven retirement, including one during a post-build unwind, retains the
bridge, newcomer, artifact ownership, pending-load lease, loading marker and
device activity. It never refunds the lease, clears the cache or regrows
survivors for that load. Retained GLM faults quarantine GLM work and grant
growth, but do not quarantine MiMo or other families. Their unpublished weight
and KV bytes are charged into every fleet KV budget, so other families' new and
regrown grants cannot reuse that memory. Allocator-cache trimming only frees
unowned cached allocations and is not native-retirement proof. Local `/metrics`
reports the retained-fault state, retained owner-object count and charged bytes
(`GLM5NextLoadFaultState`). `GLM5NextNativeOperationOwner.beginClosing`
refuses a second close attempt, so a retained close is never re-driven.
A slot unload that ends unproven keeps the slot resident and unloading until
restart, and ends every wait for it with its failure, later waits included
(`ProviderLoop.failUnload`): its requests fail, a model switch retiring it is
refused, and the startup self-test retirement finishes without it.

For a local GLM request, the current grant determines whether the engine
may start. If another model holds part of the grant, a second calculation
uses the same budget with the other slots' weights excluded. It decides
only whether to wait, not whether to allocate. The owner retries through
ordinary admission. Peer removal and redistribution are separate steps, so
the peer remains visible to this decision until survivor grants are updated.
`DARKBLOOM_GLM_SHARED_GRANT_WAIT=0` installs no second calculation
(`EngineV2Bridge.installGLMSoloGrant`), so every refusal reads as in 0.10.17,
and selects 0.10.17's busy words (`LocalMemoryRefusal.busy`).

Before weight allocation, `GLM5NextTokenizerPreflight.validate` renders through
the selected local tokenizer using the provider's actual GLM defaults,
reasoning controls and tool/history normalization. The generic template check
also remains mandatory; neither check repairs or substitutes a template.
These boundaries are implemented in
`provider-swift/Sources/ProviderCore/Inference/Models/GLM5Next/` and
`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+NativeLifecycle.swift`.

Raw same-directory GLM discovery uses a
[complete header-derived LOAD quotation](../reference/model-registry-format.md#raw-glm-discovery-quotation),
including full expert-bank, vision, MTP and tokenizer accounting plus a
measured residual above raw source bytes instead of disk × 1.2. This does not
enable the native serving path. The local selection refuses a separate
tokenizer, which this raw quote does not cover, and the provider has no
tokenizer-composition load path; the resolved source
must pass the scanner recheck and the managed native loader's independent
validation before allocation.

The low-level `glm5` tool parser uses the official XML framing and checks only
that grammar and the declared function name, as vLLM's and SGLang's GLM parsers
do: a call that leaves out a `required` argument, carries an argument the
schema does not declare, or has a value of another type is returned as
generated, and an `auto` request without `strict` publishes it for the client
to check ([#2156](https://github.com/Layr-Labs/d-inference/issues/2156)). The
declared types only choose how a value reads: one declared only as `string` is
raw text (the template writes strings verbatim); a JSON value of a declared
non-string type, or any JSON but a string where no `string` is declared, keeps
its JSON reading, so quoted delimiters in it are data; any other value is JSON
when its raw text, up to its first `</arg_value>`, parses (for a union with
`string`, only as one of the other types), else that raw text. Types come from
`type`, `nullable` and `anyOf`/`oneOf` branches
(`GLM5ToolCallParser.argumentTypes`). `GLM5ToolStream` withholds the tool
suffix until EOS so quoted XML delimiters and a later malformed call cannot
commit a partial call batch. Its retained suffix is capped at 1 MiB; rejection
returns the original text through the existing parser-failure path. This
parser does not implement constrained decoding or advertise function calling.
The suffix starts at the response's first `<tool_call>`, and GLM `auto` tool
requests do not split reasoning off first, so it also holds a tag the model only
mentioned or a call it drafted in its thought, or a tag its answer mentions.
Such a suffix does not parse as one batch. On an `auto` request it is no longer a
failure: like the reference GLM parsers (vLLM, SGLang), which never fail a
response on tool syntax, the provider returns it as text, under its own stricter
rule for what still counts as a call (`NativeToolStreamRouter.finishCompleteCalls`,
`GLM5ToolSuffix`). The calls are the frames of the trailing run of top-level
frames, separated only by whitespace and ending the response, that the SDK parser
accepts on its own; each frame of the run it refuses (an undeclared function
name, a repeated argument) is text after everything before the run, which the
service's reasoning parser then splits at `</think>`. A frame that has started its
arguments must follow the SDK parser's grammar to its own `</tool_call>` (a value
raw to `</arg_value>`, or, where a type other than `string` is declared, a
structurally valid JSON value the SDK would keep, whose quoted delimiters are
data). One that does not (a raw value holding frame tags, which the SDK refuses,
text between a value and the next tag, its own tags after a malformed header) or
that is still open at the end owns the rest of the response: no frame inside or
after its arguments is ever a call. Where the SDK
accepts a frame on its own, the lexer reads it as the SDK does; a frame the SDK
refuses keeps its end only without a `"` (one may open a JSON string that a raw
reading ends inside, or end a raw string that a JSON reading runs past), else it
owns the rest too, as does a frame's tag in top-level text (from the first
frame or `<tool_call>` read as a mention before it). A `<tool_call>`
followed by anything else, with no frame tags before the next `<tool_call>`, is a
mention; a thought that spells out the tags in order (`<arg_key>` … `</arg_value>`)
therefore owns the rest, and fails as before when its `</think>` follows. A suffix
with no such run (a malformed or cut-off final frame, text after the calls) is
all text, and so is a suffix that did not parse in an output cut at the token
limit, except that a cut that ends the answer as `length` drops the frames that
end it, closed or not, from a frame that owns the rest or a header the limit cut
(`GLM5ToolSuffix.textAtCut`, see
[cut answers](#answers-cut-at-the-token-limit)); no frame is completed or salvaged. A suffix whose release would put a think marker from
inside a frame (its name, a key or a value, or anything after a frame that owns
the rest) before the reasoning parser keeps failing (500), at a stop or at the
token limit (a cut that ends the answer as `length` drops it instead, when the
text it would keep still holds such a marker), as does a suffix the SDK refuses as oversized while it streams, and
a required or named call that does not parse or breaks its schema (422). Unlike
vLLM and SGLang, a call followed by text or by a frame that breaks the grammar
commits nothing, and a call drafted inside a closed thought stays reasoning. A
suffix that parses keeps its calls as before. The
rule follows the handler's `glm5` parser format, so a request that selects that
parser for another family gets it too. `DARKBLOOM_GLM_TOOL_TEXT_FALLBACK=0`
restores the whole-suffix failure (500).
The request-local [GLM prompt contract](../reference/protocol-messages.md#glm-native-prompt-contract)
also preserves original schema values only after a trusted loaded-model check.
It renders reasoning that OpenRouter returns on earlier assistant turns
(`reasoning` or `reasoning_details` text) as the template's `reasoning_content`
(`GLM5NextPromptPolicy.RawControls.returnedReasoning`); OpenRouter's
`reasoning.context` chooses which of it renders, `current_turn` meaning the
template's `clear_thinking` (`RawControls.contextClearThinking`). It serves
`strict` tools by validating each `auto` call against its schema before
exposure (`ToolConstraintValidation.validate`), not by constraining decoding.
A JSON `response_format` is likewise prompt-steered and validated; where
`JSONAnswerPolicy` admits it (the default on one Mac, unless
`DARKBLOOM_GLM_JSON_ANSWERS=0`), the answer is also sampled under a grammar
([Constrained Qwen JSON answers](#constrained-qwen-json-answers)). Either way
the service's instruction message renders through the template, reasoning
streams on a separate typed channel, and the answer is withheld until
generation ends, then decoded and checked (`json_schema` against the caller's
schema, through the shared compiled subset when the schema fits it) before it
is exposed; invalid output is a 422 with no
content (`GLM5NextResponseFormat`, `GLM5NextResponseFormatOutput`), and an
answer the token limit cut leaves as generated with `finish_reason: "length"`.
With `DARKBLOOM_GLM_JSON_SCHEMA_MISS=release` (`GLM5NextSchemaMiss`), an answer
that holds a JSON value (the whole text, a fenced block, or the first balanced
object or array) that misses its schema is exposed as that value instead, for
the caller's own validator to judge, when the model stopped by itself; output
with no complete JSON value is still a 422, and an output the token limit cut
is judged as without the switch. It applies to
streamed responses (every coordinator request): a non-streamed local API request
still gets the service's own schema check. One Mac
serves it with image or video input the same way: the instruction turn renders
in the media prompt (`EngineV2VisionPrefill.glm5NextUserInput`), and the media
path routes reasoning to the typed channel and records the withheld answer as
the text path does; a cluster pair refuses that combination with 400. Forced
`tool_choice` (required or a named function) is structured post-validation, as
on Qwen 3.5/3.8 and Nemotron: the forcing instruction renders, the native GLM
parser withholds the call until end of stream, and `ToolConstraintValidation`
must accept it before it is exposed (`ToolChoiceEnforcementPolicy.forcedStrategy`).
The provider advertises it for the managed GLM identities. Neither mode
installs a token constraint or requests logprobs, so these rows stay
MTP-eligible and pass the native engine's output-control refusal
(`EngineV2Bridge.nativeOutputControlRefusal`).
OpenRouter's hidden reasoning (`reasoning.exclude`, `include_reasoning` false,
or Anthropic's `thinking.display` `omitted`) leaves the prompt unchanged: on
text and media, GLM's reasoning then also takes the native typed channel, where
`NativeToolStreamRouter` withholds it as it does for Flint. It still counts as
reasoning tokens, and `WithheldReasoningLogprobsFilter` starts inside the
prompt's open `<think>`, read from the rendered prompt that seeds the native
channel (`GLM5NextPromptPolicy.withholdsReasoning`,
`MultiModelBatchSchedulerEngine.makeEventStream`). A tensor-parallel pair's
image and video paths withhold it the same way.
`GLM5NextPromptPolicy.templateSHA256` recognizes only the template shipped in
`EigenLabs/GLM-5.3-Flash-MLX-NVFP4-mtp` (and its `glm-5.3-flash` publication), and every GLM LOAD refuses any other
template (`GLM5NextLocalQualification.requireShippedTemplate`). The pinned Swift-Jinja renders it
unpatched. It is the official template with numeric attribute access written as
`[0]` subscripts; the official hash remains the golden rendering authority and
fails the load-time render check. See the [build boundary](../developer/build.md).

History tool calls and tool schemas in shapes vLLM's GLM-5.3 serving and the
OpenAI API accept are served (`DARKBLOOM_GLM_REFERENCE_TOOL_HISTORY`, on by
default). The native GLM codec reads a call's `arguments` first. It is built for
the model's own calls, whose text it keeps exactly, and bounds them at 1 MiB.
What it refuses is read again, within the request's own size bound, as one
RFC 8259 JSON object (`GLM5NextHistoryArguments`):
- a repeated key keeps its last value;
- a number that no JSON value holds exactly is read as `JSONValue` reads it.
  An integer outside the signed 64-bit range becomes its nearest double, where vLLM keeps it
  exact;
- GLM tool-call markers in argument keys and strings render as the text they are.

Every argument is rendered as this provider renders arguments: keys sorted
(vLLM keeps their order) and numbers as `JSONValue` holds them (`1.0` renders as
`1`). A tool schema number is read as the typed schema reads it.

Still refused, as there:
- arguments that are not one JSON object: malformed JSON, a trailing comma, two
  objects, raw control characters, `null` or an array;
- broken call and result pairing.

Also still refused, although Python reads them:
- `NaN`, `Infinity` and numbers beyond a double, which no JSON value holds;
- lone surrogates, which no JSON value holds;
- two keys that differ only in Unicode normalization, which one rendered object
  cannot hold apart;
- nesting past 64 levels, the provider's bound.

Requests accepted before render byte-identically. `0`, `off`, `false` or `no`
restores refusing inexact numbers, repeated keys and markers.

## Mechanism

### Prompt-completion measurements and qualified profiles

`CBv2Request.onPrefillCompleted` reports the numeric usage snapshot immediately
after actual prompt work finishes. `EngineV2Bridge+Measurements.swift`
(`consumePrefillReceipt`) consumes it once, including when generation later
cancels. Rates use actual computed suffix work and engine phase timing; zero
work, invalid cache attribution and vision-prefill samples do not train text
prefill rates. Cross-model activity is tracked across the shared runtime, not
inferred from one engine's occupancy. Engine decode rate ends at the last
confirmed token, excluding terminal delivery delays; delivered and end-to-end
rates remain separate.

Completed observations can reach the bridge out of engine-time order.
`EnginePerformanceMeasurements.Rate` keeps age and expiry anchored to the newest
observation in each aggregate, current-posture or workload-bucket series.
Rate averaging and sample counts still follow receipt consumption order;
an older receipt cannot move freshness backward or create a false evidence gap
for the next observation. A heartbeat snapshot alone never renews evidence.

A cluster's engine (`DistributedCBv2Engine`) reports the same measurements from
the requests the cluster serves (`DistributedCBv2Engine+Timing.swift`). Each
request's terminal usage carries its timing in the engine contract's terms. The
prompt runs from the owner's start, after every rank reserved, to the first
committed token. Decode runs from the first committed token to the last, in MTP
rounds when the ranks report them. The ranks report what they restored only at
the finish, so the bridge fixes the prompt's overlap with other work and its
date when the first committed token arrives (`EnginePrefillReceipt.freezeAtFirstToken`,
`EngineV2Bridge.recordFirstToken`). At a clean finish (`stop` or `length`), the
engine then reports the prompt observation once, with the final reuse. A
prompt that ran alone is therefore isolated even when another request joins its
decode, and a partly restored prompt is never measured as a cold one. A failed
request reports none, and a request with media is never a text rate. The
cluster's warmup canary submits as `startupWarmup`, so its few tokens never
become the slot's rates. Before 0.10.10, a cluster's slot reported no
measurements. The coordinator's first-content forecast of a cluster therefore
stayed `unknown`, and a feasible single Mac always displaced the cluster.

Owner-bound native MiMo submissions retain target-decoder prefill observations
in the separate `native_media_prefill` workload phase. Its timer starts at the
first target prefill launch, after image/video/audio preparation, and ends at
confirmed prompt computation. The buckets retain computed-suffix size, full
context size, cache state and same/other-model overlap. They do not train text
rates. Cold, unpacked, non-preempted samples with exclusive whole-Mac ownership
and one continuously observed nominal AC/Automatic posture can inform the
native target predictor described in [first-content routing](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/first-content-routing.md#native-media-target-observations).
These online observations are not a release-certified prediction envelope.
Generic vision submissions remain excluded. The native owner and opaque media seal are checked before a
submission can produce a completed receipt
(`EngineV2Bridge+MiMoMedia.swift`, `nativeMediaMeasurementEligible`).

Consuming a valid prompt receipt requests an aggregate capacity rebuild
independently of generation completion. New measurement epochs, sample counts and cumulative work
counters are event-heartbeat material; advancing sample age alone is not.
`CapacityHeartbeatMateriality` and `CapacityHeartbeatThrottle` in
`provider-swift/Sources/ProviderCore/CapacityEventHeartbeats.swift` rate-cap
steady-state material events at 150 ms by default (`DARKBLOOM_CAPACITY_HEARTBEAT_MS`
allows `150`–`2000` ms) with trailing-edge coalescing, while urgent availability
and transition edges (`isUrgentAvailabilityEdge`: `running -> idle`, freed
`numRunning`/`numWaiting` slots, entering or recovering from `reloading`/`crashed`,
slot additions/removals, either `loadTransitionActive` edge — which also covers
active Autopilot commands and model unloads — or decreasing
`wholeMacServiceUsed`) bypass the throttle immediately at 0 ms and cancel any
pending trailing timer so an earlier admission or prefill heartbeat never traps
a `busy -> idle` or swap-start edge.
`EngineV2Runtime.capacitySummary` coalesces bridge capacity reads into a single
actor hop for single-slot/unclamped providers (and two coalesced hops for
multi-slot fleet clamping), and diagnostics-only `mtpStatusSnapshot()` sampling
runs solely on the periodic daemon-state tick (`refreshLiveSlotPostures`) off
the hot heartbeat path. On cancellation, `EngineV2Bridge.cancelIfOwned`
immediately cancels profile-matched active engine rows and returns `true`, and
`ProviderLoop.handleCancellation` cancels the inflight `Task` ahead of a
non-blocking `scheduleAggregateCapacityUpdate()` (preserving native host-consumer
handoff ordering). When a native request's asynchronous retirement finishes in
`EngineV2Bridge.clearPumpTask`, `performanceUpdates?.notify()` immediately
triggers a capacity refresh so native slots do not remain ghost-busy until the
next periodic tick. All resident non-native-shutdown `EngineV2` slots also run
an idle Metal residency heartbeat every 1,000 ms (`DARKBLOOM_IDLE_RESIDENCY_HEARTBEAT`,
paused across surviving slots during active Autopilot swaps or model loads via
`syncIdleResidencyHeartbeatSuppression`, and stopped cleanly on unload/shutdown)
to avoid ~200–300 ms Token-1 re-wiring stalls after idle gaps. Independent 5 s
liveness adds about 200/s.
`EngineV2Bridge+SSDPrefixCache.swift` updates local SSD observations every
15 s (66.7 snapshots/s versus 8.3 at 120 s for one active store per Mac).
This does not itself send a heartbeat.

`TTFTQuantileTracker` records dispatch to first content readiness including
holdback, before sealing, queueing or transport. `ProviderLoop+InferenceHandler.swift`
tracks holdback separately. Diagnostic RAM, SSD and unattributed hit rings use
prompt length less measured prefill savings, not matched length. Current probes
request cold rings only; hit-only histories cannot establish a cold estimate.

`provider-swift/Sources/ProviderCore/Inference/Performance/ServingPerformanceProfile.swift`
matches reviewed data to verified model weights, provider/runtime revision,
resolved KV backend, GPU/RAM bin and the entire configured context limit.
Unknown profiles retain the legacy policy, except that models on the native
`auto` paged allowlist start at the legacy ceiling of 8 instead of 4 on M5 Pro,
Max and Ultra (`ServingPerformanceProfiles.automaticConcurrency`; chip identity comes from one
sysctl, not full hardware detection). With Low Power Mode off, the automatic
width holds at nominal or fair thermal state. Low Power Mode, serious or critical
thermal state, or an unknown state restores the configured width. Reviewed
profile widths and deadline profiles require nominal thermal state
(`EngineV2Bridge.widthPostureAllowsExpansion`). The concurrency/chunk catalogs remain empty;
the [qualification procedure](../developer/serving-performance-qualification.md)
is required before any width above 8 or model-specific chunk policy activates.
Qualified engines share one whole-Mac service allowance and retain physical KV,
architecture and explicit operator caps. A reservation is released only after
engine retirement, not when a caller merely requests cancellation. A text
request holds one serving share of that allowance from before its prompt is
rendered and tokenized (`EngineV2Bridge.acquirePromptPreparation`,
`WholeMacServiceBudget.acquirePreparation`): a full Mac refuses it as capacity
before that work, prompts being prepared count against the width, and
submission takes the share over in place as the request's allowance, so it
cannot be lost between preparation and admission. A share not taken over is
returned when preparation ends. The owner's local requests, which wait for room
at submission, take no preparation share. Preparation shares count only toward
admission; reported usage, deadline work and calibration evidence start at
submission, as before. Atomic
deadline admission passes its retirement acknowledgement to the event pump;
an early terminal returns to the caller while the service and KV reservations
remain owned until that acknowledgement completes. With
`DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION` (default on; `0`/`false`/`no`/`off` disables), an unseeded request on
the ordinary path also submits through `EngineV2.submitWithRetirement` and sets
`CBv2Request.terminalPrecedesCheckpointPublication`:
its client terminal does not wait for its complete-checkpoint write, while the
service and KV reservations, staging and the ready receipt are released at
retirement, after that write settles (`EngineV2Bridge+Submission.swift`). Seeded
requests, every request on a native-tracked engine (GLM-5.3-Flash, MiMo V2.6),
whose loop ignores the flag (`EngineLoopV2.finishRequest`), every Nemotron
Super request, and, when the variable is not affirmative, every request keep
the terminal after publication. Seeded sampling reuses a stable engine ID; Super's
binding answers only after the request's cleanup, so its bridge never sets the
flag (`NemotronSuperLocalBridgeBuilder`, `NemotronSuperLocalBinding`). The pump times each request that carries the
flag from its terminal to its retirement; one that retires at least
1 ms after its answer is marked with that time in the provider log and an
`engine_health` event (`EngineV2Bridge.noteRetirementAfterTerminal`,
[early-terminal marker](../reference/telemetry-schema.md#provider-early-terminal)).

For queued native requests, `CBv2NativeBlockEngine.pump` makes one cancellation
decision for both `finishWaiting` and queue removal, so a concurrent cancellation
cannot remove a request without retiring its reservation. Completion remains
exactly once (`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/NativeBlockEngine.swift`).

The optional `CBv2SchedulerConfig.mixedStepPrefillTokenCap` is per engine and
feeds the same scheduler plan used by execution and first-token projection.
An absent qualified cap preserves the existing environment/default behavior.
The prefill-only stripe, one partial prefill, recurrent checkpoints and
one-image-at-a-time vision execution keep their existing geometry.

### Model startup calibration

The startup health check exercises a one-token request through the serving
adapter with local-only `EngineMeasurementPurpose.startupWarmup`. Its first-use
timing never trains prefill, decode, workload-bucket or delivered-rate estimates.
Work accounting, resource ownership and the health-check result are unchanged;
overlapping customer requests remain independently measurable.

Completed startup preloads and the pre-registration path schedule calibration
without waiting for the first capacity tick. The health check returns only once
the bridge has released its request (`EngineV2Bridge.awaitRequestsReleased`, at
most 2 s): a native engine's stream ends before its pump releases the request's
service charge, and calibration starts only on an idle Mac, so the driver could
otherwise find the Mac busy and leave calibration to the next tick. Ordinary model loads also schedule
it after construction releases its device-work receipt. Capacity ticks retry
when loading, foreground work or device posture initially prevents calibration.
An uncancelled calibration retirement schedules the next eligible resident
slot immediately; the process-wide owner still permits only one session at a
time. That successor scheduling runs after the session's retirement, outside
the task a preempting customer request waits for; a preempted session schedules
no successor. That wait is bounded
(`provider-swift/Sources/ProviderCore/Inference/Performance/IdleCalibrationCoordinator.swift`,
`admitForeground`): it ends when the session retires, when the waiting request
is cancelled, or after `retirementBound` (30 s). A probe whose engine stopped
stepping never retires, and an unbounded wait held every later request on the
Mac accepted and never started. Past the bound the request is refused as
retriable capacity (`token_budget_exhausted: the idle calibration probe did not
retire`) before any reservation, and the slot that owns the session reads
`crashed` until the session retires (`isOverdue`). Ordinary and native MiMo load
completion share a handoff that releases the finished construction activity and
offers the newly loaded slot first,
while keeping the load-transition gate closed. It rechecks cancellation and
native ownership before releasing the gate and waking parked requests. Existing
foreground or calibration ownership can still defer calibration.
`refreshModelCalibration` asks the loaded bridge's `startModelCalibrationIfNeeded`
to measure its actual serving configuration. Ordinary `EngineV2` autoregressive engines, including dense and
MoE Qwens, and standalone `CBv2NativeBlockEngine` slots run an excluded
128-token warmup followed by two uncached solo probes
of at most 512 prompt tokens and 32 output tokens. Completed calibration seeds
prefill/decode evidence without requiring a customer job and runs once per loaded
engine. After its bootstrap an ordinary engine re-runs one of those solo probes
only when three deadline refusals that stale evidence explains ask for it
([deadlines](#deadlines), `DeadlineRefusalStreak`). A probe's prompt sample must pass the same filters as a serving sample
(`EngineV2Bridge.classifyPrefillSample`): a computation window of at least 1 ms
and a rate of at most 20,000 tokens per second (`maxPlausiblePrefillTps`). This
ceiling is equal to the coordinator's
[`MaxPrefillTPS`](https://github.com/Layr-Labs/darkbloom-platform/blob/d7de2162f2097fc9f47ae469e7933db1121482b2/coordinator/internal/registry/capacityvalue/normalize.go#L17),
and the coordinator drops a published rate above it. A probe that prefills
faster gives no prefill sample, but its decode sample still counts. One counted
probe is enough to complete the bootstrap. If no probe counts and no fresh
serving rate exists, the bootstrap fails. Failure backs off for 120 seconds;
interruption backs off for 30 seconds, except for an ordinary engine's first
bootstrap. Until that bootstrap finishes, a slot without a reviewed deadline
profile has no isolated prefill rate, so on an idle Mac [deadline admission](#deadlines)
admits coordinator requests unprojected and cannot refuse one as
`deadline_unreachable` (a busy Mac uses the contended rate, below). When a request preempts it, the bootstrap retries on the
next capacity tick (every half heartbeat, 2 s by default) that finds the Mac
idle for at least 0.5 seconds (`ModelCalibrationPolicy.fastRetryIdleGap`). That
retry also needs the gap, so neither it nor a shape-warmup session starts
between two requests of a burst. A bootstrap that a sustained burst keeps
preempting is retried at each such gap, and each preemption costs the request
that preempts it the probe step in flight. Evidence probes and native MiMo keep
the 30-second backoff; `DARKBLOOM_CALIBRATION_FAST_RETRY=0` restores it for the
bootstrap too.
Until an ordinary engine has an isolated prefill rate, a request that arrives
while the Mac is busy is priced at the slot's fresh contended prefill rate
instead of being admitted unprojected (`ContendedPrefillAdmission`, in
`EngineV2Bridge.firstTokenDeadlineAdmission`). Busy means another request is
active or submitting, on this model or another. The contended rate is
`contended_prefill`, at most 120 seconds old. This is the window of a slot
loaded lazily by a request, or of a burst from load on: unprojected, such a
request queued for as long as its absolute first-content deadline allowed.
Now one that cannot make its deadline is refused at once as
`deadline_unreachable`, and the coordinator routes it elsewhere. A contended
rate is at most the isolated one, so the projection errs toward refusing.
An idle Mac still admits unprojected: the request prefills alone and measures
the isolated rate. Isolated evidence, once it exists, always decides. Engines
with their own evidence recovery (GLM-5.3-Flash, native MiMo) and reviewed
calibrations are unchanged. Such a refusal does not count toward the refusal
streak below, which needs an idle Mac. `DARKBLOOM_CONTENDED_PREFILL_ADMISSION=0`
(forwarded by the LaunchAgent) restores the unprojected admission.
Since 0.10.25 that contended rate has a floor (`DeadlineRateFloor`, on by
default). A contended sample divides a prompt by its wall-clock window, waits
behind other work included, and one all-sizes average of such samples prices
every busy-Mac request for up to 120 seconds. The floor only lifts a fresh
contended rate: with none, the request is admitted unprojected or refused
exactly as before. Each lift is named in the decision's `prefill_rate_source`:
- `contended_size`: the fresh contended rate of this prompt's own size band
  (cold samples at most 120 seconds old, at least two since the band last
  restarted), when it is faster than the all-sizes rate;
- `floor`: one eighth of this Mac's own last isolated reference for the same
  model, artifact, KV backend and hardware (its calibration anchor, else its
  seeded isolated average). A serving slot keeps it in memory and in
  `prefill_reference.json` in the provider's folder (owner-only, numbers and the
  key's identity only, at most 64 entries and 64 KB, ignored when malformed or
  older than 7 days, never read through or written over a symbolic link or
  another non-file, checked afresh at each read and write), which an update
  keeps and `darkbloom unenroll`'s full exit removes. Nothing is remembered
  before a 0.10.25 provider has measured the model alone, including at the
  update to 0.10.25 itself;
- `fleet_floor`: one eighth of a shipped per-chip reference (the 10th percentile
  of fleet isolated rates from a named read, at least 5 Macs), read only when
  the Mac has no reference of its own. A chip with no entry gets no floor; the
  table may ship empty.

A slot's own isolated rate, once measured, decides as before: the fallback and
every lift are never reached again for that load. `DARKBLOOM_TTFT_RATE_FLOOR=0`
(forwarded by the LaunchAgent) restores 0.10.24's admission exactly and reads
or writes no file.
An unfinished bootstrap retries when that backoff expires even if its completed
probes left fresh partial rates. Fresh serving samples from an early request do
not suppress an unfinished first bootstrap either. Only completed native MiMo
maintenance waits for rate staleness. A replaced engine starts a new measurement epoch.

Before those probes, ordinary `EngineV2` slots run an excluded shape warmup
once per loaded engine (`ModelCalibrationPolicy.shapeWarmup`). MLX compiles
each kernel specialization from source on first use in a process, and macOS
caches the compiled libraries per app, keyed by source and GPU compiler. With a
cold cache (a new install, or the first start after macOS or the MLX kernel
sources change), the first long customer prompt paid those compiles; with the
warmup it matched later requests (measurements in the
[startup shape warmup report](../reports/2026-10-21-startup-shape-warmup-first-request.md)).
A warm cache leaves no measurable first-request penalty, so the
warmup first runs a greedy 128-token probe twice. Only a first run that
exceeds its repeat by more than the repeat itself and 750 ms proceeds to the
shape cells; otherwise they are skipped. One solo prompt covers stripe-wide
chunks, keys past MLX's 4,096-key looped-softmax limit and an unaligned tail.
One cell at the served width covers plain chunks beside decoding rows and decode
or MTP verify at that width. The excluded cells repeat token IDs from a short piece of plain text to reach the
requested length. The tokenizer processes only that short text before each cell.
Measured calibration requests still render complete chat templates.
Both non-probe cells use the artifact's default sampling. A cell
counts only when every row reaches its requested length: a row the sampler
stops early can retire before later rows join, so the cell reruns with another
prompt, and its third try is accepted so an artifact that always stops early
cannot keep the warmup due
(`provider-swift/Sources/ProviderCore/Inference/Performance/ModelCalibrationPolicy.swift`,
`shapeWarmupCellTries`). No probe
or cell trains a rate or counter. They share a 20-second wall budget that
includes seed encoding. The budget is checked after synchronous encoding returns. A timeout or refusal completes the attempt; only
preemption leaves it due, and the retry resumes after the probes and cells
already finished. Each finished pass records the served width it covered
(`ModelCalibrationState.shapeWarmupWidth`). If the probe judged the cache cold
(or the mode is `always`) and serving concurrency later grows past that width
(posture returns to nominal, or the KV grant grows), the warmup is due again and
the next idle session runs only the wider width's cell
(`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+ShapeWarmup.swift`,
`shapeWarmupDue`); a narrower width never lowers the record. The probe judges
the whole cache from its one short shape, so a cache that holds it but not the
long-prompt or served-width kernels (a process stopped between the probe and the
cells, an earlier attempt the budget cut short, or a cache that only saw short
prompts) skips the cells, and the first such request compiles them as before.

The startup preload warms each loaded model after any passing self-test, before
registration (or before a standalone listener opens), so routed traffic cannot
preempt it; a local-endpoint request still can. Posture does not gate this pass
because it measures nothing, and the registration gate's timeout still bounds
the preload. Later engines (lazy loads, MTP replacement engines) run it in the
idle calibration session after a 0.5-second pause that lets a triggering request
preempt first. Slots with a reviewed deadline profile run it alone under the same
idle gate, and standalone servers retry deferred engines from their 5-second
sweep tick. Each attempt logs its outcome, duration and probe times.
`DARKBLOOM_TTFT_SHAPE_WARMUP=0` restores the plain probes and `always` skips the
shader-cache probe; the launchd job forwards it.

Transaction-owned native MiMo slots retain the wider bootstrap and periodic
maintenance in `ModelCalibrationPolicy`: short and up-to-4,096-token text cells,
affordable concurrency sweeps and solo refresh after 90 seconds. The existing
15-second group deadline, context/KV limits and affordability checks bound work.
All calibration requires an idle Mac in nominal thermal state outside Low Power
Mode. Slots with a reviewed deadline profile never calibrate, because bounded
probes must not enter deadline-qualified rates; those profiles keep their own
applicability and posture checks.

`IdleCalibrationCoordinator.beginForeground` cancels the probe when a customer
request on any model arrives. Ordinary engines use `EngineV2.submitWithRetirement`
to retain shared service and KV reservations until the actual submitted stream
generation retires, including after an early watchdog terminal or cancelled
waiter. The customer's original first-content deadline continues through this
wait. Unsupported custom adapters remain ineligible until they expose a trusted
retirement boundary. Unload and shutdown stop calibration without retaining
retired weights.

Only completed, uncached, isolated receipts seed solo rates. Batched measurements
populate workload buckets without replacing solo admission rates. Calibration
produces no served-request/output-token counters; its actual in-flight work stays
visible until retirement. Prefill receipts retain their calibration identity
after cell cleanup, so delayed callback consumption cannot turn a cancelled
probe into serving counters or rate evidence. Fresh evidence is published through existing capacity
heartbeats. Memory floors, concurrency ceilings and deadline enforcement remain
unchanged. Scheduling is asynchronous: registration and customer service do not
wait for the full calibration plan to finish. Once completed slot publication
reaches this handoff, cancelling its load caller does not turn the resident slot into a failed
load; shutdown and slot-owner validity checks still apply. See the calibration entries in the
[code map](#code-map) for the enforcing paths and symbols.

Each cell stages its numeric prefill/decode observations until all its requests
have retired. Posture is checked before the cell and again before publication.
A failed, cancelled or non-nominal cell discards its own staged observations
and leaves the bootstrap retryable, including for the final cell. Earlier valid
cells and independent serving observations remain intact. Serving observations
still publish immediately, through the same rate/EWMA application helper.

### One request through the engine

The provider rejects `input_audio` parts for unknown or unsupported architectures
in every message role with HTTP 400 before model acquisition, prompt rendering
or media decoding. Local and encrypted ingress consult provider-owned resident
or advertised model metadata, never a request-name heuristic or a cold tokenizer
load. Exact `mimo_v2` metadata may select ordinary native acquisition; the acquired
architecture and the bridge's actual issued audio profile must still validate.
Generic vision preparation and text-only tokenization reject audio unconditionally;
native MiMo uses its separately owned preparation path and exact media accounting.
`MediaIngest.rejectUnsupportedAudio` in
`provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift` is shared
by scheduler ingress, prompt-contract tokenization and media preparation. SDK
parsing of the wire part alone does not authorize an audio decoder or model load.

```mermaid
sequenceDiagram
    participant C as Coordinator / local client
    participant S as MultiModelBatchSchedulerEngine
    participant B as EngineV2Bridge
    participant K as SSDPrefixCache + GlobalKVCacheBudget
    participant E as EngineV2 (CBv2)
    C->>S: OpenAI ChatCompletionRequest
    S->>S: render chat template, resolve tool parser / tool-choice, build CBv2TokenConstraint
    S->>B: submitTokenized(tokens, request)
    B->>B: normalise request id; FirstContentDeadline.check(); samplingParams
    B->>E: probe resident prefix [text-only]
    B->>K: stage useful SSD prefix if longer; reserve prompt+maxTokens [contiguous slots]
    B->>E: submit(CBv2Request, firstTokenDeadlineAdmission?)
    E->>E: admit → adopt reusable state → prefill chunks → decode steps
    E-->>B: publish complete recurrent / historical checkpoints [successful donor]
    E-->>B: token events … terminal CBv2Usage(CBv2RequestTiming)
    B-->>S: detokenised GenerationEvent stream
    S-->>C: SSE chunks / final response
```

Before it decrypts a coordinator request, a release build checks that no
other process has modified the serving process since it started and that
nothing traces it (`ServingTripwire.check`,
`provider-swift/Sources/ProviderCore/Security/ServingHardening.swift`); if
either fails, the process stops rather than open the request. Local and test
builds skip the check. For coordinator requests, `ProviderLoop+InferenceHandler.swift` decrypts the
request body and precomputes the X25519 `beforenm` shared key in one pass
(`NodeKeyPair.decryptAndPrecomputeSharedKey`, with `publicKeyBase64` cached on
`NodeKeyPair`, direct `(authenticatedCipherText:nonce:)` slicing to avoid a
redundant ciphertext copy, and stable heap-allocated `ReleasedBuffer` zeroing
after final release on a background queue), registers cancellation synchronously on the `OSAllocatedUnfairLock`-backed
`InferenceCancellationRegistry`, skips redundant per-request
`IOPMAssertionCreateWithName` Mach IPC when already covered by `serve()`'s
process-lifetime `beginActivity(.idleSystemSleepDisabled)`
(`InferencePowerAssertion.acquireCoveredByProcessActivity`), encrypts each
SSE frame, and sends it through `SendHandle.sendChunk`. The serial queue in
`provider-swift/Sources/ProviderCore/Coordinator/ChunkBatcher.swift` flushes
the first content chunk on an idle wire (or when `flushImmediately: true`)
directly on the initial queue turn without deferring to a second `queue.async`
hop, while keeping 1-turn coalescing for subsequent decode bursts arriving
within `burstCoalesceWindow` (2 ms) for `ChunkFrameWriter`, and `SendHandle.send`
flushes queued frames before sending a terminal message. On that queue, `ChunkBatcher.enqueue`
drops a frame immediately if no session sink is bound. It cannot leave that
frame pending for a deferred flush after a replacement session binds.
`CoordinatorClient+Connection.swift` unbinds the old session during teardown;
`ProviderLoop+Cancellation.swift` cancels its in-flight requests separately.
The sink check occurs when the enqueue closure runs, not when its caller
submits the frame. `SendHandle` and `ChunkSender` persist across reconnects,
so an old request's frame processed after a replacement sink binds still
passes this check; it does not enforce request-to-session identity.

A coordinator request stopped after it sent output settles with the usage it
delivered (`StreamedGenerationUsage.cancelledTerminal`) and is counted for
`darkbloom status` under what stopped it (`EndedEarlyCounts`,
`provider-swift/Sources/ProviderCore/Inference/Engine/InferenceEarlyEnd.swift`).
The first cancel of the request's `InferenceCancellationToken` names the cause:
the coordinator's `cancel` with its optional `reason` and `paid`
(`routeCoordinatorCancel`), a dropped connection
(`handleCoordinatorDisconnected`), or this Mac's own stop (`handleCancellation`
with `localCause`; a local cancel that names no cause is never counted as
paid). A paid stop
(`InferenceEarlyEndCause.isPaid`) that lands after the engine finished the
answer with `stop` or `length` is not counted: the bridge records that finish
on the request's `EngineV2RequestUsageSignal` (`answerFinished`) before it
yields the terminal events, and the coordinator pays the request as delivered.
An unpaid stop counts wherever it lands: the frames loop may not have sent the
finished answer yet, and nothing is paid for it.

While an answer runs, `darkbloom status` lists it (`Answers in progress`), since
the served counters move only at its finish. Each capacity tick,
`ProviderLoop.refreshRunningRequests` reads every bridge's active requests
(`EngineV2Bridge.runningRequestSamples`: the admission and first-token instants
and the output tokens `recordProgress` already counts per delta, so no
per-token work is added; the engine's own calibration, shape-warmup and
shader-cache probes and a pair's warmup canary are skipped), and
`RunningRequestProgressTracker`
(`provider-swift/Sources/ProviderCore/Service/DaemonRunningRequests.swift`)
turns them into the daemon state's `running_requests`: model, elapsed, tokens
so far, the rate since the previous sample, and a short hash of the request ID.
A Mac that serves only you lists them as well: the standalone server samples
its resident slots' bridges the same way, at most every 2 s, into the state it
writes every 250 ms
(`provider-swift/Sources/ProviderCore/Server/StandaloneServer+RunningRequests.swift`,
`runningRequestsForState`). A pair's leading Mac lists the pair's answers when
the pair serves through Darkbloom, since its part holds the pair's bridge; a
pair that serves only on its local API (`DistributedLocalServer`) writes no
state file, so it lists none. Nemotron Super's owner route bypasses the bridge,
so its answers are not listed.

Decoded text keeps a character the tokenizer writes as `<0xHH>` tokens wherever it
falls. swift-transformers' `ByteFallbackDecoder` releases those tokens only when a
later token arrives, so a decode ending in them drops them and shows nothing pending.
Gemma 4 writes characters outside its vocabulary this way, so `LocalTokenizerBridge.decode`
(`provider-swift/Sources/ProviderCore/Inference/Prompting/LocalTokenizerLoader.swift`)
releases a trailing run itself. A partial run reads as U+FFFD, which `DetokenizerV2`
holds back, so its segment restart cannot land inside a character. A decoder that
spells or releases these tokens turns this off.

The chat template is rendered on every request, on a thread of its own with a
16 MiB stack (`TemplateRenderStack`,
`provider-swift/Sources/ProviderCore/Inference/Prompting/TemplateRenderStack.swift`)
at the caller's quality of service, while the request's thread waits. A
template that formats a tool schema with a recursive macro, as Gemma 4's and
GPT-OSS's do, recurses in the Jinja interpreter once per schema level, and a
request's own thread has a 512 KiB stack, less than a deeply nested schema
needs, while a request may nest 64 levels (`JSONNestingLimit`). The render
stack holds that depth with room to spare in release and debug builds, and the
rendered tokens are unchanged.

When caching is enabled for
the request, `LocalTokenizerBridge` encodes the rendered prompt through
`PromptTokenCache` (`provider-swift/Sources/ProviderCore/Inference/Prompting/PromptTokenCache.swift`):
it cuts the text where an added token begins, under the conditions in which the
swift-transformers encoder already encodes those pieces independently, and
reuses the token IDs of pieces seen before in the same prefix-cache scope. New
long prompts encode their pieces on up to four cores. `PromptPieceTokenStore.lookup`
snapshots all of a request's hits before promoting them between its two bounded
generations: a promotion that rotates the cache cannot turn a later piece in
the same lookup into a miss. Token arrays share storage during that snapshot;
the existing admission and byte bounds still apply. Batches with no old-generation
hits return the snapshot without a promotion pass. The cache renders Gemma 4
and GPT-OSS templates through `ChatTemplateLoopRewrites`, linear-time forms of
their per-message history scans that render the same text, so render time no
longer grows with the square of the history length. The IDs equal the unchanged
`applyChatTemplate` path's: tokenizers or templates outside
those conditions, or failing a load-time comparison, keep that path, and
sampled background comparisons against the served template disable reuse on a
mismatch, or when the served template rejects a prompt the cache rendered. Reuse
never crosses a cache scope; `DARKBLOOM_TTFT_PROMPT_CACHE=0` restores the
unchanged path
([configuration](../reference/configuration.md#prompt-preparation-and-admission)).
A piece unused for `DARKBLOOM_TTFT_PROMPT_CACHE_TTL_SECONDS` (30 minutes by
default) is never returned again, and a sweep at least once a minute removes it,
also on an idle Mac. Reuse restarts its TTL; `0` keeps pieces until they are
displaced (`PromptPieceTokenStore`).

Decoded text keeps the spacing the tokens spell, unless the tokenizer config sets
`clean_up_tokenization_spaces` to true. swift-transformers reads an absent key as
true, which drops the space in sequences such as ` .`, ` ,`, ` ?`, ` !` and ` 's`,
and can make a streamed decode repeat bytes it already sent. Gemma 4's published
config omits the key. `LocalTokenizerLoader`
(`provider-swift/Sources/ProviderCore/Inference/Prompting/LocalTokenizerLoader.swift`)
resolves an absent key to false in memory, as Python Transformers does, and keeps
an explicit Boolean. Input IDs, sampling and cache keys do not depend on it.

Bridge-side order (`EngineV2Bridge.submitTokenized`): request-id
normalisation (`maxRequestIdLength = 256`; duplicates rejected) → first
deadline check → translation (`maxTokens = outputTokens(requested:promptTokens:)`: an omitted `max_tokens` is the
slot's 32,768-token default cut to the window the prompt leaves; every single-Mac slot refuses a prompt that fills
its window, its advertised context else its model's, `promptExceedsContext`, and cuts a larger `max_tokens` to what
the prompt leaves; a pair keeps its own limits) → resident probe / useful SSD stage → shared-KV reservation (contiguous slots
only; segmented paged admission and backing use the shared native process owner) → final deadline
check → engine request-id mint → `engine.submit`. The terminal `CBv2Usage`
carries `CBv2RequestTiming`, copied verbatim onto the wire and folded into
`EngineProfile` (`EngineV2Bridge+Profile.swift`).

A streamed request on the local API carries a `LocalPrefillProgress`
(`provider-swift/Sources/ProviderCore/Server/LocalPrefillProgress.swift`, the task-local
`LocalPrefillProgress.current` that `LocalChatUploadResponder` binds around the frames call). The
bridge reports into it what the engine reports of the prompt: its tokens once the engine admits the
request (`accept(promptTokens:)` after `holdHeadUntilAdmitted`; on a pair's API once its engine accepts it),
all of them from `CBv2Request.onPrefillCompleted`, and the end at the
first committed token (the pump's first-token branch) or when the pump ends without one. The engine
publishes no count in between (`EngineLoopV2` keeps each row's `numComputedTokens` for its prefill
lease only), so until the prompt is done the API's comments give only its size
(`: prefill in progress, <total> prompt tokens`), never a count the engine didn't report. Coordinator
requests have none, and neither do calibration probes: a calibration session that a streamed request's
model load starts (`scheduleLoadedModelCalibration`) inherits the request's task-locals, so
`runModelCalibrationRequest` unbinds `current` around its submit, and the probe neither says nor ends
the request's progress. Nothing runs per token
([prefill progress](../provider/direct-mode.md#a-long-prompts-progress)).

The SSD stage runs before `engine.submit`, off the engine queue, while the
engine may be evaluating another request's prefill chunk under MLX-Swift's
process-wide `evalLock`. A provider-staged complete-checkpoint import therefore
creates its destinations already available from host bytes and never evaluates
or fences them, so staging does not wait for that chunk; its CPU decode tests each
restored row once for values the native dtype cannot hold, and a refused row never
reaches a destination
([destination contract](../reference/ssd-kv-cache.md#complete-checkpoint-payload),
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/CompleteCheckpointTransfer.swift`
(`CBv2CompleteCheckpointImport`)).
That decode runs on up to eight cores (at most half the active ones), 1,024
whole rows at a time, and writes a paged native layer's rows straight to their
page addresses (`CBv2PagedCheckpointStorage.rowTargets`, the addresses its
`append` writes); other destinations keep the ordered copies. Each row's bytes
depend only on its coded bytes, so the staged state is the one a single thread
leaves. When the serving pool wraps zero-fill-on-demand pages
(`hostZeroedSegments`), the staged checkpoint's pages are wrapped the same way
instead of being copied from host zeros. Before this, a 1,024-token Gemma 4 26B
hit staged in about 141 ms on an M5 Ultra, mostly the one-thread decode and the
page allocation, against about 30 ms for Qwen 3.6, whose checkpoints are
native. `DARKBLOOM_PREFIX_CACHE_PARALLEL_STAGE=0` keeps the decode on one
thread
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/NativeCheckpointRowCodec.swift`,
`CBv2NativeCheckpointRowDecoder`).

A donor's stream retires only after its complete checkpoint is published
(`EngineLoopV2.finishAfterCompletePrefixPublication`), so export time holds the
donor's rows and reservations. It is added to the response's end only where the
terminal follows publication: seeded donors, Nemotron Super, native-tracked engines, and every
donor when `DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION` is disabled (`0`/`false`/`no`/`off`)
([early terminal](#prompt-completion-measurements-and-qualified-profiles)).
At a quantized checkpoint precision, export encodes each older attention row
on the CPU and writes the scalar codec's exact
bytes ([conversion](../reference/ssd-kv-cache.md#complete-checkpoint-payload),
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/NativeQuantizedCheckpointTensorSource.swift`).
It reads a head's consecutive native rows from the source in batches of up to
256 KiB (`CBv2NativeCheckpointRowCodec.exportBatchBytes`), so a read's fixed
cost is paid per batch: under GLM-5.3-Flash's native profile each read
revalidates the publication's native binding. With one read per row, a
200k-token prompt's stream on an M5 Ultra stayed open 63 s after its last
token, about 28 µs per coded row, of which coding took about 3 µs. Each batch is coded on up to four cores
(`exportCodingWorkers`, a quarter of the active ones), one prepared encoder
per core, and the encoder rotates eight lanes at a time with the scalar
butterflies' additions in the same order, so the bytes and the first refused
row are those of coding row by row (`CBv2NativeCheckpointBatchCoding`).

Segmented paged admission no longer waits for queued GPU work. A released row's
free 64 MiB segments are parked per pool, up to `min(2 GiB, slot grant / 8)`,
outside the grant, floor and ledger charge, and the next admission of the same
size class reinstalls them. New segments wrap zero-fill-on-demand host pages
when their size is a whole number of VM pages, so growth neither zero-fills on
the device nor waits on a stream synchronize under the process-wide MLX eval
lock. A provider-staged (non-native) complete prefix restore grows the backing
for the rest of its request's length the same way, inside `applyAdoption` before
the first prefill launch (`PagedKVPool.importCheckpoint`); other sizes and
native-bound restores keep the device fill
(`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+SegmentedBackend.swift`
(`makeSegmentedPagedBackend`),
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedKVSegments.swift`
(`cbv2ZeroFilledPages`)). Parked backing is dropped on a refused admission, on
a process-wide release request (memory pressure, a refused charge, a load gate
or startup-preload check short of memory) and after 30 s of engine idleness.
The proactive allocator-cache sweep flushes between busy engines' steps only
when the pool crowds out admission headroom
(`KVPoolReclaimer.proactiveWindow`); otherwise it waits for 5 s of whole-Mac
idleness and clears while request admission waits
(`WholeMacServiceBudget.performIfIdle`).
`DARKBLOOM_TTFT_SEGMENT_RETENTION=0` and `DARKBLOOM_TTFT_IDLE_CACHE_SWEEP=0`
restore the previous behavior ([configuration](../reference/configuration.md)).

The SDK's separate busy-step allocator governor defaults off. On M5 Ultra it
reduced B4 decode throughput by 6–8% and increased cold 64K TTFT by 10%.
`DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR=1` enables step-boundary pressure checks
and early graph root release. Provider pressure handling, OOM containment
and idle cache trimming operate independently of this switch.

Page placement keeps a busy pool's segmented decode at one pass per layer. The
decode binds at most 17 segments per pass
(`PagedSegmentDispatchPlan.maximumBindings`), so a layer whose partitions touch
more segments needs more passes, issued one after another. A group's free pages
form two tiers (`PagedKVFreePages`): pages that a prefix-cache alias still names
wait in eviction order and are reused only when no other page is free; every
other free page is placed by address. Each segment's usable pages split into
runs of 16 pages, one 256-token partition. A request's layer continues in the
run of its last page, then takes a free run in the same segment, then one in the
segment with the most free runs, so requests that start together use different
segments; only when no run is free does it take the lowest free page. Before, a
retired request's pages went to the front of one shared free list and the next
requests filled those holes across many segments, which took about one pass per
partition once a busy engine had retired its first requests
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedKVFreePages.swift`).

Resident publication uses a submission-unique `prefixCacheReceiptID`; the
sampling engine ID can repeat after a seeded request completes. The bridge
correlates checkpoint callbacks to that receipt so delayed donor callbacks
cannot advertise a successor's prompt. Ready anchors describe actual input
checkpoints, and billing retains the engine's actual matched/saved token counts
(`EngineV2Bridge+PrefixCache.swift`, `ResidentPrefixCacheEvidence.swift`).

### A request's cache policy

A coordinator request's sealed `cache_policy`
([protocol](../reference/protocol-messages.md#sealed-cache-policy)) reaches the
bridge with the scope (`ProviderLoop.handleInferenceRequest`, the scheduler
engine and the Nemotron Super owner pass it on), and
`PrefixCacheSubmissionPolicy` decides there what it changes
(`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+CachePolicy.swift`).
A `memory_only` text request on a single-Mac slot with a RAM-only tier keeps
its prefix cache. Its receipt is minted in the memory-only range
(`MemoryOnlyReceipt`), the bridge stages from the slot's
`MemoryOnlyCheckpointTier`, and the SSD store hands the engine's take and
donation for that receipt to the tier
([RAM-only tier](prefix-cache.md#ram-only-tier-for-memory_only-requests)).
Everywhere else (media, a pair, a slot without the tier or with a tier
budget of 0) it runs with `prefixCacheEnabled` off: the engine then makes no
prefix lookup, capture or donation, and a pair's ranks get
`ClusterWorkerPrefixCache.disabled`. In both
cases the bridge stages nothing from the SSD tier and registers no SSD ready
receipt or donation demand, the scheduler skips the prompt-token piece cache,
and no SSD read, write or index path accepts the receipt. Its answer and usage
are otherwise those of an uncached request, or of a cache hit with tier
`memory`. The local API serves its requests under
`DARKBLOOM_LOCAL_CACHE_POLICY` instead ([local
API](../provider/direct-mode.md#cache-policy-of-local-requests)).

### Blind request bounds

A [blind request](../reference/protocol-messages.md#blind-requests) is held
to the bounds the coordinator signed on every engine path it can take. The
handler sets the task-local `BlindRequestBounds.current` around the stream's
start, and the bridge checks it in every submission
(`EngineV2Bridge.submitTokenized`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Submission.swift`),
which the scheduler engine, the loop-exit continuation and the managed
Nemotron Super owner all submit through, and in every output budget it sizes
(`EngineV2Bridge.outputTokens`), which bounds a submission's limit, the
budget a loop exit's continuation is cut from and the managed Super owner's
limit for a raw body that names none. The first submission's tokenized
prompt must fit `prompt_token_bound`: a longer one is refused before
admission (`prompt_bound_exceeded`), and its lookup settles as a policy
refusal. A later submission (a loop exit's continuation) carries the
request's own output and is not compared. No budget exceeds the signed
`max_tokens`, so neither does the request's whole output. A blind request whose stream reaches its first
content without a submission having applied the bounds ends there, refused
with `posture` (`ProviderLoop.handleInferenceRequest`,
`provider-swift/Sources/ProviderCore/Blind/BlindRequestBounds.swift`).

### `CBv2RequestTiming`

Stamped by the engine thread only; instants are nanoseconds from the enqueue
instant (`0` = not observed, observed values clamped ≥ 1); durations are
elapsed nanoseconds. Numerics only — never tokens, text or hashes
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/CBv2Contracts.swift`,
`CBv2RequestTiming`).

| Field | Meaning |
|---|---|
| `admittedNanos` | First step whose plan included the row (queue wait) |
| `kvAllocatedNanos` | Per-layer KV state allocated (`ensureKVState`) |
| `prefillFirstLaunchNanos` | First step that launched one of the row's prefill chunks |
| `promptComputedNanos` | Finalize of the step where `numComputedTokens >= promptTokens` |
| `firstTokenNanos` | Finalize of the step that confirmed the first generated token (excludes detokenisation) |
| `finishedNanos` | `finishRequest` instant |
| `readmissions`, `preemptions`, `capacityRequeues` | Waiting→running crossings after the first admission; preemptions; capacity requeues |
| `prefillChunks`, `packedPrefillChunks`, `visionChunks`, `soloStripeChunks` | Prefill chunk forwards: all; in a rectangular `[B, chunk]` cohort; carrying image spans; solo chunks wider than `prefillChunkSize` |
| `prefillChunkTokensMax` | Widest prefill chunk |
| `decodeSteps`, `chainedDecodeSteps` | Finalized steps confirming a token beyond the first (an MTP round with ≥ 1 confirmed token counts once); of those, chained-decode launches |
| `batchRowsSum`, `batchRowsMin`, `batchRowsMax` | Token-producing rows per participated step |
| `stepLatencyNanosSum`, `stepLatencyNanosMax` | Readback-done − `wallStartedNanos`, summed and max |
| `mtpRounds`, `mtpProposed`, `mtpAccepted` | MTP verify rounds, drafted tokens, accepted tokens |
| `pausedNanos`, `pauseCount` | Backpressure pause time and transitions |
| `detokDelayFirstNanos` | First token only: engine confirm → detokenised emit |
| `prefixLookupNanos`, `prefixAdoptionNanos` | Submit-thread prefix lookup (hash + lookup + plan); `applyAdoption` on the engine thread |

### Scheduler and loop configuration

| Setting | Value in production | Code |
|---|---|---|
| `maxConcurrentRequests` | `engine_v2_max_concurrent` (default and clamp: [`../provider/cli-reference.md#providertoml-keys-read-by-the-cli`](../provider/cli-reference.md#providertoml-keys-read-by-the-cli); per-model map `engine_v2_max_concurrent_by_model`) | `provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift`, `productionSchedulerConfig` |
| `prefillChunkSize` / `maxBatchedTokensPerStep` | 2048 / 4096 (`widePrefillChunkTokens`; the step defaults to twice the chunk) for Gemma 4 (`usesWidePrefillChunk`); 1024 / 2048 (`qwen38PrefillChunkTokens`) for the Qwen3.8-27B builds on an M5 Ultra (`usesQwen38PrefillChunk`, `DARKBLOOM_QWEN38_PREFILL_CHUNK=0` restores 512); 512 / 4096 (raised to `max(chunk, stripe)`) for Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`); 512 / 2048 (`CBv2SchedulerConfig` init defaults) for every other family; `DARKBLOOM_CBV2_PREFILL_CHUNK`, `DARKBLOOM_CBV2_STEP_TOKENS` | `EngineV2Factory+Configuration.swift` (`prefillGeometry`) |
| `maxWaiting` | 64 (`CBv2SchedulerConfig` init default) | `CBv2Contracts.swift`, `CBv2SchedulerConfig` |
| `soloPrefillStripeTokens` | 4096 for dense Qwen3.5/3.8 (`Qwen35Model`, not `Qwen35MoEModel`) and Qwen4-35B-A3B (`defaultQwen4MoESoloPrefillStripeTokens`, promoted into its fixed prefill chunk grid alongside `maxBatchedTokensPerStep`); 2048 (`defaultSoloPrefillStripeTokens`) for other families on the 512-token chunk; none for Gemma 4, because a stripe arms only above the plain chunk; `DARKBLOOM_CBV2_SOLO_PREFILL_STRIPE` | `EngineV2Factory+Configuration.swift` (`soloPrefillStripeTokens`) |
| `bidirectionalMediaPrefillChunkCeiling` | 512 whenever the plain chunk is wider, otherwise unset | `EngineV2Factory+Configuration.swift` (`prefillGeometry`); `CBv2Contracts.swift` (`plainPrefillChunkSize`) |
| `demandedLatestCheckpointMinimumTokens` | The paged complete store's effective-token floor for dense Qwen3.5/3.8 (`Qwen35Model`, not `Qwen35MoEModel`), otherwise unset: a range ends just below the prompt end when that saves at least the floor ([end-of-prompt boundary](prefix-cache.md#streamed-complete-checkpoints)) | `EngineV2Factory+DemandedCheckpoint.swift` (`demandedLatestCheckpointMinimumTokens`) |
| `maxConcurrentPartialPrefills` | 1; `DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS` | `EngineV2Factory+Configuration.swift`, `maxPartialPrefillsKey` |
| Prompt-chunk attention | 128-query blocks (`DARKBLOOM_CBV2_ATTN_QUERY_BLOCK`; paged blocks other than Qwen4 QSA build an absolute mask), bounding the composed score tensor. A full-attention chunk with no window, softcap, vision span or bidirectional mask, whose head_dim MLX fuses (64/72/80/96/128; 256 on NAX from 1024 queries in bf16/fp16), is one `.causal` call on either KV backend (live packed paged KV keeps its own path); `DARKBLOOM_TTFT_FUSED_CAUSAL_PREFILL=0` restores blocks | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/AttentionV1.swift` (`usesFusedCausalPrefill`), `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedLayerCache.swift` (`prefillAttend`) |
| `enablePrefixCache` | true when the slot has an effective SSD cache, enabled paged resident cache, or recurrent checkpoint-bank configuration, or complete SSD checkpoint store; engine capability gates still apply | `EngineV2Factory+Production.swift` (`assembleProductionBuild`), `EngineV2.swift` |
| `requestTimeout` | 120 s legacy total wall, used only when `DARKBLOOM_CBV2_LEGACY_REQUEST_TIMEOUT` is affirmative | `EngineLoopV2.swift`, `CBv2EngineLoopConfig`; `EngineV2Factory+Configuration.swift` |
| `stepTimeout` | 30 s; 120 s (the prefill progress lease) for native MiMo, because a watchdog trip seals a native engine for good and a healthy MiMo prefill step can pass 30 s on an M3 Ultra | `CBv2EngineLoopConfig`; `MiMoV26PrefillProfile.swift` (`nativeMiMoLoopConfig`) |
| `admissionLease`, `prefillProgressLease`, `decodeProgressLease`, `backpressureLease` | 120 s each | `CBv2EngineLoopConfig` |
| `safetyCeilingDecodeFloorTPS` | 5 | `CBv2EngineLoopConfig` |

Environment variables are named here, never defaulted; defaults live in
[`../reference/configuration.md`](../reference/configuration.md).

### Gemma 4 native dispatch

The pinned SDK reduces Gemma 4 dispatch overhead in the shared text tower.
`Gemma4MLP` uses the existing compiled GeGLU product for matching GPU
FP16/BF16/FP32 inputs; CPU execution, mixed dtypes and disabled compiled decode
retain the prior expression. The intermediate dtype and model parameter names,
quantization, loaders and adapter paths are preserved. Sources:
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4Text.swift`
(`gemma4GeluProduct`), `libs/mlx-swift-lm/Libraries/MLXLMCommon/SwitchLayers.swift`
(`compiledGeGLU`).

This change does not alter command-buffer submission: Gemma 4's decode limits
are the separate [operation-count policy](#gemma-decode-command-buffers).
Step-width, admission and memory-pressure checks, paged attention, prefix
caching and SSD write policy are unchanged. See the
[hardware and memory qualification](hardware-support.md#gemma-4-dispatch-qualification)
for the measured memory scope.

An [initial endpoint A/B/B/A screen](https://github.com/Layr-Labs/mlx-swift-lm/blob/a63b4c69b73f05ff3e08ed51d22bcbb60a2a1447/docs/benchmarks/gemma4-lossless-dispatch-2026-10-25/README.md) of
`gemma-4-26b-qat-4bit` on one M5 Max measured a 3.45% and 3.90% improvement in
the two paired orderings of the HTTP decode proxy: approximately 99.2–99.6 to
103.0–103.1 tok/s. Each leg used two fixed single-request prompts with 8,192
cached tokens and 256 completion tokens, with exact MTP acceptance in both arms.
Outputs and completion usage matched; the same candidate passed 12 endpoint
capability smokes. That candidate also carried an earlier scoped command-buffer
limit (100 operations or 512 M distinct input elements, production geometry
only), which the operation-count policy has since replaced. The measurement
therefore does not isolate the GeGLU product, and it establishes no prefill,
broader-concurrency or sustained-load gain. The shared tower serves
text and VLM callers. Downstream clustering integration requires merging the
shared-layer change with its stage-specific projection policies and separately
qualifying command-buffer integration; updating its SDK pin alone is insufficient.
Clustering and non-M5 performance are unmeasured.

### Gemma 4 compiled feed-forward dispatch

The pinned SDK also reuses a shape-specialized graph for the existing Gemma 4
feed-forward expression. Eligible stock evaluation-mode MoE layers pass their
live parameter arrays as explicit compiled state, preserving the original input
geometry, routing, arithmetic order and output dtype. Child-module identity
changes invalidate the old trace; direct parameter updates and checkpoint
materialization remain visible without a second parameter tree. Sources:
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4Text.swift`
(`feedforward`, `feedforwardCompilationState`),
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4CompiledFeedforward.swift`
(`Gemma4CompiledFeedforwardCache`).

The path requires GPU BF16 inputs, sequence width 1 or 2 (width 3: see below), and either batch size
1–7 with `B * S * topK < 64`, or `B * S * topK >= 64` with `B * S <= 16` outside a
scoped batch-decode or prompt projection ([mlx-swift-lm
#450](https://github.com/Layr-Labs/mlx-swift-lm/pull/450): at top-8, decode of
8–16 rows and verification of 4–8 two-token rows). The trace then sorts the expert
assignments exactly as the eager graph does.
Width 3 (two-draft MTP verification) takes the trace only below 64 assignments
outside those scopes (`Gemma4CompiledFeedforwardCache.admitsShape`).
`DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_SORTED=0` keeps the sorted steps (64 or more
assignments) eager while `DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD` stays on. Expert banks must be
affine4 in groups of 64 or 32 (the
QAT-lattice experts of the current Gemma 4 26B build, SDK `main` since
[mlx-swift-lm #444](https://github.com/Layr-Labs/mlx-swift-lm/pull/444)); dense
and router projections may be affine4 or affine8/group64. Scheduled prefill, CPU
execution, training, adapters or custom children, fused expert layouts, unsupported formats
and active component diagnostics retain the eager expression. The default follows
the existing compiled-decode setting; `MLX_COMPILED_DECODE=0` or
`DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD=0` disables this holder. Attention, PLE,
layer scalars, MTP acceptance/depth, admission, paged KV, prefix caching and SSD
writes remain outside the change.

An [incremental endpoint A/B/B/A comparison](https://github.com/Layr-Labs/mlx-swift-lm/blob/221304cd52fdd701b41edeae4ed0e4070855983e/docs/benchmarks/gemma4-compiled-feedforward-2026-10-26/README.md)
of `gemma-4-26b-qat-4bit` on one M5 Max measured 2.5–3.2% faster HTTP decode
proxy over the prior dispatch change: 102.19 to 105.43 tok/s in one ordering and
102.94 to 105.48 in the reverse pairing. Each leg used the same two single-request
prompts, 8,192 cached tokens and 256 completion tokens, with natural adaptive MTP
and exact acceptance. Outputs and usage matched in both paired orderings and
same-arm controls. The separate C4 comparison was rejected because 7 of 8
same-arm outputs differed in both A/A and B/B; it establishes no concurrency gain.
An initial capability run had one reasoning-output variant; three immediate
repeats and a later full 12-case run matched the baseline. Those initial and
repeat results are retained, with no established attribution for the variation.

The SDK report records 11 focused tests in each feature mode and 690 exact
within-shape comparisons using original checkpoint tensors across all 30 layers.
These do not prove every complete-model trajectory. See the
[resource-lifetime qualification](hardware-support.md#gemma-4-compiled-feed-forward-qualification)
for memory scope. Cold prefill, other chips and clustering remain unmeasured.
Clustering adoption also requires merging its separate projection policies and
qualifying trace identity and evaluation modes; changing its SDK pin is insufficient.

### Gemma 4 row-mapped NAX prefill

The pinned SDK enables a guarded route for the sorted Gemma 4 expert gate/up
products. Each NAX product reads the original token row through the existing
sorted assignment map, avoiding the expanded activation gather. Gate and up
remain separate outputs with the same K16 MMA sequence, FP32 accumulation and
BF16 dequantization/stores; GeGLU, down projection and weighted reduction retain
their original expressions. Sources:
`libs/mlx-swift-lm/Libraries/MLXLMCommon/SwitchLayers.swift`
(`callAndWeightedReduce`),
`libs/mlx-swift-lm/Libraries/MLXLMCommon/Gemma4RowMappedNAX.swift`
(`tryPair`, `supportsDownProjection`),
`libs/mlx-swift-lm/Libraries/MLXLMCommon/Gemma4RowMappedNAXKernel.swift` (`pair`).

The route requires stock evaluation-mode Gemma GeGLU, H2816/F704/E128/topK8,
BF16 activations, affine4/group64 expert banks and 64–2048 production-prefill
tokens. NAX must be available on the default GPU stream and every participating
array must be ordinary and untraced. Unsupported shapes, custom children or
adapters, training, transformations, CPU and custom-stream execution retain the
complete original graph. Parameters remain live inputs; no parameter or row-map
cache is introduced. One-token tails and decode remain outside this route.

The route is enabled by default within those guards. Exact
`DARKBLOOM_GEMMA4_NAX_ROW_MAP=0` restores the original graph; unset or exact `1`
enables the guarded route, while other explicit values leave it disabled.
The provider forwards this override when creating its LaunchAgent environment.
See the [process setting and rollback](../reference/configuration.md#gemma-4-row-mapped-nax).
No new CLI command or `provider.toml` setting is added.

[Same-artifact endpoint comparisons](https://github.com/Layr-Labs/mlx-swift-lm/blob/0cada65a3ff7eb338ef9d827ce551a49d6c08831/docs/benchmarks/gemma4-row-mapped-nax-2026-10-26/README.md) on one M5 Max with 128GB memory
measured about 6–7% lower cold HTTP time to first generated frame for
`gemma-4-26b-qat-4bit`, at concurrency 1 with 4K/8K prompts and 32 completion
tokens. Four independent prompts per context in each execution order produced
16 exact paired outputs/usage, all with zero reported cached tokens. Both
orders, first-use rows and full response tails are retained. TTFT includes
request processing and scheduling; it is not an isolated engine-prefill timer.
The longer 8K/256-token ABBA control passed all A/B and same-arm exact comparisons;
its roughly 114 tok/s HTTP decode proxies differed by only 0.3–0.4%, treated as
neutral rather than an attributed decode gain. These figures are not additive
to the earlier dispatch or feed-forward measurements.

The SDK report preserves 24 native tests across eight fresh processes, including
four fixed-shape full-model runs with 1,915 native tensor/frontier records each,
and the original-checkpoint bank checks. The four HTTP capability suites passed
12 functional cases each. Their initial disabled reasoning-output variant is
retained; later OFF/ON suites matched the original output, with no established
cause for the variation. These bounded checks do not prove universal numerical
equivalence. Native plans used the retained serving TF32 posture; the separate
CI policy and local opt-in test requirements remain explicit in the report.

This SDK pin also includes the shared plain-greedy metadata shortcut from
[the preceding SDK change](https://github.com/Layr-Labs/mlx-swift-lm/blob/57ead88e24b93c230cb062e4b5ad1998cc9b422d/docs/benchmarks/gemma4-greedy-metadata-2026-10-26/README.md). Rows without bias, penalties or requested
logprobs avoid unused parameter/history arrays; an all-greedy batch omits its
unused mask. Hard constraints, request identity, RNG state and nonidentity
sampling paths retain their existing behavior. Sources:
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/LogitsPipelineV2.swift`
(`setRows`) and
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/SamplerV2.swift`
(`setRows`). Its separate measured result is not a new incremental gain for
this provider pin.

See [resource qualification](hardware-support.md#gemma-4-row-mapped-nax-qualification)
for allocation and admission scope. Other chips, concurrency and clustering
remain unmeasured. Clustering requires merging its separate SDK projection
changes and qualifying the stock-module, evaluation, stream and explicit-prefill
contracts; changing its SDK pin alone is insufficient. Paged attention, prefix
caching, SSD writes, MTP depth/acceptance and admission policies are unchanged.

### Prompt geometry

With one partial prefill (`maxConcurrentPartialPrefills`), the plain chunk is
the prompt work a busy engine runs beside its decode rows: a solo stripe never
arms beside an unpaused decode row (`SchedulerV2.plan`). Gemma 4 takes the
2,048-token plain chunk and a 4,096-token step, so a full chunk and a finishing
row's remainder share one step with the decode rows. The wider chunk amortizes
each step's fixed host and readback cost over more prompt tokens and gives MoE
expert GEMMs more rows per expert; a prompt needs a quarter of the mixed steps,
so decode rows also spend more steps without prompt work. The chunk replaces
Gemma 4's 2,048-token stripe rather than exceeding it, so the paged pool's
`maxPrefillChunk` (`max(prefillChunkSize, soloPrefillStripeTokens)`,
`makeSegmentedPagedBackend`) and every windowed-ring KV charge stay unchanged.
The same holds for the GPT-OSS and dense Qwen opt-in below. The trade is
inter-token latency: a decode token that shares a step with prompt work waits
for the whole chunk, so the p90 gap shrinks while the p99 gap grows two to
three times. The
[2026-10-21 measurements](../reports/2026-10-21-mixed-step-prefill-geometry.md)
record the load, engine and memory evidence; the activation effect is in
[hardware support](hardware-support.md#serving-width-by-chip).

While other requests decode, each Gemma 4 prompt chunk is followed by two
decode-only steps (`EngineV2Factory.gemma4DefaultDecodeStepsBetweenChunks`,
`CBv2SchedulerConfig.decodeStepsBetweenPrefillChunks`), so a decoding row
advances three steps for each chunk of an arriving prompt instead of one, and
that prompt's first token comes later by the held steps.
`DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS` sets 0 to 64; `0`, or any
other value, restores a chunk in every step. Chunk geometry is unchanged, a
step without decode rows is never held, and the [deadline projection](#deadlines)
charges every held step.

Qwen4-35B-A3B holds one (`EngineV2Factory.qwen4DefaultDecodeStepsBetweenChunks`,
read from the text configuration's `model_type`, `qwen4_moe_text`, as the SDK's
own Qwen4-35B-A3B defaults are); it held two before this change.
On a bench Mac, beside three decoding requests, one held step brought about 7K- and 15K-token prompts their first token 4.2 % and 5.3 % sooner; modeled from measured rates, a reply streamed in 500 pieces ran 1.7 % slower beside the about 7K-token prompt and at least as fast beside the about 15K-token one. With one held step, beside a very long prompt: untested (tested prompts were about 7K-15K tokens).
With two held steps, measured with the SDK keeping a prefilling
row's prompt mirror across decode steps (`DARKBLOOM_QWEN4_PREFILL_MIRROR_KEEP`,
its default), beside a 441K-token prompt a short request decodes at 20.5
tokens/s with MTP (8.7 plain) instead of about 3, and the long prompt's first
token comes 8.0 % later (5.7 % plain; a chunk in every step costs 1.5 %).
Beside a 129K-token prompt the figures are 21.2 tokens/s (10.3 plain) for
9.2 % (6.7 %). A held step costs about 10.9 ms with MTP and 6.5-7.0 ms plain,
and more with more rows decoding: about 9.5 ms plain with four, so four short
rows beside the 441K-token prompt delay its first token about 6.9 % (with two
held steps). Every
row's tokens equal its solo run. Flash-Next keeps a chunk in every step. `DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS` sets 0 to 64 for
every Qwen4 type, Flash-Next included, and an on word gives every Qwen4 type
the default; `0`, or any other value, restores a chunk in every step.

`DARKBLOOM_CBV2_FINISHING_PROMPT_LANE` (on by default since 0.10.20: the
provider sets it, `SDKFeatureDefaults`; `0` turns it off;
`CBv2SchedulerConfig.finishingPromptsPassPartialCap`) admits a waiting text
prompt whose whole remainder fits this step's chunk beside the prompt that
holds the partial-prefill slot, instead of after all of that prompt's chunks
(`SchedulerV2.plan`). A waiter that would stay mid-prompt still waits, so no
more prompts are mid-prefill than `maxConcurrentPartialPrefills`. A short
request that arrives during a long prompt's prefill then gets its first token
in the next step; the long prompt's own first token comes later by the short
prompts' share of each step. Media requests and engines on a fixed prefill
chunk grid keep serialized admission, and the [deadline projection](#deadlines)
follows the same rule (`FirstTokenDeadlineAdmissionV2.swift`). On Gemma 4 (M5
Ultra) a ~1.6K-token prompt sent 2 s into a ~35K-token prefill got its first
token at 0.80 s instead of 4.26 s; the long prompt's came 1.6 % later. A prompt
that shares a step with another prefills in one forward with it, so its greedy
output can differ at near-ties from a run where it prefilled alone (2 of 17 in
that bench), as arrival timing already varies it. A separate forward per
prompt row would make it bit-identical; that is a later change.

Requests with bidirectional media blocks, Gemma 4 images and video frames,
keep the SDK's 512-token plain chunk (`bidirectionalMediaPrefillChunkCeiling`,
`CBv2SchedulerConfig.plainPrefillChunkSize`). A paged span-bearing chunk
attends in one unblocked call whose score tensor grows with the chunk length
times the history (`PagedLayerCache.prefillAttend`); a chunk that begins at a
block still extends over the whole block. Qwen media is causal, attends in
query blocks like text and takes the plain chunk.

Families without the wide chunk (`usesWidePrefillChunk`) and their geometry:

| Family | Reason |
|---|---|
| Qwen3.8-27B (`ModelRuntimeRequirements.qwen38ConcreteModelIDs`) | On an M5 Ultra (`servingChipIdentity`) takes a 1,024-token chunk with the unchanged 2,048-token step budget (`usesQwen38PrefillChunk`): a prompt that arrives while other requests decode prefills in fewer, wider steps, so its first token comes sooner, while the step budget (the most prompt and decode tokens one step may carry), the 4,096-token solo stripe and the paged rings are unchanged. Decode rows sharing such a step wait longer for it; measured on M5 Ultra; on M5 Max the pause grew more than the first-token gain, and other chips are unmeasured, so every chip but the M5 Ultra keeps 512 / 2,048, as does an unknown chip. The chunk is on the 256-token recurrent checkpoint grid. Prompt state computed in 1,024-row chunks need not be bit-identical to 512-row chunks, the same kind of difference the solo stripe already makes, so the complete-checkpoint identity is unchanged. `DARKBLOOM_QWEN38_PREFILL_CHUNK=0` (or `off`, `false`, `no`) restores 512; an explicit `DARKBLOOM_CBV2_PREFILL_CHUNK` still wins. |
| GPT-OSS (`GPTOSSModel`), other dense Qwen3.5/3.8 (`Qwen35Model`) | Keep 512 / 2,048. Both reached the first token sooner under 2,048 / 4,096, but at eight 32k-token prompts it lifted their KV-subtracted activation peaks further above their floors: GPT-OSS from 3.50 to 3.62 GiB against 3.5, Qwen3.5-9B from 5.73 to 6.03 against 5.5. Floors are measured constants that move only with platform admission. Setting both keys to `2048` and `4096` opts them in. |
| Nemotron 3.5 Lightning, Ternary Bonsai 2 (`MLXVLM.PrismHadamardQwen35`) | Their qualified demanded short checkpoints split only an armed solo stripe (`demandedCheckpointRange`), and the 2,048-token stripe would not exceed a 2,048-token plain chunk. |
| MoE Qwen (`Qwen35MoEModel`) | Its measured activation peak rises about 2 GiB under 2,048 / 4,096, past the default floor at eight 32k-token prompts, and it has no busy-engine TTFT measurement. |
| Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) | Keeps the 512 plain chunk while defaulting `soloPrefillStripeTokens` to `4096` (`defaultQwen4MoESoloPrefillStripeTokens`) and raising `maxBatchedTokensPerStep` to at least `max(chunk, stripe)`. Because `prefillPartitionIgnoresCompany` promotes the stripe into the company-invariant fixed prefill grid and disarms solo striping, raising the step budget ensures both the 4,096 default and `DARKBLOOM_CBV2_SOLO_PREFILL_STRIPE` overrides (such as `8192`) take full chunks instead of clamping at `2048`. |
| Qwen3-VL, Flash-Next (`qwen4_exp`), MiMo and other families | No busy-engine measurement of the wide geometry. MiMo's grouped-prefill, step-owned attention and bounded MTP envelopes grow with the step budget (`EngineV2.init`). |

An explicit `DARKBLOOM_CBV2_PREFILL_CHUNK` applies to every family, and the
step budget follows it unless `DARKBLOOM_CBV2_STEP_TOKENS` is set, except
where a later family policy replaces the geometry. GLM5Next takes its own
2,048-token chunk and step limits and no stripe (`glm5NextServingScheduler`),
and calibrated Nemotron models cap the chunk at their calibrated prefill limit
and drop the stripe (`calibratedPrefillTokenLimit`), both in
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift`.
Nemotron Super local serving takes `DARKBLOOM_NEMOTRON_SUPER_PREFILL_CHUNK`
and a step that holds one chunk plus its decode rows
(`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperLocalPrefill.swift`,
`NemotronSuperLocalPrefill.Policy.apply`). Scheduler-prefill
benchmark receipts record the geometry the engine was actually built with
(`EngineV2Factory.ProductionBuild.prefillGeometry`). Like every
`DARKBLOOM_CBV2_*` key, either override enters the complete-checkpoint
numerics fingerprint (`PrefixCachePolicy.completeCheckpointIdentity`) and
disqualifies reviewed serving and deadline profiles
(`ServingPerformanceProfiles.runtimeOverridesAreAbsent`,
`DeadlineRuntimeEnvironment.permitsQualification`). A solo chunk on Gemma 4
no longer counts toward `soloStripeChunks`, which still counts chunks wider
than `prefillChunkSize`.

### Deadlines

The coordinator's relative first-content budget is anchored once at frame
receipt (`FirstContentDeadline(relativeBudgetMilliseconds:)`,
`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClientTypes.swift`)
and checked at every pre-content boundary. `prefill_deadline_mode` ∈ {`off`,
`enforce`}; when the config key is absent, `DARKBLOOM_PREFILL_DEADLINE_MODE`
exactly `off` disables, anything else enforces
(`provider-swift/Sources/ProviderCore/Inference/Engine/PrefillDeadlineMode.swift`).
Under `enforce` the bridge builds `CBv2FirstTokenDeadlineAdmission` when
`maxConcurrentPartialPrefills == 1`, the request is not multimodal, and a
prefill estimate is available. The engine's projection replays decode-only
steps between prompt chunks (`decodeStepsBetweenPrefillChunks`, GLM's
and Gemma 4's defaults) from the scheduler's live owed count and charges
each held step as a decode step of the rows decoding then
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/FirstTokenDeadlineAdmissionV2.swift`,
`SchedulerV2.firstTokenWorkProjection`). A prompt-row ceiling
(`maxPrefillRowsPerStep`) is not projected (`unsupported_scheduler`); the
Nemotron Super owner, which sets it, submits without a first-content deadline
(`NemotronSuperLocalBinding`). The ordinary admission path uses valid measured
isolated-prefill and decode EWMAs directly, without a fixed 0.5 rate multiplier.
This removes the previous doubling of projected processing time; an EWMA is a
point estimate and does not guarantee the next request's speed. Actual elapsed
deadline expiry, queue/cache projection and physical admission still apply.

Three estimator corrections and a refusal probe shape those inputs;
`DARKBLOOM_TTFT_ADMISSION_FIXES=0` restores the previous estimators and turns
the probe off with them
(`provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift`).

Decode is charged per batch step. The decode EWMA is a per-request rate, so
the policy carries the step shape of the requests that measured it
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/FirstTokenDeadlineAdmissionV2.swift`,
`CBv2DecodeRateShape`: token-producing rows, confirmed tokens and assigned
width per decode step). The rows exclude the first-token step, which the rate
does not time, unless that step's row count is unavailable
(`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EnginePerformanceMeasurements.swift`,
`EnginePrefillReceipt.firstTokenStepRows`). The engine prices each projected
step as one measured step, `tokensPerStep / rate`, scaled by `max(1, width / stepWidth)`
and `max(1, rows / batchRows)`, instead of summing every row's tokens. A step
no wider and with no more decode rows than the measured steps therefore costs
one measured step: an MTP round costs the tokens it was measured confirming,
not its `1+k` draft width. For a single measurement the scaling is a bound
when step time never falls and grows at most linearly with rows and width.
Admission smooths each request's mean step duration together with its shape
(`provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift`,
`MeasuredDecodeStep`) and passes the rate implied by that duration, so the
priced step time and time per row stay within the measured range. Across
batch widths this is an average of measured steps, not a bound; the routing
heartbeat keeps the per-request decode EWMA. That EWMA restarts only when a
new decode sample arrives, so an idle slot would keep advertising the rate it
last measured while stacked: idle M5 Macs advertised about 16 tok/s for Gemma 4
against a fleet median near 80 and were ranked last. Once nothing has run or
waited on the slot since a decode sample older than 30 minutes, the heartbeat
omits `observed_decode_tps`, and the coordinator prices the Mac from its
profile or the fleet, as after a reload; the next sample is published as
measured
(`provider-swift/Sources/ProviderCore/Inference/Performance/DecodeRateIdleAge.swift`,
`DecodeRateIdleAge`; `DARKBLOOM_DECODE_RATE_IDLE_MAX_AGE_SECONDS` sets the age,
`0` restores publishing the last rate however old). The heartbeat also sends
the published rate's own age, `observed_decode_tps_age_ms`: the time since the
newest sample that moved it, which a short reply does not reset
(`DecodeRateIdleAge.publishedAgeMilliseconds`). While the connected
coordinator's latest `trust_status` lists `decode_rate_age_decay` in
`coordinator_features`, the coordinator decays a stale rate by that age itself,
and the provider stops omitting an idle slot's rate
(`DecodeRateIdleAge.effectiveMaximum`); without it, and after a disconnect, the
heartbeat is unchanged. The published rate moves
only on a request that generated at least 32 tokens
(`EngineV2Bridge.minimumPublishedDecodeTokens`, the coordinator's
`completion_tokens >= 32` convention; `updatePublishedDecodeTps` keeps the same
EWMA and restart rule over those samples): one short reply measures mostly its
first steps or tail and could pull a Mac measuring 80–100 tok/s down to about
11. A shorter request still feeds the rate's age and `performance_measurements`,
as before, so a slot that serves only short replies never ages out while
serving; it publishes no rate until a longer one. The deadline decode rate
(`observedDecodeTpsEwma` and its measured step) follows the same 32-token rule
once a counted request (32 tokens or more, or calibration) has moved it since
it last restarted (`decodeEwmaCounted`, reset with it on calibration or when
the decode evidence expired). Until then every completed request moves it as
before, so a slot that serves only short replies keeps a rate that follows them
and is still priced for deadline admission. Before that first sample, a deadline
request beside decoding rows is priced at the slowest delivered cadence among
requests decoding on the slot now (tokens after the first emission over the
time since the first token, once a request has 8 such tokens;
`EngineV2Bridge.liveDecodeCadence`), charged per row; with no such request, or
with `DARKBLOOM_TTFT_ADMISSION_FIXES=0`, the decode rate stays unavailable and
the request is refused as before. None of
this reaches the heartbeat. Deadline admission otherwise charges the measured
step shape. The projection also mirrors the
live MTP plan's depth gates
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/CBv2MTPRoundDriver.swift`,
`CBv2MTPRoundDriver.speculationDepthCeiling`): a step with more decode rows
than `maxSpeculativeBatch`, or with no depth left inside the automatic
verification envelope (`maxAutomaticRectangularTokens / rows - 1`; five or
more rows at the 8-token M3-M5 envelope; both are
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift`
`CBv2MTPConfig` fields), charges each row one target token instead of `1+k`,
and no step charges more depth than that ceiling. A projection with any media
row keeps `1+k`, because target-only media rows can leave the planner's batch
count. A request carrying a reviewed deadline calibration gets no shape: its
calibrated conversion and its fallback keep the per-row charge with the
per-request decode EWMA, at the configured `1+k` width, that its error envelope
was measured against and that serving qualification's two-conversion proof
(`provider-swift/Tests/ServingQualificationTests/ServingQualificationDeadlineEvidence.swift`,
`ServingQualificationDeadlineEvidence`) assumes.

Ordinary engines (without the native recovery probe) bound the aggregate
isolated prefill rate by the startup calibration cell's idle rate
(`provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift`,
`IsolatedPrefillAdmissionRate`): it is never priced below one eighth of that
rate, and evidence that expired while the Mac sat idle at nominal posture is
priced at no less than it. Evidence older than 30 minutes on an idle Mac is
treated as absent, anchored or not, because a calibration cell can itself run
under another process's GPU load. Idle means no other request on this engine
and, through the shared whole-Mac service budget, no other resident model's
request and no load, encoder preparation or cache transfer
(`provider-swift/Sources/ProviderCore/Inference/Performance/WholeMacServiceBudget.swift`,
`WholeMacServiceBudget.isIdle(except:)`). A fresh isolated sample in the
request's prompt-size bucket still tightens the bounded aggregate, even below
that floor, because the anchor comes from a short calibration cell
(`provider-swift/Sources/ProviderCore/Inference/Performance/ModelCalibrationPolicy.swift`,
`ModelCalibrationPolicy.startup`) that never certifies longer work; bucket
evidence expires after 120 seconds. The published isolated rate is unchanged.
A late older cold sample no longer restarts the combined prefill EWMA.

GLM-5.3-Flash and native MiMo V2.6 bridges do not take that bound (before their
first calibration cell they keep the bounded recovery probe below) and price
prefill from evidence that can speak for a long prompt
(`provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift`,
`NativePrefillEvidence`; `EngineV2Bridge.nativePrefillEvidenceApplies`). A short
cold prompt measures mostly the request's fixed cost: on idle GLM M5 Ultras a
13-20-token prompt measured 9-140 tok/s against 1,378-2,031 tok/s for prompts
above 4K tokens. Before this, one such sample set the estimate, the Macs refused
every long prompt, and a refusal measures nothing. A cold isolated sample from a
prompt of at most 4,096 tokens now raises the estimate when it is faster and is
otherwise left out of it, since a short prompt's rate bounds a longer one's from
below. Calibration cells and longer prompts move the estimate either way, and
only they date the evidence; once the Mac has a calibration cell, only they
restart the estimate 120 seconds after the newest of them, and a faster short
sample blends in. Before the first cell, restarts follow the published
measurement's own 120-second clock, which slower short samples do not refresh.
On an idle Mac at nominal posture, evidence older than 120 seconds, or none, is
priced at no less than the calibration cell's rate; fresh evidence, a busy Mac
or another posture keep the floor of one eighth of it. Old evidence never skips
the projection: a native step cannot be preempted. The smallest prompt-size
bucket (up to 1,024 tokens) no longer tightens a prompt, because it mixes a
few-token prompt's fixed cost with real prefill; larger buckets still do. A
slower short sample stays in its prompt-size bucket only: it enters neither the
published `isolated_prefill` measurement nor `observed_prefill_tps` nor the slot
telemetry's `isolated_prefill_tps`; contended samples feed
`observed_prefill_tps` as before. The published measurement restarts whenever
the estimate does. Once calibrated, after an evidence gap a faster short sample
also restarts it on its own clock while the estimate blends the sample in, so
the published rate can read above admission's until the next long prompt or
cell. With a calibration cell, the Mac no longer takes the bounded recovery
below: idle at nominal posture the floor already admits such a prompt, and a
recovery sample could only raise the estimate. Before its first cell it still
does. Because slower short samples no longer refresh the published measurement,
it expires 120 seconds after the last sample that entered the estimate, even
while short prompts arrive, so MiMo's maintenance calibration, which waits for
an idle Mac and evidence older than 90 seconds, runs on such a Mac as on one
without traffic. Off nominal posture a short sample still cannot lower the
estimate, so the first long prompt after a posture change is priced from the
nominal estimate until it is measured.
`DARKBLOOM_TTFT_NATIVE_PREFILL_EVIDENCE=0` restores the previous estimator, as
does `DARKBLOOM_TTFT_ADMISSION_FIXES=0`. Other native block engines, Diffusion
Gemma's included, are unchanged.

Ordinary (non-native-block) CBv2 engines without a reviewed deadline profile
(such as Gemma 4 26B and Inkling 2 Mini) apply the narrower sub-calibration
filter `ShortColdPrefillFilter` (`EngineV2Bridge.shortColdPrefillFilterApplies`):
a slower cold prefill sample shorter than the 512-token calibration cell
(`< 512` tokens, isolated or contended) stays in its prompt-size workload
bucket only and never lowers an initialized published `isolated_prefill` or
`observed_prefill_tps` estimate, nor refreshes the 120-second aggregate
freshness window (so an idle Mac receiving only tiny pings ages cleanly into
idle-evidence exploration rather than publishing a fresh poisoned rate); the
smallest (`<= 1,024`-token) workload bucket also no longer tightens deadline
admission. Prompts of 512 tokens or more move the estimate either way.
`DARKBLOOM_TTFT_SHORT_PREFILL_FILTER=0` (or `DARKBLOOM_TTFT_ADMISSION_FIXES=0`)
restores the previous estimator.

A refusal admits nothing, so it measures nothing: those idle rules are the
only way expired evidence that refuses is replaced, and with no anchor or off
nominal posture they keep it for 30 minutes. Ordinary engines therefore count
consecutive `deadline_unreachable` refusals that stale evidence explains
(`provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift`,
`DeadlineRefusalStreak`;
`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Admission.swift`,
`EngineV2Bridge.recordDeadlineRefusal`): the Mac was idle, the engine's bounded
projection priced only this request's own prompt, the policy carried no
reviewed calibration and no native-media rate, the isolated aggregate was
older than the 120-second freshness window, no fresh prompt-size bucket for
this prompt priced it, with an anchor the rate was below the anchor, and the
request still had at least 5 seconds of its first-content budget
(`DeadlineRefusalStreak.minimumRemainingBudget`). A refusal beside other work,
from a fail-closed (unbounded) projection, physical capacity included, at a
fresh rate or as a late retry never counts, and any engine admission ends the
streak. After three, the next capacity tick that finds the Mac idle at nominal
posture and on AC power re-runs the
[startup calibration](#model-startup-calibration)'s probe once
(`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+ModelCalibration.swift`,
`startModelCalibrationIfNeeded`; `ModelCalibrationPolicy.evidenceRefresh`): one
uncached solo cell of 512 prompt tokens and 32 output tokens, without the
shape warmup, under the bootstrap's rules. Foreground work on any model
preempts it and a posture change discards it. Its cell replaces the stale
aggregate and the anchor, so the next request is priced from it. A streak never
submits a customer request without a projection. Starting the probe ends the
streak and starts a 120-second interval (`DeadlineRefusalStreak.probeInterval`),
so a loaded model probes at most once per interval, preempted or not. The
provider logs one `info` line when the probe starts (`darkbloom.DeadlineRefusals`:
the model, the refused rate, the evidence's age, the anchor and the last refused
prompt's tokens); no wire field changes. Unlike the startup calibration, the
probe is optional work, so it never runs on battery, Low Power Mode or not
(`EngineV2Bridge.evidenceProbePermitted`, which reads the providing power source
through `DeadlinePowerPolicyReader.activeSource` only once a probe is due); a full
streak waits for AC power. Neither calibration has a user-activity gate.
`DARKBLOOM_TTFT_REFUSAL_PROBE=0` (`DeadlineRefusalProbe`) turns the counting and
the probe off and leaves the estimator corrections on. An anchored engine at
nominal posture prices expired evidence at no less than its anchor, so its
refusals do not count: the probe is for engines with no anchor and for posture
that returned to nominal.

An independent reviewed deadline profile carries
`deadline_calibration`: prompt/context bands, actual cold/reused prefix
state, competing profile identities and work limits, phase rates, and a
measured multiplicative/additive prediction-error envelope. Independent held-out
samples must meet the profile's tail-coverage threshold; a faster live EWMA
cannot raise a reviewed phase rate. Qualified phase observations also bind the
posture epoch captured at engine submission and must remain in that same epoch
through computation and receipt consumption. A power/thermal transition clears
qualified freshness until new valid measurements arrive; generic EWMAs and
monotonic work counters remain available to unqualified models. The engine selects the largest applicable
bound after its memory-validated scheduler projection and actual prefix lookup,
then compares it with the unchanged absolute deadline. Only existing work plus
the incoming prompt and at most 33 early decode tokens enter this bound; the
incoming request's full output limit remains a memory reservation, not a TTFT
completion requirement. `deadline_profile` matches the configured context and
actual scheduler width, prefill chunk, solo stripe, mixed cap and partial-prefill
cap exactly. Its cells may cover only a measured 4k workload on a model configured
for a larger context. It has no authority over serving concurrency, chunk policy,
or throughput curves; those still require the separate full-context serving
qualification. Once a request is existing work, its full prompt/output bound
must fit its deadline profile's measured context envelope or calibration falls
back.

The deadline catalog is currently empty. Enabling a timing profile requires
independent qualification with continuous power observations, following the
[qualification procedure](../developer/serving-performance-qualification.md).
All hardware uses the ordinary observed-rate fallback in this release. Removing
the fixed rate reduction takes effect without a timing-profile entry.

`DeadlineRuntimeEnvironment.permitsQualification` rejects `MLX_*`, `MTPLX_*`,
`QWEN_*`, and unrecognized or performance-affecting `DARKBLOOM_*` settings.
Exact credential, local-state and update-control keys are exempt. The resolved
`DARKBLOOM_CBV2_KV_QUANTIZATION` key is accepted only for native precision by
both deadline and serving-profile environment checks. Balanced and 8-bit cache
formats still require separate format-bound measurements before using a profile.
CLI-projected MLX settings also retain the timing fallback until that execution
environment is covered by reviewed evidence. This deadline-only guard does not
change universal serving-profile admission.

Cooled deadline profiles preserve the collection prerequisites: whole-Mac
quiescence for 20 seconds after all request leases and unbounded GPU activity
retire, plus five seconds of observed nominal, non-Low-Power, Automatic posture
on AC power. This deadline-policy revision always rejects Battery Automatic
even when earlier AC phase rates remain fresh; battery evidence would require
a separate reviewed policy extension.
`WholeMacServiceBudget` captures the prior idle interval when acquiring the
incoming lease; only that lease may be excluded from its final atomic check.
Any intervening owned work or observed posture change invalidates the captured
guard permanently. The runtime falls back immediately when ineligible; it does
not sleep to make a request qualify.

`DeadlinePostureMonitor` observes thermal state every 500 ms and reads cached
Automatic policy through a bounded background `pmset -g custom` process every
two seconds, using public IOPS APIs for the active power source. Thermal
observations expire after one second, power-policy reads after three seconds;
unknown, stale or changed source/policy resets stability. The monitor exists
only while a loaded reviewed bridge owns a lease, and capacity notifications
occur on eligibility transitions. These are sampled OS observations, not a
guarantee against changes between observations. See
`provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/`.

`prompt_work` must reconcile with actual tokenization and the factory's verified
artifact/template identity before calibration applies. MTP profiles additionally
match the verified assistant digest, draft depth, batch limit and verification
configuration; plain-target evidence cannot certify an active assistant.
Measurement expiry and a shared-ledger invalidation token are checked again on
the engine queue, so queueing cannot refresh evidence. Whole-machine work and
reservation IDs are captured under one ledger lock; full original work remains
a safe upper bound until actual retirement, including cancellation and
pre-submit ownership. The provider publishes that envelope as `deadline_work`.
Model and assistant loading, recovery, vision preparation, device cache transfers,
and GPU cache reclamation hold noncharging activity receipts while their device
work cannot be bounded by request token counts. These receipts invalidate
captured calibration guards and publish unknown work until the last overlapping
operation finishes, including failure or cancellation cleanup. A successful
multimodal preparation hands off to an unqualified service lease that remains
unknown through actual retirement. Existing memory and service charges are
unchanged. See
`provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/WholeMacUnboundedActivity.swift`.
See `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/Deadline/EngineV2Bridge+CalibratedDeadline.swift`,
`provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/DeadlineCalibration.swift`,
`provider-swift/Sources/ProviderCore/Inference/Performance/Profiles/ServingMTPConfiguration.swift`
and `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/DeadlineAdmission/CalibratedFirstContentV2.swift`.

A two-Mac pair projects a request's first token itself
(`DistributedPipeExecutionOwner.projectFirstToken`): its whole prompt at the
bridge's prefill rate, which for a pair is the pair's own, measured end to end
from both ranks' reservation to the first committed token
(`DistributedCBv2Engine.timing`), so it carries the transfer and control costs
a rank's own compute would leave out. The ranks prefill one prompt at a time,
so the engine adds the prompt of every request holding a lane that has not
given its first token (`DistributedCBv2Engine.behindPendingPrefill`). A burst
of long prompts therefore takes only the lanes whose first token meets its
deadline, and the rest are refused `deadline_unreachable` at once, for the
coordinator to place elsewhere. Other lanes' decode steps between prompt
chunks are not charged, and a request's images or video are priced as text
tokens at that rate, the vision tower's time aside. Without a measured rate the
bridge builds no deadline admission, so the request is admitted unprojected; an
admission without a prefill rate is refused. Until 0.10.12 the owner projected
nothing (unbounded), so
once a pair's bridge had measured its prefill (0.10.11), every request carrying
a first-content budget was refused, a lone one too.

`WedgeMonitor.suspectStallSeconds =
10` flags a stalled slot
(`provider-swift/Sources/ProviderCore/Inference/Engine/WedgeMonitor.swift`):
three requests without a first token for 10 s while the engine's step counter
stands still. A two-Mac pair's engine has no step counter, and its ranks
prefill one prompt at a time and send nothing until a prompt's first token, so
that rule would report every burst of long prompts as a wedge. The bridge
(`EngineV2Bridge+Capacity.swift`, `WedgeMonitor.marksCrashed`) therefore marks a
pair's slot `crashed` only when a waiting request is still without a first
token `pastAllowanceGraceSeconds` (40 s) after its own first-token allowance.
That allowance is the one the pair's engine arms (its first-token deadline, or
its request deadline when the coordinator sent no budget), tracked by request
id: it leaves with its own request's first token or end, and an entry whose
request left the bridge never counts. The `step_wedge` telemetry still reports
the plain rule.

A slot also reads `crashed` when its engine has stopped
(`EngineV2Bridge.engineStopped`, `EngineV2Bridge+Liveness.swift`). A request
stuck behind a stopped engine never registers as an admit, so the rule above
cannot see it, and such a slot read `idle` while the coordinator kept routing
to it.
- **A sealed native fault, any slot.** When native work fails, the SDK seals
  the engine's native shutdown state `incomplete` and its step loop never runs
  again (`EngineV2.nativeCompletionFault`). The slot reads `crashed` at once,
  and the recovery driver acts on it at its next tick.
- **A stalled queue, native MiMo only.** The engine holds waiting requests, runs
  none and its step counter stands still (`WedgeMonitor.sampleQueue`, sampled on
  every heartbeat). After `WedgeMonitor.suspectQueueStallSeconds` (30 s) the
  slot reads `crashed`; after `EngineV2Bridge.recoveryStallSeconds` (120 s) the
  recovery driver retires it. A step, a running row or an empty queue restarts
  the measurement. Other engines are left out: in 7 days of production the same
  queue held a minute or more about 360 times on 11 models, nearly always ending
  by itself (vision encoding counts as waiting; a plan with nothing to assign
  takes no step), and on MiMo only once, when its engine had stopped.

A hung pair is ended
first by the engine's first-token and request deadlines, which fail the request
and cancel its lease, and by the cluster's fencing of a rank that does not
retire a cancelled lane within 30 s, which withdraws the pair's capacity.

### Multi-token prediction

| Target | Drafter | Activation |
|---|---|---|
| Qwen3.5 family (`qwen3_5`, `qwen3_5_moe`) | Embedded head (`Qwen35InlineMTPAssistant`, request-stateful) | `mtp_mode = "auto"` (default) when the checkpoint declares the embedded artifact |
| Nemotron 3.5 Lightning (`nemotron_h`) | Embedded head (`NemotronH35MTPAssistant`, request-stateful) | Explicit `mtp_mode = "on"` only: the MTP artifact must retain the embedded module and declare it, and the non-MTP artifact remains target-only. Under `auto` it serves plain decode, which commits every 100 operations with no input-size bound (`NemotronH35DecodeCommandBuffers`). The head speculates for one row only (`maximumSpeculativeBatch` 1) and charges about 45 KB of head state per context token, so beside it a second request halved decode and the slot's token budget was about an eighth of its KV. Plain decode keeps the same outputs for a single request at temperature 0, and its complete checkpoints keep the native rows they stored beside the head. On an M3 Ultra the gain is largest with several rows at once; at one row and the artifact's default temperature 1.0 it stays about even, text the head predicted very well runs up to about 30% slower, and a row decoding beside a long prefill runs at about half the head's rate The head's private paged pool is granted what the pool's segments charge for its row (`PagedKVPool.segmentedRowReservationBytes`); before, its first step failed with `capacityExhausted` from 165,849 tokens of prompt plus output, in bands, and at every length from 176,121. |
| Gemma 4 | Separate assistant checkpoint (`Gemma4AssistantDraftModel`, stateless) | Defaults to `auto` for exact `gemma-4-26b-qat-4bit`; other Gemma IDs require `on`. `SpecDecArtifactFunnel` resolves the catalog-declared `spec_dec` artifact, with `mtp_drafter_path` as a directory override |

An assistant that holds its own token tables must have a row for every id the
target admits and a head no wider than that
(`ProviderMTPAssistantHandle.requireTokenTables`), or the slot falls back to
target-only; the embedded heads use the target's tables. The Gemma 4 assistant
loads from the `config.json` and safetensors bytes
`SpecDecStore.readVerifiedFiles` reads once and checks against the digests that
admitted it, not from a second read of the directory. Its load refuses a
`token_ordering` that is not a permutation of its vocabulary, and its masked
embedder maps an ordered id outside its head to row 0 in the graph.

The shared `MTPMode.enablesMTP` policy receives the exact model ID from both
`ProviderLoop.specDecPreparation` and `StandaloneServer.specDecPreparation`.
Startup catalog prewarm includes the automatic QAT target; ordinary slot loads
remain local-only and optional artifact prefetch remains asynchronous.
A provider or standalone server whose first QAT slot starts target-only monitors assistant
readiness asynchronously. It stages a verified assistant and an unregistered
replacement over the retained target, with a separate pending-memory lease and
only the minimum serviceable KV grant. Static fleet grants and network capacity
clamps reserve the candidate's assistant and KV bytes; if the original target
is concurrently unloaded, its retained weight basis stays counted until discard. Identity follows the shared
model container, so publishing a new bridge over that same target does not count
the weights twice. Preparation pins the target before its first asynchronous lookup;
model-load feasibility, LRU eviction and idle eviction exclude pinned targets.
Explicit retirement may still unload a slot, while retained weights remain charged.
Discard releases the actual target references before removing that charge and
regrowing survivor KV grants under the reslice/load gate. Network capacity quotes
refresh at staging changes and reject snapshots from older staging generations.
Reservations follow the load generation, so delayed cleanup cannot release a
new candidate's budget.

The replacement runs no forward on the retained target while the original
engine serves it. Backend construction needs the target's native KV types, which
a short prefill/decode probe observes; that probe runs once per loaded target,
before its first engine, and later constructions over the same target (this
replacement, liveness recovery) reuse the observation. A forward from the
preparing thread would race the serving engine: a stateful compiled trace, such
as Gemma 4's compiled feed-forward on a thread whose compile cache is cold,
swaps the module's live parameters for primitive-less placeholders while it
traces, and a graph the engine builds meanwhile fails its next eval with
`Attempting to eval an array without a primitive`
(`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+NativeKVTypes.swift`,
`probeNativeKVTypes`, `NativeKVTypeObservations`). The observation is keyed by
the target module's identity and layer kinds, so a target that construction wraps anew each time
(Qwen 3.5 VLM text extraction, Nemotron Super adapters) is still probed on every
rebuild; that is harmless today because their forwards have no stateful compiled
trace. The invariant is that only one forward runs on a loaded target at a time:
any later work that needs a forward on a served target (a warmup, probe or
diagnostic) must go through its engine.

Once preparation succeeds, network providers keep serving during a random delay
from `UpdateJitter.delay`, using the existing
[`[provider] update_jitter_seconds`](../provider/cli-reference.md#providertoml-keys-read-by-the-cli)
setting. This staggers independent providers; it does not reserve fleet capacity
or guarantee that another provider remains available. Standalone serving skips
this fleet delay.

`MTPIdleUpgrade.run` then closes new admissions for this model through
`beginDrain`, while accepted network requests and local reservations finish on
the original engine. The admission fence is separate from the final publication
gate: accepted requests can still pass `ensureModelLoaded` and reach completion.
Network capacity advertises the existing `reloading` slot state and rejects
racing admissions with transient 503 `rejection_reason: slot_state` refusals. Other models remain
eligible; this does not put the whole provider into its update-draining state.
Standalone new acquisitions also receive 503 during the model drain.

The helper makes up to 120 idle checks with 500 ms pauses: about 60 seconds of
waiting plus actor-call latency, rather than a strict wall-clock deadline.
`commitIfIdle` requires no accepted work, queued engine requests or reserved KV
before taking the final swap gate. It publishes the replacement and releases the
old idle pool before regrowing grants; `finishDrain` reopens admission. On timeout,
cancellation or failure before publication, the helper discards the candidate
and reopens the original engine without force-cancelling accepted work. Target
replacement and insufficient staging memory also preserve the current owner;
no model is evicted for this optional upgrade. The readiness loop polls with
10–15 second jitter and retries unsuccessful staging after five minutes. Failed
artifact fetches independently back off exponentially with jitter, capped at
five minutes (`provider-swift/Sources/ProviderCore/Models/ModelIdleUpgrade.swift`,
`MTPIdleUpgrade.run`; `provider-swift/Sources/ProviderCore/ProviderLoop+MTPDrain.swift`,
`waitBeforeMTPUpgradeDrain`, `beginMTPUpgradeDrain`;
`provider-swift/Sources/ProviderCore/ProviderLoop+MTPUpgrade.swift`, `commitMTPUpgradeIfIdle`;
`provider-swift/Sources/ProviderCore/Server/StandaloneServer+MTPUpgrade.swift`,
`commitMTPUpgradeIfIdle`).

```mermaid
flowchart LR
  A[Target serves] --> B[Download, verify and prepare candidate]
  B --> C[Network: waitBeforeDrain jitter while serving]
  B -->|Standalone| D[beginDrain: close new model admissions]
  C --> D
  D --> E[Accepted work finishes on original engine]
  E --> F{commitIfIdle within check budget?}
  F -->|Yes| G[Separate swap gate: publish replacement]
  F -->|No, failure or cancellation| H[Discard candidate, retain original]
  G --> I[finishDrain: reopen model admissions]
  H --> I
```

Standalone uses the same coordinator catalog authority as the provider CLI
(`coordinator.url`), downloads in the background, and retains explicit local
assistant overrides. Transition logs report preparation duration, draining accepted work,
installation and fallback without repeating every readiness poll. Unpublished
candidates suppress periodic serving posture/cache logs; these start after the
old engine shuts down at commit, and closed bridges reject queued posture ticks. Missing, incompatible, or
memory-ineligible assistants preserve target-only serving; explicit `off` and
`DARKBLOOM_CBV2_MTP=0` disable MTP
(`provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift`,
`provider-swift/Sources/ProviderCore/ProviderLoop+MTP.swift`,
`provider-swift/Sources/ProviderCore/Server/StandaloneServer+MTP.swift`).

`MTPAutomaticVerificationPolicy`: `initialDraftTokens = 1`;
`fixedDraftTokens = nil` for request-stateful drafters (controller bounded by
the assistant: Qwen 0…4, Nemotron 0…7)
and exact stateless `gemma-4-26b-qat-4bit` under its lone-row policy (controller bounded to 0…1; on M5 Ultra, M3 Ultra and M5 Max a fixed depth of 2 with a per-row table, below).
Other stateless assistants and explicit offline Gemma verification controls
retain fixed depth `1`; `maxRectangularTokens = 8` on
M3/M4/M5 and `4` on M1/M2/unknown, lowered by
`DARKBLOOM_MTP_MAX_RECTANGULAR_TOKENS` (and for Gemma QAT, below)
(`provider-swift/Sources/ProviderCore/Inference/MTP/MTPAutomaticVerificationPolicy.swift`).
On measured chips the catalog `gemma-4-26b-qat-4bit` drafts two tokens a round
at fixed depth (`MTPAutomaticVerificationPolicy.gemmaTwoDrafts(chipName:m5UltraLoneRow:)`): on
M5 Ultra, M3 Ultra and M5 Max only a lone row drafts (per-row table
`fixedDraftTokensByDecodeRows = [2, 0]`, envelope 3, one `[1, 3]` rectangle).
Two or more rows get depth 0 and run ordinary chained decode.
`DARKBLOOM_GEMMA_MTP_M5_ULTRA_LONE_ROW=0` restores M5 Ultra's earlier table: one
or two rows draft (`[2, 2, 0]`, envelope 6, a `[2, 3]` rectangle at most), and the
deadline projection again charges three rows depth 1, more than they run. On M5
Ultra a request whose prompt holds more than 16,384 tokens does not draft while it
decodes alone (`MTPAutomaticVerificationPolicy.maxDraftPromptTokens(modelID:chipName:)`,
passed to `CBv2MTPConfig.maxDraftPromptTokens`): a plan whose speculation-eligible
decode rows all have prompts over the limit runs at depth 0, as ordinary chained
decode, while a plan with any row under the limit keeps the table's depth, so a
long-prompt row never stops another row from drafting. With M5 Ultra's `[2, 0]`
table two or more rows run at depth 0 anyway, so the limit changes only a
long-prompt row decoding alone, where two-draft rounds cost more than they gain.
`DARKBLOOM_GEMMA_MTP_MAX_PROMPT_TOKENS=0` removes the limit; a positive integer
moves it. Width-3
verification below 64 expert assignments (`[1, 3]`, and `[2, 3]` under that
switch), outside the batch-decode and
prompt projection scopes, takes Gemma's compiled feed-forward trace, with the
eager graph's bytes (`DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD=0` runs it eager).
Every other chip, or `DARKBLOOM_GEMMA_MTP_TWO_DRAFTS=0`, keeps the lone-row policy that
follows: the catalog `gemma-4-26b-qat-4bit` speculates only while one row decodes: its
envelope is `2` (one `[1, 2]` rectangle), so two or more decode rows get depth 0
and run ordinary chained decode. This changes two to four rows on M3–M5 (two on
M1/M2); five or more rows already ran at depth 0. Gemma's rounds at two to four
rows were slower than plain decode, while a lone row keeps MTP's gain.
`DARKBLOOM_GEMMA_MTP_LONE_ROW=0` restores the chip's envelope.
Gemma uses bounded rectangular target verification: one target traversal scores
its seed and draft columns, while ordered attention and speculative transactions
preserve causal visibility and discard rejected suffixes. The depth controller
compares ordinary decode's chained commit intervals with actual committed output
across bounded eight-round MTP learning windows. Each round streams immediately
and retains the ordinary cancellation, output-budget and capacity gates. Adaptive
stateless Gemma pairs seed time with seed output,
excludes the first positive-shape compilation from its steady estimate while
retaining that work in telemetry. Warmup is keyed by exact verification row count
and draft depth, so three and four rows do not share a cold-shape exemption.
Learning resets when request membership changes or a participating request finishes,
even if its numeric ID is reused. Launch-generation checks discard late cost,
baseline and acceptance observations from older work. It selects ordinary decode when that is faster and periodically probes
again (`CBv2MTPCommittedGoodputClock`, `CBv2MTPCommittedWindow`,
`CBv2MTPDepthController` in
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/`). Wider evaluation
can change floating-point rounding and generated wording; acceptance remains
target-authoritative. Supported sampling uses the target distribution and an
output-indexed RNG stream. Presence and frequency penalties speculate since
0.10.16: each verify position is penalized with the row's confirmed output
counts plus the drafts before it, in `LogitsPipelineV2.process`'s order and
dtype, and such rows accept exactly (`CBv2DefaultSampler.mtpVerifySample(…penalties:)`).
The engine opts in per build (`CBv2MTPConfig.penaltySpeculation`): the slot factory
sets it for the catalog Qwen 3.5/3.6 builds, `gemma-4-26b-qat-4bit` and, since
0.10.18, the served Inkling 2 Mini (`SDKFeatureDefaults.penaltyRowBuilds`); `DARKBLOOM_MTP_PENALTY_ROWS=0` keeps penalty
rows target-only everywhere. Rows with `stop` strings speculate on the builds in
`SDKFeatureDefaults.stopStringRowBuilds` (`gemma-4-26b-qat-4bit` and, since 0.10.18,
the served Inkling 2 Mini, whose answer-channel stop scope the row's detokenizer applies;
`CBv2MTPConfig.stopStringSpeculation`): the round's finalize confirms each committed
token through the row's detokenizer and ends the row at the first match, rolling back
the rest: given the committed tokens, stop matching, scope, truncation and the finish
reason follow ordinary decode; `DARKBLOOM_MTP_STOP_STRING_ROWS=0` keeps
them target-only. Since 0.10.18 rows with a repetition penalty speculate on the builds in
`SDKFeatureDefaults.repetitionPenaltyRowBuilds` (the same builds;
`CBv2MTPConfig.repetitionPenaltySpeculation`): each verify position's window is the last
`repetitionContextSize` tokens of prompt, confirmed output and the drafts before it, penalized
with `LogitsPipelineV2.process`'s ops before presence/frequency, and such rows accept exactly
(`CBv2DefaultSampler.applyWindowRepetition`); `DARKBLOOM_MTP_REPETITION_PENALTY_ROWS=0` keeps
them target-only. Rows that request logprobs speculate on the builds in
`SDKFeatureDefaults.logprobRowBuilds` (Inkling 2 Mini; `CBv2MTPConfig.logprobSpeculation`),
which the SDK honours only on a `.rectangularExact` target under exact acceptance: each
committed token's logprob and top logprobs are gathered from the verify window's raw
logits, which on that target equal a one-token decode step's, so they are drafter-off's
bit for bit; `DARKBLOOM_MTP_LOGPROB_ROWS=0` keeps them target-only. Rows with a
`logit_bias` speculate on the builds in `SDKFeatureDefaults.logitBiasRowBuilds` (Inkling 2
Mini; `CBv2MTPConfig.logitBiasSpeculation`): every verify position adds the row's bias
before its other transforms, as ordinary decode's first stage does, and such rows accept
exactly (`CBv2DefaultSampler.verifyWindow`); `DARKBLOOM_MTP_LOGIT_BIAS_ROWS=0` keeps them
target-only. Bias on other builds, token constraints and logprobs on other builds retain
their ordinary-decode exclusions. When several rows draft in one round on a drafter that
commits each row's own accepted prefix, the round's depth is the one with the most
committed tokens per round cost over all its rows, not the smallest of the rows' own
choices, and each target-only step moves a row's acceptance estimate back toward the prior
(`CBv2MTPMarginalDepthPolicy.selectBatchDepthByCost`, `relaxTowardPrior`). Drafters that
commit a common width keep their old cadence (`CBv2MTPRoundDriver.batchDepthApplies`).
`DARKBLOOM_CBV2_MTP_BATCH_DEPTH=0` restores the smallest-of-rows depth.
Explicit offline serial
verification remains available as a diagnostic oracle; drafter-required modes
retain priority (`provider-swift/Sources/ProviderCore/Inference/MTP/EngineV2MTPAssistant.swift`,
`providerMTPVerificationPolicy`).
When neither a global nor a per-model acceptance value is configured, serving
uses exact acceptance for every model (0.10.18; `MTPAcceptancePolicy.resolve`).
Typical acceptance is used only where `mtp_acceptance` or
`mtp_acceptance_by_model` names it. Before 0.10.18 the built-in rule was typical
except for a list of builds, each added after a sampled-loop finding: the
catalog Qwen 3.5/3.6 builds (`Qwen3.5-9B` looped under typical acceptance in
the 0.10.12 gate), the catalog `gemma-4-26b-qat-4bit` (OpenRouter's 10-31 GPQA
run: 30 % of drafted answers ended at the 32,768-token cap), the Qwen 3.8 27B
builds, the owned Bonsai 9B candidate, and Inkling 2 Mini (OpenRouter's GPQA
shape at temperature 0.5: none of 8 drafter-on samples answered under typical
acceptance; with exact acceptance the same questions answered, token for token
as with the drafter off). The served families whose sampled drafting rows
change with the all-model default are GLM-5.3-Flash (`glm5_next`) and Qwen 4
(`qwen4_exp`) where served; Nemotron does not draft under `auto` and native MiMo
was already exact. Greedy rows accept exactly under either rule.
Exact keeps the model's output distribution; its tokens are not bit-identical
to MTP off, since verify windows round differently.
Inkling 2 Mini replaces the generic depth with its drafter's own profile
(`Inkling2DSparkDrafter.defaultMTPConfig`: up to 7 drafts, adaptive), and
`DARKBLOOM_INKLING_MTP_MAX_DRAFT` (1 to 7) lowers that cap, and
`DARKBLOOM_INKLING_MTP_COUPLED=1` turns on coupled drafting (off by default:
sampled rows under exact acceptance propose their verify draw's keyed race;
tokens are unchanged); the acceptance setting still applies (`Inkling2MTPProfilePolicy` in
`provider-swift/Sources/ProviderCore/Inference/MTP/Inkling2MTPProfilePolicy.swift`).
Gemma 4's step drafter takes the same coupled proposals through the SDK's
`CBv2MTPCoupledStepDrafter` when `DARKBLOOM_GEMMA4_MTP_COUPLED=1` (off by
default; `Gemma4MTPCoupledPolicy` in
`provider-swift/Sources/ProviderCore/Inference/MTP/Gemma4MTPCoupledPolicy.swift`).
`DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS=1` (off by default on every chip) runs
each row's draft block over its own context in a DSpark round of several rows,
instead of padding every row's context to the longest
(`Inkling2DSparkDrafter.rowBlocksEnabled`); drafts can differ across bf16
near-ties, and under exact acceptance tokens cannot.
Under typical acceptance a draft is kept when the sampler-filtered target row
gives it probability above `min(1, 0.2 * exp(-H))`, `H` the row's entropy in
nats; the first rejected position and the bonus position still commit the keyed
target sample. Output
is approximate, not distribution-exact for the target. Greedy rows keep the exact
walk. Explicit `"exact"` opts out; invalid values warn and safely resolve to
exact, including an invalid per-model override rather than falling back to the
global value (`MTPAcceptancePolicy.resolve`;
`CBv2MTPAcceptance` in
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift`;
`mtp_acceptance` in slot posture telemetry). Design record:
[`../design/typical-mtp-acceptance.md`](../design/typical-mtp-acceptance.md).
Configuration precedence and exact rollback are in the
[CLI reference](../provider/cli-reference.md#providertoml-keys-read-by-the-cli).
The benchmark session and default `--mtp-acceptance exact` are unchanged
(`provider-swift/Sources/ProviderBenchmark/MTPProductionSession.swift`). The
[recorded benchmarks](../reports/2026-10-07-typical-mtp-acceptance-benchmarks.md)
cover only single-host B=1 runs; they do not qualify sampled-output quality or
fleet-wide speed.
Native MiMo remains exact: its separately owned slot construction does not
apply this preference, so `typical` is unsupported on that path
(`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2SlotFactory+Native.swift`,
`nativeMiMoMTPConfig`). The setting does not enable MTP or widen model eligibility.
Nemotron's assistant uses one speculative request and adaptive depth up to
seven proposed tokens. Captured target verification, batched M=1 projections
and KV-only trusted-history priming default on, with separate rollback controls.
Its verifier builds a layer-major window while retaining native one-token
recurrence and every-prefix state. These controls do not establish
a fleet-readiness claim. Target activations retain the
checkpoint's native dtype and persistent Mamba SSM state remains FP32
(`libs/mlx-swift-lm/Libraries/MLXLLM/Models/NemotronH35MTP.swift`,
`NemotronH35MTPAssistant`; controls in the
[configuration reference](../reference/configuration.md)).
Engine contract: `CBv2MTPConfig` with `testedMaxDraftTokens` (≤ 7) and
`testedMaxSpeculativeBatch = 8`
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift`).
The common planner caps every offered draft depth at the shortest eligible
row's remaining output slots minus one, including fixed and exploration offers.
A valid input carry does not consume the mandatory next target-output slot.
With one output slot left, draft depth is zero; existing seed/history handling
continues without speculative verification. The cap runs before step/KV
reservation (`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/EngineLoopV2+MTPPlanning.swift`,
`mtpDepthWithinOutputBudget`, `beginMTPPlan`).
The process-wide kill switch is `DARKBLOOM_CBV2_MTP` (`CBv2MTPConfig.envEnabled`;
see [`../reference/configuration.md`](../reference/configuration.md)).
The Qwen inline assistant speculates for one decode row only. While more rows
decode, its rows run ordinary decode that may chain: the target forward also
returns its hidden rows, and finalize appends them to the assistant history in
step order and stores the carry once no successor is in flight, with no policy
top-two or extra readback. The final prompt row's hidden is the first carry, so
a round can follow the first token without a seed step. Opt-in is per drafter
(`supportsOrdinaryDecodeHistory`); drafters that need the committed-observation
fence and native completion tracking keep MTP steps
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/EngineLoopV2+MTPOrdinaryHistory.swift`,
`finalizeMTPOrdinaryHistory`). The rollback switches are
`DARKBLOOM_TTFT_QWEN_MTP_CHAINED` and `DARKBLOOM_TTFT_QWEN_MTP_CARRY`
(`CBv2MTPConfig.envOrdinaryDecodeHistory`, `envPrefillCarry`; see
[`../reference/configuration.md`](../reference/configuration.md)).
Assistant history keeps lazy views of each committed step's token and hidden
arrays until a draft round reads them. This applies to the Qwen 3.5-family
backlog, the Qwen4 Flash-Next backlog and Lightning's `pendingHidden`.
`asyncEval` leaves its completion event (an `MTLSharedEvent`, from a finite
system-wide pool) on every array it evaluated, until the array is waited on or
read again. So while rows stayed batch-gated, each step kept one event alive.
After a step's readback, the engine now drops the fired event from those arrays
in both history paths (`finalizeMTPOrdinaryHistory` and `finalizeMTPRound`;
`CBv2MTPHistoryEvents.release` in
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/CBv2MTPHistoryEvents.swift`).
The call does not block and changes no value or evaluation.

Complete SSD recurrent reuse with a persistent MTP assistant requires the
serializable `CBv2MTPPrefixCheckpointCoding` contract. The Qwen implementation
restores normalized trusted prompt history into fresh assistant state; verifier
mode and draft policy remain unchanged. The default store streams only a
matched checkpoint and retains no idle payload RAM. The optional resident bank
uses `CBv2MTPPrefixCheckpointDrafter` and retains its existing compact-publication
and conservative reservation behavior. Resident model measurements do not yet
validate the streamed SSD path; exact gates and validation scope are in
[`prefix-cache.md`](prefix-cache.md).
The Nemotron embedded assistant implements the same explicit checkpoint
contract using exact shifted post-norm target history and frontier
(`libs/mlx-swift-lm/Libraries/MLXLLM/Models/NemotronH35MTP+PrefixCheckpoint.swift`,
`capturePrefixCheckpoint`, `restorePrefixCheckpoint`). At a committed prefill
boundary, the complete checkpoint pairs target attention KV and Mamba state
with immutable trusted assistant history. Restoring it creates fresh
request-owned assistant pages and primes them before drafting; speculative
draft KV is never shared. This is prompt-prefix reuse, not persistence of an
in-flight speculative round. The ordinary attention-only prefix index remains
disabled for this hybrid model.

On the Qwen 3.5/3.6 (also Qwen3.8-27B, which uses the same embedded head),
Nemotron Super and native Qwen4 assistants (not the embedded Nemotron head
above), and Inkling 2 Mini's DSpark drafter, a request the assistant cannot draft for still records its prompt
history when its prompt can be cached
([prefix-cache invariant 9](prefix-cache.md#invariants)). That covers a token
constraint, logprobs, `logit_bias`, a penalty or a `stop` string, so it
includes a Qwen 3.5/3.6 request with the card presence penalty (the 35B
builds' default), which keeps it from speculating. Its prompt chunks run the
MTP step's hidden-returning prefill, the forward a speculating prompt runs,
followed by the same sampler call, and its checkpoints equal a speculating
request's. It never drafts, verifies or seeds a carry, and `beginMTPPlan`
releases its assistant state at the first plan after its prompt completes.
Through 0.10.11
such a request staged no checkpoint on these heads, so from 0.10.5, which gave
the Qwen builds' default request the card penalty, those builds donated almost
nothing. The opt-in is per head
(`CBv2MTPPrefixCheckpointDrafter.checkpointsNonSpeculatingRows`); the rows are
chosen by `EngineLoopV2.mtpRecordsPromptHistory`
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/EngineLoopV2+MTPPlanning.swift`).
A step that holds such a prompt chunk is an MTP step: its prompt rows are not
packed, the next step does not chain from it, and decode rows beside it take
the MTP step's plain decode, which is distribution-exact. In the SDK's tests
(`Qwen35CardDefaultCheckpointTests`) its tokens and logprobs equal ordinary
decode's bit for bit; on real weights that is checked in the GPU validation, not
by CI. `Qwen35CardDefaultDonationTests` covers the donation and an exact restore,
including a restored request's own extended donation, on the provider's
production assembly and encrypted store.

### Sampling parameters

`EngineV2Translation.samplingParams(from:defaults:)`
(`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Translation.swift`):

| OpenAI field | Honoured as | Default |
|---|---|---|
| `temperature` | `temperature` | artifact default, else `0.0` (greedy) |
| `top_p` | `topP` | artifact default, else `1.0` |
| `top_k` | `topK` | artifact default, else `0` |
| `repetition_penalty` | `repetitionPenalty` | artifact default, else `1.0` |
| `frequency_penalty` / `presence_penalty` | `frequencyPenalty` / `presencePenalty` | `0`; `presence_penalty` takes the model card's 1.5 on the catalog Qwen 3.5/3.6 builds (`DARKBLOOM_QWEN35_9B_PRESENCE_PENALTY=0` drops it on `Qwen3.5-9B`) |
| `seed` | `seed`; also keys a stable engine request id | nil |
| `logit_bias` | `logitBias` — string keys parsed to non-negative `Int`; invalid keys dropped and counted | `[:]` |
| `logprobs` + `top_logprobs` | `topLogprobs = logprobs ? min(20, max(1, top_logprobs ?? 0)) : 0` | `0` |
| `max_tokens` | `maxTokens = max_tokens ?? 4096` | 4096 |
| `stop` | `stopStrings`, matched on held-back detokenised text (`StopHoldback`). GPT-OSS sets `stopStringScope` to the Harmony `final` message (`ModelEOSPolicy.stopStringScope`), so analysis and tool-call frames never match. Gemma 4 and `<think>` parsers exclude their reasoning spans per request instead, starting inside reasoning when the prompt opened a think block, and their tool-call spans when the request parses tool calls (`ReasoningStopScope`). Otherwise a literal tool tag in an answer is text the client receives, so stops still apply to it. So a client stop never cuts an open tool-call frame into an error. Nemotron Super's owner, which submits past the scheduler, gets the same scope from its prompt's tail and its declared tools (`ReasoningStopScope.nemotronSuper`, `DARKBLOOM_SUPER_STOP_SCOPE`, on by default). Before, it had none: a stop inside its frame cut it, and the owner refused the unterminated frame (`malformedToolFrame`); `0` restores that. The native block engine (diffusion Gemma) gets its request's scope too (`NativeBlockStopScope`, `DARKBLOOM_NATIVE_BLOCK_STOP_SCOPE`, on by default; it needs the SDK's scoped `CBv2NativeBlockTextDecoder`, TESTAUDIT d2c38fe9): its stops skip its thought and `<|tool_call>` frames. `0` matches the whole output with no scope, as before. The reported sequence replays the request's scope (`EngineV2Bridge+StopSequence.swift`) | `[]` |
| `min_p` | `minP`, forwarded by `EngineV2Bridge.submitTokenized` after translation | `0` |
| `priority` | **Ignored**: always `0` | — |
| `n`, `best_of` | **Not represented**: one alternative | — |

The engine applies `top_k`, `top_p` and `min_p` in one stage of
`LogitsPipelineV2` (`applyTopKTopPMinP` in
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/LogitsPipelineV2.swift`),
by default over a descending sort of the whole vocabulary at every sampled
position, in plain decode and at each MTP verify position. With
`DARKBLOOM_CBV2_TOPK_FIRST` (on by default since 0.10.20; `0` restores the full
sort for every row) a sampled row
whose `top_k` is at most 1,024 sorts only its `top_k` largest logits
(`applyTopKFirst`) and reads `top_p` and `min_p` against the whole row's mass,
so it keeps the full sort's tokens except where a token sits exactly on the
`top_p` or `min_p` edge or ties the k-th logit. Greedy rows and other sampled
rows keep their own filter.

"Artifact default" means the value declared in the checkpoint's
`generation_config.json`, resolved once at slot construction by
`EngineV2SamplingDefaults.resolve(modelId:modelType:modelDirectory:)`
(`provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2SamplingDefaults.swift`)
and stored on the `EngineV2Bridge` next to the stop-token set. It fills only
the knobs a request omits; an explicit request value always wins, so
`temperature: 0` is still greedy. Admission is per family, like
`ToolChoiceEnforcementPolicy.nativeStructuredTarget`: `model_type == nemotron_h` with a qualified Nemotron 3.5 Lightning listing id
(`EngineV2SupportedModels.isNemotron35ListingModelID`) honours its artifact
(`temperature 1.0`, `top_p 0.95`, `do_sample true`, the values the model card
recommends). The exact `prism-ml/Ternary-Bonsai-2-9B-mlx-2bit` and
`EigenLabs/Ternary-Bonsai-2-9B-MLX-2bit` identities also require `model_type == prism_hadamard_qwen35` and honors its pinned artifact
defaults (`temperature 1.0`, `top_p 0.95`, `top_k 20`, `do_sample true`). Its
qualification requests explicitly supply `presence_penalty: 1.5`; that value
is absent from the artifact and is not injected as a default. This request
policy enables native channels, nested reasoning and forced-media framing.
These exact 9B identities separately default to paged attention and encrypted SSD
prefix caching. Explicit operator selections, kill switches, native capability
and cache identity/security checks still apply. The 27B admission/MTP cohort
does not expand to 9B.
`Bonsai9BModelPolicy.contextLimit` passes this artifact's positive native
context limit into the bridge even without a measured performance profile.
The existing overflow-safe prompt-plus-output check rejects an oversized
envelope before cache lookup or engine submission, for both KV backends.
This does not claim physical full-context capacity or alter pre-load listing
metadata.

The default `mtp_mode = "auto"` requests MTP for these exact 9B identities.
An optional `mtp_drafter_path` override takes precedence; otherwise the existing
validated catalog `spec_dec` path prepares the assistant asynchronously and
attaches it at an eligible idle boundary. No request waits for a download.
The raw publisher sidecar has a zero-layer declaration and remains invalid
for native binding: a separately qualified assistant and immutable catalog
reference are required. `off` and the process kill switch disable MTP.
`SpecDecArtifactFunnel.prepare` keeps the exact identity, Prism type, local
artifact validation and kill-switch gates. `ProductionProviderMTPAssistantLoader`
binds the independently validated head through the Prism wrapper, with exact
acceptance by default and a fixed maximum draft depth of two. The separate
head's artifact contract and unchanged base precision are documented in
`libs/mlx-swift-lm/docs/bonsai2.md`. Its strict binding accepts the inspected
F16 and affine 4-bit/group-64 heads, preserving the original path for rollback.
Actual model, cache and speed qualification
remain separate from this automatic intent and validated loading path.

The catalog `Qwen3.5-9B`, `qwen3.5-35b-a3b` and `qwen3.6-35b-a3b-vl-mtp-mxfp8`
builds (`EngineV2SamplingDefaults.qwen35CardModelTypes`, each bound to its
`model_type`) take their model cards' thinking-mode values for omitted knobs:
`temperature 1.0`, `top_p 0.95`, `top_k 20`. Greedy decoding made them repeat
themselves until `max_tokens` (#1530). Every build also takes the cards'
`presence_penalty 1.5` for a request that omits one (`qwen35CardDefaults`):

| Build | Omitted `presence_penalty` | Built-in MTP acceptance | Without the penalty |
|---|---|---|---|
| `qwen3.5-35b-a3b`, `qwen3.6-35b-a3b-vl-mtp-mxfp8` | 1.5 | **exact** since 0.10.16 (typical before) | The 0.10.12 gate on the signed 0.10.11 (temperature 1 / 0.95 / 20; #1652's four loopers and five tool transcripts at 32,768 tokens, nineteen everyday prompts at 8,192, three seeds each; an M5 Ultra): `qwen3.5-35b-a3b` ran away under typical acceptance (5 of 19 everyday prompts, 8 of 12 loopers to 32,768, MTP running at concurrency 1) and under exact (2 of 12 loopers); the 3.6 build shares its architecture |
| `Qwen3.5-9B` | 1.5; none under `DARKBLOOM_QWEN35_9B_PRESENCE_PENALTY=0` (`qwen35NineBNoPenaltyDefaults`, 0.10.12's default) | **exact** (`MTPAcceptancePolicy.resolve`) | The same gate (the Studio M3 Ultra) saw it run away on 13 of 31 draws under typical acceptance and on 0 of 31 under exact, so 0.10.12 shipped it without the penalty. In production that was a regression. On 2026-11-12, on 0.10.12 Macs against 0.10.11 Macs (the penalty, MTP off) over the same period, answers with `max_tokens` ≥ 8,192 hit the cap on 5.5 % against 1.7 %, about three times as often. On the 4,096-token JSON `response_format` workload, in the same 10-minute windows, answers ran out and failed in 51 % of requests against 23 %. Its constrained JSON rows never speculate and their template is unchanged since 0.10.4, so the penalty is the difference we can establish: with nothing else running they failed 32.7 % against 13.6 %. A registry `presence_penalty` 1.5 brought both back within the hour |

Through 0.10.15 a row with a penalty did not speculate, so these builds'
requests that omit the penalty ran without MTP (0.0–0.1 % of production rows
drafted). Since 0.10.16 a presence/frequency penalty row speculates with exact
acceptance: the verifier re-derives the penalty at every window position from
the row's confirmed output counts plus the preceding drafts
(`EngineLoopV2.mtpPenaltiesEligible`, `CBv2DefaultSampler.mtpVerifySample(…penalties:)`),
so the penalty stays and the output distribution is the target's.
`DARKBLOOM_MTP_PENALTY_ROWS=0` keeps penalty rows target-only as in 0.10.15
(the exact acceptance default is separate: `mtp_acceptance_by_model`). Such rows stage prefix
checkpoints either way ([prefix caching](prefix-cache.md#invariants),
invariant 9). The Qwen 3.5/3.6 drafter speculates only for one decoding row
(`Qwen35MTP.maximumSpeculativeBatch`), so with two or more decoding requests no
row drafts. A request's own `presence_penalty` always wins: `0` speculates
(exact acceptance on all three builds since 0.10.16) and donates checkpoints. The coordinator forwards a build's registry runtime defaults for
the fields a request omits
([`requestRuntimeDefaultKeys`](https://github.com/Layr-Labs/darkbloom-platform/blob/a9c111db3e235fa979a914d6a46bf93cba8e4268/coordinator/api/inference/request/model_runtime_defaults.go),
`presence_penalty` included). Since 2026-11-12 19:17Z the registry sets
`presence_penalty` 1.5 on `Qwen3.5-9B`, which reaches 0.10.12 Macs too; to
the provider it is the request's own value, so `DARKBLOOM_QWEN35_9B_PRESENCE_PENALTY=0`
changes nothing while the registry sets it.

Other model identities keep the legacy defaults in the table byte-for-byte. `do_sample: false` or an absent/unreadable file is legacy. The
sampler is not part of prompt or cache identity, so prefix-cache and SSD
checkpoint identity do not change.

A native-tracked engine (`EngineV2.nativeShutdownExecutionContractID` set: the
protected GLM5-Next and MiMo V2.6 engines) refuses a token constraint at
submit, and a `topLogprobs` row unless its contract qualifies capture
(`EngineV2.acceptsLogprobRows`; the GLM5-Next page-bank profiles do, MiMo
does not). The engine's SDK-internal error could reach the coordinator only
as a 500 `generation_failure`, which strikes its inference-error breaker, so
`EngineV2Bridge.nativeOutputControlRefusal`
(`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Submission.swift`)
refuses such a request first, before any reservation, as
`MultiModelBatchSchedulerEngineError.unsupportedOutputControl`: 400
`invalid_request` with reason `client_error` on both submit paths.

A GLM5-Next logprob row samples through the engine's ordinary sampler, like a
logprob row on any CBv2 engine: it never drafts or verifies
(`EngineLoopV2.mtpBasicEligible`), and its gather rides the step's retained
native work. GLM has no request-scoped target-only fallback, so while such a
row decodes beside other rows the whole step decodes target-only, as it does
beside a GLM media row; output stays exact and the other rows speculate again
once it finishes. Its entries follow
[Super's contract](#nemotron-super-logprobs) on the relay
(`ProviderLoop.logprobsCoverReasoning`): one per generated token in generation
order, reasoning tokens included, so a response that ends while reasoning still
carries them. The local API returns GLM's entries through the ordered stream
instead: content chunks carry them, and a reply that ends while reasoning carries
none.

### Loop guard

An answer that starts repeating one block verbatim repeats it until its output
cap: the slot stays busy for the rest of the cap (up to 131,072 tokens) and the
answer is wrong anyway. `GenerationLoopGuard`
(`provider-swift/Sources/ProviderCore/Inference/Streaming/GenerationLoopGuard.swift`)
stops such a row early.

- **Detection** (`GenerationLoopDetector`): exact token periodicity, no
  semantics. Every 64 generated tokens, once at least 4,096 were generated,
  the row fires when its last `span` tokens repeat a block of `p` tokens back to
  back, with 8 ≤ `p` ≤ 512, `span` ≥ 2,048 and `span` ≥ 8 × `p`. A shorter
  period (a single repeated token) is found through its multiples and reported
  as itself. A check reads at most the last 4,096 tokens and stops at the first
  mismatch for each period.
- **Where:** the bridge's per-row pump (`EngineV2Bridge+Events.swift`), which
  sees every generated token of every engine, for the requests that take the
  scheduler's text path (`MultiModelBatchSchedulerEngine.prepareCompletion`):
  single-Mac MLX slots, the native GLM-5.3 and MiMo engines, and the cluster
  pairs; and for one Mac's image and video requests
  (`EngineV2VisionPrefill`, the same function's media path), with the same
  rule. The pairs' media routes and MiMo's native media pass no guard.
  Super's coordinator and local requests take the owner's own route
  (`ProviderLoop+InferenceHandler`, `superOwner.chatEngine` →
  `NemotronSuperLocalImageHTTP`). The HTTP hook resolves the guard for text;
  `NemotronSuperLocalImageBinding.runEncoded` resolves it for images and video.
  Both use `NemotronSuperRequestPlan.loopGuard(setting:exitThinking:)` and pass
  the guard to the same pump.
- **On fire:** the pump cancels the row in the engine without the caller's
  cancel bookkeeping (`EngineV2Bridge.stopRepeatingRow`), and turns the
  engine's cancelled terminal into a `length` finish with the engine's usage:
  `finish_reason: "length"`, the tokens produced, no error frame, paid like
  any completion. It logs one public line (category `engine_v2_loop_guard`:
  model, `model_type`, period, span and whether the stop ended a thought; a
  debug build adds the request ID and the tokens so far, a release build names
  neither, `EngineV2Bridge.loopGuardLine`)
  and emits an `engine_v2_loop_guard` engine-health event with the same fields
  (`ends_thought`). To the coordinator it is a `length` finish below the
  request's bound.
- **Never on:** the first 4,096 tokens; a request with a token constraint, a
  forced tool call or a JSON `response_format`; the rest of a row once its text
  shows a tool-call frame (`<tool_call>`, `<|tool_call>`, `<function=`,
  `to=functions.`, `<start_function_call>` and the request parser's own tags);
  a request with tools whose parser also reads untagged calls (bare JSON).
- **Models** (`GenerationLoopGuardPolicy`, by `model_type`): on by default
  for `gemma4`, `gemma4_text`, `qwen3_5`, `qwen3_5_moe`, `qwen4_exp`,
  `qwen4_exp_text`, `gpt_oss`, `nemotron_h` (Lightning), `nemotron_h_omni`
  (Super), `glm5_next` and `mimo_v2`. `DARKBLOOM_LOOP_GUARD=0` (or `off`)
  turns it off; a comma-separated list of `model_type`s replaces the default list.
- **A loop inside a Gemma 4, GPT-OSS, Qwen 3.5 9B/35B or Qwen 3.6 35B thought (or a named Qwen 3.8
  27B or Nemotron 3.5 Super one) ends the thought, not the answer** (`GenerationLoopExitThinkingPolicy`, `LoopExitThinkingContinuation`).
  For `gemma4`, `gemma4_text` and `gpt_oss` (on by default) and `qwen3_5_moe` (Qwen 3.5/3.6
  35B) and `qwen3_5` (Qwen 3.5 9B, Qwen 3.8 27B), on by default for the builds the GPU
  A/Bs proved only, `Qwen3.5-9B`, `qwen3.5-35b-a3b` and `qwen3.6-35b-a3b-vl-mtp-mxfp8` (`provenBuilds`, each with its own
  `model_type`; on the GPU A/B at OpenRouter's GPQA settings, T 0.5, on its loop-prone questions, the
  35B answered 14 of the 27 thoughts the guard ended, 6 right, and the 9B 11 of 29, 3 right; the
  others looped again and still ended `length`; no change where the guard did not fire; Qwen 3.6, on
  594 draws a side at a 65,536 cap plus its loopers, answered 14 of the 20 thoughts the guard ended, 8 right, with no
  error and no accuracy difference outside noise), while
  Qwen 3.8 27B and any other build
  of these families keep `length` unless a list set on the Mac names them (`keepsLength`),
  the guard also
  follows the thought channel (`<|channel>` … `<channel|>`, `<think>` …
  `</think>`, `<|channel|>analysis` … `<|end|>`; the prompt's tail seeds the state: Qwen's served template opens
  `<think>` in the prompt) and records
  every token the row produces, the in-flight ones after its stop included. A
  detection inside the thought stops the row as above; the scheduler
  (`prepareCompletion`) then holds the row's `length` terminal, waits until the
  row has released its serving slot (`EngineV2Bridge.waitForRowRelease`, as
  model calibration waits: its pump's retirement cleanup and its whole-Mac
  service charge; a row with a retirement handle, the coordinator's atomic
  admission path, ends its stream before that; at most 5 s), and submits one
  continuation on the same bridge: the prompt, every generated
  token and the family's end of thinking (the exit tokens: Gemma's
  `<channel|>`; Qwen's `\n</think>\n\n`, as its template closes a thought, with
  `</think>` as its own token and the newlines tokenized on each side;
  GPT-OSS's `<|end|><|start|>assistant` (`harmonyAnalysis`): the analysis
  message ends and the next assistant message starts, as after the model's own
  analysis, so the model picks `final` for the answer or a
  `commentary to=functions.…` call; `<|end|>` and `<|start|>` must resolve as
  their own tokens. For a GPT-OSS request without tools (or with
  `tool_choice: "none"`, which renders none) the exit also opens the final
  channel, `<|end|><|start|>assistant<|channel|>final<|message|>`
  (`harmonyAnalysisToFinal`; `<|channel|>` and `<|message|>` as their own
  tokens too): left to pick its channel, the model reopened its analysis and
  looped again in 10 of 10 GPQA loopers on the GPU A/B, and without tools there
  is no call to pick. `DARKBLOOM_GPTOSS_FINAL_EXIT=0` (or `off`) keeps those
  requests' `length` stop, as with the tools-only exit), with
  `max_tokens` = the output the bridge resolved for the row minus the tokens
  produced minus the exit tokens, at most 8,192; the same sampling, stop strings
  and cache scope, the stop strings scoped as for output that starts outside the
  thought (GPT-OSS's final exit: as for output that starts inside the final
  channel, `GPTOSSHarmonyTemplateFix.insideFinalChannelStopScope`, since the
  model's own scope would wait for a header the exit already fed; a stop that
  ends the answer is the request's matched stop sequence);
  and a loop guard without the exit, so a loop in the answer still ends
  as `length`. The client's stream carries the thought, the exit text as one
  chunk and the answer, then one terminal: the original prompt, completion =
  the row's tokens + the exit tokens + the answer's, the continuation's finish
  reason. (GPT-OSS: the Harmony reasoning parser, streaming and collected, reads
  `<|end|>` as the analysis's end and `<|start|>assistant` as the next
  message's role (and the final exit's `<|channel|>final<|message|>` as the
  answer's header), so none of them reaches `content` or `reasoning_content`, and the
  Harmony tool-call parser holds `<|start|>assistant` until a call header
  completes in the continuation; the prompt is reused as rendered, its
  `Reasoning: low|medium|high` included.) The continuation is an ordinary row,
  admitted ahead of the requests waiting in the engine's queue
  (`LoopExitThinkingContinuation.admissionPriority`, `CBv2Request.priority` 1
  through `EngineAdmissionPriority`; every other request has 0): it takes its
  stopped row's place. On a busy Mac the waiting requests take the slot the row
  frees, and a continuation queued behind them in arrival order waited past the
  engine's 120 s admission lease and ended `admission_timeout`, the held
  `length` (21 of 29 exits on 0.10.13 `.181` at 12-on-8 concurrency); ahead of
  them it starts at the next free slot (the slot its own row freed has gone to
  the queue's head by then, so on a Mac whose every slot holds a generation
  longer than the lease past the exit it can still time out). The same holds
  for the whole-Mac service allowance: the row's share was released before the
  continuation asks, and on a full Mac work waiting for a slot takes it first,
  so the continuation is never refused for width
  (`acquireServiceAllowance(takesStoppedRowPlace:)`,
  `WholeMacServiceBudget.acquire(overcommit:)`): each continuation may exceed
  the width by one row until it ends (on a width-1 profile, a second whole
  Mac), while other work waits; never beside the idle prefill-evidence
  recovery before its prompt completes (`Charge.exclusive`). What the budget
  reports (`whole_mac_service_used`, each model's deadline work) stays capped
  at 1. The engine's KV
  preemption reads the same priority: the continuation is evicted after
  ordinary rows, and when its own chunk doesn't fit, the youngest ordinary
  running row is evicted instead (it re-prefills); at the queue's head, a
  continuation whose reservation fails holds back the requests behind it, as
  any head does. The bridge's queue reading (`queueState(of:)`, me first's and
  the held local head's) counts only the requests that can't overtake it, so it
  still errs toward "waiting"; me first treats a continuation as admitted (it never
  gives way). Exact MTP drafting stays on for it and its batch; a cancelled row donates no KV, so the
  continuation prefills the thought again (its prompt part can hit the prefix
  cache). When the continuation cannot start (under 256 tokens of budget left,
  the row closed its thought itself (its in-flight tokens after the stop hold
  the close marker's token, or its in-flight text closes the thought; a close
  token in the stopping delta whose text has not arrived keeps the stop a
  `length`), the row did not release its slot in time,
  a refused submission, a failure before its first token, a cancel), the held
  `length` terminal is
  delivered as before; a failure after its first token ends the answer there,
  as `length` (only the client's cancel keeps its error). Never with
  logprobs or on a cluster pair. Never when the exit's tokens do not decode to
  its text. `DARKBLOOM_LOOP_EXIT_THINKING=0` (or `off`)
  turns it off; a comma-separated list keeps it to the listed `model_type`s
  that have a marker (`gemma4,gemma4_text,gpt_oss,qwen3_5,qwen3_5_moe` is the default;
  `gemma4,gemma4_text,gpt_oss` turns Qwen's off, and `gemma4,gemma4_text` GPT-OSS's too).
  In any list Qwen's families take only the builds above, and another build when the list
  names it, its family listed too, by a case-insensitive part of its id with a `.`, `-` or
  `/` (`…,qwen3.6` adds Qwen 3.6, `…,qwen3.8-27b` both Qwen 3.8 27B builds; `qwen3`, `mtp`
  or `4bit` name no build, while a punctuated part such as `-4bit` names every build that
  contains it). A row the strict-tool grammar constrains keeps its guard but
  not the exit (the continuation would answer without the grammar).
  Nemotron 3.5 Super supports the exit only for text (`nemotron_h_omni`: off by
  default until its A/B; `…,nemotron_h_omni` turns it on). Its request plan
  resolves the exit from the rendered prompt
  (`NemotronSuperRequestPlan.exitThinking`; the exit is `</think>` alone, as its
  template writes a thought) and `NemotronSuperLocalBinding` continues the
  answer the same way, within the same admitted request. A cancel or drain
  during the stopped row's release wait submits no second row (one that races
  the submission cancels it at once); the request joins the splice and then
  waits for both rows' terminal observations before the owner's admission
  returns. The guard follows the last thought marker, Super's reasoning channel
  the first `</think>`: a model that writes `<think>` in its answer and then
  loops is continued, and its `</think>` reaches the client as content. `darkbloom start` passes it, and `DARKBLOOM_LOOP_GUARD`,
  to the launchd daemon (`LaunchAgent.inferencePassthroughEnvKeys`). One `darkbloom.loop-guard.exit-thinking` line per ended
  thought gives the outcome.
- **Image and video requests on one Mac** (`prepareCompletion`'s media path,
  `EngineV2VisionPrefill`) take the same guard and, for a family with an exit,
  the same exit. The continuation re-submits the same evaluated media input
  (`PreparedSubmission.multimodalInput()`: the same spans and embeddings; the
  vision tower does not run again) with the longer prompt, so it runs only for
  a media prompt with plain positions (Gemma's): a prompt with model positions
  (`CBv2PositionState`, Qwen's M-RoPE) covers only its own length, which the
  engine checks at submit, and its loops keep ending as `length`. Unlike the
  text continuation, it prefills the whole prompt again (media rows take no
  prefix cache) and runs as a media row (target-only where the model's MTP
  has a media fallback). It emits its own `engine_v2_vision` engagement event
  (request id `…-exit`), and its outcome line carries `media_kind`. The pairs'
  media routes and MiMo's native media take neither; Super's image and video
  answers take the guard but not the exit, so their loops end as `length`.

### Collected and streaming reasoning state

The local HTTP responder selects an omitted reasoning parser from the model
type supplied by its application, using `ProviderLoop.inferReasoningParser`.
An explicit parser, including `none`, is preserved, and selecting a Responses
parser preserves the request's reasoning effort. The raw request wrappers keep
template controls while allowing parser selection before service creation
(`provider-swift/Sources/ProviderCore/Server/LocalChatUploadResponder.swift`,
`resolveReasoningParser`, `respond`; `LocalChatRequest`, `LocalResponseRequest`).

`NativeChannelSplitter` treats tool payloads as opaque while routing reasoning
markers. It emits unclosed-frame payload incrementally and retains only a
possible closing-marker suffix; it does not buffer an entire unfinished tool
call (`provider-swift/Sources/ProviderCore/Inference/Streaming/NativeChannelSplitter.swift`).
The provider's stream splitters and filters find, hold and cut their markers by
Unicode scalar (`ProviderScalarMarkers`):
- `NativeChannelSplitter`: `<think>`, `</think>`, `<tool_call>`, `<function=`,
  frame end tags, and the trailing-call promotion;
- `HarmonyFinalHeaderFilter` and `GPTOSSToolCallRecovery`: the Harmony
  controls;
- `DiffusionGemmaChannelSplitter`: `<channel|>` and the thought envelope;
- `NemotronSuperReasoningChannel`: `</think>` held across chunks;
- the router's checks of held frame text at a cut;
- the loop guard's think state.

A Swift Character joins a prepend scalar (U+0600–0605, U+06DD, U+070F,
U+0890–0891, U+08E2, U+110BD, U+110CD) with the `<` after it, and an Extend
scalar (a combining mark, ZWJ/ZWNJ, VS16, an emoji modifier) or a SpacingMark
with the `>` before it. A Character search missed a marker next to one, with
these effects:
- a `</think>` after U+0600 kept the answer and its calls in the thought;
- a GPT-OSS answer starting with a combining mark lost its header rewrite and
  came back empty;
- a Diffusion Gemma answer stayed in the reasoning.

By scalar, the marker is read and the mark stays on its own side: a prepend
mark with the text before, an Extend scalar with the text after.
`DARKBLOOM_PROVIDER_SCALAR_MARKERS=0` (forwarded by the LaunchAgent) restores
every Character search. The SDK's own reasoning and tool parsers are fixed
separately, behind `DARKBLOOM_TOOL_PARSER_FIXES`.

GPT-OSS can open its answer with Harmony header attributes, as in
`<|channel|>final <|constrain|>json<|message|>`. The SDK's Harmony reasoning
parser routes only the exact header `final` to content and drops every other
message, so `MultiModelBatchSchedulerEngine.makeEventStream` first passes the
raw output of a GPT-OSS request on the `harmony` parser through
`HarmonyFinalHeaderFilter`. A `final` header that carries attributes and no
recipient becomes `<|channel|>final<|message|>`, as does a whitespace-padded
`final`; a `final` header holding a control marker other than `<|constrain|>` is
left as it is.
Analysis, commentary and call headers, and the text of well-formed Harmony
messages, pass byte for byte (the filter does not track message bodies, so a
body that literally spells a `final` header is read as one). It holds back at
most a partial `<|channel|>` marker, or a header of up to 256 bytes and a partial
`<|message|>`
(`provider-swift/Sources/ProviderCore/Inference/Streaming/HarmonyFinalHeaderFilter.swift`).

Only qualified Nemotron Lightning listings absorb a stray `</think>` already
in content state, leaving preceding text as content and tool arguments opaque.
`ToolChoiceEnforcementPolicy.absorbsStrayThinkClose` gates the behavior by exact
listing and `nemotron_h` type; `MultiModelBatchSchedulerEngine.makeEventStream`
passes it through `NativeToolStreamRouter` to the splitter. Other native-channel
families retain their previous literal-close behavior
(`provider-swift/Sources/ProviderCore/Inference/Tools/ToolChoiceEnforcementPolicy.swift`).

Qwen 3.5, 3.6 and 3.8 (`qwen3_5`, `qwen3_5_moe`) keep their legacy tool
framing, but a text request with tools and their own tool parser (`.qwen35`,
the default) takes the same reasoning-first split
(`ToolChoiceEnforcementPolicy.splitsQwenReasoningBeforeTools`):
`MultiModelBatchSchedulerEngine.prepareCompletion` seeds `NativeChannelSplitter`
with the prompt's own think state, the `ReasoningPromptProbe` prefix that would
otherwise seed the downstream think parser. A `<tool_call>` that a thought
mentions, or a call that it drafts, stays reasoning, and the calls after
`</think>` parse. Before, the tool handler scanned the raw text, thinking
included: one mentioned tag opened a frame that swallowed the real call and
came back as text, and a drafted call was executed. Their `auto` calls still
stream while generated (`ToolStreamPreparation` keys on `usesNativeTextChannels`,
which these families are not). Forced calls keep their prompt policy (thinking
stays off); a stray thought before one is now reasoning instead of a 422. A
thought that never closes and ends in complete `<tool_call>` frames (whitespace
aside) is the model calling from inside it, a known Qwen 3.5 failure mode
(vLLM #35687): when the output ends there, the splitter
(`promotesTrailingCalls`) also returns those frames as content, so they parse
as calls, as on the raw route. Such a call leaves when the output ends, not
while generated, and its text stays in the streamed reasoning too. Frames are
read as the Qwen parser frames content, and only frames that parse with a
declared name count: a mention never starts one, unless it reaches its first
`<parameter=` (then it cannot be told from a call whose argument spells the
tags, as on the raw route), and a frame that never closes holds the rest of the
thought. Only the frames at the very end count: a frame followed by more
thought, or by `</think>`, stays reasoning, and so does an earlier call that
text separates from them (a drafted call and a second real call cannot be told
apart; the raw route ran both). A thought the token limit cut off (`length`)
promotes nothing (`NativeToolStreamRouter.outputReachedTokenLimit`). The search
is bounded by a fixed multiple of the thought's length; past that bound nothing
is promoted. Inside a thought a literal `</think>`, even in a call's arguments,
ends it, as on every native family. A request without tools, another requested
`tool_call_parser` and an explicit non-think reasoning parser keep the raw-text
route; so does a prompt whose think state the probe cannot read, unless the
request has the local server's streamed content seed. A collected local
response carries content and reasoning untrimmed, as on the native families: a
call's message keeps the `\n\n` after `</think>` as its content, and a
collected Responses `output` has it as a message item before the calls.

`ReasoningPromptProbe.streamingPrefix` in
`provider-swift/Sources/ProviderCore/Inference/Prompting/ReasoningPromptProbe.swift`
decodes only the final eight prompt tokens to initialize Qwen/DeepSeek
collected and streaming parsing. A prompt ending in `<think>` receives an opening marker;
a prompt ending in `</think>` receives an empty closed block. The downstream
think parser consumes these prefixes as state transitions, so reasoning or
ordinary answer text streams immediately. The prefix bypasses tool parsing
and does not add output frames or token usage.

Both text and media paths in `MultiModelBatchSchedulerEngine` apply the
probe before forwarding model output. This matters for media because
`templateAdditionalContext` defaults `enable_thinking` to false unless the
caller supplied a thinking control: the template already closes the block,
and generated answers need not emit another marker.

The same default applies to a JSON `response_format` (`json_object` or
`json_schema`) on the Qwen template family (`Qwen35TemplateFix.applies`).
The answer follows the reasoning block, and Qwen's default thinking regularly
spends the caller's `max_tokens` before any JSON is written. A nested
`reasoning.enabled`, a raw `enable_thinking` or `chat_template_kwargs`
switch, any reasoning effort, or a positive `reasoning.max_tokens` budget
keeps the caller's choice. The family predicate also matches Qwen3.8
Flash-Next by model ID, whose template takes
the closed block. Other families keep their thinking defaults because the
predicate excludes them; GLM5-Next, MiMo and Nemotron Super also build their
own template context, and Flint's template ignores the switch.
The coordinator prompt sidecar mirrors the rule so cache planning renders the
same prompt; the public prompt vectors pin it for the Qwen-family JSON cases.
On `qwen3_5` and `qwen3_5_moe` text requests the answer itself is then
grammar-constrained ([constrained Qwen JSON answers](#constrained-qwen-json-answers)).

A Qwen3-VL (`qwen3_vl_moe`) request on the `qwen3` parser whose tail carries
no think marker also receives the empty closed block
(`ReasoningPromptProbe.plainTailContentModelTypes`). Qwen3-VL Instruct
renders a bare `<|im_start|>assistant\n` generation prompt and does not
reason; without the seed its whole answer waited for a tag or the end of
generation. A `<think>` the model emits itself still opens reasoning in
content state. Other Qwen types get no seed: the Qwen 3.5, 3.6 and 3.8
templates always end in a marker, and a close-only reasoner such as
`qwen3_next` writes its reasoning before a bare `</think>`, which a content
seed would expose as answer text. `DARKBLOOM_TTFT_THINK_CONTENT_SEED=0`
disables the seed.

Explicit `.none`, other parser families (`deepseekR1` keeps close-only
parsing) and other unrecognized prompt tails receive no prefix from the
probe. Local HTTP additionally enables `seedsContentForUnknownPromptTail`:
for a streamed think-format request with an unknown tail, `contentSeed` starts
the parser in content mode. A generated `<think>` can still open reasoning.
Other callers keep the default fallback disabled. Native parsed channels
bypass this synthetic prefix (`MultiModelBatchSchedulerEngine.makeEventStream`).

For a token-limit stop inside an open think block, the collected SDK parser
keeps the unfinished text in `reasoning_content`, retaining any answer text
that preceded the block. Chat and Responses collection, retrieval and continued
history preserve that separation; usage and the length-stop status still
describe generated tokens (`libs/mlx-swift-lm/Libraries/MLXLMServer/Parsing/ReasoningParser.swift`,
`parseThinkTags`; `MLXOpenAIService.collectChatOutput`, `responseObject`).
This requires the SDK parser's unclosed-block handling as well as the provider
prompt seed. The [local API tests](../developer/test.md#local-responses-and-reasoning-regressions)
check their composition.

Responses continuation reconstructs input history before tokenization; it does
not restore native KV state or grant model capacity. Its application-local
history LRU and the SDK response-object store have different retention rules;
see [Responses continuation and retention](../provider/direct-mode.md#responses-continuation-and-retention).

### Gemma reopened thought channels

The SDK parser behind `DARKBLOOM_GEMMA_REOPENED_THOUGHTS` is adopted through the `libs/mlx-swift-lm` gitlink. Every reopened thought span routes to reasoning, and stray channel-close markers are absorbed. The collected path shares the streaming state machine. Native, JSON and escape-quoted tool argument data stays opaque to channel routing. See the [process switch](../reference/configuration.md#gemma-o5-conformance). Source: `libs/mlx-swift-lm/Libraries/MLXLMServer/Parsing/StreamingGemma4ReasoningParser.swift` (`StreamingGemma4ReasoningParser`).

On by default since 0.10.13 (`SDKFeatureDefaults`); `DARKBLOOM_GEMMA_REOPENED_THOUGHTS=0` restores 0.10.12. It applies to every model the provider serves with the `gemma4` reasoning parser (the `gemma*` model types; DiffusionGemma's native route uses its own channel splitter). Besides reopened thoughts, the shared state machine changes four ordinary cases:

- an empty thought adds no reasoning text;
- a bare `thought\n` prefix is stripped when streaming;
- collected output keeps text before the first thought and absorbs a close with no opener (a caller that pre-opens the thought in its prompt must set `=0`; the provider never does);
- `<turn|>`/`<eos>` before any channel are dropped.

### Gemma with `tool_choice` `none`

On a pinned Gemma 4 prompt contract, `tool_choice` `none` samples under
`GemmaNoToolTokenConstraint`, which refuses the tool-call markers
(`<|tool_call>`, `<start_function_call>`) anywhere in the output, even split
across tokens. `GemmaTokenVocabulary` keeps Gemma 4's reasoning delimiters,
`<|channel>` and `<channel|>`, in a set of their own
(`noToolReasoningDelimiterTokenIDs`), outside the byte pieces the structured
tool grammar reads. The no-tool automaton allows them only at its neutral
state, where no marker is partial, so a request with reasoning on opens and
closes its thought as it would without the constraint, and a marker can't be
spliced across a boundary the reasoning parser later hides. Required and named
`tool_choice` grammars and the other families are unchanged
(`provider-swift/Sources/ProviderCore/Inference/Tools/GemmaNoToolTokenConstraint.swift`,
`provider-swift/Sources/ProviderCore/Inference/Tools/GemmaTokenVocabulary.swift`).

### Gemma 4 prompt contracts

Gemma 4's template renders a string system message as is and a list of text
parts with a space after each part (`item['text'] | trim + ' '`); it trims each
part of any other list-shaped message on its own (`strip_thinking` for the
model's turns) and joins the parts without a separator, and it joins a tool
message's parts as they are. Two renders follow from it (`GemmaPromptContract`):

- **Contract 1** (0.10.12, and what the coordinator's prompt sidecar plans and
  counts unless told otherwise): message content as one string, list parts
  joined first (`OpenAIMessageContent.text`).
- **Contract 2**: every system message (string or list) and a user message's
  list content as the template's text parts; assistant and tool content as in
  contract 1. vLLM reads this template as OpenAI content format and hands it
  every string as one text part, so for system and user content, and for
  strings of any role, this is vLLM-served endpoints' prompt: one more token
  before the first system turn closes (OpenRouter's GPQA prompt is 88 tokens,
  not 87). vLLM renders list-shaped assistant content part by part; contract 2
  keeps it joined, because `Gemma4TurnStructure` merges only string assistant
  turns. Tool lists render the same either way. A null system content stays
  contract 1's empty string, with no part and no trailing space (an empty
  string is a part: one space).

The provider registers `gemma_prompt_contract: 2` and renders contract 2 only
for a coordinator `inference_request` that carries `gemma_prompt_contract: 2`
(`ChatTemplateControls.servingCoordinatorRequest(planned:gemmaPromptContract:)`),
on a text request of the model types `gemma4` and `gemma4_text`. The model
types `gemma4_vision` and `diffusion_gemma` render contract 1 either way, as
the coordinator's prompt sidecar plans them. The coordinator asks only a
provider that registered contract 2, only for text requests, choosing again for
every attempt, with contract 2's cache plan and exact count, so a cache plan or
exact prompt-work count never meets a prompt it was not made for (a mismatching
prompt fails its cache receipt with `prompt_anchor_mismatch` and fences the
provider's cache routing; it also withdraws calibrated deadline admission,
`PromptWork.reconciled`).
Every other request, the local API, media requests and other models render
contract 1, so the capability is dormant until the coordinator switches a model
on. The usage floor recounts through the same pipeline
(`ProviderPromptContractPipeline.normalizedInput`). A body cannot ask: only the
authenticated coordinator frame can. `DARKBLOOM_GEMMA_PROMPT_CONTRACT_V2=off`
stops advertising contract 2 and renders contract 1 everywhere.
`ProductionPromptParityTests.gemmaPromptContractVectors` checks both contracts
on the served artifacts against `fixtures/prompt-contract/v1/gemma4_prompt_contract_vectors.json`.

### Gemma required and named tool-call grammar

Required and named `tool_choice` on the pinned Gemma 4 contract sample under
`GemmaToolCallTokenConstraint`, a byte-level automaton of the exact call the
template renders, built from the compiled tool schemas
(`ToolConstraintSchemaCompiler`: at most 64 tools, 16 levels, 128 properties
per object, 16 array items and 50,000 grammar-cost units). The builder makes
each property's `name:value` and the members after it once per object and
enters it both after a comma and without one, so an optional nested object
costs its own size once however many optional siblings precede it; a
grammar's state count grows with the schema, as its cost does. The
100,000-state limit is checked while the automaton is built
(`GemmaByteNFABuilder.maxStates`), so a schema past it is refused within one
value of the limit, before the minimum-distance pass, instead of after
building the whole grammar
(`provider-swift/Sources/ProviderCore/Inference/Tools/GemmaToolConstraintGrammar.swift`,
`provider-swift/Sources/ProviderCore/Inference/Tools/GemmaToolCallTokenConstraint.swift`).

### Forced tool choice outside the compiled subset

Qwen 3.5–3.8, Nemotron and MiMo prompt-force a `required` or named call, and
Qwen4 frames it natively (`Qwen4NativeToolConstraint`); none of them holds the
arguments to a schema grammar. A forced request whose parameters fall outside
the compiled subset (`anyOf`/`oneOf`/`allOf`, `pattern`, `format`, string
lengths, numeric bounds, number enums, arrays of more than 16 items, property
names outside `^[a-zA-Z0-9_-]{1,64}$`, a schema for `additionalProperties`) is
served on these families instead of refused before generation (400
`unsupported_forced_tool_choice`): `Prepared.compiledTools` is nil and
`forcedSchemaUncompiled` set (`ForcedToolWiden`). The call is still forced:
its presence, name and cardinality are checked as for every forced call. Its
arguments are checked against the caller's schema as sent (Draft 7,
`ToolConstraintValidation.validateJSONSchema`) when the function is `strict`
or the call was cut off at the token limit; otherwise a call that misses the
schema leaves as generated, as an `auto` call without `strict` does. A schema
inside the subset keeps its compiled check.

Gemma 4, Inkling 2 and GPT-OSS hold a forced call with a grammar over the
compiled declaration. For them each tool that does not compile as written is
widened instead (`ForcedToolWiden.widenedTools`): `ResponseSchemaRewrite`
rewrites its parameters into the subset, exactly where it can and otherwise
dropping the assertions the subset cannot spell (`pattern`, `format`, lengths,
numeric bounds), with every node stating its type
(`requireExplicitResponseTypes`). The grammar then holds that superset, so
every argument the declaration accepts can still be written, and the types,
enums and required keys stay held. `forcedSchemaWidened` is set and the
arguments are checked as above: against the declaration as sent for a
`strict` function or a cut call, otherwise left as generated. A tool the
rewrite cannot bring into the subset (an allow-all `{}` value, a union wider
than the grammar spells) is refused as before, and so is a declaration the
family's own grammar cannot spell (Gemma's keys). `DARKBLOOM_FORCED_TOOL_WIDEN=0` (or `false`, `no`, `off`; read once per
process; forwarded by the LaunchAgent) restores the refusal on every family
(`provider-swift/Sources/ProviderCore/Inference/Tools/ForcedToolWiden.swift`).

### Constrained Gemma 4 JSON answers

Gemma 4 answers to a JSON `response_format` are sampled under the same JSON
grammar as constrained Qwen answers (below), with three differences: Gemma's
vocabulary, its thought framing, and best-effort semantics.
`ToolConstraintFactory.make` asks `GemmaJSONAnswerPolicy` first: a text request
on `gemma4` or `gemma4_text` with a JSON `response_format`, no `tools`, no
`tool_choice` (or a tool-free `auto`), no client `stop`, the `gemma4` reasoning
parser and the pinned chat template (`TokenizerHandle.toolConstraintContractVerified`)
gets a `GemmaJSONAnswerConstraint`. The prompt is unchanged. Since 0.10.21
a request with images or video gets the same constraint on the media path
(`MediaJSONAnswers`, over its rendered media prompt; `DARKBLOOM_JSON_ANSWERS_MEDIA=0`
keeps such answers prompt-only, as before).

**Vocabulary.** Gemma's tokenizer is SentencePiece BPE with byte fallback, not
byte-level BPE. `GemmaAnswerPieces` gives every id the bytes its decoder writes:
U+2581 becomes a space, a `<0x80>`…`<0xFF>` token is that byte, other pieces are
their UTF-8 (the provider's tokenizer runs no clean-up for Gemma). The 24 added
tokens and the `<unusedN>` slots have no piece, and neither do the ASCII
byte-fallback tokens: a byte-fallback run is decoded as a whole, so what one byte
becomes depends on its neighbours (a run that is not UTF-8 reads as U+FFFD),
while every ASCII character JSON needs has a piece of its own. Non-ASCII bytes
occur only inside strings, where U+FFFD is still a character.
Before constraining, `GemmaAnswerPieces.vocabulary` checks `<|channel>` 100,
`<channel|>` 101, `<turn|>` 106 and `<eos>` 1 by id, spelling, encoding and
decoding, that the tokenizer has exactly 262,144 ids, and that `<turn|>` and
`<eos>` are engine stop tokens. The
vocabulary is built on the first such request per loaded tokenizer and stop set
and cached (two entries).

**Phases.** The rendered prompt's tail selects the first phase
(`GemmaJSONAnswerPolicy.initialPhase`). Thinking off renders an empty, closed
thought (`<|turn>model\n<|channel>thought\n<channel|>`), so output starts in the
answer. Thinking on ends at `<|turn>model\n`, so a thought may open with
`<|channel>`, or the answer may start at once (whitespace before either stays
content, so an answer can read `"\n{...}"`, still one JSON value). The thought
is free text: no EOS or added token other than the two thought markers, and the
first `<channel|>`, as its token or spelled from ordinary pieces (the stream's
Gemma parser reads text), ends it. The answer is one JSON value of the request's
grammar (`JSONAnswerFormat`, `FlintJSONGrammar`);
no Gemma control spelling can complete in it, strings included. `<turn|>` or
`<eos>` is allowed once the value is complete, and a value that delimits itself
(an object, array, string or literal) is followed by the terminator only, never
by text a client would have to strip. JSON whitespace outside strings runs at
most 64 bytes (`GemmaJSONAnswerBoundary.maximumWhitespaceRun`), so a model that
keeps reaching for a refused spelling (a code fence) cannot fill its budget with
blank lines. States that differ only in a run
no piece can push past that cap share one mask key (`maskEquivalent`), so
indentation does not multiply mask builds; a request keeps at most two broad
allowed sets (about 2 MB each) and the sampler its per-key device masks.

**Best effort.** Unlike constrained Qwen answers, nothing is validated after
generation (`MultiModelBatchSchedulerEngine` checks only `JSONAnswerConstraint`
answers): a budget that ends first stays `length` with the partial value, as
before. A request whose interned states reach the cap
(`GemmaJSONAnswerConstraint.defaultMaximumStates`, 16,384) continues
unconstrained instead of failing. A `json_schema` in the shapes common clients
generate is first rewritten into the shared subset where the result admits
exactly the same instances (`ResponseSchemaRewrite`: `$ref`s to plainly named
entries of the root's `$defs`/`definitions` inlined, a one-branch `allOf`
unwrapped, `anyOf` of one schema and `{"type": "null"}` made nullable, with only
annotations beside them; `$comment` on every node it rewrites, the root's `$id`
and a draft-06 to 2020-12 `$schema` dropped; at most 16 levels, 8 references or
compositions in a row and a bounded amount of copying and hashing,
`maximumWork`).
One still outside it (`pattern`, `format`, a recursive `$ref`, a wider `anyOf`,
an older `$schema`, a nullable enum of 128 values, …) whose root is
`"type": "object"` is held to a JSON object; any other
unsupported schema, an unpinned template or tokenizer, another
prompt end or a nonpositive budget keeps prompt-only steering with one
content-free line (category `json-answer`). An engine that runs no token
constraint (a cluster pair or a native-tracked engine) would refuse one, so
`EngineV2Bridge.admittedConstraint` submits the request there unconstrained.
`DARKBLOOM_GEMMA_JSON_ANSWERS=off` restores prompt-only answers everywhere.

**Speculative decoding.** A constrained row never drafts
(`EngineLoopV2.mtpBasicEligible`), and Gemma's target is not recurrent, so a
step that holds one runs target-only for every row in it, as for a `stop`,
penalty or logprob row (see the Qwen notes below). Rows in steps without one
are unchanged.

Sources: `provider-swift/Sources/ProviderCore/Inference/Tools/GemmaJSONAnswerPolicy.swift`,
`provider-swift/Sources/ProviderCore/Inference/Tools/ResponseSchemaRewrite.swift`,
`provider-swift/Sources/ProviderCore/Inference/GemmaJSONAnswerConstraint.swift`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Submission.swift`.

### Tool calls that break only their schema

The tool parsers check their frame grammar and the declared function name,
not the caller's schema: a call that leaves out a `required` argument,
carries an undeclared argument, or has a value without a declared type, of a
union or of another type is returned as generated on every family, and an
`auto` request without `strict` publishes it for the client to check
([#2156](https://github.com/Layr-Labs/d-inference/issues/2156)). GPT-OSS,
Qwen 3.5–3.8 and Nemotron already parsed this way; GLM-5.3-Flash
([above](#glm5next-implementation-boundary)), Gemma 4 (an undeclared argument
under `additionalProperties: false`, shown as text before) and MiMo V2.6 (a
union or a value of another type, a 500 before) do with
[#2157](https://github.com/Layr-Labs/d-inference/pull/2157)
(`GrammarOnlyToolParsing` in `libs/mlx-swift-lm`, from SDK `main` since
[mlx-swift-lm #434](https://github.com/Layr-Labs/mlx-swift-lm/pull/434)). A `strict` function, and a
required or named `tool_choice`, keep their schema check
(`ToolConstraintValidation`). A pair parses on its leader as one Mac does.
`DARKBLOOM_GRAMMAR_ONLY_TOOL_PARSING=0` restores the three parsers' refusals and
GLM's whole-run rule ([configuration](../reference/configuration.md)).

### Gemma quoted numeric tool arguments

The SDK parser behind `DARKBLOOM_GEMMA_SCHEMA_COERCION` is adopted through the `libs/mlx-swift-lm` gitlink. Numeric marker strings become numbers at frame close only when the parameter schema unambiguously requests a numeric type. Potentially converted values stay withheld from argument deltas until the completed parse; unsupported or ambiguous schemas preserve their quoted text. The provider still validates strict calls. See the [process switch](../reference/configuration.md#engine-and-scheduler). Source: `libs/mlx-swift-lm/Libraries/MLXLMCommon/Tool/Parsers/GemmaFunctionParser.swift` (`GemmaFunctionParser`).

### Constrained Qwen JSON answers

Qwen, Qwen4-35B-A3B, Bonsai 2 27B, Nemotron 3.5 Lightning and GLM-5.3-Flash
share this machinery.
The format instruction alone leaves some answers outside the requested schema:
a near-miss key, a string for an integer, an invented key under
`additionalProperties: false`, a raw newline inside a string, or prose. On the
text path of the families with a pinned answer contract the answer is therefore
sampled under a grammar, as on [exact Flint](#native-flint).
`ToolConstraintFactory.make` asks `JSONAnswerPolicy` before any tool-choice
constraint: a text request with a JSON `response_format`, no `tools`, no
`tool_choice` and the `qwen3` reasoning parser gets a `JSONAnswerConstraint`
when its model is admitted (`JSONAnswerPolicy.profile`). Since 0.10.21 a request
with images or video gets the same constraint on the media path
(`MediaJSONAnswers`), with the answer's own channel and end checks as on the
text path; GLM-5.3-Flash's media path keeps its own withheld, checked answers.
On the Qwen profile a request whose prompt renders no tool is admitted
although it names a choice: `tool_choice` `auto` or `none` with no tools
declared, or `none`, whose tools are removed before rendering
(`JSONAnswerPolicy.rendersNoTools`; `DARKBLOOM_QWEN_JSON_TOOL_FREE_CHOICES=0`
keeps those prompt-only):

| Family | Admission | Contract (`JSONAnswerProfile`) |
|---|---|---|
| Qwen 3.5, 3.6, 3.8 | `model_type` `qwen3_5` or `qwen3_5_moe` | `qwen35` |
| Qwen4-35B-A3B | `qwen4_moe` or `qwen4_moe_text` (Flash-Next's `qwen4_exp` / `qwen4_exp_text` too with `DARKBLOOM_QWEN4_JSON_ANSWERS=1`), `DARKBLOOM_QWEN4_JSON_ANSWERS` not off, on a single Mac whose engine runs token constraints | `qwen35`: the same ids, think markers and terminators; the answer starts at its value (`JSONAnswerBoundary.startsAtValue`), so the plain response, which trims surrounding whitespace, and the stream return the same text |
| PrismML Bonsai 2 27B, 9B | `prism_hadamard_qwen35` and a 27B listing id (`EngineV2SupportedModels.isBonsai2ListingModelID`), or the 9B's id with `DARKBLOOM_BONSAI9B_JSON_ANSWERS` on | `bonsai2`: Qwen 3.5's tokenizer and ids, its own name in messages, `<|im_end|>` its one terminator |
| Nemotron 3.5 Lightning | `nemotron_h` and a Lightning listing id (`EngineV2SupportedModels.isNemotron35ListingModelID`; Nano shares the type) | `nemotron35` |
| GLM-5.3-Flash | `glm5_next`, `DARKBLOOM_GLM_JSON_ANSWERS` not off, and an engine that runs token constraints (`EngineV2Bridge.acceptsTokenConstraints`) | `glm5Next` |

Bonsai and Lightning are admitted for their answers only
(`JSONAnswerProfile.constrainsReasoning` false): a prompt that opens a thought
keeps prompt-only steering, silently and before the schema compiles, as it is
Lightning's default. A constrained row never drafts and, on Lightning's target,
no row in its decode step does (below); Lightning's reasoning runs long, and
both families' thinking answers met the schema in the checks that motivated
them. Neither is constrained on a cluster pair, which refuses any token
constraint before reserving (`constrainedDecodingUnsupported`); their pairs
keep prompt-only service. Qwen keeps both, as before. The Bonsai 2 9B
(`Bonsai9BModelPolicy.matchesModelID`) is admitted under the same `bonsai2`
contract while `DARKBLOOM_BONSAI9B_JSON_ANSWERS` is on (the default). It
drafts when an assistant is available, and its JSON prompts render thinking
off by default, so each of its JSON rows decodes without drafting and stops
its decode step from speculating. On the 0.10.21 catalog (read 2026-12-03
00:29Z) its entry carries no `spec_dec` assistant, so the fleet's 9B is
target-only and the grammar costs no speculation. Limits: (i) a catalog change
can flip this with no provider release: registering a 9B sidecar makes each
live JSON row cost the speculating row's gain, so that sidecar's qualification
must include this measurement on its own drafter, or set
DARKBLOOM_BONSAI9B_JSON_ANSWERS=0 first; (ii) a Mac with a local
mtp_drafter_path (a canary) can still draft today. "This measurement" is the
Bonsai 9B decode tok/s with and without a live JSON row (the 0.10.21 release
record). `0` restores its prompt-only answers.

GLM-5.3-Flash is admitted unless `DARKBLOOM_GLM_JSON_ANSWERS` is `0`, `off`,
`false` or `no` (read once per process; forwarded to the LaunchAgent), and only
where its engine runs token constraints: the native page-bank profiles qualify
them in the SDK (`CBv2NativeExecutionContract.supportsTokenConstraints`, the
profiles that qualify logprob rows: every target row samples with the ordinary
sampler), a cluster pair does not. Its reasoning-first prompts, the JSON
default, are constrained too. Such a row still drafts: grammar-aware MTP
verification (`DARKBLOOM_CBV2_MTP_GRAMMAR`, on by default for the GLM build,
`SDKFeatureDefaults.nativeGrammarMTPBuilds`) samples each committed position
under the grammar, and the page bank runs those samples under the native work
protocol (`CBv2NativeExecutionContract.supportsConstrainedMTPVerification`).
Measured cost with it on: a constrained JSON row decodes at about 0.70× the
tokens per second of an unconstrained one on a Mac Studio M3 Ultra (76.3 vs
108.9, 11-16, 24 paired rows) and 0.853× on an M5 Ultra (93.6 vs 109.8, 11-14,
72 rows); time to first token is unchanged. Because such a row drafts, GLM's
assistant records its prompt history, so an admitted row donates and reuses
prefix checkpoints as an unconstrained one does. With it off, the row decodes
target-only throughout (about 0.575×, the speculation cost below). On GLM's engine a constrained row never chains its decode steps
(`EngineLoopV2` in `libs/mlx-swift-lm`). Admitted or declined, GLM keeps its withheld answer and
its check ([GLM5Next implementation boundary](#glm5next-implementation-boundary) above). With grammar MTP off, an
admitted row donates no prefix checkpoint: GLM's assistant records no prompt
history for a row that never drafts, so checkpoint capture declines it, and
repeated JSON prompts do not reuse each other's prefix.

`DARKBLOOM_JSON_ANSWER_GRAMMAR=qwen` (or `0`, `off`, `false`, `no`, `none`)
keeps the grammar to the Qwen types, as before Bonsai and Lightning were
admitted (read once per process; forwarded to the LaunchAgent); GLM-5.3-Flash
keeps its own switch. The prompt is
unchanged (the service's format instruction and the Qwen no-thinking default
above), so the coordinator prompt sidecar needs no rule.

The rendered prompt's tail selects the first phase
(`JSONAnswerProfile.initialPhase`, through `ReasoningPromptProbe.streamingPrefix`).
After `</think>` output starts in the answer. After `<think>` it starts in
reasoning, which stays free except that every EOS is masked, the spellings
`<|im_end|>`, `<|endoftext|>` and `<|im_start|>` cannot complete, and the first
`</think>`, as its token or spelled from ordinary pieces, ends it. The answer is
one JSON value of the grammar compiled from the schema (`JSONAnswerFormat`: the
shared fail-closed subset and the byte-level `FlintJSONGrammar` automaton), so
declared properties are the only keys generated. `<think>`, `</think>`,
`<tool_call>`, `</tool_call>`, `<function=`, `<|im_start|>`, `<|im_end|>` and,
for Qwen and Bonsai, `<|endoftext|>` cannot complete anywhere in it, strings
included, and an answer terminator is allowed only once the value is complete.
Lightning's `</s>` has no piece, so its spelling (an HTML close tag) stays
writable.

`JSONAnswerVocabulary` admits the profile's byte-level BPE ids and its
`<think>`/`</think>` tokens only; other added and special tokens and the model's
padding are never allowed. Qwen and Bonsai: BPE ids below `<|endoftext|>`
(248044), padding up to 248,320, the markers `<think>` 248068, `</think>` 248069;
Qwen's terminators are `<|im_end|>` 248046 and `<|endoftext|>` 248044, Bonsai's
`<|im_end|>` alone (its 27B artifact names no other EOS; a slot that also stops
at 248044 never samples it). Lightning: its 1,000 special and added tokens come
first, BPE ids 1000–131071, the markers `<think>` 12 and `</think>` 13 (ordinary
output pieces), terminators `<|im_end|>` 11 and `</s>` 2 (the checkpoint's two
EOS ids). GLM-5.3-Flash: BPE ids below `<|endoftext|>` (154820), padding up to
154,880, the markers `<think>` 154841 and `</think>` 154842, terminators
`<|user|>` 154827 and `<|endoftext|>` 154820; neither its reasoning nor its
answer can spell `<|user|>`, `<|assistant|>`, `<|system|>`, `<|observation|>` or
`<|endoftext|>`, and the answer none of its tool-call markers. Before
constraining, it checks that every terminator is an engine
stop token (first, so a mismatched slot never decodes the vocabulary), each
marker and terminator by id, spelling, encoding and decoding, and that every id
in the BPE range decodes as a byte-level piece. It is built on the first such
request per loaded tokenizer and stop set and cached like Flint's
(`TokenizerVocabularyCache`, four entries).

A constraint's budget must equal the engine request's `maxTokens`, or the engine
refuses it (`CBv2SchedulerError.tokenConstraintBudgetMismatch`). The bridge
resolves the request's output once (`EngineV2Bridge.outputTokens(requested:promptTokens:)`:
an omitted `max_tokens` is its default cut to the window the prompt leaves, and a slot
held to its model window cuts a larger one), and the text path names that value on the
request before it builds any token constraint, Qwen's and Flint's.

The request streams through the native reasoning split (`NativeToolStreamRouter`
seeded from `JSONAnswerConstraint.channelPrefix`), so `JSONAnswerOutput` checks
only the answer when generation ends: content that is not one JSON value of the
schema is a 422 `MLXOpenAIServiceError.invalidResponseFormatOutput`
(`tool_noncompliance`) after the content has streamed (GLM's answer is withheld,
so its 422 carries none). A budget that ends first
ends the answer as a normal `length` finish with its content as generated
([cut answers](#answers-cut-at-the-token-limit)). Engine `stop` strings still
apply as for the other Qwen requests; a stop that cuts the value short fails the
same check.

Constraining keeps an answer inside the schema, not on topic: a model that wants
a key the schema forbids may keep writing the string it is in (one Lightning
answer ran 1,955 tokens repeating its `reply` before closing it), and one asked
for a `json_object` without a JSON-shaped prompt may put its prose in a key.
These rows have no loop guard; a long one ends at `max_tokens` as a `length`
finish with its answer as generated (unchecked).

On the Qwen profile, JSON whitespace outside strings runs at most 64 bytes
(`JSONAnswerBoundary.maximumWhitespaceRun`, Gemma's cap), and a value that
delimits itself (an object, array or string, or a number or literal a
whitespace byte ended) is followed by the terminator only, so a model that
keeps reaching for a refused spelling (a code fence before or after the value)
cannot fill its budget with blank lines and end as a cut `length` answer. A
piece fits after a run iff the whitespace it starts with fits the room left,
so states that differ only in runs leaving the same longest fitting leading
run (of the vocabulary's distinct ones; the real Qwen vocabulary's reach 128)
admit the same pieces and share one mask key
(`JSONAnswerBoundary.maskEquivalent`); indentation adds states but few mask
builds. `DARKBLOOM_QWEN_JSON_WHITESPACE_CAP=0` restores unbounded whitespace.
Bonsai, Lightning and GLM keep it unbounded.

A Qwen prompt that opens a thought keeps part of the output for the answer,
as [GPT-OSS JSON answers](#gpt-oss-json-answers) do: half of `max_tokens`,
between 64 and 256 tokens, plus the close marker
(`JSONAnswerConstraint.answerReserve`). Once only that much is left and the
thought is still open, `</think>` is the one allowed token, under its own
mask key, so a long thought can no longer use the whole budget and leave an
empty `length` answer. A free span drafted by MTP is not budget-aware and can
run past that point by its draft length; the next sampled position then ends
the thought, out of the allowance. Answer-first prompts (thinking off) are
unchanged. `DARKBLOOM_QWEN_JSON_ANSWER_RESERVE=0` lets the thought run to the
budget again.

**Client schemas outside the subset (Qwen).** On the Qwen profile a
`json_schema` the subset refuses is widened before it is declined
(`QwenJSONSchemaRewrite`; `DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE`, on by default,
an off word restores the decline; read once per process; forwarded to the
LaunchAgent). It is rewritten exactly when it can be, as Pydantic, OpenAI's
strict mode and zod write it (`ResponseSchemaRewrite`, as for
[Gemma](#constrained-gemma-4-json-answers): `$defs`/`definitions` references
inlined, a one-branch `allOf`, `anyOf` with null made nullable, a draft-06 to
2020-12 `$schema` dropped). Otherwise its value assertions are dropped
(`ResponseSchemaRewrite.valueAssertions`: `minimum`, `maximum`, `pattern`,
`format`, `minLength`, `maxLength`, `multipleOf`, `uniqueItems`, …; item bounds
beyond 16; on an open node, one that declares no properties and wraps no
reference or composition, also `keyAssertions` such as `minProperties` or
`not`, and an `additionalProperties` schema becomes `true`): the grammar keeps the structure, types, enums and required keys, and
the values are the model's. This is a superset of the schema under the subset's
closed objects (an object that declares properties generates only those keys,
as for every constrained schema), so a catch-all or a key count beside declared
properties, or beside a reference or composition, stays and the schema falls
back. An object root the subset still
cannot shape (a union, `patternProperties`, …) is held to a JSON object. A
widened answer is best effort, as these requests were unconstrained before: the
provider's check when generation ends passes it (`JSONAnswerFormat.unchecked`;
Gemma's exact rewrite keeps its check), so that check never refuses it,
whatever its values or finish. Two refusals remain as on any path: the local
non-streaming API checks the request's own schema in the SDK
(`OpenAIResponseFormatSupport`), as it does for prompt-only answers, and an
answer that exhausts the grammar's interned states fails like any constrained
answer (`tool_constraint_impossible_state`). The grammar's integers have at
most 15 digits. Each widened answer logs one content-free line. Bonsai,
Lightning and GLM keep declining these schemas.

Every other case keeps prompt-only steering and gains no refusal. A schema
outside the subset that is not widened (including an enum value containing a
forbidden spelling), a tokenizer that fails the checks, a prompt tail without a think marker or a
nonpositive budget logs one content-free private line (category `json-answer`);
a Bonsai or Lightning prompt that opens a thought logs nothing.
Tools or `tool_choice` beside the format keep today's behavior; Flint's
format-over-tools precedence does not apply. Image and video requests take the
media path, which installs no token constraint.

A constrained row never drafts (`EngineLoopV2.mtpBasicEligible`) unless
grammar-aware MTP is on for its engine (`DARKBLOOM_CBV2_MTP_GRAMMAR`: by default
Qwen 3.8 27B 4-bit MTP with constraint spans, and GLM-5.3-Flash). The Qwen 3.5
targets, Lightning's and GLM's do not declare the row-exact recurrent fallback
(`CBv2RecurrentMTPRequestScopedMediaFallback`), so
`ineligibleRowsDecodeBesideSpeculation` is false for their MTP driver and
`EngineLoopV2.mtpDraftBatchRows` keeps the whole cohort: while a constrained
row that does not draft is in a decode step, no row in that step speculates. A `stop`,
`logit_bias`, penalty or logprob row has the same effect on these engines.
Decoding such rows beside speculation needs that SDK capability and row-exactness
evidence for each target. Bonsai 2 27B has no drafter. Lightning drafts, so only
its answer-first prompts (thinking off) are constrained: those trigger it, and
every Lightning row sharing their decode step, thinking or not, stops
speculating meanwhile. GLM's JSON rows draft by default (grammar-aware
verification, above), so neither they nor their neighbours lose MTP. With
`DARKBLOOM_CBV2_MTP_GRAMMAR=0`, GLM's default rectangular profile drafts with at most two
decode rows (the serial profile with one), so a lone GLM JSON request loses MTP
for its whole reasoning and answer, a plain request sharing a two-row step with
one loses it too, and at three or more rows nothing changes.

Sources: `provider-swift/Sources/ProviderCore/Inference/Tools/JSONAnswerPolicy.swift`,
`provider-swift/Sources/ProviderCore/Inference/Tools/QwenJSONSchemaRewrite.swift`,
`provider-swift/Sources/ProviderCore/Inference/Tools/ResponseSchemaRewrite.swift`,
`provider-swift/Sources/ProviderCore/Inference/JSONAnswerProfile.swift`,
`provider-swift/Sources/ProviderCore/Inference/JSONAnswerVocabulary.swift`,
`provider-swift/Sources/ProviderCore/Inference/JSONAnswerConstraint.swift`,
`provider-swift/Sources/ProviderCore/Inference/Prompting/JSONAnswerFormat.swift`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Scheduler/MultiModelBatchSchedulerEngine.swift` (`makeEventStream`),
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/EngineLoopV2+MTPPlanning.swift`.

### JSON answer coverage per served family

In [0.10.28](../releases/provider-v0.10.28.md), the coordinator relay uses the original
client `stream` flag for the SDK's final Chat format check. After streaming output, a miss
produces a fixed `Committed Chat response_format miss` notice and the normal stream terminal.
It does not rewrite the delivered text. Collected requests and streams with no output yet
still fail validation. The SDK honors `nullable: true` unless `enum` or `const` excludes null.

Every served `model_type` has one entry in `JSONAnswerCoverage`, which says how
it answers a JSON `response_format`:

- `grammar`: a policy holds the answer, so a streamed answer is JSON by
  construction. This covers Qwen 3.5, 3.6 and 3.8, Qwen4-35B-A3B, Bonsai 2,
  Nemotron 3.5 Lightning, GLM-5.3-Flash, Gemma 4, GPT-OSS and Flint, on a
  single Mac whose engine runs token constraints.
- `withheld`: the answer is held until it validates. This covers Nemotron
  Super.
- `exempt`, with the reason. This covers Flash-Next unless
  `DARKBLOOM_QWEN4_JSON_ANSWERS` admits it, Qwen3-VL MoE, MiMo, Inkling 2 and
  Diffusion Gemma. Only the collected response is normalized and checked
  (`OpenAIResponseFormatSupport.normalizedContent`). A stream returns the raw
  text, which can be a fenced block or not JSON at all.

A grammar family can still decline a request and serve it prompt-only, for
example with a rendered tool, on a cluster pair, or when a thought opens on a
profile that constrains only the answer (Bonsai 2 and Lightning).

`JSONAnswerCoverageGuardTests` derives the served types from
`EngineV2SupportedModels` and requires an entry for each. It checks every
`grammar` entry against its policy's own admission
(`JSONAnswerPolicy.profile`, `GemmaJSONAnswerPolicy.admits`,
`GPTOSSJSONAnswers.isCandidate`, `FlintResponseFormat.resolve`), and requires
every exemption to give a reason. So a newly served family with no
JSON-answer path fails a test instead of streaming non-JSON answers (F34).

Source:
`provider-swift/Sources/ProviderCore/Inference/Tools/JSONAnswerCoverage.swift`,
`provider-swift/Tests/ProviderCoreTests/Inference/Tools/JSONAnswerCoverageGuardTests.swift`.

### Request JSON limits before decoding

A decrypted coordinator request that nests objects and arrays more than 64
deep (`JSONNestingLimit.maximumDepth`) is refused before anything parses it,
as `invalid_request` with the `malformed_body` reason, and so is one passed to
`ProviderLoop.decodeInboundChatRequest` or `decodeOpenAIRequest` from
elsewhere. `JSONSerialization`, `JSONDecoder` and the provider's schema walks
recurse once per level on Swift concurrency's 512 KiB task stacks, where a
body of a few KB nested a few hundred levels deep (128 in a debug build) ended
the process with SIGBUS, below `JSONSerialization`'s own 512-level limit. The
coordinator forwards such a body unchanged: it parses with Go's decoder and
normalizes tool schemas only to depth 64. The scan counts levels without
recursing and skips brackets inside strings. It also refuses a body holding a
NUL byte: Foundation's parsers read UTF-16 and UTF-32 JSON too, whose bytes the
scan cannot count, and every such body has one while no UTF-8 JSON text does.
A tool call's `arguments` is JSON inside a string, which the scan skips and
template rendering decodes and walks, so after decoding each one is checked
against the same limit and refused as `invalid_tool_arguments`. The local API
applies the same limits ([direct mode](../provider/direct-mode.md)).

`ChatTemplateLoopRewrites` leaves unscoped and cold renders on the served
template by default. Matching a loop fragment alone cannot prove that a break
preserves later output. `DARKBLOOM_TTFT_UNSCOPED_TEMPLATE_LOOPS=1` opts in;
`DARKBLOOM_TTFT_TEMPLATE_LOOPS=0` disables even scoped rewrites.

`ToolSchemaNormalization.ensureParameterTypes` keeps the original request bytes
when repaired tools are structurally equal and `hasSafeNumberLiterals` accepts
the entire body. It checks the original bytes before relying on rounded values:
`9007199254740993.0`, exponents, nonzero fractional parts and negative zero
take the legacy re-encoding path even outside the tools array. Quoted numbers
are strings. Passthrough defaults on; `DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH=1`
selects intrinsic tracking with the same numeric guard, and `0` disables both.
Eligible requests retain the combined `InboundChatRequest` decode path.
`ProviderLoop.handleInferenceRequest`
also passes `nestingAlreadyChecked: true` to `decodeInboundChatRequest` after
its upfront `JSONNestingLimit.refuses` check, and
`ToolSchemaNormalization.containsReservedMetadata` gates `JSONSerialization`
behind a UTF-8 byte-substring prefilter (including `\u00` escape detection) so
non-matching requests skip the parse. When normalization rewrites a body, it
rewrites at most 100,000 schema nodes per request
(`ToolSchemaNormalization.maxNormalizedNodes`). Each positional `{}` or boolean
becomes a two-key map, so a few MiB of them rewrote into tens of MiB of JSON
and hundreds of MiB of objects before the request was decoded. Past the budget
the body is decoded as sent, as one above `maxNormalizationBytes` (4 MiB)
already is. Gemma 4's prompt step applies the same repair again
(`Gemma4ToolSchemaEnforcement`, through `injectDefaultTypes`) under its own
100,000-node budget, shared by the request's tools, so it leaves a schema past
the budget as sent too; its render invariants still apply
(`provider-swift/Sources/ProviderCore/Protocol/JSONNestingLimit.swift`,
`provider-swift/Sources/ProviderCore/Inference/Tools/ToolSchemaNormalization.swift`,
`provider-swift/Sources/ProviderCore/Inference/Tools/Gemma4ToolSchemaEnforcement.swift`,
`provider-swift/Sources/ProviderCore/ProviderLoop+InboundDecode.swift`).

On the local API, tool schemas with `$ref` are resolved before that repair
(`ToolSchemaRefResolution`, as the coordinator resolves routed requests;
`DARKBLOOM_TOOLSCHEMA_REF_RESOLVE_MODELS`, forwarded to an installed service):
`inline` copies local, non-recursive targets within 2,048 values and 24 levels
a schema and 16,384 values a request, and every reference it keeps gets its
target's type. A target that is not a schema object or boolean is kept
unresolved (typed `object`). Hostile reference graphs are bounded without
recursion along the references: pointers over 1,024 bytes or 32 tokens are
unresolved (`maxPointerBytes`, `maxPointerTokens`); an inline follows at most
32 references (`maxChainHops`) and stops past 24 levels; typing follows at most
32 hops; one request, across its schemas and batch items, spends at most 65,536
typing lookups (past them a reference is typed `object`) and walks at most
65,536 values, plus 2,048 for each of its schemas, looking for cycles
(`maxRequestLookups`, `maxRequestVisits`, `visitsPerRoot`,
`ToolSchemaRefResolution.Work`); cycles are found with an explicit stack over
at most 512 targets and 65,536 values a schema (`maxGraphTargets`,
`maxRootVisits`), the per-schema grants adding up to at most 1,048,576 a body
(`maxGrantedVisits`); and an inline copies at most 65,536 bytes of target text
a schema, 262,144 a request and 4 MiB a whole body, a batch's items together
(`maxRootBytes`, `maxRequestBytes`, `maxBodyBytes`; UTF-8 bytes of strings and
keys, scalars as the coordinator's `refScalarBytes`), so a large target is not
multiplied. A type found through `anyOf`/`oneOf`/`allOf` remembers the hops of
the `null` members it skipped, so it is reused only where recomputing it would
not hit the hop cap. A schema past the cycle
search's bounds inlines nothing: its references are kept, typed by target.
Each schema resolves a pointer once and remembers each target's type when no
cut-off decided it (`Pointers`), and lookups use Foundation's collections, so
a pointer shared by many references, or into a large `$defs`, costs one lookup
(`provider-swift/Sources/ProviderCore/Inference/Tools/ToolSchemaRefResolution.swift`).

### Tool-call parsers

`ServerToolParser.resolve(requested:modelType:)` honours an explicit
`tool_call_parser`, else `ToolCallFormat.infer(from:configData:)`
(`libs/mlx-swift-lm/Libraries/MLXLMServer/Parsing/ServerToolParser.swift`,
`libs/mlx-swift-lm/Libraries/MLXLMCommon/Tool/ToolCallFormat.swift`).
Resolution happens before submit so a bad parser name never orphans a request.

| `model_type` rule | Format | Parser |
|---|---|---|
| `gpt_oss` | `.harmony` | `HarmonyToolCallParser` |
| prefix `gemma` (`gemma4`, `gemma4_text`) | `.gemma` | `GemmaFunctionParser` |
| prefix `qwen3_5` | `.qwen35` | `Qwen35ToolCallParser` (XML first, framed-JSON fallback) |
| prefix `qwen3_next` | `.xmlFunction` | `XMLFunctionParser` |
| prefix `nemotron` | `.nemotron` | Native Nemotron tool-frame parser |
| `llama` with `vocab_size ≥ 128000` or `rope_scaling.rope_type == "llama3"` | `.llama3` | `Llama3ToolCallParser` |
| prefix `lfm2` / `glm4` / `mistral3` | `.lfm2` / `.glm4` / `.mistral` | `PythonicToolCallParser` / `GLM4ToolCallParser` / `MistralToolCallParser` |
| anything else, including `qwen3_vl_moe` | `nil` → `.json` | `JSONToolCallParser` (`<tool_call>…</tool_call>`) |

`.kimiK2` and `.minimaxM2` exist but are selectable only explicitly.

Every parsed call's arguments are read by the declared parameter types
(`ToolCallProcessor`, `ToolArgumentNormalization.normalize`): textual values,
such as Qwen XML parameters, become numbers, booleans, objects or arrays where
the schema allows exactly one reading, and a string parameter keeps its text,
`null` included. A parameter the client declares nullable
(`"type": ["integer", "null"]`, or `anyOf` with a `null` branch) reaches the SDK
as `"nullable": true` beside one type (`ToolSchemaNormalization`). The SDK adds
null to that node's types, so a model's `null` (also `none` or `nil`) becomes
JSON null, and its `ToolSchemaValidator` lets null through that node's type
check while `enum`, `const` and combinators still apply; the provider's own
validator already accepts null there (`ToolConstraintValidation`). A Gemma 4
value written without its `<|"|>` marker (`zip:01000`) is also read by the
schema, the other way round: where the schema admits a string but not the
value's JSON type, the written text is kept (`"01000"`, `"1.10"`), as vLLM's
`convert_value` does, at any depth; other parameters, and calls without a
schema, keep the JSON reading (`GemmaArgumentValueParser`,
`ToolArgumentNormalization.bareLiteral`). A marker-quoted value stays a string
for any parameter. The schema read is the one Gemma is shown, after
`ToolSchemaNormalization`: a property declared without a type (or `{}`) is
shown as STRING and a union as its first member's type, so `any:5` there reads
`"5"` where vLLM, reading the declared schema, returns 5 (both valid for the
declared schema, except for an `enum` that mixes types, such as `["a", 1]`,
on a property shown as STRING, untyped or a string-first union: its unquoted
`1` reads `"1"`). Sources:
`libs/mlx-swift-lm/Libraries/MLXLMCommon/Tool/ToolArgumentNormalization.swift`
(`declaredTypes`, `bareLiteral`),
`libs/mlx-swift-lm/Libraries/MLXLMCommon/Tool/Parsers/GemmaFunctionParser.swift`,
`libs/mlx-swift-lm/Libraries/MLXLMCommon/Tool/ToolSchemaValidator.swift`.

Required/named `tool_choice` on a Qwen 3.5-family checkpoint accepts its
inferred `.qwen35` parser or `.xmlFunction`. The coordinator routes those
requests only to builds listed in `tool_constraint_models`, which
`ToolChoiceEnforcementPolicy.advertisesCapability` fills per exact build
(`provider-swift/Sources/ProviderCore/Inference/Tools/ToolChoiceEnforcementPolicy.swift`).
Both concrete Qwen3.8-27B builds, including the embedded-MTP one, are listed.
So are the `structuredForcedToolModelTypes` catalog builds, each only with
its own `model_type`:

| Build | `model_type` | Parser |
|---|---|---|
| `Qwen3.5-9B` | `qwen3_5` | `.qwen35` |
| `qwen3.5-35b-a3b` | `qwen3_5_moe` | `.qwen35` |
| `qwen3.6-35b-a3b-vl-mtp-mxfp8` | `qwen3_5_moe` | `.qwen35` |
| `mimo-v2.6-flash-mopd` | `mimo_v2` | `.mimoV2` |

These calls are prompt-forced, withheld and schema-validated
(`ToolChoiceEnforcementPolicy.forcedStrategy` `.structuredPostValidation`).

GPT-OSS (`gpt_oss`, `.harmony`) frames forced calls in the sampler
(`.harmonyFraming`, `GPTOSSForcedToolConstraint`): the catalog build
`gpt-oss-20b` is listed. The prompt is prepared as for the other families (the
forcing instruction in the system and last user turns; a named function renders
only its own declaration), so the coordinator sidecar's prompt-contract vectors
hold. After the prompt's `<|start|>assistant` the sampler forces
`<|channel|>analysis<|message|>`: the model reasons as unforced, at the
request's `reasoning_effort`, in free text that can never spell a Harmony
control token. `<|end|>` ends the analysis; then only
`<|start|>assistant<|channel|>commentary to=functions.NAME <|constrain|>json<|message|>`
of a declared function (the named one, or any declared one for `required`), one
JSON object of that function's compiled schema (a `JSONAnswerConstraint` on the
`JSONAnswerProfile.gptOSS` byte vocabulary) and `<|call|>`. A final answer, a
commentary preamble, an undeclared function and off-schema arguments cannot be
sampled. Within the output kept back for the call (`<|end|>`, the longest call
header, 128 argument tokens and `<|call|>`) the analysis must end, and it ends
once 16,384 tokens are out whatever the budget (`analysisCap`): the loop guard
is off for constrained output, so a looping analysis reaches the call instead
of the context limit. The headers'
token sequences are the tokenizer's own encodings, checked by round trip; a
tokenizer that fails the check, or a prompt that does not end at the assistant
boundary, refuses the request (400 `unsupported_forced_tool_choice`), as does a
schema outside the shared forced-choice subset (`$ref`, `anyOf`, …; the
coordinator refuses those first, 422 `tool_schema_unsupported`). One call per
response, as Harmony's `<|call|>` stops generation: `parallel_tool_calls`
changes nothing. The call is withheld, parsed by `HarmonyToolCallParser` and
validated like every forced call; the only text the router lets through first is
the analysis message (`HarmonyForcedCallText`), which the Harmony reasoning
parser turns into reasoning. `DARKBLOOM_GPTOSS_FORCED_TOOLS=off` (or `false`,
`0`, `none`, `no`, `disabled`, in any case; read at launch, passed to the
launchd daemon) restores 0.10.12:
the model is not listed and forced choice is refused. The coordinator also
routes these requests only to providers at or above its GPT-OSS floor
(darkbloom-platform `modelarch.ForcedToolsMinimumProviderVersion`, 0.10.13), and
never to a cluster pair, whose engine runs no constrained decoding.

In forced mode `NativeToolStreamRouter` drops framing whitespace (ASCII space,
tab, CR and LF; `ToolChoiceEnforcementPolicy.isFramingWhitespace`) around and
between call frames on every path, including legacy Qwen text without native
channels. Whitespace alone is still a missing call
(`ToolConstraintValidation.validate`), and any other visible text, including
other Unicode whitespace, is a `tool_choice` violation (422).

### Streamed auto tool calls

Chat streams (`MLXOpenAIService.streamChatCompletionFrames`, which serves the
coordinator path and local `stream: true` requests) set `streamToolCallDeltas`.
For `tool_choice` `auto` on the `.gemma`, `.qwen35`, `.harmony` and `.json`
formats, `ToolStreamPreparation.makeHandler` then gives `ToolCallProcessor`
streaming options, except on Gemma 4 while `DARKBLOOM_GEMMA_AUTO_CALL_CHECK`
is on (the default): its `auto` calls are checked like `strict` ones until
the response starts (`GemmaAutoCallCheck`, as `InklingAutoCallCheck` does for
Inkling 2), so they leave whole when generation ends, and one whose arguments
the declared schema refuses is refused (422 `tool_noncompliance`) while
nothing has left, for the coordinator to retry on another Mac. Gemma 4's
thought reaches the engine's stream as answer text (the SDK's `gemma4`
reasoning parser splits it downstream), so on its own it would start the
response. With `DARKBLOOM_GEMMA_TOOL_REASONING_HOLD` on (the default; `0`
turns it off), on the coordinator path it is held until the first byte past it
(`InklingToolReasoningHold`, `Mode.gemmaThoughtText`), so a call after the
thought is still checked, and a refused one served once more on the same Mac
(`GemmaAutoCallRetry`). The hold ends 4 s before the first-content deadline or
5 s after the stream starts, whichever is sooner (`gemmaFallbackHold`; Inkling
2's held thought waits up to 8 s), so the hold, a refusal and the retry still
send a first byte within OpenRouter's no-byte cut (≈10 s).

Qwen4-35B-A3B follows Gemma 4's trio. Its `auto` calls are checked like
`strict` ones until the response starts (`Qwen4AutoCallCheck`, on by default,
`DARKBLOOM_QWEN4_AUTO_CALL_CHECK`); a call refused before anything left is
served once more on the same Mac as a `required` call framed by Qwen4's
forced-call constraint (`Qwen4AutoCallRetry`, on by default,
`DARKBLOOM_QWEN4_AUTO_CALL_RETRY`); and the visible thought can be held so
that thinking requests are covered too (`InklingToolReasoningHold.appliesToQwen4`,
`DARKBLOOM_TOOL_REASONING_HOLD_QWEN4=1`, off by default). Qwen4's calls
already leave whole when generation ends, so the check moves no call byte.
The check and retry decisions are made in one place,
`MultiModelBatchSchedulerEngine+AutoCallSeam.swift`; the hold is decided
where the stream is built.

A forced
(`required` or named) call gets streaming options too when the
client itself streams (`Prepared.clientStreams`: the request's `stream`, on
the coordinator path the body's own), on three families:

- Gemma 4 (`.gemmaGrammar`): the sampler's grammar holds the call to a
  declared function and its schema.
- Qwen 3.5–3.8 (`.structuredPostValidation` on the `qwen3_5` and
  `qwen3_5_moe` types, `.qwen35` format): prompt-forced, with no sampler
  grammar, so the name, schema and cardinality are checked when each frame
  closes. Thinking, when on, still streams first, classified before tool
  parsing.
- GPT-OSS (`.harmonyFraming`): after its analysis message the sampler admits
  only a declared function's Harmony header, then one JSON object of its
  schema. The analysis messages before the call are shown as reasoning, as on
  the complete-call path (`HarmonyForcedCallText`); any other message is
  refused.

The call's name and fragments then leave as they are generated instead of
with the engine terminal. Before, a long forced answer had no first content
until generation ended (GPT-OSS's analysis aside) and missed the
coordinator's first-content deadline (9 s + 1 ms per prompt token). The forced
rules still hold while it streams: text outside the call is refused and
framing whitespace dropped, each call is checked in full when its frame closes
(name, schema, cardinality; never returned as generated), a call that fails
after it started is refused with its check, a response without a call or with
a call to another function is refused, `parallel_tool_calls: false` keeps the
first call, and a cut at the token limit ends `length` with the call left
open. A refusal after the first fragment is in-band, as for `auto` calls; on
the complete-call path it came before any content. Streamed, a forced call is
held to its generated text: a repeated parameter with another value, or, after
a whole call, text still held or a frame left open at the end of generation, is
refused, where the complete-call path kept the parse's value or dropped the
text. A client that does not
stream keeps the complete-call output. Each takes an off word (`0`, `off`,
`false`, `no`): `DARKBLOOM_TTFT_STREAM_FORCED_QWEN_TOOL_CALLS` and
`DARKBLOOM_TTFT_STREAM_FORCED_GPTOSS_TOOL_CALLS` withhold one family's forced
calls again, `DARKBLOOM_TTFT_STREAM_FORCED_TOOL_CALLS` every family's,
GLM-5.3-Flash's and the native families' below included. GLM-5.3-Flash's
forced calls stream too (below).

MiMo V2.6 (`.mimoV2`), Nemotron 3.5 (`.nemotron`: Lightning on this path,
Super through its own owner, `NemotronSuperLocalOutput`) and the admitted
Bonsai 2 builds (`.qwen35`) are native-channel families: their reasoning is split off before tool parsing
(`NativeChannelSplitter`, `NemotronSuperReasoningChannel`), and a call their
reasoning mentions stays reasoning. Their `auto` and forced calls stream too
when the client itself streams (`ToolStreamPreparation.streamsNativeFamilyCalls`):
the content after the thought passes the same streaming processor and
`NativeToolStreamRouter` rules as above, forced ones included (they are
prompt-forced, not grammar-constrained, so a forced call the model breaks
fails in-band after it started instead of before any output, refused with its
check). A MiMo value the parser keeps as raw text (a `string` parameter, an
untyped or undeclared one) streams byte for byte up to the first
`</parameter>`; any other value leaves converted when it closes
(`MiMoV2ArgumentStreamer`). Nemotron frames, wrapped or bare `<function=`,
stream as Qwen XML parameters without the JSON dialect its parser does not
read; Bonsai frames stream as Qwen 3.5 frames do. Qwen 4 and diffusion Gemma,
not served, keep their withheld framing. A frame that fails before any of it
left (it never named a declared function, or did not parse) ends as it does on
the complete-call path: MiMo's and Super's are refused before their text can
leave, and dropped when a cut left them open; Lightning's and Bonsai's stay
text. A Nemotron frame ends at its first textual end tag (`</tool_call>` for
a wrapped frame, `</function>` for a bare one), so a value that contains one
fails after exposure and is refused, where the complete-call path returned the
frame as text. Super's owner never returns a `strict` call as generated
(`StrictToolCallPolicy` is the scheduler's): it is held to its schema, streamed
or not. A client that does not
stream keeps the complete-call output in every mode, and so does every other
build whose parser now streams. `DARKBLOOM_TTFT_STREAM_NATIVE_TOOL_CALLS` (an
off word) withholds these families' calls again, `auto` and forced; it lies
outside the SSD checkpoint-identity fold. `DARKBLOOM_TTFT_STREAM_FORCED_TOOL_CALLS`
off withholds their forced calls too. Before, a long tool answer from these families had
no first content until generation ended.

Other families' forced calls keep validate-then-expose: other Nemotron builds,
Flint, Qwen 4, Qwen3-VL and Diffusion Gemma are prompt-forced or natively
framed and post-validated. Once a frame's function name resolves
to a declared tool, the processor emits the name, then argument JSON fragments as they become
certain: Gemma marker-quoted strings and Qwen XML parameters whose text the
complete parse keeps stream as generated, other Qwen XML parameters once they
close, and framed-JSON and Harmony arguments verbatim. A Qwen XML parameter
streams as text only when the complete parse would keep every text of it as
written (`ToolArgumentNormalization.keepsText`): a parameter typed through a
union, a type list, `nullable` or a `$ref` the parse reads as a number,
Boolean, array or object waits for its closing tag, so the two never disagree.
Qwen XML values read a local `$ref` as the schema it names in the tool's
`parameters`, or by the `type` beside a reference that names nothing, so a
parameter declared by reference is not returned as a string. Other Gemma values arrive with the closing frame,
because one later value outside the strict grammar makes the complete parse
read bare scalars and composites as raw strings. When the frame closes, the
complete parse must agree with everything already exposed
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/Tool/ToolCallStreaming.swift`).
`NativeToolStreamRouter` admits `parallel_tool_calls` cardinality at the first
fragment: with `parallel_tool_calls: false` it exposes the first call only and
drops every later call frame, unexposed and unvalidated, as OpenAI returns one
call and vLLM keeps the first; the complete-call paths, Nemotron Super's
included, keep the first the same way (`ParallelToolCallPolicy`). A later
frame keeps its family's malformed-output rule: one the parser returns as
text (an undeclared name it cannot read) stays visible text, and one that does
not parse still fails a GLM, MiMo, Flint or Nemotron Super response. When
the request is `strict` (below), it validates name and schema at frame close;
the service renders OpenAI fragments (`index`, `id`, `type`
and `function.name` first, then `function.arguments` pieces). A response that
begins with a call therefore reaches its first content frame at the function
name instead of the engine terminal, which also ends the frame loop's
pre-content deadline check.

GLM-5.3-Flash calls, `auto` and forced, stream to a client that itself
streams (`ToolStreamPreparation.streamsGLMCalls`): the SDK's `.glm5` format
keeps its whole tool suffix to EOS (`GLM5ToolStream`), because a JSON argument
may quote GLM's own tags, so these frames are read by the provider's
`GLM5ToolCallStream` instead, with the SDK parser's grammar. Its reasoning is
then split before tool parsing on the native channel, so a frame drafted in a
thought stays reasoning; an `auto` call from a thought that never closed is
still a call, promoted at the end (`GLM5ToolSuffix.trailingCalls`). A frame is
exposed only once it is unambiguous: `<tool_call>`, a valid name declared once
and allowed by the request, then the frame's own `<arg_key>`; a `<tool_call>`
followed by anything else is a mention and stays text. A value whose only
declared type is `string` is raw text up to its `</arg_value>` and streams as
generated; any other value ends incremental exposure for the rest of its frame.
The frame closes at the first `</tool_call>` where the parser reads it as one
call and every typed value in it has already ended as JSON (or broken it), so a
quoted `</tool_call>` never closes it early; the call must agree with what was
exposed. A key quoted inside a typed value is data: at the end of output a
typed value that never ends as JSON takes the raw reading, as the parser does.
The `auto` text rule of the complete-call path ("a suffix that does
not parse at EOS is text", `GLM5ToolSuffix`) cannot apply to fragments that
already left, so on this path an exposed frame that later breaks the grammar,
or is still open when generation stops, is refused with its check, as any
streamed call is. A frame never exposed that does not parse (or a mentioned
`<tool_call>`) is the complete-call path's parse failure: for `auto` it is
text and counts as `tool_constraint_fallback`, unless
`DARKBLOOM_GLM_TOOL_TEXT_FALLBACK=0`, which fails it as there; for a forced
request it is refused as `native_output` before its text is routed. The
parser's 1 MiB bound applies per frame here, and to the whole tool suffix on
the complete-call path.
Text before a call, and text after one, is content as it is generated (the
complete-call path made a call followed by text all text); whitespace between
and after calls is framing and dropped. Forced answers stay calls-only, a cut
at the token limit ends `length` (a frame never exposed that the cut left open
is dropped, as the complete-call path drops it), and `parallel_tool_calls:
false` keeps the first call. A client that does not stream, a JSON `response_format` (withheld
until it validates) and media keep the complete-call path, byte for byte.
`DARKBLOOM_TTFT_STREAM_GLM_TOOL_CALLS` (an off word) withholds GLM calls again;
`DARKBLOOM_TTFT_STREAM_FORCED_TOOL_CALLS` also withholds forced GLM calls
(`ForcedCalls.glm`).

`auto` without `strict` returns the model's calls as generated, as OpenAI and
vLLM do (`ToolChoicePromptPolicy.Prepared.returnsAutoCallsAsGenerated`): on
every path and family (`ToolConstraintValidation.validate`), an undeclared
function and arguments off the declared schema are returned instead of
failing a response whose reasoning has already streamed. A call whose
arguments do not parse is not one of them: a streamed call that fails after it
started is refused (table below). OpenRouter validates every returned call
against the caller's schema (`@cfworker/json-schema`, Draft 7) and counts a
`tool_calls` finish with arguments that do not parse (InvalidJson) against the
endpoint's tool-call success, which flags an endpoint well short of its peers'
error rate; a response that fails partway is a failed response the client can
retry, and the coordinator refuses a later turn whose history carries
arguments that do not parse (`tool_arguments_not_object`). Each returned call
is counted in the terminal profile, with those that break the declaration
(`tool_calls`, `tool_calls_breaking_declaration`: the provider's validator over
the declared schema with local `$ref`s inlined, an approximation of
OpenRouter's check; [profile counts](../reference/protocol-messages.md)). The request stays
validated when any declared function sets `strict: true`, when it declares no
tools (a call is then never returned), and for `required`, named and `none`
choices; `parallel_tool_calls: false` holds either way, and a call that
`max_tokens` cut off is never completed by the end-of-generation parse
([cut answers](#answers-cut-at-the-token-limit)). A `strict` call that fails
its check once an event of a streaming client's response has left returns as
generated too ([strict calls after the start](#strict-calls-after-the-response-started)).
Strict `auto` checks
each call against the caller's schema as sent
(`Prepared.declaredTools`, from the body before ingress normalization
(`ToolSchemaNormalization`) filled `type: "string"` into typeless properties
for the templates), so a typeless property accepts any value. That holds for
requests to the Mac's own API and for GLM-5.3-Flash: for every other model the
coordinator writes `type: "string"` into typeless properties before
forwarding, so through it a strict request still refuses a non-string value
there. Every refusal that remains names its check on the error frame
([`tool_check`](../reference/protocol-messages.md#inference_error)).

This schema check (`ToolConstraintValidation.validateJSONSchema`; also forced
calls served widened or uncompiled, GLM-5.3-Flash answers and `json_schema`
answers outside the compiled subset) first inlines the schema's local `$ref`s
(`QwenStrictToolSchema.inlineReferences`). A schema the inliner refuses (a
cycle, a non-local pointer, a constrained reference) is checked as written.
Each assertion is then pass, fail or undecided, and only a decisive fail
refuses. A literal `pattern` is compared directly. With
`DARKBLOOM_TOOL_PATTERN_REGEX` on (opt-in, as formats are: deciding a pattern
turns a call that misses it from served into refused, so it stays off until
QUAL measures it), any other `pattern` (and a `patternProperties` or
`propertyNames` pattern) is decided as OpenRouter's validator decides it, `new
RegExp(pattern, "u").test(value)` (`JSPatternRegex`, TESTAUDIT D7-L1): a
backtracking-free subset of JavaScript's `u` mode, compiled to a
Thompson NFA and run over code points: escapes, `.`, classes, `\d \w \s` and
their negations (ASCII digits and word characters, JavaScript's white space),
`\b \B`, `^ $`, alternation, groups and counted repeats. Lookaround,
backreferences, named groups, `\p{...}`, every pattern `u` mode refuses as a
syntax error, and a pattern or check past its bounds (1,024 code points, 2,048
instructions, 4 million steps) stay undecided. Like V8 and JavaScriptCore, it
also tries a start between the two halves of an astral code point, where only
zero-width steps can match. It agreed with JavaScriptCore on every one of 2.7
million generated pattern and value pairs, and with V8 (node 24, cfworker's
engine) on the 1.5 million of them checked there. Unset (the default), only
literal patterns are decided, as before; the LaunchAgent forwards the switch.
Qwen4-35B-A3B tool calls are checked as OpenRouter's validator checks them: a
string's `format` and a non-literal `pattern` are asserted
(`Qwen4ToolArgumentChecks`, `DARKBLOOM_QWEN4_TOOL_ARGUMENT_CHECKS`, on by
default; `0` keeps the two switches above), wherever a call is checked
(`strict`, forced outside the compiled subset, or cut at the limit). Gemma 4
tool calls are checked the same way (`GemmaToolArgumentChecks`,
`DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS`, on by default; `0` keeps the two
switches above), including an `auto` call checked before the response starts
(`GemmaAutoCallCheck`). Gemma's tool grammar holds neither assertion, so such a
refusal has no same-Mac retry (`GemmaAutoCallRetry`) and the coordinator tries
another Mac. Other models keep `DARKBLOOM_TOOL_ARGUMENT_FORMATS` and
`DARKBLOOM_TOOL_PATTERN_REGEX`.
Undecided covers:
- a non-literal `pattern` (with the switch on, only one outside that subset);
- a `format` it does not assert (`DARKBLOOM_TOOL_ARGUMENT_FORMATS` off, the
  default; on, every format of OpenRouter's validator except `regex` is checked
  exactly as its `format.ts`, in `CfworkerFormat`);
- a `$ref` left uninlined;
- `dependencies`, `unevaluatedItems` and `unevaluatedProperties`;
- a schema past the depth bound.

Undecided propagates soundly:
- `not` of it is undecided;
- `oneOf` counts only decisive passes, and stays undecided while an undecided
  branch could change the count;
- an undecided `if` passes when `then` and `else` both pass and fails when
  both fail;
- `anyOf`, `contains` and `patternProperties`/`additionalProperties` likewise.

Before, an undecided assertion read as satisfied, so `not`, `oneOf` and `if`
refused values OpenRouter's validator accepts. A Pydantic `oneOf` of `$ref`s
refused every value. Without references, the check never refuses more than
before: a 20,000-case differential found none, and with the switch off it
matched the earlier check on every case. `DARKBLOOM_TOOL_SCHEMA_TRISTATE=0`
(forwarded by the LaunchAgent) restores the earlier verdicts, with no
inlining.

| Case | Behavior |
|---|---|
| Undeclared or unresolvable name | Never exposed early: completes in one piece, returned as generated (refused under `strict`), or the existing text fallback when it does not parse, subject to the [strict Qwen 3.6 exception](#strict-calls-after-the-response-started) |
| Parse failure, divergence or a frame still open when generation stops (not at the token limit), after exposure | Refused with its check (`tool_check` `malformed`, `diverged` or `unterminated`), `strict` or not: what already left is only part of the arguments, and closing it as it stands could hand the client a call the model did not make, so it is refused rather than finished (`FailedStreamedCallPolicy`; `DARKBLOOM_REFUSE_FAILED_STREAMED_CALLS=0` restores closing it with the arguments it sent, `finish_reason` `tool_calls`, for `auto` without `strict` and `strict` once the response started) |
| Schema violation after exposure | Returned as generated; under `strict`, the same once the response started; before it, a typed `tool_choice` violation |
| Call cut off by `max_tokens`, whether the end-of-generation parse of its partial frame fails, diverges or completes it | Previously exposed fragments stop, unclosed, and the call stays open; `finish_reason` is `length` |
| Required or named `tool_choice` (except Gemma 4, Qwen 3.5–3.8, GPT-OSS, GLM-5.3-Flash, MiMo V2.6, Nemotron 3.5 and Bonsai 2 to a client that streams), MiMo V2.6, Nemotron 3.5 and Bonsai 2 to a client that does not stream, other native-channel families, other formats, GLM-5.3-Flash to a client that does not stream or with a JSON `response_format` or media, non-chat surfaces, `DARKBLOOM_TTFT_STREAM_TOOL_CALLS=0`, and for forced calls `DARKBLOOM_TTFT_STREAM_FORCED_TOOL_CALLS=0` or the family's own switch, `DARKBLOOM_TTFT_STREAM_GLM_TOOL_CALLS=0` for GLM calls, `DARKBLOOM_TTFT_STREAM_NATIVE_TOOL_CALLS=0` for MiMo, Nemotron 3.5 and Bonsai 2 | Complete calls released at the engine terminal after validation (for `auto`, as above) |

The response hash adds one `tool_call` marker per fragment in wire order; a
complete call encodes exactly as before
(`provider-swift/Sources/ProviderCore/ProviderLoop+SSEParser.swift`,
`encodeToolCallsForHash`).

Inkling 2 (`inkling2_loop`) reads a call from its own `invoke_tool_json` frame
(`Inkling2OutputChannels.parseCall`): `{"name", "args"}`, or
`{"name", "arguments"}` (the OpenAI shape), and nothing else (both keys,
neither, another key, or arguments that are not an object are refused). A
frame that does not parse is refused as the model's native noncompliance
with any tool choice: 422 `tool_noncompliance`,
`tool_check` `native_output` (`NativeToolStreamRouter.checkNativeToolFailure`).
After reasoning has streamed it is an in-band error, never a 500 counted against
the serving Mac. A public log line names the failed frame check
(`Inference failure: Inkling tool frame (…)`). Answer text shaped like a call
stays text.

### Tool-call argument order

A call in the Qwen XML dialect (`<function=…><parameter=…>`: Qwen 3.5–3.8,
Qwen4, Nemotron and the SDK's cross-dialect recovery) returns its top-level
arguments in the order the model wrote the parameters, not sorted by key. The
SDK parser builds `ToolCall.Function(name:argumentPairs:)`, and every surface
writes that call's own JSON (`encodedArguments(using: .openAIServer)`): the
non-stream Chat and Responses bodies, a call `NativeToolStreamRouter` publishes
whole (a buffered `strict` Qwen 3.6 call, a forced call, a call that was never
exposed), and the fragments of a streamed call, whose members never exposed
follow in the parsed order. The fragments add up to the non-stream string byte
for byte, so a client that replays a call in history replays what the model
wrote. Nested objects stay key-sorted. A payload that repeats a parameter name
keeps its first value and the repeat is dropped (below). Validation reads the dictionary view, and
history keeps the request's own JSON order (`TemplateJSONOrder`), so neither
changes. `DARKBLOOM_TOOL_ARGUMENT_ORDER=0` (read once per process by the SDK,
`ToolArgumentOrder`) returns the arguments key-sorted, as before; the
LaunchAgent forwards it. Tokens, MTP and the prefix cache are unaffected.

A parameter repeated within one Qwen XML call keeps its first value; the
repeat is dropped from the streamed fragments and the complete call alike
(logged at debug level), so the arguments never hold a duplicate key and the
fragments still add up to the non-stream string byte for byte. Readers
disagree on duplicate names (Foundation's `JSONDecoder` and
`JSONSerialization` keep the first, `JSON.parse` and Python's `json` the
last), so this deviates on purpose from vLLM's `qwen3_coder` parser, which
keeps the last. Before, `.qwen35` kept the last value and failed the streamed
call (`diverged`), `.xmlFunction` kept the last and `.nemotron` refused the
call. The same switch, `DARKBLOOM_TOOL_PARSER_FIXES=0` (read once per process
by the SDK, `ToolParserFixes`; forwarded by the LaunchAgent), restores the
earlier behaviour of this rule and of the SDK's other parser fixes: a frame
after a held start-tag prefix that turns out to be text is found, `.nemotron`
and `.xmlFunction` keep the text before a frame that stays open past its
chunk, one framing line feed is trimmed by Unicode scalar (a value ending in a
carriage return keeps it), and JSON values keep a leading U+FEFF. A Nemotron
or `.xmlFunction` frame still ends at its first textual end tag, as vLLM's
`qwen3_coder` parser's non-greedy patterns end it, so a value that holds
`</tool_call>` (a bare frame's `</function>`) breaks the call there.

### GPT-OSS auto tool-call grammar

GPT-OSS (`gpt_oss`) `auto` requests that declare tools are sampled under
`GPTOSSAutoToolConstraint`
(`provider-swift/Sources/ProviderCore/Inference/Tools/GPTOSSAutoToolConstraint.swift`)
on one Mac. The model still decides whether to call. Reasoning (`analysis`),
commentary preambles, `final` answers and every message header without a
function recipient are free spans: their mask admits every id of the model's
vocabulary, so those tokens are sampled exactly as without the grammar. Only
the header bytes are watched. Once a header reaches ` to=functions.` (either
Harmony shape: `<|start|>assistant to=functions.NAME<|channel|>commentary json<|message|>`
or `<|start|>assistant<|channel|>commentary to=functions.NAME <|constrain|>json<|message|>`),
the call is constrained:

- NAME follows a byte trie over the declared names and ends where
  `HarmonyToolCallParser` ends it: a space, `<|constrain|>`, `<|message|>`, or
  `<|channel|>` followed by `commentary`. The trie never steers a name: at the
  first byte no declared name continues (a byte off every name; a space, a
  header control or a stop before a name is complete, the empty name
  included; a byte after a complete name that is neither a space nor a longer
  declared name's next byte), the rest of the answer is released to free
  sampling, and the call reaches the parser under the name the model wrote,
  where it is refused (below). A complete declared name keeps the rules that
  follow. Until 0.10.23 an undeclared name could not be sampled: the mask
  admitted only declared names' bytes, so a model reaching for another
  function (GPT-OSS's built-in `browser` or `python`, say) was silently
  turned into a call to a declared one.
- The rest of the header spells no Harmony marker and cannot stop the answer.
- After `<|message|>` the arguments are one JSON object of that function's
  compiled schema (`JSONAnswerConstraint` on the `JSONAnswerProfile.gptOSS`
  byte vocabulary), and `<|call|>` is admitted only once the object is
  complete. The schema is compiled from the caller's declaration with local
  `$ref`s inlined (`ToolSchemaRefResolution`, same bounds).
- Before compiling, a `type` that is only a render hint is dropped
  (`GPTOSSAutoToolGrammar.withoutRenderHintTypes`, the rule
  `QwenParserLiteralReading.rendersSiblingType` the call parser and the strict
  check read): the type beside an `anyOf` / `oneOf` naming one of their
  branches, a mixed `enum`, a `not` of that type or an `if`/`then`/`else` typed
  otherwise; a node marked `nullable` then carries `null` in its union or
  `enum`. A `not` of the render type was held to that type before; unions and
  mixed enums beside it already compiled to free arguments. A declaration
  without such a type is unchanged; forced choices compile the request's tools
  as before.
- A schema outside the compiled subset as written is widened
  (`GPTOSSAutoToolGrammar.widenedArguments`): the render type that ingress
  normalization writes beside a nullable `anyOf` (`type`, `nullable`, and an
  empty `properties` for an object) is dropped where the other branch states
  its own `type`, `enum` or `const`, then `ResponseSchemaRewrite` rewrites the
  declaration exactly (`$defs`, a nullable `anyOf`, a one-branch `allOf`, a
  root `$schema`), else without its value assertions (`minimum`, `maxLength`,
  `pattern`, `format`, …). Every node of the result must state what it
  accepts (`requireExplicitResponseTypes`, as for a `json_schema` answer): the
  compiler reads an untyped node as a string, which would refuse values the
  declaration accepts. The grammar then holds the structure, types, enums and
  required keys; a value limit it cannot spell is left to the model, whose
  arguments were as generated before. This also applies to `strict` tools;
  their arguments are still checked against the declaration after
  generation. `DARKBLOOM_HARMONY_AUTO_TOOL_WIDEN` (an off word, as below)
  keeps such functions' arguments as generated.
- A function keeps free arguments, while its name is still followed, when
  its schema falls outside the compiled subset even once widened (a wider
  `anyOf`, a nullable `oneOf`, an allow-all `{}` such as `Optional[Any]`, an
  untyped node, cyclic `$ref`, …) or when its rendered schema
  (what the prompt shows, after ingress normalization) still holds a `$ref`.
  The legacy repair types such a reference as a string, which GPT-OSS renders
  `string[]`; holding the arguments to the referenced object would contradict
  the prompt.
- A ` to=functions.` that follows another channel in a header
  (`<|channel|>analysis` or `final`) is constrained the same way, but
  `HarmonyToolCallParser` never parses such a call; as without the grammar,
  `<|call|>` ends the response with no call.

Nothing is reserved or forced near the budget: a call that `max_tokens` cuts
ends `length`, unfinished, as before. Streaming is unchanged (name first, then
argument fragments), and Harmony's `<|call|>` still ends the response after one
call. The loop guard stays on for the free spans, and its exit from a looping
analysis (`<|end|><|start|>assistant`, `harmonyAnalysis`) submits the
continuation under the same grammar with the continuation's budget
(`GPTOSSAutoToolConstraint.withMaxTokens`): its prompt ends at a new assistant
header, where the grammar starts. Should the header, name and call-header
states run out, the rest of the answer is released to free sampling; should a
call's argument grammar run out of states (`JSONAnswerConstraint`'s own bound),
the request fails as an impossible state, as a forced call's does. A release,
for an undeclared name or for states that ran out, frees the whole rest of
the answer: a declared call after it has no argument grammar. A continuation
the loop guard submits starts the grammar afresh at its new header. A request
writes one public fixed notice line (kept on disk, so it can be counted later),
once per REQUEST, at its first release for
an undeclared name (`ProviderOperationalMessage.gptOSSAutoToolUndeclaredName`:
"GPT-OSS auto tool call named an undeclared function (grammar released)";
never the name, the arguments or the prompt). The line is shared with the
request's loop-guard continuations and is not repeated when the sampler
replays the request's committed tokens. Forced choice keeps
`GPTOSSForcedToolConstraint`, unchanged.

The grammar is not built, and the request is served as before, for a cluster
pair or a native-tracked engine (no constrained decoding), a prompt that does
not end at `<|start|>assistant`, a tokenizer that fails the Harmony
control-token checks (`GPTOSSHarmonyFraming`), or a model whose logits width
(the checkpoint's `vocab_size`, `EngineV2Bridge.logitsWidth`) is not the
vocabulary's 201,088 ids, or unknown: a free mask admits every id, and a
narrower logits row would refuse it. Each is logged with a fixed reason. The
vocabulary-only masks (every id, the pieces holding `.`) are built once per
vocabulary.

A GPT-OSS `auto` call to an undeclared function, whether the grammar released
it (above) or did not run (a cluster pair, a native-tracked engine, a declined
request), is refused, with or without `strict` and before or after the
response started:
`NativeToolStreamRouter` throws the typed `undeclared_name` violation that a
`strict` request gets, on the streamed and the complete-call path: before the
response started a 422 model noncompliance with bounded failover; after it
(a streaming client that already received reasoning, which GPT-OSS streams
first) an in-band error that ends the stream, which `StrictToolCallPolicy`
does not turn into a call returned as generated. No declared function can stand in for it,
and its Harmony frame is not an answer: as text it would reach the client as an
empty `stop`, because the Harmony reasoning parser shows only `analysis` and
`final` messages. The refusal's `tool_check` is recorded per model in the
coordinator's request outcomes.

`DARKBLOOM_HARMONY_AUTO_TOOL_GRAMMAR` (an off word: `off`, `false`, `0`, `none`,
`no`, `disabled`, any case; read at launch, passed to the launchd daemon)
restores the previous behavior exactly: no grammar, the local API's previous
`$ref` list, and every `auto` call, an undeclared one included, returned as
generated (a `strict` request still refuses one before its response starts).
Its name avoids the `DARKBLOOM_GPTOSS_` prefix, which is part of the SSD prefix
cache's checkpoint identity. Like every non-operational `DARKBLOOM_*` key,
setting it disqualifies deadline qualification (`DeadlineRuntimeEnvironment`).

While the grammar is on, the local API also inlines every GPT-OSS build's
`$ref`s (`ToolSchemaRefPolicy.defaultRules`, pattern `gpt-oss`), for every
tool choice and for requests the grammar declines, so the prompt shows the
objects the grammar holds the arguments to. Routed requests keep the
coordinator's rendering, which types a `$ref` as a string for GPT-OSS, so their
`$ref` tools keep free arguments until the coordinator inlines for GPT-OSS
(`EIGENINFERENCE_TOOLSCHEMA_REF_RESOLVE_MODELS` with `gpt-oss=inline`, the
local default's pattern).

### GPT-OSS JSON answers

A GPT-OSS (`gpt_oss`) text request with a JSON `response_format`, no `tools`,
no `tool_choice` and no media, split by the Harmony reasoning parser (the
provider's default for GPT-OSS), is sampled under `GPTOSSJSONAnswerConstraint`
(`provider-swift/Sources/ProviderCore/Inference/Tools/GPTOSSJSONAnswerConstraint.swift`)
on one Mac, the Harmony counterpart of a
[constrained Qwen JSON answer](#constrained-qwen-json-answers):

- The response opens with `<|channel|>analysis<|message|>`, and the reasoning
  is free text that never spells a Harmony control token, as a forced call's
  is (`GPTOSSForcedToolConstraint`). It ends with `<|end|>`, and must end
  within the output kept back for the answer (`analysisReserve`: `<|end|>`, the
  longer final header, the answer allowance and `<|return|>`; the allowance is
  half the budget, between 64 and 256 tokens, so a small `max_tokens` still
  leaves room for both the reasoning and a typical answer) and once
  `analysisCap` tokens are out.
- Then only a final header, `<|start|>assistant<|channel|>final<|message|>`
  or the `final <|constrain|>json<|message|>` GPT-OSS writes for JSON answers
  (which `HarmonyFinalHeaderFilter` rewrites to `final` for the stream's
  parser), then one JSON value of the request's format
  (`JSONAnswerConstraint` on the `JSONAnswerProfile.gptOSSFinal` contract: the
  GPT-OSS byte vocabulary, no answer may spell a Harmony marker, `<|return|>`
  admitted only once the value is complete).
- The format is compiled as a Qwen answer's is (`QwenJSONSchemaRewrite`): as
  written, else rewritten exactly (Pydantic, OpenAI strict, zod), else
  without its value assertions, else, for an object root, as a JSON object.
  `DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE` does not apply here; this feature's own
  switch is the only one.
- A client `stop` string still applies to the final message, as before, and
  can end the answer before the value is complete.
- Nothing is checked after generation: the stream's Harmony parser separates
  the answer from the reasoning downstream, and the grammar already holds the
  answer. An answer that `max_tokens` cuts ends `length`, unfinished, as
  before, and the loop guard stays off for JSON answers.

A request is served prompt-only, as before, when it is declined: a cluster pair
or a native-tracked engine (no constrained decoding), a prompt that does not
end at `<|start|>assistant`, a format outside the subset even once widened, or
a tokenizer that fails the Harmony contract or does not encode the final headers
exactly. Each is logged with a fixed reason. `DARKBLOOM_HARMONY_JSON_ANSWERS`
(an off word: `off`, `false`, `0`, `none`, `no`, `disabled`, any case; read at
launch, forwarded to the launchd daemon) restores prompt-only answers. Its name
avoids the `DARKBLOOM_GPTOSS_` prefix, which is part of the SSD prefix cache's
checkpoint identity. Like every non-operational `DARKBLOOM_*` key, setting it
disqualifies deadline qualification (`DeadlineRuntimeEnvironment`).

### Answers cut at the token limit

When the engine finishes `length`, the answer ends as a normal completion with
`finish_reason: "length"` and its usage, never as a `tool_noncompliance` refusal
or a native frame failure (`TokenLimitCutPolicy`,
`provider-swift/Sources/ProviderCore/Inference/Tools/ToolOutputLeniency.swift`);
a GLM suffix the SDK refuses as oversized while it streams still fails before
the end ([GLM5Next boundary](#glm5next-implementation-boundary)).
The limit is the request's `max_tokens` or this Mac's clamp of it, not the model
breaking a contract, and OpenRouter does not count a call cut by the caller's
`max_tokens` against the provider. In the forwarder
(`MultiModelBatchSchedulerEngine.makeEventStream`, `Prepared.cutAtLimit`):

- What already left stays as generated, including reasoning that spent the
  whole budget.
- A streamed `auto` call stays open with the fragments it sent, and the
  end-of-generation parse completes no call
  (`NativeToolStreamRouter.finishToolCalls`): the provider closes nothing (the
  parse's remainder is its own closure, not generated text), so the arguments
  end unparseable, as in an OpenAI stream the limit cut, and no client can run
  the call; the stream finishes `length`. A call not yet exposed is not
  exposed.
- A constrained JSON answer (exact Flint; Qwen, Bonsai 2 27B and Lightning
  under the JSON-answer grammar) skips its final check. GLM's withheld JSON
  answer leaves normalized when it already holds a whole valid value (the
  candidate extraction, as before), and otherwise as generated
  (`GLM5NextResponseFormatOutput.finalAnswer`).
- Withheld calls (forced choices, except Gemma 4's, Qwen 3.5–3.8's and
  GPT-OSS's to a client that streams, which stream as above; native families;
  `DARKBLOOM_TTFT_STREAM_TOOL_CALLS=0`)
  whose set fails its checks are checked one by one, and a call that fails is
  dropped instead of refused: forced choices hold every call to its schema, as
  always, and for `auto` only the last call, which the limit may have cut, is
  held to the declarations without `strict`. A forced choice left with no call
  ends `length` (`ToolConstraintValidation.validateWithheld`). A call under
  `tool_choice: none` is the model's and still refused;
  `parallel_tool_calls: false` keeps only the first call before any check
  (`ParallelToolCallPolicy`). A native Flint or MiMo frame, or a forced GLM
  frame, the limit left unparsed is dropped, never published as text. An
  `auto` GLM suffix that does not parse is not split into calls at a cut and
  stays text (`GLM5ToolSuffix`) without the frames that end the output: from a
  frame that owns the rest (open at the end, or broken, as the lexer reads it)
  or a header the limit cut (in its name or a tag, after the start of a
  declared name), or from the end, back over the closed frames separated from
  it only by whitespace; they are dropped, whether or not they parse
  (`GLM5ToolSuffix.textAtCut`). A `<tool_call>` the lexer reads as a mention,
  and frames followed by text, stay, unless a frame's tag later in top-level
  text makes the lexer own the rest from the first of them: everything from
  there is dropped. If the text kept would still hold a think marker from
  inside a frame, the whole suffix is dropped. A withheld `auto` frame of
  another family (Qwen without `stream`, or with
  `DARKBLOOM_TTFT_STREAM_TOOL_CALLS=0`) that the end-of-generation parse cannot
  read is dropped, not shown as text; the coordinator path streams such calls
  and leaves a cut one open. Calls that pass still leave.
- A cut inside a call frame that has not finished ends `length` even when
  whole calls left before it (`ServerGenerationInfo.truncatedToolCall`):
  whether the frame's fragments left (the call stays open with them) or not
  (a streamed frame whose name was not yet fixed, a withheld frame the
  end-of-generation check dropped or could not read, a native frame left
  unparsed, the frames that end a cut GLM suffix). Before, a frame dropped
  before any of it left finished the response `tool_calls`, so a client could
  not tell a call was lost. `parallel_tool_calls: false` still keeps only the
  first call, so a later frame it drops anyway is not the cut's and the
  response finishes `tool_calls`. `DARKBLOOM_LENGTH_FINISH_FOR_CUT_CALLS=0`
  (or `off`, `false`, `no`; read once per process, forwarded by the
  LaunchAgent) restores the `tool_calls` finish and the withheld frame's text
  (`TokenLimitCutPolicy.cutFramesEndAtLength`). Super's own output path keeps
  its rules below.
- The cut rule, as OpenRouter's Exacto reads a cut response
  (`TokenLimitCutPolicy`):
  - A cut that leaves a call whose arguments are incomplete (inside a parameter
    or value, or before `</function>`) finishes `length`.
  - A cut after a call's `</function>` but before `</tool_call>` leaves a
    complete, usable call: it is returned and the response finishes
    `tool_calls`.
  - A start tag the cut left partial (`<tool_`) after complete calls opens no
    call: the response finishes `tool_calls` with the complete calls, and the
    partial tag's text is dropped, never shown
    (`NativeToolStreamRouter.droppingPartialStartTag`; the text before it
    stays). The same switch restores that text.

  For the second case the end-of-generation flush is the signal. On the
  `qwen35`, `nemotron` and `json` formats it completes a call only when the
  payload closed (`</function>`, or the JSON call object). Every earlier cut
  gives `.callFailed(.unterminated)`, or the frame as text when the call was
  never exposed. So at a cut, the router routes a call the flush completed as at
  a normal close (`NativeToolStreamRouter.flushCompletesWholeCalls`), and the
  response finishes `tool_calls`, when the call passes the check a normal close
  applies (`passesAtClose`). One that fails it (a forced call missing a required
  argument) is still read as cut and ends `length`: at a cut nothing is refused. GLM, Gemma 4, Harmony and MiMo keep their own
  cut rules; MiMo never completes a call at the end of output, so its cut calls
  stay `length`. A cut inside the end tag itself (`</function>\n</tool_`) is
  still read as cut until the SDK drops a partial end tag at the end of output.
  `DARKBLOOM_LENGTH_FINISH_FOR_CUT_CALLS=0` restores reading a flush-completed
  call as cut.
- An Inkling 2 request with declared tools and `tool_choice` `auto` finishes
  `length` whenever the limit ended it, its whole calls included
  (`LengthFinishWithCallsPolicy.appliesByDefault`), whether or not the `auto`
  tool grammar (off by default) holds its calls: the cut rule's `tool_calls`
  cases above, calls that all closed at the limit, text after them, and a
  later frame `parallel_tool_calls: false` drops. A client told `tool_calls`
  would take a list the limit cut short for the model's whole turn. The calls leave and are checked as before; the
  forwarder marks the terminal info as cut
  (`ServerGenerationInfo.truncatedToolCall`), so Chat streams, collected Chat
  and Responses (`incomplete`, `max_output_tokens`) all keep `length`. Every
  other request keeps the cut rule. `DARKBLOOM_LENGTH_FINISH_WITH_CALLS=1` (or
  `on`, `true`, `yes`) applies it to every request and `0` (or `off`, `false`,
  `no`) to none; read once per process, forwarded by the LaunchAgent.
- The text the end of generation flushes leaves after the calls' checks, so a
  refusal with nothing else sent stays one the router can fail over on. This
  order does not depend on the switch: with it off, such a refusal also comes
  before that text instead of after it.
- Super's output (`NemotronSuperLocalOutput.finish(cutAtLimit:)`) does the same
  for its unterminated frame, its calls and its withheld JSON answer, and a
  thought the limit cut is not promoted to the answer by
  `force_nonempty_content`. Its internal qualification route stays strict.
- A loop the loop guard stops, and an exit-thinking continuation that ends as
  `length`, end `length` too and count as cuts.

The coordinator relays such a response as any `length` finish: it settles and
bills its usage. Its own length finish for a refusal after commit (platform
#897, `EIGENINFERENCE_LENGTH_FINISH_AFTER_TOOL_CHECK`) then only covers older
providers. A local request without `stream` still gets the service's 422
`responseFormatCutOffByMaxTokens` when its cut content is not one JSON value:
the service checks complete responses itself. Telemetry
`tool_constraint_cut` records each outcome by reason: `open_call` (a streamed
call left open), `dropped_calls` (calls dropped, withheld or never exposed),
`dropped_frame` (a native frame the cut left unparsed, or the frames that end
a cut `auto` GLM suffix, closed or not), `forced_no_call` (a
forced choice that ends with no call) and `unchecked_answer` (a structured
answer whose skipped check would have refused it). Super's output records none.
`DARKBLOOM_LENGTH_FINISH_AT_LIMIT=0` (or `off`, `false`, `no`) restores the
refusal; it is read once per process and reaches the launchd job.

### Strict calls after the response started

A call to a `strict` function of an `auto` request that fails this provider's
check (schema, declared name, arguments that parse) returns as generated, as a
non-strict call does, once an event of the response has left and the client
streams (`StrictToolCallPolicy`, `Prepared.strictCallsAsGenerated`,
`returnsAutoCallsAsGenerated(afterResponseStarted:)`). By then the client
holds part of the answer, so a refusal could only break the stream partway,
which OpenRouter counts as a failed response; a returned call is the client's
to check, as with any unconstrained server. Before anything left the refusal
stays, a status the coordinator can fail over on; so does every refusal for a
client that does not stream, which OpenRouter does not count. The coordinator
path serves every request as a stream, so the client's own `stream` is read
from the body (`ChatTemplateControls.clientStreams`). The forwarder marks the
response started at the first event it yields
(`NativeToolStreamRouter.responseStarted`); a call validated in the same chunk
as its first fragment is refused before it leaves. A streamed call's name
leaves before its arguments close, so in practice only a withheld call (or one
whose whole frame arrives in one chunk) can still be refused before anything
left. Forced choices, `none` and `parallel_tool_calls: false` keep their
checks; Super's output keeps refusing. Telemetry
`tool_constraint_strict_as_generated` counts the responses that returned such
a call. `DARKBLOOM_STRICT_CALLS_AS_GENERATED=0` (or `off`, `false`, `no`)
restores the refusal; it is read once per process and reaches the launchd job.
With that switch off, a text-only streaming chat request for
`qwen3.6-35b-a3b-vl-mtp-mxfp8` (type `qwen3_5_moe`, native Qwen parser)
that uses automatic choice and declares a strict function receives each validated
call in one fragment when tool-call deltas are enabled. A fully wrapped call
the parser cannot read is refused. An admitted call cut short stays withheld
and its stream retains the length finish, including after an earlier valid call. Text and reasoning can
still precede the call. A refusal can still end a started SSE stream in error.

### Media in system, assistant and tool messages

An image or video may sit in any message role. The single-Mac media path
(`EngineV2VisionPrefill.prepare`: Gemma 4, Qwen 3.5–3.8) keeps every message's
media, in message order, with its template fields (`tool_calls`,
`tool_call_id`), and lets the model's chat template place it, as vLLM does (it
collects media from every role). GLM-5.3-Flash, on one Mac and on a
tensor-parallel pair, places media parts in every role the same way. Before
any tower work the provider checks that every image has its placeholder; video
frames are paired when their spans are carved. A request whose media is only
in user messages is built exactly as before (`MediaIngest.buildUserInput`,
`keepNonUserMedia`). Where the template refuses such media or leaves it
without a placeholder (Qwen 3.5–3.8 raise on a system-message image; Gemma 4
renders only the text of its first system message and of tool results), the
request fails with HTTP 400 `invalid_request`, refusal reason
`media_role_not_rendered`, on every such provider, matching vLLM's 400 for an
item without a placeholder; other processor and tower faults keep their
retriable refusal. Qwen pairs and the GLM still-image pair profile still
refuse media outside user messages, Diffusion Gemma still refuses system and
assistant media, and Nemotron Super already rendered every role with its
pinned template. Before this, such media was dropped: alone it was refused as
`invalid_media`, and beside a user image the model answered without seeing it.
`DARKBLOOM_MEDIA_ON_EVERY_ROLE=0` restores each family’s previous media handling.

### Chat-template render check

The Qwen 3.5, 3.6 and 3.8 and Ternary Bonsai 2 templates (`qwen3_5`,
`qwen3_5_moe`, `prism_hadamard_qwen35`) raise "No user query found in
messages." when no user turn is more than a `<tool_response>` wrapper. Such
histories are refused before rendering with the typed HTTP 400
`missingUserQuery` (refusal reason `missing_user_query`) instead of a
provider-fault 500 `template_render`
(`provider-swift/Sources/ProviderCore/Inference/Prompting/Qwen35TemplateFixes.swift`,
`validateUserQuery`).

At scan time `TemplateRenderCheck.renderOK(at:)` compiles every template
source in runtime precedence (`chat_template.jinja`, `chat_template.json`,
`tokenizer_config.json`) with swift-jinja `lstripBlocks: true, trimBlocks:
true` and renders canonical fixtures; multimodal fixtures run only when
the shared media discovery policy accepts the configuration (see
[model registry boundary](model-registry.md#mechanism)). The result is advertised per model as
`template_render_ok` (`nil` = no template, key omitted); the model stays
advertised, but the provider's capacity quotes reject it with reason `template`
and the coordinator can refuse to route
(`provider-swift/Sources/ProviderCoreFoundation/TemplateRenderCheck.swift`,
`provider-swift/Sources/ProviderCore/Coordinator/CapacityQuoteEngine.swift`).

swift-jinja cannot take a JSON null, so the shared message sanitizer drops
null leaves before rendering, with one exception: an earlier tool call's
decoded `arguments` keep each null as Jinja `null`, at its key or array
position, because dropping it shows the model a different call than the one it
made (`sanitizeMessageForJinja`; Gemma 4's string-argument path does the same,
`Gemma4ToolCallArguments`). Templates that print a plain argument value with
swift-jinja's string rendering gain a branch that writes `null`: Gemma 4's
`format_argument` macro and the Qwen 3.5 / Nemotron 3.5 Lightning XML parameter
value (`renderingToolArgumentNulls`, applied by the serving tokenizer and the
render check only, not the managed Nemotron Super contract). Templates that
write arguments with `tojson` print the null as they already did. Tool
parameter schemas keep the drop policy. GLM-5.3, MiMo and Flint build their own
history and already kept these nulls. Such a request still plans and counts
under normalization v9, which drops them, so it is served without the
coordinator's prompt cache ([prefix cache](prefix-cache.md)).

Gemma 4's `format_parameters` prints one render type per parameter and never
`anyOf` / `oneOf`. The shared schema repair (`ToolSchemaNormalization`) gives
a union the first non-null member's type, so a `string`-first union of
`string` and one other scalar type rendered `STRING` and the model quoted
typed values. Gemma's tool enforcement now renders the other member there
(`INTEGER`, `NUMBER`, `BOOLEAN`; invariant 7 in
`provider-swift/Sources/ProviderCore/Inference/Tools/Gemma4ToolSchemaEnforcement.swift`).
The union stays on the wire, so the validator and constrained decoding, which
read the request's tools rather than the render input, accept both members.
Unions with more members, non-scalar members or an `enum` keep `STRING`, and
other families keep the shared repair's render type. A property the caller
declared without any type or schema keyword (`{}`) renders an empty type
(`type:<|"|><|"|>`, the served template's rendering of a typeless property)
instead of the injected `string` (invariant 8). The same holds for a
property that is only a local `$ref` to such a schema, for an
`anyOf`/`oneOf`/`allOf` whose non-null members all accept any value (a `null`
member still renders `nullable`), and for a typeless `enum` whose values have
more than one JSON type, which the template would otherwise print under
STRING. A tuple (`prefixItems` with `items` false or absent) renders no `items`
block, as the template renders an array without a mapping `items`. Gemma's render reads the
caller's declarations as sent (`ChatTemplateControls.declaredTools`) on every
path that renders a coordinator request: serving, prompt recount and the
diffusion media path. Such a request is also
served without the coordinator's prompt cache ([prefix cache](prefix-cache.md)).

GPT-OSS's Harmony template renders a schema as written: a `type` list as
`a | b`, a `oneOf` as the union of its members and a node without a type as
`any`. GPT-OSS therefore renders each tool's parameters from the body's own
declaration (`ChatTemplateControls.declaredTools`) through the same repair
with its invented types left out: a type is written only where the node
states one (a single concrete member beside `null`, a union whose typed
members share one type, `enum` / `const` values, structure or assertions of
one family); a positional boolean becomes `{}`
(`provider-swift/Sources/ProviderCore/Inference/Tools/GPTOSSToolSchemaRender.swift`,
`ToolSchemaNormalization.repairedParameters`). A tool whose declaration the
repair would not change keeps its prepared tool, so a body whose tools arrive
already repaired renders byte-identically. The prompt-token floor renders the
same tools. The auto tool grammar already compiles each call's arguments from
the declarations, so `{}` stays free and a union admits each member. Such a
coordinator request is served without the prompt cache
([prefix cache](prefix-cache.md)).

A template `raise_exception` at request time is classified `jinja_template`
and returned as HTTP 500, the provider-fault class, so a caller control that
a template is known to reject must be resolved before rendering. The
Flash-Next and Qwen3.8-27B templates raise for any effort but `low`, `medium`
and `xhigh` while thinking; they receive one of those for every effort a
client sends ([reasoning effort](#reasoning-effort)), on text and media
requests alike. Media preparation rethrows typed request errors instead of
wrapping them as a retryable 503 construction refusal.

### Tool JSON as Transformers renders it

A request that carries `"_darkbloom_template_json": "transformers"` (from the
network, only one the coordinator did not plan; see below) renders its tool
declarations, earlier tool calls and tool results exactly as Hugging Face
Transformers renders the model's template, for Qwen 3.5, 3.6 and 3.8, Ternary
Bonsai 2, MiMo v2.6, GLM-5.3 and GPT-OSS:
- `tojson` is Python `json.dumps(value, ensure_ascii=False, indent=None,
  separators=None, sort_keys=False)` with any of those arguments a template
  passes (`", "` and `": "`, non-ASCII and `/` as written), and `string` is
  Python `str` (`True`, `None`); swift-jinja's sort keys, write compact JSON,
  escape `/` and non-ASCII, and print `true`/`none`
  (`provider-swift/Sources/ProviderCoreFoundation/HFTemplateFilters.swift`);
- tools and each call's arguments reach the template as ordered values: the
  normalized content (schema repairs, family rules) in the request's own member
  order, with the `null` members and items the generic sanitizer drops, the
  number types as written (`1.0` stays a float) and the declaration's own
  members (`strict` included) restored. Tools come from the body's `tools`, read
  with an order-preserving parser; arguments from each call's own string
  (`provider-swift/Sources/ProviderCore/Inference/Prompting/TemplateJSONOrder.swift`).
  Nemotron 3.5 Lightning takes only the order: its own filters already match.

Inkling 2 Mini renders earlier calls' arguments and its tool declarations
this way on every request, asked or not, planned by the coordinator or not,
text or media, and `DARKBLOOM_TEMPLATE_JSON_LEGACY=1` does not change it: its
template prints both with Transformers' `tojson`, its reference renders the
caller's JSON, and the rendering depends only on the request's own JSON, so
the same client JSON always gives the same prompt. A declaration renders as
the body sent it, without the members the provider's schema repairs add (its
template sorts the keys), read from every body that declares tools; arguments
that are not a JSON object render as before
(`TemplateJSONOrder.callerArgumentModelTypes`).

When an Inkling 2 Mini `auto` request declares no tools, its prompt has no
`tool_declare`, so no call can be valid. A call frame the model writes anyway,
for example because the conversation describes a tool in text, is answer text:
`<|content_invoke_tool_json|>` opens a content body, as `invoke_tool_text`
does, and the client gets the frame's JSON body as content with no
`tool_calls`. A header-only message, where the model writes its answer as a
message header with no content kind (`<|message_model|>get_weather(city:
Paris)<|end_message|>`), is answer text too: its header text is the content,
where other requests drop it as text outside every message. A header never
holds `<`, so no control token reaches the answer. Client stop strings apply everywhere but the thought for such a
request, since the model's usual stop scope covers only `<|content_text|>`.
Requests that declare tools, and `required`, named or `none` tool choices,
still validate every frame. `DARKBLOOM_INKLING_UNDECLARED_CALL_TEXT=0`
restores the refusal: 422 for a call that parses, and 422
`tool_noncompliance` / `native_output` for a frame that does not.
Source: `Inkling2OutputChannels` (`callsAreText`) and
`Inkling2PromptContract.stopStringScope` in
`provider-swift/Sources/ProviderCore/Inference/`.

The `string` filter of those templates is renamed at load and bound to
swift-jinja's, so every other request renders the same bytes as before.
`DARKBLOOM_TEMPLATE_JSON_LEGACY=1` turns the rendering off. Gemma 4 sorts in
its template and Nemotron 3.5 Super's owner already renders the body as
written, so neither changes.

Which requests render this way:
- **Coordinator requests:** only one the coordinator did not plan for its
  prompt cache, so it carries no cache scope or receipt nonce
  (`ChatTemplateControls.servingCoordinatorRequest`). The prompt sidecar plans
  a request for the prompt as rendered before; a planned request that rendered
  another prompt would contradict its cache receipts, and the coordinator
  would quarantine this Mac's cache affinity for the model. A coordinator that
  forwards unknown body fields would also carry a caller's own field to a
  planned request, which therefore renders as before. A coordinator that sets
  the field for a build (darkbloom-platform#919) does not plan such tool
  requests, so they are served without a cache scope.
- **Local API:** a single chat request that carries the field, or every one
  while the provider runs with `DARKBLOOM_TEMPLATE_JSON=transformers` (the
  variable does not apply to coordinator requests).
- **Rendered as before:** media requests, which render outside the text path
  (their prompt recounts too; Inkling 2's still take earlier calls' arguments
  and tool declarations as sent); the local batch route and `/v1/responses`, which
  do not read the request's bytes; `/apply-template`, which renders the
  template as published; and a body whose `tools` the order-preserving parser
  refuses (more than 64 levels, an integer outside 64 bits, a lone surrogate).
  None of these renders Transformers' filters over sorted tool declarations.
  A request that does ask still reads members sorted where it gives no order:
  tool-call arguments that do not parse or match a call, tools that share a
  name, and a body whose sender sorted its members (today's coordinator
  re-encodes the bodies it forwards sorted; darkbloom-platform#919 keeps the
  caller's order for the builds it names).

No object of a prompt renders in a Swift dictionary's order, which differs
between dictionary instances (each storage seeds its own hashing) and between
processes. Members the request's JSON does not order render sorted by key
(`TemplateJSONOrder.overlay`, `Qwen4NativeChatEncoding.json`,
`Jinja.Value(any:)`), so the same body always gives the same prompt and
prefix-cache key. When a `callerArgumentModelTypes` request (Qwen4-35B-A3B,
Inkling 2) declares tools whose declarations as sent were not read, or whose
name the body does not hold exactly once, those declarations render sorted,
and an info line in the `template-json` log category says so; the model's
reference renders the request's order there. `Qwen4ToolDeclarationOrderTests`
holds the served decode to the official render of a two-tool request and the
prompt fixed across dictionary layouts.

A coordinator that repairs a body re-encodes it sorted (today's coordinator;
darkbloom-platform#919 keeps the caller's order), so Qwen4-35B-A3B's
declarations "as sent" arrive in key order, and the model reads a schema's
property order as the order of its arguments: on QUAL's fuzz v3 (F28, grammar
off) sorted declarations targeted 57/60 against 60/60 as sent and added a
spurious second call on `bh-required` and `bh-parallel`. For a coordinator
request the coordinator did not plan (none of Qwen4's is planned:
`PromptContractIdentity.qwen4MoEModelTypes`) whose body lists the members of
its top level and of every object in `tools` in key order, the provider
restores the order from what the sort leaves (`ToolOrderRestore`): a schema's
`properties` list the keys its `required` array lists, in that array's order,
then the others sorted, and the declaration and schema members take the
conventional order (`type`, `function`; `name`, `description`, `parameters`,
`strict`; `type`, `description`, `properties`, `required`, ...), the others
after them sorted. Restored, the same run targeted 59/60 with no spurious
second call; Exacto's differences were within prompt-order noise. The
restore equals the Python arm QUAL ran on all 648 of its declarations, and
126 of them come back exactly as sent. A body whose order its client set (the local
API, a coordinator that forwards the caller's bytes; none of QUAL's 170 as-sent
bodies) renders as sent. `DARKBLOOM_TOOL_ORDER_RESTORE=0` renders the sorted
declarations, as before.

### Native reasoning token budgets

Supported local Super and MiMo requests can opt into a thought-token ceiling
through [the default-off switch](../reference/configuration.md#native-reasoning-budgets).
`NemotronSuperPromptContract` and `MiMoV26RawControlEvidence` retain validated
`reasoning.max_tokens`; explicit thinking-off conflicts with the budget. MiMo
retains the value across both Chat and Responses decoding. Super uses its bound
Chat owner; this change does not register a Super Responses route.

`NativeReasoningBudget` is an internal sidecar excluded from
`ChatCompletionRequest` wire coding. Family owners set the initial thought
state: Super's rendered prompt opens the thought, while MiMo waits for an open
marker. `EngineV2Bridge.submitTokenized` checks its actual engine capability and
validates atomic marker encode/decode round trips with the loaded tokenizer
before admission. Distributed or unsupported engines refuse the control.

The SDK default sampler counts confirmed thought payload tokens, permits an
early natural close and forces the close at N before continuing the same
request's answer. Markers do not spend N, later opens cannot reset it, and the
original total output ceiling and stops still win. The close counts toward
completion usage; logprobs remain the raw model probabilities. Budget rows use
ordinary target decoding for their full lifetime; they do not chain or draft.
Other rows keep their sampling semantics, but a mixed batch may lose chaining.
A generic token constraint or cancel/resubmit thought-exit continuation cannot
be combined with this first budget contract.

Text and supported native image paths carry the same sidecar. Native media
seals, admission, cancellation and retirement remain owned by the existing
engine lifecycle. This capability changes no model memory limit or hardware
qualification and makes no throughput or full-model quality claim.

Sources: `provider-swift/Sources/ProviderCore/Inference/Prompting/NativeReasoningBudget.swift`
(`resolved`), `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Submission.swift`
(`submitTokenized`), and `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/ReasoningBudgetV2.swift`
(`CBv2ReasoningBudget`).

### Reasoning effort

Every model that reasons takes each effort a client names (`none`,
`minimal`, `low`, `medium`, `high`, `xhigh`, `max`) as `reasoning_effort` or
`reasoning.effort`; Responses' `reasoning.effort` arrives as the latter, which
wins over the top-level spelling (Nemotron 3.5 Super reads both, below). Its
template receives one of the model's own levels: its own where the model has
it, else the next one up (an effort between two levels rounds up, toward more
reasoning), and the highest past them all. So `minimal` selects the lowest
level and `max` the highest. `none` (also `off` or `0`) switches thinking off
where the model can, and selects the lowest level where it can't. Spellings
are trimmed and read in any case,
except by GLM-5.3-Flash and Flint, which read the names exactly as written.
Each family's table of the seven efforts is in one place,
`provider-swift/Sources/ProviderCore/Inference/Prompting/ReasoningEffort.swift`,
and `ReasoningEffortValuesTests` checks every row against this rule. One Mac,
a pair's leader (tensor parallel and pipeline) and the coordinator path render
through the same prompt pipeline; the local router returns this Mac's answer
as it is, or passes the request's body on unchanged.

| Family | Its levels | What each effort renders | Source |
|---|---|---|---|
| The Qwen 3.5 template family (`qwen3_5`, `qwen3_5_moe`, `prism_hadamard_qwen35`: Qwen 3.5, 3.6 and 3.8, Bonsai 2) and the owned Qwen 3.8 Flash-Next build | Qwen 3.8's `low`, `medium` and `xhigh` (its default), and a thinking switch | While thinking: `minimal` and `low` render `low`, `medium` renders `medium`, `high`, `xhigh` and `max` render `xhigh`, as the coordinator's first-party pool sends `high`. Thinking off: the effort as sent, which the template ignores. The 3.5, 3.6 and Bonsai templates read only the switch | `ReasoningEffort.qwen38Level`, `ReasoningEffortPolicy.templateEffort`, `Qwen4SupportPolicy.ownsEffortTemplate` |
| GLM-5.3-Flash | `low`, `high` and `max` (its default); thinking off closes `<think>` | `minimal` and `low` render `low`, `medium` and `high` render `high`, `xhigh` and `max` render `max`, as the platform sidecar maps them | `ReasoningEffort.glmLevel` (`GLM5NextPromptPolicy`) |
| Nemotron 3.5 Super | `medium_effort`, and the template's default depth | `minimal`, `low` and `medium` set `medium_effort`; `high`, `xhigh` and `max` keep the default | `ReasoningEffort.nemotronSuperMediumEffort` (`NemotronSuperPromptContract.controls(body:)`) |
| MiMo V2.6, Gemma 4 (`gemma4`, `gemma4_text`, `gemma4_vision`), DiffusionGemma | one depth, and a thinking switch | Every effort but `none` thinks (Gemma 4's template defaults thinking off) | `ReasoningEffort.oneDepthThinking` (`MiMoV26TemplateFix`; `ReasoningEffortPolicy.effortSetsThinkingSwitch` in `templateAdditionalContext`; `DiffusionGemmaReasoningControl`) |
| Nemotron 3.5 Lightning | a thinking switch | `none` switches thinking off; any other effort keeps the template's default (on) | `MultiModelBatchSchedulerEngine.templateAdditionalContext` |
| GPT-OSS | Harmony's `low`, `medium` (its default) and `high`; no thinking switch | `none`, `minimal` and `low` render `low`, `medium` renders `medium`, `high`, `xhigh` and `max` render `high`, for every caller: the coordinator passes every effort as sent, OpenRouter's included (darkbloom-platform#721, below) | `ReasoningEffort.harmonyLevel`, `ReasoningEffortPolicy.templateEffort` |
| Flint | none: Flint decides whether to reason | Every effort is taken, with no effect | `FlintRequestPolicy` |

An effort that is none of the names is refused on any model that reasons,
with `MultiModelBatchSchedulerEngineError.unsupportedReasoningEffort(field)`
(HTTP 400), before the prompt renders or any KV is reserved. The engine
checks the effort once the request holds its model
(`MultiModelBatchSchedulerEngine.prepareCompletion`, after
`acquireForCompletion`; Super's owner in `NemotronSuperRequestPlan`), so a
cold model may load first, and on one Mac's unified endpoint the request
counts as the owner's use for "me first". The refusal releases the model.
MiMo's and Flint's efforts are checked before that when the model is
resident, and through the coordinator MiMo's, Flint's and GLM-5.3-Flash's are
refused before the request is accepted
(`ProviderPromptContractPipeline.nativeControlsRefusal`). The local API
answers `invalid_reasoning_effort` naming the field and the names ([direct
mode](../provider/direct-mode.md#reasoning-effort)); the coordinator receives
the closed `invalid_request` failure, which it shows as "invalid inference
request". A model of no family above ignores any effort
(`ReasoningEffortPolicy.validate`). The same table (`ReasoningEffortPolicy.reasons`)
says which models the local `/v1/models` lists as reasoning
(`"supported_features": ["reasoning"]`, `LocalModelFeatures` in
`provider-swift/Sources/ProviderCore/Server/LocalModelFeatures.swift`), by the
type a model registers or a pair installs, so the list and the API never
disagree ([the list](../provider/direct-mode.md#when-this-mac-cant-take-a-request-the-local-router)).

Nemotron 3.5 Super reads both fields rather than letting `reasoning.effort`
win, and refuses two that differ, even two names such as `high` and `max`,
with `conflictingReasoningEfforts` (HTTP 400) at the same point
(`NemotronSuperPromptContract.controls(body:)`). The local API answers it in
the same shape: code `invalid_reasoning_effort`, `param` naming both fields
(`"reasoning_effort, reasoning.effort"`), and a message naming both fields and
the names, never the values sent. Through the coordinator it is the same
closed `invalid_request`. The same effort in both fields, in any spelling, is
served.

The coordinator maps every effort from a copy of these tables: darkbloom-platform's
ingress refusal, first-party pool and prompt sidecar, which plans these prompts
for cache-aware routing. `fixtures/prompt-contract/v1/reasoning_effort_vectors.json`
is the agreement test, the provider's reading of 446 requests: every family and
every type that reasons, every effort in both fields, other spellings, an effort
that is none of the names, and both fields together. It also lists the sets
these tables keep (the types that reason, the Qwen 3.5 template family's, the
types whose effort sets a thinking switch, the concrete Qwen 3.8 builds), which
each copy checks for equality, so a type added on one side only fails a test.
`scripts/generate-reasoning-effort-vectors.py` restates these tables and writes
it, `CachePromptParityTests.reasoningEffortVectors` runs every case through the
production prompt pipeline, and the platform copies the file byte for byte and
checks its readers against it
([how it is kept in step](../developer/test.md#public-fixtures-and-private-qualification)).
Gemma 4's thinking switch and GPT-OSS's Harmony levels change the prompt of
the requests that name such an effort. The platform's production prompt vectors
(`ProductionPromptParityTests`) carry one effort case per model,
`reasoning_effort: "medium"`, so they pin Gemma 4's switch; GPT-OSS's levels are
bound by the agreement test above. The platform keeps its normalization
version, so while a provider and the sidecar render different levels, during a
staggered rollout, those requests' cache receipts mismatch and their cache
affinity is quarantined; serving continues.

The coordinator doesn't cap GPT-OSS's effort. #703 capped OpenRouter's
GPT-OSS `high` at `medium` to avoid upstream timeouts, and an early version of
darkbloom-platform#721 moved that cap to the coordinator. The merged #721
removed it: every caller's effort, OpenRouter's included, reaches the provider
as sent, so OpenRouter's GPT-OSS `high`, `xhigh` and `max` render `high`.

### Strict tool-call grammar

When the [constraint-span setting](../reference/configuration.md#engine-and-scheduler)
(`DARKBLOOM_CONSTRAINT_SPANS`) enables speculation, `QwenStrictToolConstraint`
exposes ordinary reasoning and content as free spans through
`CBv2FreeSpanTokenConstraint`. Its pure preview accepts only tokens that stay
in the same state without touching a marker prefix. Call openings, framing,
arguments and partial markers remain protected; text after a closed call can
become free again. `QwenJSONAnswerConstraint` (the Qwen-family
`JSONAnswerConstraint` that `JSONAnswerPolicy` builds) exposes only Qwen
reasoning before the answer: the JSON value, string bodies and trailing
whitespace stay protected. Other JSON families build the plain
`JSONAnswerConstraint`, which does not conform to `CBv2FreeSpanTokenConstraint`,
so they neither draft nor keep MTP history and retain target-only decoding.
Neither constraint mutates its interned states while previewing a speculative
token.

Disabling the setting retains request-wide target-only constrained decoding.
Existing grammar admission, masks and sampler/model/lifecycle eligibility remain
authoritative. Required/named calls acquire no new strict-auto grammar. An
eligible native Qwen assistant retains committed history through protected
spans, but starts no draft there. Engines with native completion tracking remain
ineligible. The LaunchAgent forwards the flag at installation; the SDK snapshots
it at engine construction.

`QwenConstraintSpanServingTests` checks streamed content, reasoning, calls and
accounting through the scheduler, bridge and engine. Coverage includes multiple
calls, thinking on/off, short budgets, cancellation and refusal recovery. Tiny
native Qwen target/assistant fixtures check committed history across protected
entry and return to free text. These are bounded integration fixtures, not
full-model throughput or production qualification.

A `strict` `auto` call is checked against the caller's schema only when its
frame closes ([streamed auto tool calls](#streamed-auto-tool-calls)), after the
answer has started, so on the Qwen 3.5 template family (`qwen3_5`,
`qwen3_5_moe`: Qwen 3.5 9B and 35B, 3.6 and 3.8) the provider can also
constrain such calls in the sampler. By default it does so on the MoE builds
(`qwen3_5_moe`: Qwen 3.6 and Qwen 3.5 35B), which do not draft with MTP by
default (their cards' presence penalty), and on Qwen 3.8 27B (`qwen3.8-27b`),
whose strict calls that missed their schemas were its main remaining failure,
at the cost of its MTP on those answers (see below). The coordinator turns the grammar off for a build by
forwarding its tools without `strict` (`EIGENINFERENCE_STRICT_TOOLS_UNMARK_MODELS`).
The 9B drafts too, so a Mac opts it in (`DARKBLOOM_STRICT_TOOL_GRAMMAR=on` or a
list, [configuration](../reference/configuration.md)). `QwenStrictToolGrammar` (in
`provider-swift/Sources/ProviderCore/Inference/Tools/`) admits a request that
is `auto`, declares a `strict` function (any tools with
`DARKBLOOM_STRICT_TOOL_GRAMMAR_ALL_TOOLS`), parses with `.qwen35`, has no media,
runs on an engine that samples under token constraints (not a cluster pair, not
a native-tracked engine) and whose prompt ends in an open or closed think
block; the scheduler's text path asks it after `ToolConstraintFactory`. Every
declared tool must compile (`QwenStrictToolSchema`): local `$ref`s are inlined
(cycles refused), `anyOf`/`oneOf` of one schema and `null`, a single `allOf`
branch and objects beside an open object are folded (also with the render
repair's `type` and empty `properties` beside the union, as the coordinator
forwards Tau2's tools), annotations (`format` included) are dropped, and the
rest must fit the shared fail-closed subset
(`ToolConstraintSchemaCompiler.compileResponseSchema`). Anything else, an
unrecognized prompt boundary or a vocabulary that does not verify leaves the
request as before, with a content-free log line, never a refusal.

`QwenStrictToolConstraint` is a byte-level automaton over the shared Qwen
vocabulary contract (`JSONAnswerVocabulary` with the call markers as pieces).
Reasoning and text are free and only watched for `</think>` and `<tool_call>`;
they admit every byte-level piece, the think and call markers and the stop
tokens, so an answer can end wherever it could before (the other added tokens,
such as `<|im_start|>` or the media placeholders, are not sampled). After
`<tool_call>`, whitespace may precede `<function=`, where the call commits; a
first other byte is no call the parser can read, so the answer goes on as text,
as without the grammar (`{`, the JSON dialect, and a non-ASCII byte, which could
be whitespace the parser skips, are refused). Inside a call every byte follows
the template's framing (`<function=NAME>\n`, `<parameter=KEY>\nVALUE\n</parameter>\n`,
`</function>\n</tool_call>`): a declared function, declared parameters at most
once, required ones before `</function>`; with `parallel_tool_calls: false` no
second call opens. A value's grammar follows how `Qwen35ToolCallParser` reads it
under the rendered schema (`QwenStrictToolSchema.parserConversion`, a mirror of
the SDK's `ToolArgumentNormalization` that `QwenStrictToolGrammarTests` checks
against the parser): text the parser keeps as a string is free (or one of an
enum's values), and a value it converts is one JSON value of the declared
schema (`FlintJSONGrammar`). The request stays unconstrained where the parser's
reading and the declared type disagree (a top-level `$ref` the render repair
typed as a string; the mirror reads no `$ref`, so a parameter declared by a
reference to anything but a string stays unconstrained too). A streamed call
exposes a parameter as text only when the parser keeps its text
([streamed auto tool calls](#streamed-auto-tool-calls)), so type lists such as
`["integer","null"]` and `{"type":"null"}` parameters are constrained like any
other converted value. A text value
ends where the parser ends it (`QwenXMLValueClose`, `DARKBLOOM_QWEN_VALUE_CLOSE`,
on by default; the grammar reads it only for Qwen4-35B-A3B unless
`DARKBLOOM_QWEN_VALUE_CLOSE_GRAMMAR` widens it, so other families' held frames
and the Qwen 3.5 call end guard close a value at its first `</parameter>`, as in
build 21): at the
first `</parameter>` followed by ASCII whitespace (space, tab, LF, CR; any
count, none included) and then `<parameter=` or `</function>`. Any other
`</parameter>` is value text, so a string argument may hold the tag; the
grammar then holds the key (a declared parameter not yet given) and
`</function>` (only once the required ones are in), and a value cannot hold that
sequence. Before, and with `0`, a text value's first `</parameter>` closed it,
so a string argument holding the tag came back cut (`use </parameter> to close
a parameter` returned `use `, valid but wrong); without the grammar the parser
read no call at all, leaking the frame as text, and a forced call failed with
HTTP 422. No JSON or enum value can spell `</parameter>`, no value a turn,
reasoning or call marker, and a JSON value never writes a surrogate escape (`\uD800`…`\uDFFF`; the parser's
JSONSerialization refuses a lone one and the value would stay a string; an
escaped backslash followed by such text is refused too). The validator still
checks every call.

Calls drafted inside the thought are reasoning to the grammar. Where the Qwen
route parses calls before it splits off the reasoning, such a call is parsed
and checked like any other, unconstrained; where the reasoning is split first,
only a call at the end of a thought that never closes is. The loop guard stays on
(`GenerationLoopGuardPolicy`); the continuation after an exited thought runs
without the grammar. As with constrained JSON answers (above), a constrained row
never drafts MTP tokens and, on these engines, no row of a decode step it shares
speculates (`ineligibleRowsDecodeBesideSpeculation` is false). Where a Mac would
draft (at most `maxSpeculativeBatch` decode rows, 8 by default; the 3.6 and 35B
cards' presence penalty keeps those builds from drafting unless a request sets
`presence_penalty: 0`), the whole constrained answer, reasoning included, and
every answer decoding beside it run target-only while it decodes. That is why
the 9B takes the grammar only when a Mac opts in.

### Tool-call argument grammar

`DARKBLOOM_TOOL_ARGUMENT_GRAMMAR` (unset: Qwen4-35B-A3B only, `qwen4_moe` and
`qwen4_moe_text`, every other type off; an off word: off for every type,
Qwen4 included; `on`: every
supported type, which is native Qwen4 (`qwen4_exp`, `qwen4_exp_text`,
`qwen4_moe`, `qwen4_moe_text`), the Qwen 3.5 template family (`qwen3_5`,
`qwen3_5_moe`: Qwen 3.5, 3.6 and 3.8) and `nemotron_h` (Nemotron 3.5
Lightning's listing builds only); or a list of those `model_type`s; read once
per process, forwarded by the LaunchAgent; `ToolArgumentGrammar`) holds every `auto` tool
call of a named build, `strict` or not, with the strict grammar's call
automaton (`QwenStrictToolConstraint`, lenient schemas):
- Once `<tool_call>` opens a frame, the function name must be a declared tool
  (so a call to an undeclared function cannot be written), each parameter a
  declared one at most once, the required ones present before `</function>`,
  and each value one the parser reads as an argument of the declaration
  widened to what the grammar can spell: `pattern`, `format`, lengths, numeric
  bounds and the other value assertions are dropped (left to the model and to
  validation). A parameter the compiled subset cannot hold even then is widened
  node by node where the parser reads it as JSON (`FlintJSONGrammar.Shape`,
  `QwenStrictToolSchema.widened`): only the node the grammar cannot spell
  admits more. `oneOf`/`anyOf` become a union with one branch per first byte;
  object branches merge into one object whose keys must stay within one
  branch's keys and close with that branch's required keys. `allOf` objects
  merge, keys may be any name a JSON string spells unescaped (non-ASCII,
  dotted, spaced), arrays of arrays recurse with their item bounds, `[T, null]`
  is `T` or `null`, and a node nothing describes is any JSON value. Objects
  generate only their declared keys, as everywhere in this grammar. Only a
  parameter the parser keeps as text (a union with a string, a type-less
  schema) stays free text up to its close (`</parameter>` before `<parameter=`
  or `</function>`, above). No JSON value may contain `</parameter>`, and no
  value a call or turn marker or a think tag. Validation after the
  call is unchanged.
- Reasoning and text outside calls, with or without a partial marker in them,
  are sampled with no mask at all (`CBv2TokenConstraint.leavesUnmasked`):
  before a frame opens the output is bit-identical to the grammar off, so
  whether and when the model calls is untouched. `parallel_tool_calls: false`
  never stops a second frame (the first call is kept, as without the grammar).
  A request the call grammar already held without the switch (a `strict` tool
  on a build the strict grammar takes, every Lightning `auto` request) keeps
  that grammar's masks outside calls instead, so its output before a frame is
  also what it was; the switch then holds all of its tools leniently.
- `required` and named: the same automaton in forced mode replaces
  `Qwen4NativeToolConstraint` on Qwen4 and the end-of-turn guard
  (`QwenCallEndGuard`) on Qwen 3.5–3.8 and Lightning
  (`QwenStrictToolGrammar.forcedConstraint`):
  reasoning stays free but cannot end the answer; after it only framing
  whitespace and call frames are admitted, each held to the declaration as
  above (named: only the selected function), with no JSON-dialect frame; the
  answer ends only after a call closed, and `parallel_tool_calls: false`
  admits one call. A request the grammar declines keeps the native framing or
  the guard. `none` is unchanged.
- Whitespace the call parser skips is capped at 64 bytes per run
  (`QwenToolWhitespaceCap`, `DARKBLOOM_QWEN_TOOL_WHITESPACE_CAP`: Qwen4-35B-A3B
  unset; `1` also the strict-call grammar's and Nemotron's frames). That covers:
  - the run between a typed value's JSON tokens, and after a complete value
    before its closing line break;
  - in forced mode, the run before `<tool_call>` and between it and
    `<function=`.

  A JSON string or a text value is content and never counts, and the cap is
  per run, never per value. JSON whitespace never changes the arguments, so
  no call is refused.
  
  Without the cap, a model reaching for a refused byte could fill its budget
  with blanks instead of closing the frame. QUAL's fz-038 did this: a number
  its description calls tab-separated was written "100.5\t200.75" unheld;
  held, the tab after `100.5` was admitted and the `2` refused, and the forced
  call ran to `max_tokens` with no call.
- A request the grammar declines (a tool without declared properties, a
  parameter name the frame cannot carry, an unverified tokenizer or prompt
  boundary, an engine without token constraints) is served unconstrained.
  This depends only on the request, never on time.
- MTP: the engine of every model type the grammar holds turns constraint spans
  on (`SDKFeatureDefaults.applyMTPDefaults`; its load line,
  `engine_v2: <model> SDK feature defaults on: DARKBLOOM_CONSTRAINT_SPANS (model type …)`,
  also reaches the serve log), so reasoning and text draft (Lightning does not
  draft under `auto`). `mtp_controller_fallbacks_total{reason="ineligible"}` on
  `/metrics` counts the steps a non-drafting row kept plain. A call
  frame decodes target-only unless the build already runs grammar MTP
  (Qwen3.8-27B), and on Qwen4
  every row of that step then decodes without drafting until the frame closes.
  A text state holding a partial marker (an answer that writes `<`) does not
  draft either. A held row with a penalty, a logit bias or logprobs does not
  draft at all, as every constrained row. Tokens are exact either way.

### No end of turn inside a Qwen call frame

Qwen 3.5–3.8 (`qwen3_5`, `qwen3_5_moe`) sometimes end their turn inside a call: on long forced writes the model stops
right after the last line of a string value, before `</parameter>`, `</function>` and `</tool_call>`, about 1 time in
10, and the call is refused as `unterminated` after its arguments streamed. `QwenCallEndGuard`
(`provider-swift/Sources/ProviderCore/Inference/QwenCallEndGuard.swift`) samples such requests under a token
constraint that admits no stop token from a frame's `<function=` to its `</tool_call>`, so the model finishes the value
and the framing itself. Ordinary text tokens and the reasoning and call markers stay allowed in every position (other
special tokens are not, as under the strict grammar); text, reasoning and the arguments are not held to a schema. A
frame the parser would not read as XML (the JSON dialect, text between the tags) is not held, for the rest of the
answer. Nor is a value that writes `</tool_call>` before its `</parameter>`: that is read as the model closing the call
with the parameter left open, where holding would most likely run the row to the token limit (a deliberate trade-off; a value
that legitimately contains the text is served as without the guard). A value's `</parameter>` ends it only before
whitespace and `<parameter=` or `</function>`, as the parser reads it (`QwenXMLValueClose`); other text after it is
still the value's, and the turn stays held. The token limit still ends the answer as `length`.
`QwenCallEndBoundary` keeps only the step and the bytes of the markers being matched, so the constraint has two masks
(the vocabulary with and without the stops); with `DARKBLOOM_CONSTRAINT_SPANS` on, plain text outside frames and inside
values is a free span for drafting (`CBv2FreeSpanTokenConstraint`).

It applies on one Mac that runs token constraints to text requests whose `tool_choice` is `required` or a named
function, where an unfinished call fails the request, when no other constraint serves it. A constrained row gives up
MTP drafting by default: on Qwen 3.6 that cost about 8 % of single-request decode (159 vs 174 tok/s; at 8 concurrent
requests 1 %), so `auto` requests, which return calls as generated, are left as they are.
`DARKBLOOM_QWEN_CALL_END_GUARD=0` (or `off`, `false`, `no`) turns it off; forwarded to the LaunchAgent.

### Vision constraints

- **One image per tower pass.** `EngineV2VisionTowerRun` drives the Qwen
  tower one image per call and evaluates final + DeepStack features before the
  next; peak attention memory falls from `(Σᵢ nᵢ)²` to `maxᵢ nᵢ²`. Gemma 4's
  SigLIP tower is one image per forward pass already. Each image is checked
  with `MLX.withError` right after `eval`
  (`provider-swift/Sources/ProviderCore/Inference/Vision/EngineV2VisionTowerRun.swift`).
- **Own GPU stream (Qwen 3.5 family).** The engine's steps run on the process
  default GPU stream, whose command buffers execute in submission order. On that
  stream the tower's command buffers queued behind the running rows' steps, and
  each step behind the tower's buffers submitted before it, so a busy Mac's media
  preparation took several times its idle time. A `Qwen35` wrapper (and its
  MoE subclass) runs the processor and the tower inside
  `Stream.withNewDefaultStream` (`EngineV2VisionPrefill.onMediaPrepStream`). That removes the shared queue's
  ordering; the two queues still share the GPU, memory and MLX's `evalLock`.
  Before the scope ends, every array of the submission is evaluated and the
  stream is synchronized (on a thrown exit too), which takes any error a failed
  command buffer stored on the pooled stream. A deferred vision tower's
  first-use construction draws its placeholder weights from a task-local random
  state, so no lazy split of the process-global key stays bound to the stream.
  The tower selects kernels by device, shape, dtype and settings, not by
  stream, so the embeddings are expected to be identical (measured in
  `QwenMediaPrepStreamTests`; and over 84 fresh starts on M5 Ultra and M5
  Max, for the same pixel input the tower-output hashes were identical with
  the option on and off, first use included). Families whose fused
  kernels require the default stream (`MLXProcessStreams`), and
  `PrismHadamardQwen35`, `Qwen4Exp` and `Qwen3VL`, keep the default stream. The
  Qwen 3.8 tensor-parallel owner already prepares its patches on a CPU stream
  of its own (`QwenTensorParallelMedia`). `DARKBLOOM_TTFT_MEDIA_PREP_STREAM=0`
  (or `false`, `no`, `off`) restores the shared stream.
- **Own GPU stream (Gemma 4, opt-in).** With
  `DARKBLOOM_GEMMA_MEDIA_PREP_STREAM=1` (or `on`, `true`, `yes`), a `Gemma4`
  wrapper prepares media in the same scope
  (`EngineV2VisionPrefill.preparesOnOwnStream`). Its processor resizes in Core
  Image. Its SigLIP tower and projector use stock MLX operations and one
  shapeless compiled GELU (`safeGeluApproximate`), whose trace mlx-swift keys
  by the task's stream, so the pooled stream traces its own copy; none of the
  SDK's default-stream-only fused kernels runs there. The embeddings are
  therefore expected to be identical (`GemmaMediaPrepStreamTests`; the
  weight-gated `GemmaMediaPrepStreamLiveTests` compares a production
  checkpoint's bytes). The switch changes no numerics and sits outside the
  `DARKBLOOM_GEMMA4_` prefix that complete-checkpoint identities fold in, so
  setting it moves no model's checkpoint namespace. It stays off until that
  identity and its first-token effect are measured on M5 hardware, and the
  shared switch's off values turn it off too.
- **N² budget.** `N_max = floor(sqrt(maxBufferLength / (headFactor ×
  attentionElementBytes)))` with `attentionElementBytes = 2`,
  `fusedAttentionHeadDims = {64, 80, 128}` (`headFactor = 1` when fused-eligible,
  else `numHeads`); `DARKBLOOM_VISION_MAX_TOWER_PATCHES` is a lower-only ceiling
  (`provider-swift/Sources/ProviderCore/Inference/Vision/VisionTowerBudget.swift`).
- **Media caps** (`provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift`):
  `maxImagePixels` 100 Mpx, `maxRequestImagePixels` 384 Mpx,
  `maxMediaDecodedBytes` 25 MiB, `maxVideoDurationSeconds` 600,
  `maxImagesPerRequest` 16 (per model through `imageCap(forModel:)`: 64 for the
  four Qwen3VL-family builds and for Inkling 2 Mini, 24 for Gemma 4 26B;
  `DARKBLOOM_MAX_IMAGES_PER_REQUEST` sets one cap for every model),
  `maxVideosPerRequest` 8, `maxRequestVideoFramePixels` 384 Mpx;
  `decodeOverheadFactor = 4`. Past 16 images a Qwen build's request shares an
  image budget of 16 x 1,048,576 px among its images (`modelImageBudget`,
  `imagePixelTarget`; never below 262,144 px an image): `buildUserInput` sets
  `UserInput.Processing.maxPixels` to the share, and the processor sizes each
  image to it in its one resize, so the request has at most 16,384 visual tokens.
  Inkling 2 Mini has no image budget: it takes one visual token per 40x40 px of
  the image as sent (a side above 4,096 px is scaled down), so the 384 Mpx
  request cap bounds its 64 images to about 240K visual tokens.
  The pixel caps still count source pixels.
- **Media decoded outside the process.** ImageIO decodes JPEG, PNG, WebP,
  GIF, BMP, TIFF and JPEG 2000 inside the provider process
  (`InProcessImageTypes` in
  `libs/darkbloom-cluster/Sources/DarkbloomClusterProtocol/InProcessImageTypes.swift`;
  pinned by `InProcessImageDecodeTests`). HEIC and AVIF frames, and every
  H.264 or HEVC video frame, decode in VideoToolbox's decoder service
  (`com.apple.coremedia.videodecoder`, `VTDecoderXPCService`). That holds for
  `AVAssetReader` and for `VTDecompressionSession` with software or hardware
  decoding requested, and macOS has no public in-process video decoder.
  Reading the type, an image header or a video container stays in process. A
  process reaches that service by name through the bootstrap port its launcher
  chose, so release builds still decode these types there. That is an accepted
  residual (`docs/threat-model.yaml`, T-063). It depends on the bootstrap-port
  residual (T-064), for which no Developer ID control exists today. Every
  generic decode site asks `InProcessImageTypes.refusal(for:)` before decoding
  any raster:
  `MediaIngest.decodeImageData`, the Qwen pair leader's and MiMo's
  encoded-media admission, and, in the cluster runtime,
  `QwenMediaDecoding.image` and `GLM5NextTensorParallelMedia.image`. Today it
  refuses nothing in any build (`refusesOtherTypesInReleaseBuilds` is off).
  Turned on, a release build would refuse an image ImageIO recognises no type
  in as `imageDecodeFailed` (`invalid_media`), and any other type as
  `unsupportedMedia` (`unsupported_media`) with fixed text. Video would need its
  own refusal. Nemotron Super's decoder already accepts only JPEG, PNG, WebP,
  GIF and BMP, and the GLM pair's still-image path accepts only PNG. Observed on
  macOS 27 (26A428): the fixture and a scratch program read
  `launchctl print pid/<own pid>` after decoding; no other process was
  inspected.
- **Inline video formats.** `MediaIngest.decodeVideo` decides by the bytes,
  not the `data:` media type: MP4 or QuickTime bytes are opened under any
  label (`video/mov`, `video/x-m4v`, `application/octet-stream`, a `codecs`
  parameter or none; a coordinator release carrying darkbloom-platform #1038
  also rewrites such a label to `data:video/mp4;base64,` or
  `data:video/quicktime;base64,` unless switched off). The payload must be
  base64, marked by a lower-case `;base64` parameter (as `dataFromDataURI`
  reads it, so `;BASE64` is refused); anything else is `malformedDataURI`. Bytes
  that `MemoryBackedVideoAsset` refuses and that do not start with an ISO BMFF
  atom (`startsWithISOBMFFAtom`: WebM, Matroska, MPEG streams, AVI, Ogg,
  anything else) are `MediaError.unsupportedMedia`, failure code
  `unsupported_media` (415 at the coordinator; the local API answers 400 with
  its fixed message); a damaged ISO BMFF file, or an empty payload, stays
  `malformedDataURI`, `invalid_media` (400). Nemotron Super's binding still
  admits only the two canonical labels before it calls `decodeVideo`.
- **Qwen video.** `Qwen3VLProcessor` follows Transformers' `Qwen3VLVideoProcessor`
  (`libs/mlx-swift-lm/Libraries/MLXVLM/Models/Qwen3VL.swift`,
  `Qwen4ExpVideoPreparation`): frames sampled at 2 FPS (at least 4, the reference's
  frame indices over the track's shown span, read at their presentation times so a
  clip trimmed without re-encoding, a late start or gap (an empty edit; a time in it
  moves to the nearer shown frame, which slots may then share) and a long clip need no
  full decode; a variable-rate clip is sampled evenly in time), one resize per clip so
  that frames × height × width stays within the clip's pixel budget, and per frame
  pair a `<t.t seconds>` label and its own `<|vision_start|>…<|vision_end|>` block.
  M-RoPE positions each block as a `t = 1` grid, as the reference's `get_rope_index`
  does (`QwenVL.positionVideoGrids`). Per-model caps
  (`provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest+VideoBudget.swift`):
  the four Qwen builds (`EigenLabs/Qwen3.8-27B-4bit-mtp`, `Qwen3.5-9B`,
  `qwen3.5-35b-a3b`, `qwen3.6-35b-a3b-vl-mtp-mxfp8`) and Qwen4-35B-A3B's IDs (whose
  `Qwen4ExpProcessor` reads `processing.video`; `DARKBLOOM_QWEN4_VIDEO_BUDGET=0` keeps its
  checkpoint's sampling) sample up to 32 frames a clip,
  and a request's clips share 4,096 visual tokens (one per 32×32 px of a frame pair;
  no frame above a still image's 1,280). `DARKBLOOM_QWEN_VIDEO_MAX_FRAMES` (1–64) and
  `DARKBLOOM_QWEN_VIDEO_MAX_TOKENS` (256–16,384) replace them. Other Qwen3VL-processor
  models keep 8 frames and about 1,024 tokens. A clip the coordinator condensed to K
  keyframes plays them at 1 FPS, so its labels count keyframes, not source seconds.
  Geometry and track failures are the processor's 400s (`clientFault(for:)`); a
  template the tokenizer does not decode and re-encode unchanged expands in token
  space. The tower runs once per clip and attends within each frame pair, so the N²
  gate admits one pair's patches (`EngineV2VisionPrefill.qwenPerVideoVisionFeatures`).
  The pair's Qwen media contract (`Qwen3VLMediaProcessor.policyID`, one span per clip)
  keeps the earlier layout: 8 frames of at most 512², one block, no timestamps.
  The image budget's share (`UserInput.Processing.maxPixels`, past 16 images) sizes
  only the request's images; its clips keep their video budget
  (`UserInput.Processing.video`, set in `EngineV2VisionPrefill`).
- **Media memory gate.** The scheduler's `VisionMemoryGate` reserves a media
  request's decode memory and its KV (1,024 tokens per image; a Qwen request
  past its image budget at most the budget's 16,384, or 256 an image once an
  override above 64 images floors the share, plus a quarter,
  `projectedImageTokens`; a native Qwen4 image is charged its own visual tokens
  from its header size through the loaded processor's resize plus two delimiters,
  `Qwen4ImageReservation`, `DARKBLOOM_QWEN4_IMAGE_GEOMETRY_RESERVATION=0` restoring
  the flat charge) before any decode. A reservation that doesn't fit is refused as a retryable 503 with
  the reason `media_memory_unavailable`, as MiMo's media reservation is, so
  the coordinator sends the request elsewhere without a capacity strike or a
  budget clamp.
- **A failed video or audio reader decodes again once.** An `AVAssetReader` can
  fail on a valid clip. When a reader pass of the GLM 5.3, MiMo V2.6, Qwen4 or
  Nemotron Super video decoder, or of the MiMo V2.6 audiovisual decoder's audio
  track (LPCM or AAC), ends in a state other than `.completed`, the decoder
  keeps the track's medium, the reader status and the domain and code of its
  error chain (`VideoReaderFailure`) and decodes again with a new reader over
  the same in-memory asset (`VideoReaderRetry`; the Super frame reader replaces
  its reader once and decodes from the first frame again). A second success
  gives the same frames or samples. A second failure with an AVFoundation or
  VideoToolbox decoder, hardware or interruption code
  (`VideoReaderFailure.isTransient`) refuses as a retryable 503 (failure code
  `capacity`, error reason `media_memory_unavailable`), so the coordinator can
  send the request to another provider. The reason is health-neutral at the
  coordinator: the re-route counts toward its three capacity refusals, but the
  provider gets no capacity strike and no budget clamp.
  Any other second failure is the media's `invalid_media` 400. Each failed pass
  emits a WARN `engine_health` event, operation `video_reader_failed` for a
  video track and `audio_reader_failed` for an audio track, with `retrying`,
  `transient`, `reader_status` and `reader_error` (codes only)
  (`libs/mlx-swift-lm/Libraries/MLXLMCommon/VideoReaderFailure.swift`,
  `provider-swift/Sources/ProviderCore/Inference/Vision/VideoReaderFailureReport.swift`).
- Vision requests never stage SSD blocks and get no deadline projection; VLM
  slots require a backend that honors span masks. The current paged cache
  satisfies that structural gate; supported vision serving still requires its
  own regression checks before paged default promotion ([`prefix-cache.md`](prefix-cache.md)).
  `DARKBLOOM_ENGINE_V2_VLM_PARITY_CHECK` gates the load-time parity prefill
  between MLXVLM's inline text model and the extracted MLXLLM target
  (`provider-swift/Sources/ProviderCore/Inference/Vision/EngineV2VLMTextExtraction.swift`).

### Paged runtime type failures

Paged writes validate actual projected K/V dtypes against the pool's observed
native contract. `CBv2PagedKVWriteValidation` latches the first mismatch across
that pool and prevents later cache reads or writes from extending the failed
graph. `EngineLoopV2.checkedModelForward` checks the latch before evaluating
or sampling the result. Failure synchronizes submitted work, restores valid
write fences, and retires affected rows and recurrent/MTP aliases before their
request reservations return; cursor rollback alone cannot repair an overwritten
window. The diagnostic contains only layer and dtype metadata
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedKVWriteValidation.swift`,
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/EngineLoopV2.swift`).
The [runtime validation report](../reports/2026-09-05-paged-runtime-dtype.md)
records tiny-model correctness and remaining release gates.

### Supported `model_type`s and quantization

| `model_type` | Family | Notes |
|---|---|---|
| `gpt_oss` | GPT-OSS | Harmony tool format; a bf16 checkpoint keeps bf16 activations and native K/V on every layer, because the expert SwiGLU clamps with scalar bounds that take the activation dtype (`libs/mlx-swift-lm/Libraries/MLXLLM/Models/GPTOSS+Experts.swift`, `swiglu`); historical complete checkpoints [default on for exact `gpt-oss-20b`](prefix-cache.md#kv-layouts); native contiguous and paged paths require observed dtype/capability gates; measured activation floor ([`hardware-support.md`](hardware-support.md)) |
| `gemma4` | Gemma 4 VLM wrapper | Served through its text tower + vision prefill; historical complete SSD is text-only and requires loaded capability and observed native types |
| `gemma4_text` | Gemma 4 text target | Assistant checkpoints share the prefix; never advertised |
| `diffusion_gemma` | Native DiffusionGemma wrapper | Committed-block generation with native image/video-frame processing; see the [native adapter and qualification boundaries](native-block-inference.md) |
| `qwen3_5` | Dense Qwen 3.5/3.8, recurrent state | Embedded MTP head; complete streamed SSD checkpoints on native contiguous or segmented paged KV; explicit paging requires observed native types; resident bank is opt-in |
| `qwen3_5_moe` | Qwen 3.5/3.6 MoE, recurrent state | Same complete-checkpoint and segmented-native paging gates as dense Qwen |
| `qwen3_vl_moe` | Qwen3-VL MoE wrapper | Served via CBv2 adapter + vision prefill; paged KV supports its positioned wrapper attention. Prefix reuse, compiled decode, packed prefill and MTP capabilities remain disabled. |
| `qwen4_moe`, `qwen4_moe_text` | Qwen4-35B-A3B | The native Qwen4 stack (as `qwen4_exp`) with its own media geometry, effort levels, prompts from the SDK's segment-wise `Qwen4ChatEncoder` through the tokenizer bridge (`LocalTokenizerLoader`; `DARKBLOOM_QWEN4_NATIVE_ENCODER=0` restores the compat template), reserved-token mask and resident-by-default n-gram table (a loaded model logs its residency against its quote, `ModelContainerLoading`). The SDK's kill switches reach an installed service at their restoring value; kernel switches keep reviewed serving profiles, capacity switches drop them ([kill switches](../reference/configuration.md#native-qwen4-kill-switches-in-the-service)). Identity, quotes and limits are in the [support reference](../reference/qwen4-35b-a3b-support.md) |
| `qwen4_exp`, `qwen4_exp_text` | Native Flash-Next candidate | Native QSA/GDN/HC/MoE with SSD PLE, retained embedded MTP, qualified image/video processing and identity-bound complete prefix state. Exact identity, capability limits and qualification are in the [support reference](../reference/qwen4-next-support.md) |
| `inkling2_loop` | Inkling 2 Mini | Native looped target (`Inkling2Model`, `Inkling2VLM`) on paged KV only, with a 48-slot cache, still-image input, Transformers-filter template, effort table, later system messages rendered in place as user turns when `DARKBLOOM_INKLING_LATER_SYSTEM_AS_USER=1` (`Inkling2PromptContract.normalizeSystemMessages`; off by default), its own output channels (`Inkling2OutputChannels`) and a separate DSpark drafter; see the [provider contract reference](../reference/inkling2-mini-support.md) |
| `nemotron_h` | Nemotron 3.5 Lightning | Advertisement is limited to `EngineV2SupportedModels.isNemotron35ListingModelID`, not every checkpoint sharing this type. Native Mamba/MoE/attention target; `nemotron35LightningModelID` is target-only and `nemotron35LightningMTPModelID` retains the embedded head. Listing eligibility is not registry publication or performance qualification |

Quantization is detected by name, in order: `4bit`|`q4`|`int4` → `4bit`;
`8bit`|`q8`|`int8` → `8bit`; `3bit`|`q3` → `3bit`; `bf16`; `fp16`|`f16`; else
`quantize_config.json` `bits`; else `nil`
(`provider-swift/Sources/ProviderCore/Models/ModelScanner+Discovery.swift`,
`detectQuantization`). Weight precision is independent of live KV and checkpoint
precision. `EngineV2KVQuantizationPolicy` defaults to native live execution and
separately requests balanced checkpoint storage (native for `nemotron_h`). Native `auto` backend selection
is unchanged; storage compression never forces paging. Eligible native paged
and contiguous checkpoints encode older attention rows and restore into native
state, preserving exact recent and recurrent/auxiliary state. Older reconstructed
rows remain lossy. On the paged backend Gemma 4's two assistant-access rows stay
native whenever an assistant is configured for the slot, attached or not
(`EngineV2KVQuantizationPolicy.gemmaAssistantAccessExpected`;
`DARKBLOOM_GEMMA_NATIVE_ROWS_BEFORE_ASSISTANT=0` restores the attached-only
rule with MTP left on). That rule,
effective native fallback and the unchanged opt-in live packed path are
described in the
[precision architecture](kv-cache-quantization.md); controls are in the
[CLI reference](../provider/cli-reference.md#providertoml-keys-read-by-the-cli).
Admission prices actual live/native destination owners rather than a disk
compression ratio. Memory sizing
(native Qwen4's validated loading envelope, fallback padding and the load gate) is in
[`hardware-support.md`](hardware-support.md).

Explicit live-packed slots reuse durable prefixes only through the complete packed
checkpoint contract, which preserves the coded rows and original-precision
tail. Their legacy resident blocks and attention-only native tensor snapshots
are disabled. DiffusionGemma's packed prefix codec remains unqualified, so its
quantized slots report `unsupported_layout` and retain no resident or SSD prefix
payloads. Generation continues with packed KV; selecting `native` preserves the
existing native prefix policy.

### Native MiMo V2.6 candidate

The native `mimo_v2` path is distinct from Qwen, older MiMo Flash and a
separately packaged DFlash assistant. It preserves unequal K/V widths, hybrid
full/sliding attention, partial RoPE, trained sinks, native value scaling and
sigmoid MoE routing. The embedded three-head MTP assistant consumes target
post-final-norm features; it does not chain one predictor head's output into
the next. See the [SDK implementation map](https://github.com/Layr-Labs/mlx-swift-lm/blob/3fd4944c3b3ee5cb45c5cbfac8805876332d3a29/docs/mimo-v26/README.md).

`MiMoV26ServingLoad.inspect` validates the source-bound serial load plan.
Discovery quotes that same full main LOAD request plus the ordinary installed
audio-sidecar request through
`provider-swift/Sources/ProviderCore/Models/MiMo/MiMoV26DiscoveryLoadFootprint.swift`
(`estimate`). The quote validates a closed payload inventory without loading
tensors or authenticating weight payloads. It preserves legacy scanner pricing
when the native inventory cannot be validated; it never replaces actual load
reservations, native source authentication or post-load KV checks.
Before Standalone native allocation, `MiMoV26DiscoveryLoadFootprint.isCurrent`
revalidates a declared quote against the same main-plus-sidecar inventory without
requiring Qwen's SSD-offload field. Foreign families, positive SSD discounts and
underpriced or incomplete declared inventories refuse. A legacy nil declaration
is not allocation authority: the native caller still admits, claims and rechecks
the actual fresh load requests (`StandaloneServer.prepareAndPublishNativeMiMo`
and `buildNativeMiMoCandidate` in
`provider-swift/Sources/ProviderCore/Server/MiMo/StandaloneServer+NativeMiMo.swift`).
`MiMoV26NativeLoadTransaction` retains actual construction tasks, container,
engine, bridge and consumer leases before publication. A stopped generation
cannot publish a late load. Retirement joins real SDK/native, bridge and
consumer completion before detaching aliases and settling the existing permit.
Standalone CLI preloading precedes listener startup. Starting the listener keeps
healthy published owners in their existing open generation; incomplete or closing
loads refuse. A closed generation still requires all prior owners to retire before
the registry can reopen it (`reopenNativeMiMoLifecycleForStart` in the same file).
A required-completion fault retains actual owners and prevents new work or
speculative reclamation; a timeout, zero counter or logical settlement is not
physical release. The optional shared-manager residency ticket follows that
same lifetime and is not memory admission authority.

Ordinary serving installs the selected audio-tokenizer sidecar before publishing
the model, even when the first request is text-only. Its indexed downsampling
stage is registered as a one-element module array so the checkpoint's `.0.weight`
path installs through strict SDK loading. The target-only benchmark does not
install this sidecar; its success alone cannot validate ordinary multimodal
startup (`MiMoV26OrdinaryServingPolicy` and `makeNativeMiMoBundle`).

Managed vision prepares each temporal grid separately and synchronously
evaluates every transformer block through the existing native-work owner
(`MiMoV26VisionTower.forwardBounded`, `MiMoV26MultimodalProcessor.admitted`).
The reservation includes the largest frame/block working set plus all retained
decoded inputs, patches and features (`MiMoV26VisionWorkingSet.frameBytes`,
`MiMoV26ManagedVisualCommitment`). It does not multiply peak attention memory
by the full tower depth or video length. Codec weights, target KV and the
process OS/activation reserves remain separately enforced.

On the default Metal stream, MiMo's validated 64-wide attention heads use a
fused kernel. The vision quote counts live projection, rotary, MLP and mask
buffers without inventing a full per-head score matrix. Other head geometries,
wider local windows and CPU/custom streams retain the conservative full-score
quote. The synchronous engine scope keeps quoting and execution together.
Owned audio preparation also completes every encoder block and RVQ codebook
step; its scratch quote uses the original padded groups, actual tile length,
retained mels/features and real causal masks. Codec-load accounting and the
global activation reserve are separate from these request workspaces.
After each successful checked evaluation, the native owner retires completed
scratch-array registrations. It retains the preparation owner and loan until
the request's real retirement; a failed evaluation retains all fault roots.
This prevents the ownership registry from keeping every old layer output alive.

A refused media reservation maps to the typed `media_memory_unavailable`
reason (`MiMoV26EncodedMediaIngress.outwardFailure`), and so does an audio or
video reader that failed twice with a transient decoder fault. It leaves a
healthy text engine and its routing budget available. Failed required native completion
still retains and quarantines the actual owner; it is not reclassified as a
recoverable media refusal.

```mermaid
flowchart LR
  A[Validated source and load permit] --> B[Owned native construction]
  B --> C[Exact engine and bridge contract]
  C --> D[Publication generation check]
  D --> E[Request-local rows and consumers]
  E --> F[Native completion and consumer joins]
  F --> G[Detach aliases then settle permits]
  E --> H[Required completion failure]
  H --> I[Retain owners and refuse new work]
```

| Boundary | Implemented contract | Source |
|---|---|---|
| Entry point | Dedicated native factory and managed benchmark; generic TokenIterator is refused | `libs/mlx-swift-lm/Libraries/MLXVLM/Models/MiMo/MiMoV26ModelFactory.swift` (`MiMoV26FactoryError.nativeCBv2Required`); `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+BenchmarkLoading.swift` (`loadNativeMiMoBenchmarkSession`) |
| MTP | Embedded heads requested by default under `auto`, subject to real native inventory/owner/budget validation; explicit `off` or process kill switch disables them. Exact rectangular verification is the default; `DARKBLOOM_MIMO_RECTANGULAR_VERIFY=0` selects serial target ([configuration](../reference/configuration.md#native-mimo-v26-candidate)) | `provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift` (`MTPMode.enablesMTP`); `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2SlotFactory+Native.swift` (`nativeMiMoVerificationMode`) |
| Media | Explicit decoded visual/audio profiles bind the real processor/codec, load generation and reservation; media requests stay target-only even when a text assistant is installed | `libs/mlx-swift-lm/Libraries/MLXVLM/Models/MiMo/MiMoV26LoadedModel.swift`; `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/MiMo/MiMoV26ServingLoad.swift` |
| Prefix | [Exact MiMo identities default to SSD reuse](prefix-cache.md#mimo-complete-state); sampled and greedy text requests both write checkpoints (the head records history for requests that cannot speculate); text-only COMPLETE checkpoints bind the exact store, observed dtypes, assistant codec, process owner and loaded validator; async store work participates in retirement | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/MiMo/EngineV2SlotFactory+MiMoPrefix.swift` (`prepareNativeMiMoPrefix`); `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/CBv2NativeCompletePrefixWork.swift` |
| Native paging / generic fast paths | Separate opt-in target-only or explicit serial-MTP paging binds the actual asymmetric pool, bank and process owner. Authenticated text-prefix composition restores target pages and assistant state before publication; rectangular verification and paged media remain refused. Generic prefix reuse, compiled decode and packed-prefill flags remain disabled | `libs/mlx-swift-lm/Libraries/MLXVLM/Models/MiMo/MiMoV26NativePagedProducer.swift` (`makeNativePagedExecutionResources`); `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2SlotFactory+Native.swift` (`makeNativeMiMoBundle`) |
| Fast prefill | Native-rounded NAX attention and admitted query-block grouping default on where eligible. The provider budgets fixed workspace for all configured concurrent requests, target rings, the watermark and minimum KV allowance before choosing a larger solo-text stripe. Unaffordable candidates retain a narrower or ungrouped profile; actual request charges and explicit overrides remain intact. Runtime and matched-speed qualification remain separate | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/MiMo/MiMoV26PrefillProfile.swift`; `libs/mlx-swift-lm/Libraries/MLXLMCommon/Models/MiMo/MiMoV26PrefillMemoryBudget.swift`; [SDK policy](https://github.com/Layr-Labs/mlx-swift-lm/blob/3fd4944c3b3ee5cb45c5cbfac8805876332d3a29/docs/mimo-v26/FAST-PREFILL-POLICY.md) |
| Public availability | Exact `mimo_v2` is admitted by the ordinary allowlist; normal callers select bounded visual/audio policies through MiMoV26OrdinaryServingPolicy. This does not create a catalog entry or qualify all endpoints | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2SupportedModels.swift` (`isSupported`); `provider-swift/Sources/ProviderCore/ProviderLoop+ModelLoading.swift`; `provider-swift/Sources/ProviderCore/Server/StandaloneServer.swift` |

The native contiguous and paged factories use the same artifact-bound serving
policy as generic backends:
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+ServingPolicy.swift`
(`productionServingPolicy`). Coordinator and standalone native load paths retain
the verified artifact identity independently of SSD cache eligibility. The
resolved scheduler width drives bridge admission and reported capacity; explicit
operator caps, benchmark construction, and assistant-ineligible qualification
remain distinct. This integration does not add a reviewed MiMo performance
profile or change native load, ownership, paging or memory admission safeguards.

A retained MiMo fault quarantines the registry's native owners; it does not
overwrite unrelated resident slots' own health or routing states.
`ProviderLoop.hasNativeMiMoOwner` follows actual containers and retained/retiring
ownership, not model-name heuristics. `nativeMiMoRefusesRequest` leaves existing
non-native residents subject to their normal retirement, request and KV gates.
`EngineV2Bridge.canSubmitWithNativeOwner` applies the same ownership distinction
at both submission boundaries, so a healthy advertised peer actually reaches
its own engine. Native bridges still require their real serving transaction.
Cold loads and allocator reclamation remain process-fenced; aggregate capacity
reports zero `freeForLoadGb` and `loadUsableGb` while that fence applies. No
retained ownership or memory credit is released by this routing distinction.

Typed media support does not grant encoded audiovisual/container support,
speech output, coordinator audio routing or media-prefix reuse. Complete
target+assistant prefix adoption, encrypted restart, paging and composed
lifecycle/API qualification are separate gates; a helper or component result
does not certify them. `input_audio` remains excluded from text-only cache
planning and is not treated as vision.

MiMo encoded audio accepts RIFF/WAVE integer PCM8/16/24/32 and IEEE Float32,
mono or stereo, at 8–192 kHz. The transport decoder converts interleaved samples
to planar Float channels and preserves the source rate; the existing native
frontend resamples each channel to 24 kHz before averaging channels. PCM8 is
unsigned and centered at 128. Float32 signed zero and finite values are preserved.
Byte, frame, channel, sample-rate and working-memory limits are checked before
allocation. Provider admission counts every channel's decoded samples and
bounds the possible 8-to-24-kHz expansion; the native plan charges the actual
resampling geometry. MP3/compressed audio and WAVE_FORMAT_EXTENSIBLE are not
accepted by this WAV path. A single AAC track in MP4/MOV is decompressed to
bounded Float PCM at its source rate/channels by `MiMoV26EncodedAACAudio`; the
native frontend then resamples and mixes. The decoder honors one container trim,
including AAC priming, and validates contiguous output timing and the complete
presented sample count. Multiple tracks, gaps and retiming remain refused.

Native MiMo preserves original function-tool schemas across model-blind provider
and local Chat ingress. `MiMoV26ToolEvidence` captures typed declarations beside
`ChatTemplateControls`; after the loaded model resolves to exact `mimo_v2`,
`restoring` replaces normalized tools before tool-choice preparation in serving,
provider-body tokenization, prompt recount and benchmark rendering. Typeless
enums and Boolean property schemas consequently reach the native template with
their original values. Other model families keep their existing normalization.

Capture shares `InboundChatNormalization.isRepresentableTool` with ingress
repair: entries with a function object or string name are retained for SDK
decoding, while unrepresentable hosted entries follow the existing fallback.
Malformed retained declarations fail. Client-supplied reserved schema metadata
is rejected before tool-choice handling, including `none`; restoring original
schemas grants no tool, media or memory-admission bypass. The bounded raw-control
refusal capsule remains separate from the typed tool declarations.

Sources: `provider-swift/Sources/ProviderCore/Inference/Prompting/MiMo/MiMoV26ToolEvidence.swift`
(`MiMoV26ToolEvidence.restoring`),
`provider-swift/Sources/ProviderCore/Inference/Prompting/ProviderPromptContractPipeline.swift`
(`tokenizeProviderBody`),
`provider-swift/Sources/ProviderCore/ProviderLoop+InboundDecode.swift`
(`promptTokenFloor`) and
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+BenchmarkPrompt.swift`
(`benchmarkPrompt`). See the [schema regression procedure](../developer/mimo-prompt-fixtures.md#tool-schema-ingress-regressions)
for the public fixture boundary.

MiMo accepts the Boolean `chat_template_kwargs.thinking` alias used by OpenRouter.
`reasoning.enabled` takes precedence, followed by top-level `enable_thinking`,
kwargs `enable_thinking`, then kwargs `thinking`. Every supplied value is type
checked, including shadowed aliases. `MiMoV26TemplateFix` and the coordinator's
`mimo_v26::additional_context` implement the same normalization. Existing
reasoning history remains intact; this alias adds no granular effort or
reasoning-budget support.

MiMo tool results pair with their calls by `tool_call_id` only. The pinned
template renders a result's content but never its `name` or ID, so
`MiMoV26TemplateFix.normalizeHistory` keeps a result's `name` unchanged and does
not compare it with the call's function. It reorders a complete parallel result
batch into call order. A result without a pending call, a repeated result, and a
call left unanswered before the next non-tool message or the end of history are
refused with 400 `invalid_request`. The coordinator's
[`mimo_v26::normalize_history`](https://github.com/Layr-Labs/darkbloom-platform/blob/4b048a0edb1596df055aa27db494fc4df0474a1e/coordinator/promptsidecar/src/mimo_v26.rs)
still compares the name. For such a request it returns no exact prompt plan,
and the coordinator dispatches the request without one.

Encoded MiMo visual ingress passes the existing transport ceiling
`MediaIngest.maxMediaDecodedBytes` to the SDK decoder's `maximumEncodedBytes`.
`MiMoV26EncodedMediaIngress.decode` enforces the same bounded input contract
before ImageIO parsing or AVFoundation asset reads; SDK callers without a
separate ceiling default to their declared working-byte limit. Raster/frame
and owned-reservation checks remain additional gates.

In 0.9.13, native MiMo's decode charge is **retained owners and RGB results +
the largest sequential decode transient**. `MiMoV26MediaDecodeMemory` sums
retained bytes and takes the maximum scratch from the SDK's
`MiMoV26VisualDecodeMemory`. Images retain 12 bytes/pixel (planar Float RGB) and
allow 20 bytes/pixel + 1 MiB scratch. Video retains only sampled Float RGB,
encoded ownership and bounded frame/control metadata; its transient is one
32 bytes/pixel + 1 MiB allowance, not that amount times every source frame.
ImageIO and each AVAssetReader iteration drain an autorelease pool. Video BGRA
is read directly under a read-only buffer lock, with actual row-stride checks,
into the retained Float output. No extra Data/CGImage/CFData raster chain is made.
A 300-frame 1080p clip sampled to 20 frames consequently needs about 0.53 GiB
of visual decode allowance, excluding encoded bytes, rather than about 19 GiB.

Native preparation also uses the actual pixel working-byte calculation shared
with `MiMoV26Pixels.prepare`, rather than reserving
`limits.pixels.maximumWorkingBytes` (a ceiling that can approach physical RAM).
The maximum actual pixel workload remains charged alongside conservative
retained decoded/patch/feature amounts. Vision work uses the largest temporal
grid/block workspace, with the fused-kernel or conservative full-score path
described above; completed frames and layers do not multiply that workspace.
Allocator node rounding and retained outputs remain charged.

This is application-owned decode accounting, not a claimed bound on private
AVFoundation codec pools. The same process ledger, system headroom, activation
reserve, native feature/KV charge, limits and ownership-until-retirement gates
remain mandatory. Pixel preprocessing separately prices every retained RGB
input and output patch. Base64 transport size is not used as KV tokens; its
bounded encoded owners/copies remain charged before decoding. Audio and
unsupported representation policies are unchanged.

The SDK's `MemoryBackedVideoAsset` derives both its resource-loader type and
in-memory URL suffix from the validated container. QuickTime uses `.mov`, MP4
uses `.mp4`; neither path writes the payload to disk. AVFoundation also consults
the suffix: a mismatched `.mp4` URL can hide valid QuickTime PCM tracks, causing
an audio-bearing clip to appear silent despite the correct type hint. The
container bytes, audio samples and frame sampling policy remain unchanged.

Valid ready zero-sample/zero-payload AV reader markers do not count as video
frames. The decoder bounds them independently, includes their metadata allowance
in the immutable working-byte quote, and intersects that allowance with a reused
caller's limit. Payload-bearing, unready or retimed markers remain typed refusals;
real-frame limits and native sampling/timestamps are unchanged.

Joint contiguous text-prefix/media issuance shares the real process/store/model
ownership contract: text can use complete checkpoints, while media remains
noncacheable and target-only. This does not enable media-prefix reuse or the
separate paged profile. The [composed SDK component record](https://github.com/Layr-Labs/mlx-swift-lm/blob/3fd4944c3b3ee5cb45c5cbfac8805876332d3a29/docs/mimo-v26/qualified-composition-20260928.md)
identifies selected executed checks and the still-open full-artifact gates.

The newer serial-paged-prefix composition retains the real encrypted store on
the existing paged process owner. Cancellation captures engine and execution IDs
before a real-store closing veto; a nil-store fallback retains the same uncached
owner. These source paths have prepared regression tests and remain unqualified
until their actual native, encrypted-restart and lifecycle runs complete.

This source candidate does not register a catalog model, change context or
hardware limits, or activate a release. Defaults and opt-in spellings are in
the [MiMo configuration reference](../reference/configuration.md#native-mimo-v26-candidate);
qualification requirements and numerical boundaries are in the
[SDK qualification contract](https://github.com/Layr-Labs/mlx-swift-lm/blob/3fd4944c3b3ee5cb45c5cbfac8805876332d3a29/docs/mimo-v26/qualification.md).

### Native Flash-Next ownership and admission

Native Qwen4 bounds assistant catch-up to2048tokens by default and initializes
an unprimed head from the trusted carry consistently across cold and restored
target histories. Already-primed caches are preserved. Eligible singleton sparse requests read only selected paged KV rows,
binding up to17 segments per pass, with the existing ordered attention math.
The exact switches, explicit zero rollback and numerical/ownership tests live
in `libs/mlx-swift-lm/docs/qwen4/qualification.md`. Target weights, native
architecture and the target's prefill chunk policy remain unchanged; assistant
proposals and their cost must be qualified separately from committed outputs.

`ModelContainerLoading.factorySelection` selects the native VLM factory for the
canonical Qwen4 artifact with validated vision geometry and explicit
`language_model_only=false`; text-only declarations retain the native text factory.
Both preserve the checkpoint config. The model owns its PLE
directory lease; `CheckpointWeightLoadFiltering` removes learned-table and
unserved vision arrays before evaluation. Failed load and normal unload release
the same owned external resources
(`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/ModelContainerLoading.swift`,
`loadContainer`, `releaseExternalResources`). The shared
`ModelMediaPolicy.advertisesMedia` keeps scanner/template/loader media policy
consistent (`provider-swift/Sources/ProviderCoreFoundation/ModelMediaPolicy.swift`).

The registry and legacy serving IDs share exact native policies through
`provider-swift/Sources/ProviderCoreFoundation/Qwen4ModelIdentity.swift`.
HF source/download identifiers are not substituted for the registry ID, and
the developer-only model-path override remains limited to the legacy ID.

The slot factory passes native context (or an explicitly lower operator limit)
into the bridge; the generic bridge does not impose a second Qwen-sized cap
on this or other model families. Coordinator admission owns SLA policy, while
provider context and physical-memory checks remain mandatory.
`EngineV2Bridge.submitTokenized` cuts the output reservation to what the prompt
leaves of the context and refuses a prompt that fills it
(`promptExceedsContext`), with overflow-safe arithmetic, before cache probes or
tickets. Both refusals (`promptExceedsContext`, and `advertisedContextExceeded`
for an invalid reservation) are 400s through both submission overloads and the
shared HTTP mapper; cache hits cannot bypass them. On the coordinator relay a
prompt that fills one Mac's window is sent as a cluster pair sends the same
bound (`DistributedRequestRefusal.contextLengthExceeded`): failure code
`capacity`, error reason `request_exceeds_context`, so the coordinator answers
its uptime-neutral 429 `oversized_request` for both (`ContextRefusalAsPair`,
`DARKBLOOM_CONTEXT_REFUSAL_AS_PAIR`, on by default; TESTAUDIT PE-1). Before, it
was `invalid_request` / `client_error`, a generic 400. Like the pair's, the
frame carries no refusal reason and no token counts. The local API keeps its
400 `context_length_exceeded`. `advertisedContextExceeded`, which on one Mac
only a negative output reaches, stays a client error. `0` restores
`invalid_request` / `client_error`.
The [candidate reference](../reference/qwen4-next-support.md) owns the
identity, configuration and qualification boundary.

Local Chat/Responses cache usage is request-owned in
`MultiModelBatchSchedulerEngine.streamChatCompletion`; forwarding waits for the
engine's accounting rather than borrowing another request's signal. The local
connection cancellation registration reaches the owned upstream row and is
removed when forwarding ends (`makeEventStream`;
`provider-swift/Sources/ProviderCore/Server/LocalRequestCancellation.swift`).
The close callback observes complete connection closure. Legal half-close and
real cache-enabled cancellation/readmission remain runtime qualification gates.

### Coordinator-serving native channels

Coordinator requests construct `MultiModelBatchSchedulerEngine` inside
`provider-swift/Sources/ProviderCore/ProviderLoop+InferenceHandler.swift`
(`handleInferenceRequest`). Native Nemotron output passes through
`NativeToolStreamRouter` and the SDK's typed `.parsed` event, so tool arguments
are not reparsed as reasoning markers. `MLXOpenAIService.streamChatCompletionFrames`
serializes SSE frames; the provider encrypts and sends them back over the
coordinator connection. This integration does not start a local HTTP endpoint
or change consumer/OpenRouter routing.

### Cluster member registration

A member whose saved setup carries a cluster approval registers the roster and
the plan both members derive from their saved setups
(`provider-swift/Sources/ProviderCore/Coordinator/NativePairMemberRoster.swift`).
The plan names its generation mode and that mode's layer cuts
(`provider-swift/Sources/ProviderCore/Protocol/ClusterRosterRegistration.swift`,
`ClusterPlan.cutCount`): none for `tensor_parallel_v1`, where every member holds
a share of every layer, and one fewer than the members otherwise, as the
coordinator requires. A setup with unequal tensor-parallel shares is refused at
registration, because the provider does not encode the plan's
`tensor_parallel_shares` yet: a plan without them is an equal split to the
coordinator. So a cluster served through Darkbloom is planned with equal shares
only (`ClusterPlacementPolicy.equalTensorShares`, which
`ClusterPlacementFlow.decide` sets for the coordinator scope: the guided setup,
the plans it forwards and the service's re-plans after an update or a memory
refusal), and a local cluster keeps the faster unequal split. Each Mac's check
of a cluster approval refuses one beside unequal shares
(`ClusterApprovalAttachment.attachment`;
[coordinator-paired member](../reference/configuration.md#coordinator-paired-member)).
Under a model approval, which names no build, the plan also carries
the member's own runtime block (`ClusterPlan.runtime`: worker, capability,
resource policy and profile from its saved setup,
`DistributedInstalledNativeStart.runtimeBlock`), so both members must run the
same runtime to register the same plan; the start must carry that block
([model approvals](../reference/configuration.md#model-approvals)). For a
cluster that serves through Darkbloom, the onboarding's start
line says it serves its owner's requests, and public requests where Darkbloom
has qualified the model and split
(`provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterOnboardingFlow.swift`);
the coordinator decides each public placement.

### Two-Mac cluster stages (experimental)

The registered `EigenLabs/Ternary-Bonsai-2-9B-MLX-2bit` revision
`2026-10-15-base-r2` has its own Prism pipeline row. Its 32 layers admit
whole-interval cuts 4 through 28; pipeline, compact decode and phase split
retain F32 activations and the artifact's 4096-wide Hadamard blocks. The 27B
pack retains its 1024-wide blocks. Configuration, manifest and canonical text
inventory hashes bind each row before loading; mixed or unsupported blocks
and a transform file that disagrees with the declaration fail closed. Neither
Prism row declares tensor parallelism or an inline speculative head. Sources:
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Metadata/QwenDenseRegisteredSpecification.swift`
(`QwenDenseRegisteredSpecification`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Prism/QwenPrismHadamardStage.swift`
(`QwenPrismHadamardSource`). This implementation still requires the installed
worker's numerical and hardware qualification before a pair-serving grant.

The Bonsai 9B qualification request and prompt catalogs bind the same exact
manifest and runtime identity. `PromptTokenizer` verifies the three tokenizer
files before encoding the artifact's existing Qwen wrapper; `QualificationRequest`
selects this row's profile, cuts and Prism arithmetic switches. Its declared
context is cut by the worker protocol limits in `QualificationLimits`, and
`PairBatchCancellation` applies the Qwen pipeline lane retirement contract.
These control-only catalogs live in `libs/darkbloom-cluster-worker/Sources/`;
request construction does not establish a numerical or hardware qualification.

A paired cluster splits one model across Macs joined by Thunderbolt 5. Each Mac
runs a rank: a `darkbloom-cluster-worker` process started by that Mac's own
installed owner, driven over the owner-authenticated link control channel, with
activations and KV hand-offs crossing the cable only on the encrypted,
authenticated data plane (JACCL over RDMA). Before it reads its data-plane or
prefix-SSD key, a request or a weight, the worker applies start-up hardening and
exits 1 if it cannot (`WorkerMain`, `libs/darkbloom-process-hardening/`); its
native build links a fixed 8 MiB main-thread stack, independent of the limit it
is started with (`build-native-worker.sh`, `scripts/check-fixed-stack.sh`). A
release-signed worker then applies the release serving gate the serving CLI
shares (`WorkerServingGate`, `ProcessServingGate`): before it reads its
data-plane credential, any other key or a request (a rank, and the GLM
calibration and quotation commands), it exits 1 if it was started with an exception
handler that could be sent its task port or rewrite its registers (or cannot
say), or if `ProcessIntegrity` reports a problem (traced, translated, not held
to a hardened-runtime signature, debuggable, not slid, or modified by another
process); unread facts refuse. Before each request starts, and before each step
of a continuous batch, it checks again that no other process has modified it
(`TASK_EXTMOD_INFO`) and that nothing traces it; if either changed, the
coordinator fails the active requests, releases the model and the worker exits.
The worker is always compiled with the release configuration, so "release" is
the signature the kernel holds it to: team `SLDQ2GJ6TL`
(`ProcessIntegrity.teamIdentifier`, `csops(CS_OPS_TEAMID)`). A signed provider
starts only a worker with its own leaf certificate (see
[launched cluster children](#launched-cluster-children-run-the-verified-executable)),
so every worker of a release provider enforces; an ad hoc local build only
reports the facts in its startup record. Apple's platform restrictions are not
part of the worker's gate: the provider that owns it requires them before it
serves, and the release lane checks the signed worker reports them. The `--describe-runtime` and
`--uptime-nanoseconds` commands read no key and are not gated; the per-request
check runs only for a rank. The
stage runtimes reuse the CBv2
engine: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/` hosts each
stage's KV pool (`CBv2StageKVHost`, at the single-Mac live precision, see
[cluster stage KV precision](#cluster-stage-kv-precision); the prefill mirror is on
only for one-request hosts) on the paged chain of
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedLayerCache.swift`
(pinned to the paged-engine branch; the mirror refuses quantized KV layers).
Both ranks keep and look up prompt prefixes only under the request's own
partition, its cache switch and tenant, which its reservation carries from the
leader ([tenant partitions](prefix-cache.md#cluster-prefix-tenant-partitions)).
Placement is derived at run time from both Macs' device profiles, measured
speed records and the model's own configuration
(`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/`); a pair serves a
model only on the chip and numerics classes its qualification records granted
(`libs/darkbloom-cluster-worker/`). Provider-side membership, onboarding,
pairing, model provisioning, control leadership and the installed session live
in `provider-swift/Sources/ProviderCore/Inference/Distributed/`. The user
procedure is [two Macs as one provider](../provider/two-mac-cluster.md):
`darkbloom cluster` on each Mac, pick a model, done. The onboarding
(`Onboarding/ClusterOnboardingFlow.swift`, pure; `ClusterOnboardingLive.swift`)
shows the adopted plan as one deployment line (`ClusterOnboardingDeployment`:
the plan's mode in words, each Mac's layers or tensor-parallel share), lists
the choices that fit in free memory first and measures the fit again before
the start, and never offers a model whose pair-serving grant refuses the pair.
Two Macs on different Darkbloom versions (`ClusterOnboardingVersionSplit`,
from the other Mac's published `pairUpdate.running`) end a start at once and
are the status line's reason; versions compare as semantic versions, DevNet
builds (`0.10.13-dev.branch.N`) included (`ClusterOnboardingVersionSplit.order`,
which the joined Mac's "different builds" lines use too through
`ClusterOnboardingLeaderStep.isOlder`). That reason outranks the pair's 15-min
line (`ClusterPairWatch.line`, `ClusterPairSummary.startedButNotRunningLine`):
a split never clears by itself.
A copy or download of the chosen model shows its progress on the console's
live line (`ClusterOnboardingDriver.move`, `ClusterOnboardingProgress.live`),
laid out by `TransferProgressLine` through `ClusterTransferReports`; a
transcript without a live line keeps only the reports
`TransferProgressLine.takeLogLine` marks and the lines for the record.
Each Mac that receives a model is judged by its disk as `ClusterDiskSpace`
counts it (`ClusterModelStore.diskSpace` in `Onboarding/ClusterModelProvisioning.swift`):
the volume's available capacity, or `statfs`'s free blocks when that is not
read, with `ClusterModelProvisioning.reserveBytes` kept free. macOS's
important-usage capacity adds space it could purge (local snapshots, files
iCloud keeps elsewhere) and may never free: on an M3 Ultra it read 256.6 GB
with 54.1 GB free, and the list offered a 172.9 GB download (2026-11-03). That
space is never counted. The refusal names it only when it alone would make room
(`ClusterModelProvisioning.diskShortWords`). The plan (`ClusterModelProvisioning.plan`),
the receiving Mac's cluster service (`ClusterModelReceiver.begin`) and the
setup report each Mac sends (`ClusterSetupReport.modelStoreFreeBytes`,
`modelStorePurgeableBytes`) use these figures. A choice a Mac has no room for
carries `ClusterOnboardingProvisionOffer.fitsOnDisk` false and is listed last,
ending "not enough free disk". A clone from the product's store takes no new
blocks and is not checked.
Its restart line reads FileVault with `fdesetup isactive`
(`OnboardingLive.fileVaultOn`): five seconds, then SIGTERM and two more, and no
answer reads as unknown. The exit comes from `ProcessExitObserver`, which does not run the calling thread's run loop.
A Mac hashes its worker again only when the worker's size, modification time
or inode moved (`LiveContext.workerSHA256`), in 4 MiB reads that each release
their buffer before the next.
After a Darkbloom update changes a Mac's worker digest, the control leader's
cluster service re-plans and re-adopts the same model by itself
(`ClusterService.checkForUpdate`, `ClusterOnboardingUpdate`), once both Macs
answer with the same worker build (`ClusterOnboardingUpdate.oneBuild`): the
[pair's coordinated update](../provider/cluster-always-on.md#the-pairs-coordinated-update)
restarts the two Macs seconds apart, and a plan made while one still runs the
other build would fail and wait 600 s. It acts only once the other Mac confirmed
the leader's claim (the Mac back first may have taken control meanwhile), and a
failure, of its stop too, keeps the pair's saved start
([planned cluster stop ordering](#planned-cluster-stop-ordering)). On a pair that serves only on the leader's local
API, `darkbloom update` restarts each Mac's cluster service at once (`ClusterPairUpdateCycle.Part.localOnly`), so a
restart can end this re-plan after its stop: the re-plan marks the setup record from just before its stop until it
ends (`ClusterSetupRecord.updateReplan`), and the service's next run drops the mark and puts the saved start back
when the mark is under an hour old, this Mac still holds the control claim
(`followsPeer`, not the onboarding's role), the start is still cleared and no stop was counted since
(`ClusterService.resumeInterruptedUpdateReplan`; `darkbloom stop` while the pair is down and `releaseForSingleMac`
drop it first, `forgetInterruptedUpdateReplan`). `DARKBLOOM_CLUSTER_LOCAL_UPDATE_RESTART=0` turns both off. Any other
pair's coordinated update also installs before it restarts the services, so the old leader service's check could find
the new workers on disk and begin a re-plan that the restart then ended, the start cleared (seen on a DevNet pair
during an update): while this Mac's update has drained or is restarting into a release this process doesn't run, its
progress rewritten within `ClusterPairUpdate.progressStaleSeconds`, the check waits
(`ClusterUpdateReplanGuard.holdsReplan`, on a local-only pair too; the service after the restart re-plans) and says so
once per wait in the service log (`ClusterUpdateReplanGuard.holdLine`: "this Mac's update to … restarts the cluster
service next …"), and every re-plan writes the same mark, which the next run resumes.
`DARKBLOOM_CLUSTER_UPDATE_REPLAN_GUARD=0` turns off that wait on any pair, and the mark on a pair that isn't local-only
(a local-only pair's mark stays with `DARKBLOOM_CLUSTER_LOCAL_UPDATE_RESTART`). A Mac that rolls a release back is
followed by the other
Mac to the same release ([a rollback on one Mac](../provider/cluster-always-on.md#a-rollback-on-one-mac)),
which the leader then plans the same way. A model change of
a serving cluster (`m`, or `darkbloom cluster local <model>`) plans the same way:
its list was priced while the running parts held their memory, where tensor
parallel may not fit now, so once both parts stopped and both Macs gave the
memory back (`OnboardingLive.awaitReleased`) it plans again and adopts the
chosen model's new plan, found by its id (`OnboardingLive.localAdopt`,
`ClusterOnboardingUpdate.servableIndex`). When planning again fails, the listed
plan stands (it was priced with less memory than the Macs then have); a model
the new plan does not offer is not started, and the screen says why. The
automatic re-plan after repeated memory refusals at load adopts through the
same path (`ClusterService.noteMemoryRefusal`, `replanForMemory`). It plans with
`ClusterPlacementPolicy.freePagesFirst`: within each hardware group the
candidates whose every rank's need fits its Mac's free pages alone
(`ClusterDeviceMemory.admitsOnFreePages`) go first. A rank's live fit counts the
file cache, as the gate does on one sample at normal pressure, but the gate
withdraws that cache mid-load once the load has compressed or swapped out past
its limits, so a re-plan on the same numbers chose the refused split again
(a DevNet pair, 2026-11-15: Gemma 4 26B's 29 layers on the M5 Max, 12.8 GiB
free beside a VM, refused on 3.09 GiB free "plus no file cache"); when no
candidate fits the free pages, the order is unchanged. A wider tensor-parallel
or pipeline width replaces a free-pages fit only when it fits the free pages
too (`ClusterPlacementCandidate.keepsFreePagesFit`). It is the re-plan's
sample: the gate still decides each load, and free pages can fall while it
runs. Until the pair loads, the leading Mac's part refused for memory in that
run (its own `memory_gate_refused` incident since its start, which names a
follower's refusal too; mirrored incidents are stamped on arrival and don't
count) waits twice as long after each such
end, up to 5 minutes (`ClusterControlPartChoice.restartBackoff`,
`memoryRefused`), instead of starting every 30 s; a part of another setup (the
re-plan's new split) starts at once, from the first wait. The follower keeps
its ordinary restarts, waiting for the leader. `DARKBLOOM_CLUSTER_MEMORY_REFUSAL_REPLAN=0`
(`ClusterMemoryRefusalReplan`, `ClusterService.memoryRefusalReplan`) turns both
off. A part whose start this Mac's device journal refuses ("Unresolved
native ownership journal": an earlier owner ended before its worker was seen to
exit, as when a stop lands seconds after the pair came up) is recovered by the
service once per run of such refusals (`ClusterService.recoverRefusedJournal`):
`darkbloom cluster recover`'s own `ClusterDeviceRecovery.recover`, which clears
only when no process holds the device scope and none carries the recorded
epoch and signals nothing, then the removal of bootstrap directories no process
has bound; cleared, the part starts again at once. A save of the setup that the
journal refused (`ClusterApprovalAttachment.save`: the cluster approval's save
right after the approval step's own stop) runs the same recovery once and saves
again (`ClusterApprovalJournalRecovery`); when that recovery refused, the part's
recovery that clears the journal later replaces the leading Mac's approval note
(`ClusterJournalAutoRecover.clearedSaveNote`) and brings the next approval check
forward. `DARKBLOOM_CLUSTER_JOURNAL_AUTO_RECOVER=0` (`ClusterJournalAutoRecover`)
turns all of it off. It comes due
when a part ends, so also right after an owner's stop: once it holds the
command lock it acts only while the pair's start is still saved and this Mac's
claim is confirmed, so it never starts a pair its owner stopped. Finding the
pair stopped, it gives its 10-minute slot back, so the owner's next start is
re-planned at its next refusals. Its adoption
stops a serving pair first; from there every failure, of that stop too, puts
the saved start back (`ClusterService.restoreStart`), as the re-plan after an
update does, so a failed automatic stop never leaves the pair stopped. The stage memory
gate's two fixed margins (the admissible floor, 6 GiB, and the loading
headroom, 4 GiB, measured on 256 GiB Macs) apply on Macs with 96 GiB or more;
below that they are the same share of the observed Mac's memory, never under
2 and 1.5 GiB (`QwenDenseStageLoadPolicy.minimumAdmissibleBytes(physicalMemoryBytes:)`),
so a smaller Mac takes the share it can hold instead of none. Every load and
request is still checked against that Mac's memory at that moment. At normal
memory pressure the gate counts every file-backed page as admissible
(`QwenDenseStageLoadPolicy.decide`): the kernel drops clean file pages on
demand. The kernel's file-cache minimum and its inactive-share bound are
recorded with each decision, not applied. Pressure above normal, or more than
512 MiB compressed or 64 MiB swapped out since a load's or request's first
sample, withdraws all of it, and such a refusal stands on the gate's own
sample: the room-making pass (`QwenDenseStageLoadReclaim`) runs only at normal
pressure, for file cache the gate does not count, and with every file-backed
page counted there is none, so it does not run.

The kernel gives most of that cache back one page at a time: up to two
anonymous pages (compressed) for each file page, and only anonymous pages once
the cache is below its minimum. A load into a cache that holds mostly its own
model therefore compresses past the guard and is refused, and a restart that
read the model back into the cache was refused again (MiMo on two 128 GB Macs,
680 refused starts, 2026-11-01). So the model's own pages leave the cache
before a load reads them:

- Before this Mac's part starts, the cluster service drops the cached pages of
  the model folder's regular files and of those one folder down (MiMo's
  `audio_tokenizer/`), never through a link (`ClusterModelStore.dropCachedPages`,
  called from `ClusterService.supervise`).
- When a selected loader turns its payload reads uncached, it drops each weight
  file's cached pages through the pinned descriptor
  (`VerifiedCheckpoint.bypassTensorPayloadCache`). The MiMo, Qwen, Gemma and
  GPT-OSS pipeline and tensor-parallel loads take this path. GLM's prepared
  tensor-parallel load still reads through the cache on purpose.

Both use `msync(MS_INVALIDATE)` over a read-only shared mapping: no privileges,
and the files' bytes and identity are unchanged. After each load, or at the
failure that ended it, the worker writes one `darkbloom-load-memory-v1` line per
load gate (`QwenDenseStageLoadAdmissionSummary.logLine`): its decisions and
refusals, the rule that settled it, the numbers of the decision it rests on
(required, admissible, free, file-backed and counted bytes, the kernel's
file-cache minimum) and what was compressed and swapped out since its first
sample. These lines also carry the worker's start-up phases so far as
`phase_*_ms` fields after their own; a reader ignores keys it does not know.

Each worker start also writes one `darkbloom-owner-phases-v1` line when its
readiness is published (`WorkerOwnerPhases`). It names the rank, the epoch and
generation, the model, the mode and the stage cut, and gives each phase in
milliseconds on the uptime clock, from the end of its start-up hardening:
configuration, lease, credential
read, orphan-wired check, JACCL bootstrap attach, the runtime load and the
readiness publication. Inside the load it gives what every adapter passes
through (`ClusterLoadPhaseClock`): the JACCL group, the data-plane keying, the
link probe, the checkpoint verification (every file of the artifact hashed),
the tensor reads, the copies into MLX storage, the Qwen stage's evaluation and
GPU waits, and the rest of the load. On a pair member,
`darkbloom-pair-owner-timeline-v1` gives the provider's side of the same start:
the previous session's cancel and owner stop, the prepare, the commit, the
owner's launch and the first readiness it saw; a
`darkbloom-pair-session-heartbeat-v1` line follows each heartbeat a change of
the session's report sends. The lines are records only and carry no key.

Explicit placement requests may exceed a layout's default prompt or output
reference while remaining inside the registered family profile. Both the native
helper and provider obtain a metadata-only `ClusterPlacementRequestScope` for
that exact request, bound to the model, artifact and configuration. The provider
also compares its bounds with the pinned worker capability. The planner applies
the family's conservative every-rank charge and continues pricing per-layer
state and transients at the requested context. Missing or mismatched quotes
refuse extension; default layouts and GLM's exact adapter quotations are
unchanged. Sources: `ClusterPlacementArtifact.requestedScope` in
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Placement/ClusterPlacementArtifact.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterPlacementRequestScope.swift`,
and `ClusterPlacementFlow.decide` in
`provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementFlow.swift`.

In optional Qwen pipeline batches, decode selection uses each row's own
request sampler, including its bias, penalties, seed and output history.
`QwenResidentRuntime.selectBatchTokens` checks the complete logits matrix
before advancing any sampler. An all-greedy batch keeps the vectorized argmax
path. Qwen 3.5's batched decode frame scopes its GDN, attention, dense MLP
and readout projections to singleton matmul arithmetic. Supported ordinary
affine packed projections broadcast the weights over `[B,1,K]`, preserving
native `M=1` without repeating the weights. Floating/custom modules (including
Hadamard transforms) and routed sparse blocks use their original forward once
per row. The scope applies only to the model's ordinary CBv2 decode entry
points; singleton, prompt, speculative, Qwen4 and GLM paths keep their original
graph. Both peers bind `qwen35-row-m1` in batch load agreement v3, so an older
batch worker cannot silently join. Full-model output agreement remains an
artifact qualification requirement; projection tests alone do not establish
recurrent/attention parity or throughput
(`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35BatchDecodeProjection.swift`,
`Qwen35BatchDecodeProjection`;
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Generation/QwenLayerStageSession.swift`,
`decodeBatch`).


Nemotron Lightning's installed plain text pipeline accepts an explicit
`DARKBLOOM_CLUSTER_BATCH_LANES` width through the existing typed owner launch.
The default remains one, and speculative, compact, phase-split, tensor-parallel
and media paths do not gain lanes. The qualification driver admits only the
registered Lightning row for isolated lane cancellation. Each lane retains
the existing live memory and request-capacity gates; this source capability
is not full-artifact or paired throughput qualification. Sources:
`DistributedInstalledPlan.laneAdapters` in
`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledPlan.swift`
and `PairConfiguration.lanesRetireAlone` in
`libs/darkbloom-cluster-worker/Sources/DarkbloomClusterQualification/PairBatchCancellation.swift`.

Qwen's pipeline loop retains an outstanding token credit for each published
lane. `QwenBatchDecisionProgress` services queued control and polls answers at
step boundaries; a lane without its answer cannot run another forward. The
leader still exchanges headers and replies when no lane can advance, with
`role.none` and no model work. This lets the follower admit a joining request
while the provider's synchronous reservation is holding the queue needed to
answer an older token. The installed lane default stays one, except for a
serial-prefill Gemma 4 pipeline ([Gemma pipeline lanes](#gemma-pipeline-lanes)); multi-lane
sampling, joining and native output equivalence require separate qualification
(`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Batch/QwenBatchDecisionProgress.swift`,
`QwenResidentRuntime.leadBatch`).

If some decode rows are ready while other decode rows still owe a token
credit, `QwenBatchDecodeCoalescing` gives nearby answers up to two milliseconds
from the first partial-ready observation. This absolute scheduling window
never extends as answers arrive; an unanswered client cannot hold the other
rows indefinitely. A complete or sole live decode lane needs no clock read or
delay. Joins, prefills and retirement bypass the window, and every deferred
step still services control and exchanges a header/reply before the existing
idle backoff. Cancellation and deadline checks remain before planning. The
window changes no model arithmetic or token credit. Width and clean throughput
measurements, separate from output parity, determine its benefit
(`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Batch/QwenBatchDecodeCoalescing.swift`).

```mermaid
flowchart LR
    A["Service control and poll answers"] --> B["Retire finished lanes and plan work"]
    B --> C["Exchange header, available work and reply"]
    C --> D["Publish tokens and retain their credits"]
    D --> A
    classDef control fill:#dbeafe,stroke:#1d4ed8,color:#172554;
    classDef native fill:#dcfce7,stroke:#15803d,color:#14532d;
    class A,D control;
    class B,C native;
```

A step with no available work still exchanges control; it changes no lane's
native frontier. In the optional plain-pipeline batch loop, cancellation or a
request deadline retires that lane at a common step boundary. A forward already
announced by rank 0 completes on both ranks before either leaves it. Rank 1
reports cancellation in its reply; rank 0's next header names the cancelled
leave and both ranks validate the request and selected frontier. Batch wire
version 2 and the load agreement refuse older peers before native work.

`QwenBatchCancellation.retire` attempts every active or tentatively restored
session's cleanup, verifies closure and discards captured prefixes before
releasing that lane's charge and publishing retirement. A cleanup failure
still fails the pair; an acknowledgment never substitutes for native release.
The loop removes only the retiring lane's token credit. A start accepted but
not yet joined follows the same matched join/leave protocol, so it cannot be
withdrawn while the other rank expects it. A reservation whose start was never
accepted retains the existing withdrawal path. Duplicate cancellation shares
the worker's pending acknowledgment
(`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Batch/QwenBatchCancellation.swift`,
`QwenResidentRuntime.cancelLane`, `QwenBatchLaneBook`, `WorkerCoordinator`).

Native, installed-owner and qualification gates enable independent retirement
only for the existing Qwen-family lane adapters in plain pipeline with 2...8
lanes (installed image candidates are excluded). The default stays one, except
for a serial-prefill Gemma 4 pipeline ([Gemma pipeline lanes](#gemma-pipeline-lanes)). Other
modes retain their existing failure policy, and GLM tensor-parallel retirement
and its eight-lane default are unchanged. A cancellation racing an already
finishing lane retains the existing clean-finish linearization: native state
is closed and the coordinator reports cancellation, but a valid prompt prefix
may already have entered the cache. Multi-lane hardware cancellation and
output agreement remain separate qualification requirements
(`NativeWorkerRuntime.qwenLanesRetireAlone`,
`DistributedInstalledPlan.lanesRetireAlone`, `PairConfiguration.lanesRetireAlone`).

The installed provider, owner lease and native worker use the same locally
resolved lane count. `DistributedInstalledPlan.localOwnerConfiguration` passes
only that typed 1...8 value through the fixed local-owner launch for the leader
and link follower; coordinator-member installation carries the same value.
Unsupported modes and pipeline image profiles keep nil; model defaults are unchanged.
A malformed override resolves explicitly to one lane on both sides; absence
cannot silently restore a wider family default.
`ClusterLocalOwnerConfiguration` validates the integer before child creation and
adds only its canonical decimal spelling to the otherwise fixed environment.
No peer-supplied environment or launch argument is accepted. This prevents API
admission from offering multiple lanes while the sanitized owner child silently
falls back to one. Both workers still bind their lane count in load agreement
and refuse a disagreement before serving.

For installed tensor-parallel diagnostics, each Mac may also resolve its own
`MLX_METAL_FAST_SYNCH=0|1` into an optional boolean. The fixed owner launcher
passes its canonical binary spelling, and the native launch preserves it.
Absent or malformed values leave the worker default unchanged; non-TP modes
do not forward it. The service's arbitrary environment, peer inputs and secrets
remain excluded. A job setting alone is insufficient evidence: fresh native
startup must report `fast_synch=0 source=launcher` for a slow-fence diagnostic.

Before native initialization, `WorkerCollectiveSynchronization` gives every TP
worker MLX fast synchronization, widened Qwen TP workers included (pair
diagnostic qwen27-c40-fast1-02 at two lanes, and the installed acceptances since
c41, four lanes on c44 with rows retiring mid-cohort: no stall);
the event path below is history. The event path adds
about 230 µs to each of a round's ~140 sealed sums (a widened owner's
one-request round took 99.7 ms against 67.4 ms with fast fences), but the fast
fence still stalls widened owners: after c37 gave them fast fences, a
four-lane owner's ranks stopped meeting in the next collective right after a
row retired (c39, 2026-10-25; the same signature as c17), even with the rule
that never evaluates independent rows' collectives together. The existing runtime lane parser still determines
capacity, and invalid values refuse startup. The batch driver, tensor shards,
simultaneous rows, media and memory accounting are unchanged. A local launcher
override still wins. Exact output comparisons remain a separate release gate.

An optional local `MLX_EAGER_FENCE_COMMIT=0|1` diagnostic follows the same typed
owner/native boundaries. It keeps the existing default off and is forwarded only
for TP. `WorkerEagerFenceCommit.report` emits its explicit canonical value before
MLX initialization without changing it. In the MLX fork, enabling this choice
commits a cross-device GPU producer immediately after its fence update. It does
not change lane capacity, tensor placement, memory guards or the synchronization
default; native progress and throughput must be measured separately.

Optional Qwen batch diagnostics leave selection and scheduling unchanged.
`QwenBatchStepSummary` records decode-width and token-credit counts, emitting
one content-free summary per batch. `QwenBatchRowCapture` copies selected
native rows at six fixed output ordinals only when explicitly requested through
the qualification helper; raw rows, request identities and frontier hashes stay
in the separately named private directory. Its bounded output is diagnostic
evidence, not a change to the normal final-row contract or the near-tie rule
(`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Batch/QwenBatchDiagnostics.swift`).

## Invariants

1. Only `model_type`s accepted by `EngineV2SupportedModels.isSupported` are
   advertised or loaded; an unsupported load request fails the advertised-set
   guard (404) — `EngineV2SupportedModels.swift`.
2. A request is admitted to a contiguous slot only after
   `prompt + maxTokens` bytes are reserved in `GlobalKVCacheBudget`; a second
   reservation failure throws `token_budget_exhausted` before any stream exists
   (a nonthrowing caller gets it in-band) —
   `EngineV2Bridge+Submission.swift` (`submitTokenized`).
3. Every request carries a first-content deadline anchored at frame receipt and
   checked before submit; the budget value is the coordinator's, not a provider
   constant — `CoordinatorClientTypes.swift` (`FirstContentDeadline`).
4. No request outlives its leases: 120 s admission / prefill-progress /
   decode-progress / backpressure leases and a 30 s step timeout —
   `EngineLoopV2.swift` (`CBv2EngineLoopConfig`).
5. Tool parser and tool-choice strategy are resolved before submit —
   `MultiModelBatchSchedulerEngine.swift` (`ServerToolParser.resolve`).
6. `CBv2RequestTiming` contains numerics only — `CBv2Contracts.swift`.
7. MTP is fail-open to target-only decode: artifact resolution failure or
   `DARKBLOOM_CBV2_MTP` off never refuses a load — `EngineV2SlotFactory+MTP.swift`,
   `MTPContractsV2.swift` (`envEnabled`).
8. Default prompt geometry never widens the largest schedulable chunk or a
   bidirectional media chunk: the wide plain chunk equals Gemma 4's former
   stripe, and block-bearing requests keep the SDK chunk — `EngineV2Factory+Configuration.swift`
   (`usesWidePrefillChunk`, `prefillGeometry`), `SchedulerV2.swift`
   (`prefillChunkCap`).
9. A Gemma 4 block chunk never exceeds the `maxPrefillChunk` its windowed
   rings hold, although a chunk that starts at a block covers the whole block
   and submit validation bounds blocks only by the step budget:
   `Gemma4Processor` gives every image and video frame its own
   `boi`/`eoi`-delimited block of `image_seq_length` or
   `video_processor.max_soft_tokens` soft tokens (280 and 70 by default; the
   vision family's largest image budget is 1,120). The default 2,048-token
   chunk covers that, and a chunk override that leaves `max(chunk, stripe)`
   below 1,120 tokens is raised to 1,120. A step budget below 1,120 is raised
   to 1,120 as well, because submit validation refuses a block longer than the
   step budget —
   `libs/mlx-swift-lm/Libraries/MLXVLM/Models/Gemma4.swift` (`Gemma4Processor`),
   `MultimodalV2.swift` (`CBv2MultimodalPlan.validate`),
   `EngineV2Factory+Configuration.swift` (`gemma4MaximumMediaBlockTokens`,
   `prefillGeometry`).
10. A coordinator request refused as a client error, before its inference task
   or while its prompt is prepared, writes exactly one fixed public log line
   naming a closed `InferenceRefusalReason` and a private line pairing it with
   the request ID, never request text; the refusal's `inference_error` frame
   carries the same reason as `refusal_reason` and its fixed sentence as
   `refusal_message`, with its `error` text unchanged (`InferenceFailure.refusal`,
   set by the handler's `reject` and by `sanitizedInferenceFailure` for an
   `invalid_request` failure). Prompt-time reasons ride on the typed error
   (`MultiModelBatchSchedulerEngineError.invalidToolPayload`'s `refusal`, or the
   error case), never on its message —
   `provider-swift/Sources/ProviderCore/ProviderLoop+InferenceHandler.swift`
   (`handleInferenceRequest`),
   `provider-swift/Sources/ProviderCore/Inference/Engine/InferenceFailure.swift`
   (`InferenceFailureLogger`),
   `provider-swift/Sources/ProviderCore/Inference/Engine/InferenceRefusalReason.swift`
   (`init(promptRefusal:)`). The lines are listed in the
   [CLI reference](../provider/cli-reference.md#refusal-lines).

## Failure modes

| Symptom | Cause | Where |
|---|---|---|
| `token_budget_exhausted: duplicate request ID` | Request id already live on the bridge | `EngineV2Bridge+Submission.swift` |
| `token_budget_exhausted: … shared KV budget has no headroom` | Two failed `GlobalKVCacheBudget` reservations; thrown before any stream exists (in-band to a nonthrowing caller) | `EngineV2Bridge+Submission.swift` |
| `token_budget_exhausted: …` from engine admission | On one Mac, a request the engine's own admission can never hold (a paged slot's only memory gate, `EngineV2.requireRequestCanEverFit`); thrown before any stream exists, so a streamed local request gets 503 (in-band to a nonthrowing caller) | `EngineV2Bridge+Submission.swift` (`submitTokenized`) |
| `capacityExhausted(needed: …, available: …)` from the engine (503 `capacity`, `token_budget_exhausted`) | A request's paged pages could not be reserved when its step was built, for example a drafter's private pool; retryable capacity, never an untyped generation failure | `provider-swift/Sources/ProviderCore/Inference/Engine/Scheduler/MultiModelBatchSchedulerEngineError.swift` (`fromSchedulerMessage`) |
| `PreContentDeadlineFailure.deadlineUnreachable` | First-content budget spent before submit or during prefill projection | `CoordinatorClientTypes.swift`, `EngineV2Bridge+Submission.swift`, `EngineV2Bridge+Admission.swift` |
| Request cancelled by lease | No admission/prefill/decode progress within 120 s, or a step over 30 s. On this Mac's API a streamed request's head waits for its admission (`holdHeadUntilAdmitted`), so a queued request that waits out the admission lease gets the memory 503 before any SSE header, as does one a paged pool keeps full through its requeues; one that isn't streamed gets the same words | `EngineLoopV2.swift`; `EngineV2Bridge+Events.swift`; `EngineV2Bridge+HeadHold.swift` |
| `promptExceedsContext` (400; on the coordinator relay `capacity` / `request_exceeds_context`, as a pair's) | The prompt alone fills the slot's window (its advertised context, else its model's); a larger output is cut, never refused | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Submission.swift` (`submitTokenized`) |
| `advertisedContextExceeded` (400) | Candidate output reservation is negative or overflows; with the output cut to the window, nothing larger reaches it on one Mac | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Submission.swift` (`submitTokenized`); `provider-swift/Sources/ProviderCore/ProviderLoop+ErrorMapping.swift` (`sanitizedInferenceFailure`) |
| `unsupportedReasoningEffort` (400; on the local API `invalid_reasoning_effort`) | A model that reasons received an effort that is none of `none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max` ([reasoning effort](#reasoning-effort)) | `provider-swift/Sources/ProviderCore/Inference/Prompting/ReasoningEffort.swift` (`ReasoningEffortPolicy.validate`); `provider-swift/Sources/ProviderCore/Server/StandaloneServer+HTTP.swift` (`CORSResponder`) |
| `conflictingReasoningEfforts` (400; on the local API `invalid_reasoning_effort`, `param` naming both fields) | Nemotron 3.5 Super received `reasoning_effort` and `reasoning.effort` that differ ([reasoning effort](#reasoning-effort)) | `provider-swift/Sources/ProviderCore/Inference/Prompting/NemotronSuperPromptContract.swift` (`controls(body:)`); `provider-swift/Sources/ProviderCore/Server/NemotronSuperLocalImageHTTP.swift` (`SuperHTTPErrors.map`); `provider-swift/Sources/ProviderCore/Server/StandaloneServer+HTTP.swift` (`CORSResponder`) |
| Model dropped from advertised set | Unsupported `model_type` | `EngineV2SupportedModels.swift` |
| Model advertised, capacity quotes rejected with reason `template` | Scan-time render check failed (`template_render_ok = false`) | `TemplateRenderCheck.swift`, `provider-swift/Sources/ProviderCore/Coordinator/CapacityQuoteEngine.swift` (`reject(.template)`) |
| Image rejected | Over `MediaIngest` caps or over the N² tower budget | `MediaIngest.swift`, `VisionTowerBudget.swift` |
| `video_reader_failed` or `audio_reader_failed` WARN event, `retrying: true`, and the request served | A video or audio reader pass failed and the second pass decoded the track; `reader_error` names the reader's error codes | `libs/mlx-swift-lm/Libraries/MLXLMCommon/VideoReaderFailure.swift` (`VideoReaderRetry`), `VideoReaderFailureReport.swift` |
| Video refused after two `video_reader_failed` or `audio_reader_failed` events (503 `capacity` with `media_memory_unavailable`, or 400 `invalid_media`) | Both reader passes failed: 503 for a transient decoder, hardware or interruption code, 400 otherwise | `EngineV2VisionPrefill.swift` (`clientFault(for:)`, `constructionRefusal(for:mediaKind:)`), `EngineV2GLM5NextMediaPrefill.swift` (`glm5NextInputError`), `MiMoV26EncodedMediaIngress.swift` (`outwardFailure`), `NemotronSuperLocalImageHTTP.swift` (`SuperHTTPErrors.map`) |
| Nemotron Super video refused with 503 `capacity` (`media_memory_unavailable`) and no `video_reader_failed` event | The wait on the decoder outlasted `decodeAllowance` (wall time; a slow or loaded Mac), `NemotronSuperVideoDecode.Failure.decodeAllowanceSpent` | `NemotronSuperVideoDecode.swift` (`decodeAllowance`, `SerialReader.earlyEnd`), `NemotronSuperLocalImageHTTP.swift` (`SuperHTTPErrors.map`) |
| `missingUserQuery` (400) | Qwen 3.5/3.6/3.8 or Bonsai 2 history with no user turn beyond `<tool_response>` wrappers | `provider-swift/Sources/ProviderCore/Inference/Prompting/Qwen35TemplateFixes.swift` (`validateUserQuery`) |
| `Inference failure: invalid request (<reason>)` in `darkbloom logs` (400) | The sealed request, its body decode or the model's native controls refused it before the inference task, or a prompt policy or engine admission refused it while its prompt was prepared; the reason is the closed [refusal line](../provider/cli-reference.md#refusal-lines) | `provider-swift/Sources/ProviderCore/Inference/Engine/InferenceRefusalReason.swift` (`InferenceRefusalReason`, `init(promptRefusal:)`); `provider-swift/Sources/ProviderCore/Inference/Prompting/ProviderPromptContractPipeline.swift` (`nativeControlsRefusal`) |
| Load refused: `pagedUnavailable` (503) | Explicit `engine_v2_kv_backend = paged` and the paged pool/kernels failed | `EngineV2Factory+BackendPreparation.swift` — see [`prefix-cache.md`](prefix-cache.md) |
| Cold load refused with the ordinary slot (503) or insufficient-memory error although an idle model is resident | That slot holds an unexpired Autopilot placement hold: held slots are excluded from eviction (`ProviderLoop.evictableModelSlots`, `autopilotHoldsModel`) and their weights get no `free_for_load_gb` reclaim credit (`autopilotHeldWeightBytes`); the refusal's `Not evictable:` list names it with the hold's UTC expiry; see [Autopilot placements](model-autopilot.md#placements-after-an-operation) | `provider-swift/Sources/ProviderCore/Autopilot/ProviderLoop+AutopilotPlacement.swift`, `provider-swift/Sources/ProviderCore/ProviderLoop+EvictionExclusions.swift` |
| Load refused (503), or a running load ends before it installs a slot | An [add-on hold](addon-hold.md) is active: no load takes the load gate, and one already running stops at its next check (after hashing, after the weight load or before install; the managed Super and native MiMo loads before their weights and at publication) | `provider-swift/Sources/ProviderCore/Addon/ProviderLoop+AddonHold.swift` (`addonHoldLoadRefusal`), `provider-swift/Sources/ProviderCore/ProviderLoop+ModelLoading.swift` (`ensureModelLoaded`), `provider-swift/Sources/ProviderCore/MiMo/ProviderLoop+NativeMiMo.swift` (`requireNativeMiMoPublication`) |
| Slot flagged wedged | No engine progress for `suspectStallSeconds = 10`; a two-Mac pair only once a request is 40 s past its own first-token allowance | `WedgeMonitor.swift` |
| A pair's request ends mid-generation with 503 or a `request_exceeds_node_budget` error chunk; both workers keep serving, and their logs show `darkbloom-stage-abort-v1` | A pipeline stage's running memory check refused it; both ranks ended that request alone ([a pipeline stage's memory refusal](#a-pipeline-stages-memory-refusal-ends-that-request-alone)) | `QwenStageAbort.swift`, `WorkerCoordinator.swift`, `DistributedPipeExecutionOwner.swift` |
| Provider exits with `Trace/BPT trap: 5`; its log shows `[metal::Device] Unable to build metal library from source` | MLX compiled a Metal kernel at runtime and the compile failed. mlx-swift builds MLX's JIT kernel path, and the release metallib holds no NAX attention kernels, so on M5 GPUs fused attention compiles on the Mac when a shape is first used; MLX throws on a failed compile and the Swift error handler stops the process. 0.10.2 failed this way for full attention with head dim 256 or 512 and at least 1,024 query tokens (`attention_nax_dsplit`), fixed in 0.10.3. Check an MLX pin change that touches `jit_kernels.cpp` or the NAX kernels on an M5 with a long Gemma 4 or Qwen prompt | `libs/mlx-swift/Source/Cmlx/mlx/mlx/backend/metal/jit_kernels.cpp`, `device.cpp` (`build_library_`) |
| Provider crashes in a loop on a pre-release macOS 27.2 build (for example 26B5091g); the crash report shows a call to address 0 | The build was made with SDK 27.2 and compares Dates with `>=` or `<=`. SDK 27.2 back-deploys these two operators: Swift 6.4.2 calls them through weak Foundation imports behind an OS version check. These macOS builds pass the check but do not export the symbols. DevNet build `0.10.6-dev.branch.87` crashed this way. The cluster service's timed checks (memory replan, member sync, update and approval checks, part restart backoff, supervision wait, model manifest repair retry and deadline) compare with `timeIntervalSince(_:)` and keep the same thresholds. `scripts/check-date-comparisons.py` (the `Provider Tests` gate and Release Integrity) refuses the pattern in shipped source. To fix a hit, write `a.timeIntervalSince(b) >= 0` for `a >= b` and `a.timeIntervalSince(b) <= 0` for `a <= b`; `<`, `>` and `==` are safe. The release lane runs `scripts/check-provider-weak-imports.py` on the built binaries. A failure means a binary still imports `Date.>=` or `Date.<=`; the check names the calling functions. See the [build guide](../developer/build.md#sdk-27-release-builds-and-caches) | `provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterService.swift`, `provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterModelProvisioningStore.swift`; `scripts/check-date-comparisons.py`, `scripts/check-provider-weak-imports.py` |
| A Mac's provider or cluster service grows by tens of KB for each saved setup or parse of `provider.toml`, for example while a paired leader keeps sending setups | Built with TOMLKit 0.6.0, which never freed a parsed table: saving a setup the other Mac sent parses `provider.toml` again, and so does every reader that does not reuse a remembered text. The provider now builds the copy in `libs/TOMLKit`, which frees each tree once nothing refers to it ([vendored TOMLKit](../developer/build.md#vendored-tomlkit)) | `libs/TOMLKit/Sources/TOMLKit/TOMLNodeOwner.swift` (`TOMLNodeOwner`); `provider-swift/Sources/ProviderCore/Config/ClusterConfigurationProviderStore.swift` (`updatingProviderData`) |

## Code map

Folders under `provider-swift/Sources/ProviderCore/Inference/` separate
responsibilities within the existing `ProviderCore` target. SwiftPM discovers
these sources recursively (`provider-swift/Package.swift`, `package`).

| Folder | Responsibility and entry points |
|---|---|
| `Engine` | Runtime registration and slot lifetime (`EngineV2Runtime`, `ProviderEngineBundle`); `Bridge` owns request admission, submission and completion (`EngineV2Bridge`), `Factory` constructs slots (`EngineV2SlotFactory`), and `Scheduler` adapts the multi-model engine (`MultiModelBatchSchedulerEngine`). |
| `Memory` | Process and KV budgets, allocation ownership and memory telemetry (`ProcessMemoryLedger`, `GlobalKVCacheBudget`). |
| `PrefixCache` | Reuse policy, identity, receipts and routing evidence (`PrefixCachePolicy`, `ResidentPrefixCacheEvidence`). Encrypted storage stays in `provider-swift/Sources/ProviderCore/KVCacheSSD/`. |
| `MTP` | Assistant loading, verification policy and activation (`ProductionProviderMTPAssistantLoader` in `MTP/EngineV2MTPAssistant.swift`, `MTPAutomaticVerificationPolicy`). |
| `Prompting` | Request normalization, templates and tokenization (`ProviderPromptContractPipeline`). |
| `Tools` | Schema normalization and constrained generation (`ToolSchemaNormalization`, `ToolConstraintFactory`). |
| `Streaming` | Reasoning/tool output routing, logprobs and usage (`NativeToolStreamRouter`, `StreamedGenerationUsage` in `Streaming/UsageAccounting.swift`). |
| `Vision` | Media decoding, feature preparation and memory gates (`MediaIngest`, `VisionMemoryGate`). |
| `Distributed` | Two-Mac cluster (experimental): onboarding, pairing, link control, model provisioning, derived control leadership and failover, installed sessions and diagnostics (`ClusterService`, `ClusterControlNode`, `ClusterModelProvisionResponder`). |

| Concern | File / symbol |
|---|---|
| Bridge submit path | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Submission.swift` (`submitTokenized`) |
| Calibration scheduling | `provider-swift/Sources/ProviderCore/ProviderLoop+ModelCalibration.swift` (`refreshModelCalibration`); `provider-swift/Sources/ProviderCore/ProviderLoop+StartupPreload.swift` (`finishStartupPreload`); `provider-swift/Sources/ProviderCore/ProviderLoop+Serve.swift` (`run`); `provider-swift/Sources/ProviderCore/ProviderLoop+ModelLoading.swift` (`finishModelLoad`); `provider-swift/Sources/ProviderCore/MiMo/ProviderLoop+NativeMiMo.swift` (`finishNativeMiMoSlotPublication`) |
| Calibration plan and retry gates | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+ModelCalibration.swift` (`startModelCalibrationIfNeeded`, `runModelCalibration`); `provider-swift/Sources/ProviderCore/Inference/Performance/ModelCalibrationPolicy.swift` (`startup`, `bootstrap`, `maintenance`) |
| Calibration evidence and foreground priority | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EnginePerformanceMeasurements.swift` (`EnginePerformanceMeasurements`); `provider-swift/Sources/ProviderCore/Inference/Performance/IdleCalibrationCoordinator.swift` (`startIfIdle`, `beginForeground`) |
| Per-cell evidence publication | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+RateObservations.swift` (`recordRateObservation`, `applyRateObservation`); `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+ModelCalibrationRequests.swift` (`runModelCalibrationCell`) |
| Request identity | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Identity.swift` (`normalizedRequestId`, `mintEngineRequestId`) |
| Admission and resizing | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Admission.swift` (`firstTokenDeadlineAdmission`); `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Resizing.swift` (`updateKVBytesCapacity`) |
| Cancellation and completion | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Lifecycle.swift` (`cancel`, `shutdown`); `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Events.swift` (`runPump`, `finishAndEmit`) |
| Me first: an owner's request waiting in the queue | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+OwnerWait.swift` (`watchOwnerWait`, `hasAdmitted(darkbloomRequest:)`, `MeFirstOwnerRequest`, `MeFirstDarkbloomRequest`); `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+QueueState.swift` (`queueState(of:)`, which a held head reads too); `provider-swift/Sources/ProviderCore/ProviderLoop+MeFirst.swift` (`giveWayToOwner`); `provider-swift/Sources/ProviderCore/Inference/Engine/InferenceCancellation.swift` (`claimOutput`, `giveWay`): Darkbloom work still queued gives way ([owner pause](owner-pause.md#when-the-owners-request-waits)) |
| The owner's request waiting for memory running requests hold | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+OwnerMemoryWait.swift` (`OwnerMemoryWait`, `OwnerMemoryQueue`, `submittingOwnerRequest`, `ownerMemoryRefusal`): a local-API request (`OwnerMemoryWait.current`, bound by `MultiModelBatchSchedulerEngine.ownerMemoryWait`) refused before the engine took it, for memory the slot would hold idle, waits in arrival order and tries again when a request on the slot retires (`noteOwnerMemoryReleased`) or each second, as long as it takes unless `DARKBLOOM_LOCAL_MEMORY_WAIT_SECONDS` or the request's `X-Darkbloom-Max-Wait` (`OwnerMemoryWait.requestLimit`, bound by `LocalChatUploadResponder`) names a bound (`effectiveLimit`), its pair budgets starting after the wait. The engine's end of one it queued and never admitted (a held head's `headHoldLeaseExpired`, `headHoldKVExhausted`) waits the same way and submits it again, at the back of the engine's queue; the owner's request is held until admission streamed or not, and a bound reached while it is still queued cancels it there (`holdHeadUntilAdmitted(until:)`); never a coordinator request (refused at once, as before), nor one the local router would pass on (`LocalRouter.waitsHereForMemory`). Busy or too large is read from the refusal and the slot (`ownerMemoryRefusal`): a contiguous slot's shared budget against the bytes it refused (`OwnerMemoryAttempt`), a native block engine's figures against its whole capacity (it gives the same figures for busy and never-fits). With me first on, each refusal it waits after calls `MeFirstOwnerRequest.makeRoom`. On a pair it also carries no first-token allowance (`OwnerMemoryWait.waitsForFirstToken`, `DARKBLOOM_LOCAL_FIRST_TOKEN_WAIT`; the bridge skips `DistributedFirstTokenBudgetPolicy` for it, so neither the distributed engine's `prefill_stall` nor `cluster local`'s HTTP content timer fires): only its request deadline bounds its wait for a first token, and that deadline is the worker protocol's hour (`DistributedCBv2Engine.ownerRequestTimeout`, through `deadlineContext(requestTimeout:)`, `submitAwaitingQueue(requestTimeout:)` and each rank's reservation in `DistributedPipeExecutionOwner`), not the setup's request timeout. A retried Qwen pair media admission waits for its own generation's retirement (`DistributedQwenMediaLifetime.requireNativeRetirement`). Nemotron Super's local engines keep their own admission and don't bind it |
| A local request at its overall deadline | `provider-swift/Sources/ProviderCore/Server/LocalDeadlineAnswer.swift` (`LocalDeadlineOutcome`): the local router binds one per request it answers here (`LocalRouter.answerHere`), else `CORSResponder` does; `MultiModelBatchSchedulerEngine` (and Nemotron Super's local route, `NemotronSuperLocalImageHTTP`) marks it when the engine ends the request at its safety ceiling (`InferenceTerminalCause.safetyDeadline`, also a pair's request deadline) or its legacy total wall (`request exceeded Ns deadline`). Not streamed: `CORSResponder` answers 503 with `Retry-After` in `LocalMemoryRefusal.deadline`, code `capacity_busy`, whatever error ended it (`deadlineResponse`); streamed: `CORSResponder` rewrites the failure event of any SSE body it returns (`answeringBusy`: a chat or completions chunk, a Responses `response.failed`); `cluster local`: `DistributedHTTPEventStream.deadlineFailureFrame`. The router never passes such a request on. Coordinator requests have no outcome and keep their typed terminal |
| A local request's head, held until admission | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+HeadHold.swift` (`holdHeadUntilAdmitted`, `recordHeadHoldRefusal`, `LocalHeadHold`): a streamed request's, and the owner's first submission streamed or not (`holdsOwnerHead`). The engine's end before admission is the hold's refusal: the owner's request waits and is submitted again (the new attempt reuses the request id and usage signal, so it first waits for the earlier attempt's pump task, cleanup included, then resets the signal, `EngineV2RequestUsageSignal.awaitEarlierAttempt`); past a bound, or with the wait off, the memory 503 before any SSE header. A KV end with no other request on the slot (the bridge's `active`; a lone row whose step can't reserve its scratch) is refused as larger than the slot holds idle. A request with `LocalHeadHold.enabled` off (a raw-body owner's request whose logprobs ride a side channel) isn't held, and the 120 s admission lease still ends it |
| Sampling translation | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Translation.swift` (`samplingParams`) |
| Slot construction | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2SlotFactory.swift` and `EngineV2SlotFactory+AttentionPrefixCache.swift` |
| Scheduler config, backend prep | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Configuration.swift` (`productionSchedulerConfig`); `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+BackendPreparation.swift` (`prepareProductionBackend`) |
| Model adaptation and assembly | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+ModelAdapter.swift` (`ProductionModelAdapter`, `directServingModel`); `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Production.swift` (`assembleProductionBuild`) |
| Refusal taxonomy, retired env knobs | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Config.swift` (`EngineV2RefusalReason`) |
| Deadlines | `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClientTypes.swift`, `provider-swift/Sources/ProviderCore/Inference/Engine/PrefillDeadlineMode.swift`, `provider-swift/Sources/ProviderCore/Inference/Engine/WedgeMonitor.swift`, `provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/AdmissionRateEstimators.swift` (`DeadlineAdmissionFixes`, `MeasuredDecodeStep`, `IsolatedPrefillAdmissionRate`) |
| MTP | `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAutomaticVerificationPolicy.swift`, `provider-swift/Sources/ProviderCore/Inference/MTP/EngineV2MTPAssistant.swift`, `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/MTP/MTPContractsV2.swift` |
| Vision | `provider-swift/Sources/ProviderCore/Inference/Vision/MediaIngest.swift`, `provider-swift/Sources/ProviderCore/Inference/Vision/VisionTowerBudget.swift`, `provider-swift/Sources/ProviderCore/Inference/Vision/EngineV2VisionTowerRun.swift`, `provider-swift/Sources/ProviderCore/Inference/Vision/EngineV2VisionPrefill.swift` |
| Tool constraints, reasoning probe | `provider-swift/Sources/ProviderCore/Inference/Tools/ToolConstraintFactory.swift`, `provider-swift/Sources/ProviderCore/Inference/Prompting/ReasoningPromptProbe.swift` |
| Constrained JSON answers | `provider-swift/Sources/ProviderCore/Inference/Tools/JSONAnswerPolicy.swift` (`JSONAnswerPolicy`), `provider-swift/Sources/ProviderCore/Inference/JSONAnswerProfile.swift` (`JSONAnswerProfile`), `provider-swift/Sources/ProviderCore/Inference/Prompting/JSONAnswerFormat.swift` (`JSONAnswerFormat`, `JSONAnswerOutput`), `provider-swift/Sources/ProviderCore/Inference/JSONAnswerConstraint.swift`, `provider-swift/Sources/ProviderCore/Inference/ByteLevelVocabulary.swift` |
| Engine contracts, timing, scheduler, loop | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/CBv2Contracts.swift`, `SchedulerV2.swift`, `EngineLoopV2.swift`, `CBv2RequestTiming+Stamps.swift` |

### Native Flint

`model_type: flint` resolves to `FlintModel` and the production CBv2 adapter.
The model derives its full/sliding layer map from the checkpoint: per-head QK
normalization, learned attention sinks, RoPE only on sliding layers, dense early
MLPs and sigmoid-routed experts with a shared expert. Router correction bias
changes selection only; selected sigmoid probabilities are normalized. The
output head and routed weighted reduction use FP32 arithmetic inputs/reduction.

`FlintModel.cbv2Prefill` implements `CBv2LanguageModelPrefillForwardable`: every
prompt token traverses the full trunk and writes KV. Evaluation-only chunks omit
the vocabulary projection; a chunk requiring logits projects only its last
position, with FP32 head inputs. Ordinary forward retains full logits and packed
prefill remains disabled. This removes unused head work; its throughput effect
requires a matched benchmark. Source:
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Flint/Flint+PrefillOutput.swift`.

The strict model-owned loader accepts the documented BF16 layout or Recursive's
mixed affine export (group-64 INT4 projections/experts, INT8 embeddings, BF16
sensitive tensors), with native BF16 KV for the official export. It rejects
missing/extra/duplicate tensors, conflicting aliases and unsupported geometry
rather than silently filling a checkpoint.
This format is not NVFP4. Flint always uses native KV and native checkpoint
precision. `EngineV2KVQuantizationPolicy.resolve` ignores the provider-wide
defaults for it (checkpoints default to `balanced`), so a default configuration
serves Flint, and refuses an explicit per-model or environment selection of
anything other than native. The production factory also checks an explicitly
supplied checkpoint selection. Reduced KV and MTP are not supported by this
integration.

Flint is served only on paged attention.
`EngineV2Factory.prepareProductionBackend` treats an automatic
`engine_v2_kv_backend` selection for a verified `FlintModel` as explicit paged:
the automatic crash-loop guard cannot move it to contiguous, and paged
construction failures refuse the load. An explicit `contiguous` selection, the
paged kill switch or a model-capability veto also refuses the load instead of
serving contiguous. Pass `--kv-backend paged` to its qualification benchmarks
and record the resolved backend in every performance receipt. The plain
`darkbloom benchmark` command runs Flint through the production CBv2 session
(`ModelBenchmark.usesNativeGeneration`), and `--sweep` skips its scalar,
non-paged prefill pass for Flint (`ThroughputSweep.measuresScalarPrefill`);
measure paged prefill with `--scheduler-prefill`.

Flint always decides for itself whether to reason; it has no trained switch,
effort level or budget, and its pinned template reads none of these controls
([Recursive's serving guide](https://github.com/RecursiveSI/flint/blob/2a247be0c0aec895ccb0ac7ca92229ec6df37288/sglang/README.md)).
`FlintRequestPolicy` accepts `reasoning_effort` and `reasoning.effort` (none,
minimal, low, medium, high, xhigh or max, exactly as written),
`reasoning.enabled`, `enable_thinking` and
`chat_template_kwargs.enable_thinking`/`thinking` with no effect on the
prompt. Malformed values, unknown efforts (`invalid_reasoning_effort`),
`preserve_thinking`, other reasoning
keys and media are refused. When a request sets `reasoning.exclude` true,
`include_reasoning` false or `reasoning.enabled` false, `NativeToolStreamRouter`
withholds the generated reasoning, so chat completions, the Responses API and
the coordinator relay return only content and tool calls. The withheld tokens
still count in `completion_tokens` and `completion_tokens_details.reasoning_tokens`,
except Inkling 2's thought with thinking turned off, which counts only in
`completion_tokens` (`MultiModelBatchSchedulerEngine.recordWithheldReasoning`);
the response hash covers only emitted output, and withheld reasoning counts as
first output for the first-content deadline. The provider loop gathers the
emitted output (for the response hash), the delivered text (for the
cancelled-stream billing floor) and the visible and withheld reasoning (for
`reasoning_tokens`) in `ResponseTextBuffer`s, storage it zeroes as it grows and
when the request ends; it hashes the output from the buffer and builds a string
only to re-tokenize a count. Relay logprobs cover every sampled
token and attach to the next content frame; for withheld reasoning,
`WithheldReasoningLogprobsFilter` drops the entries of the initial
`<think>…</think>` span, matched on bytes like the native boundary, so hidden
reasoning never returns as entry tokens. GLM-5.3-Flash withholds hidden
reasoning through the same router and filter. Output limits remain ordinary
completion-token limits.

`ToolConstraintFactory.make` attaches `FlintNativeProtocolConstraint` to every
exact `model_type: flint` request, including requests without tools. It verifies
the rendered assistant boundary and pinned tokenizer markers. Engine stop-string
matching stays off for Flint because it could end an unfinished reasoning span
or call. Instead, up to four client `stop` sequences of at most 256 bytes are
matched by `FlintAnswerStops` against visible answer bytes only: reasoning,
call frames and arguments never advance a match. `FlintAnswerStopConstraint`
leaves only an answer EOS after the first match, so the request finishes with
`stop`, and `FlintAnswerStopFilter` withholds the sequence and everything after
it before the channel splitter or tool parser sees it. Other model families
retain their policies.

A JSON `response_format` (`json_object`, or `json_schema` within the shared
fail-closed schema subset) constrains the content after optional reasoning, as
in Recursive's guide. `FlintJSONContentAutomaton` replaces the boundary's
content phase: reasoning is unconstrained, and visible content must be one JSON
value of the compiled grammar; declared object properties are the only keys
generated. A schema outside the subset is a 400 before generation.
`JSONAnswerFormat.validate`, shared with
[constrained Qwen answers](#constrained-qwen-json-answers), decodes and checks
the completed content again; a failure is a typed 422 rather than a successful
completion, and an output budget that ends before the value completes ends the
answer as `length` ([cut answers](#answers-cut-at-the-token-limit)).
Its strings admit a `\uXXXX` escape exactly as `JSONDecoder` reads one:
- a high surrogate (`\uD800`-`\uDBFF`) only with its low surrogate
  (`\uDC00`-`\uDFFF`) right after it;
- never a lone surrogate. `JSON.parse` keeps one, but `JSONDecoder` refuses
  the text, so the 422 would follow from the grammar's own output.

On 280,885 escape strings the grammar and `JSONDecoder` agreed on every one.
`DARKBLOOM_FLINT_SURROGATE_PAIRS=0` (forwarded by the LaunchAgent) admits any
four hex digits, as before.
Tools plus a response format
get only the response format, whatever `tool_choice` asked: the prompt renders
as it would without the format, so the coordinator prompt sidecar needs no
format rule, and no call may be generated or returned.

| Prepared tool choice | Native output boundary |
|---|---|
| `none` | Optional initial reasoning, then ordinary content; no top-level call |
| `auto` | Optional initial reasoning, then content or declared calls; content may precede calls |
| `required` | Optional initial reasoning, then at least one declared call; visible prose is prohibited |
| Named function | Required-call behavior restricted to the selected function |

Because this constraint enforces required/named framing,
`ToolChoicePromptPolicy.prepare` keeps the caller's messages and the trained
template for exact `flint` rather than adding the generic tool-only instruction
to system and user text. Named choice still renders only the selected
declaration, and name, schema and cardinality validation are unchanged. The
verified artifact type selects this path, never the catalog ID or a request
field. With the generic instruction, a greedy paged named-tool request wrote
its call inside an unclosed reasoning span; reasoning masks the observation
stop, so the call repeated until the 512-token budget and the request failed.
With native framing the same request closed reasoning and emitted one valid
call. The model can still quote calls inside reasoning; that text stays
reasoning and stops stay masked there, as in rec. The prompt-token change is
request-normalization v9, mirrored by the platform prompt sidecar.

`parallel_tool_calls=false` prevents a second call. The byte-level boundary
machine recognizes markers split across tokens and checks the entire candidate
piece, including text after a close. Effective EOS token IDs are masked while
reasoning or a call is open. Answer termination permits end-of-text/user EOS;
observation EOS is permitted only after a completed call. Developer EOS is never
a successful assistant terminator. Reasoning also excludes textual stop-marker
spellings, including spellings assembled from ordinary tokens. A tool-looking
quotation inside reasoning remains reasoning; the first `</think>` closes that
channel, without enabling nested-reasoning semantics.

The constraint receives the exact prepared tool specifications. Declared string
arguments retain raw whitespace even when they begin with `{` or `[`. Structured
JSON values protect quoted delimiters and escapes; payload text cannot switch
channels or create nested calls. Dedicated EOS tokens remain unavailable inside
payloads because the engine terminates on their IDs. Their literal spellings can
still be represented by ordinary token pieces inside opaque values.

This is an envelope constraint, not a full JSON-Schema sampler. The `.flint`
complete-frame parser and `ToolConstraintValidation.validate` still reject
malformed JSON, duplicate arguments, schema violations and invalid call sets
before tool calls are exposed. Auto mode does not require the finite schema
compiler to accept every schema. Native `<think>` output is separated from
content, and `FlintTemplateNormalization` preserves null object values and array
positions during template replay. A valid envelope does not prove a useful
answer: output-budget exhaustion does not synthesize a close, and the constraint
does not force nonempty visible content.

The protocol design credits Recursive's Apache-2.0
[pinned rec grammar](https://github.com/recursive-oss/rec/blob/e53663b262af4cb1ca498e596ca8b1a2d79e0800/engine/src/rec_mlx/grammar_builder.py).
The independent Swift implementation adds required/named and single-call policy,
covers the artifact's developer EOS in addition to rec's three stop markers,
and retains full JSON/schema post-validation. It does not import rec's scheduler
or XGrammar runtime. Constraint memory and decode scheduling costs are described
under [Flint memory admission](hardware-support.md#flint-memory-admission).

The constraint does not stall decode. `FlintNativeProtocolConstraint` and
`FlintAnswerStopConstraint` opt into the CBv2 engine's constrained chaining:
step N+1 is sampled while step N is still on the GPU, using the mask of the
state confirmed through N-1, and is redrawn from its retained logits (penalty
state and per-row RNG step restored) when N moves to a different state, so the
token stream is identical to unchained decode. Their `maskCacheKey` is the
constraint state while output budget remains, because the allowed set depends
only on the state; repeated states reuse a cached device mask instead of
rebuilding the vocabulary-sized mask on the host. The catalog artifact
`RecursiveSI/flint-int4` is on the automatic paged list, so it starts at the
legacy serving width (`ServingPerformanceProfiles.legacyMaximumConcurrency`) on
M5 Pro, Max and Ultra without an operator override.

Decode also runs fewer, fused kernels: one quantized matmul for q/k/v on single
rows and for dense/shared gate+up on small batches, routed gate/up banks fused
at load (the checkpoint is still validated in split form), compiled router
steps, and one kernel for the MoE combine, shared-expert add and residual add.
The batch-1 decode graph drops from about 2,000 to about 1,200 GPU primitives
per token with byte-identical outputs. Larger row counts keep the separate
projections, because MLX's split-K choice depends on the output width.

The published tool protocol has no escape for a literal `</arg_value>` in a
top-level raw string value. `FlintRequestPolicy` rejects such historical
arguments; syntactically indistinguishable generated frames cannot be recovered
unambiguously. Arbitrary delimiter-bearing strings are not a supported
round-trip contract. Malformed or incomplete frames fail closed.

The loaded Flint configuration supplies the context bound to both backend
sizing and bridge admission. Prompt tokens plus the reserved output budget
must fit that bound; excess requests return HTTP 400 before success or SSE
headers. The limit is not replaced with the largest locally tested prompt.
Native memory admission still bounds executable work on the current host. [Physical validation scope](../provider/hardware-requirements.md#flint-validation-scope)
is separate from architecture registration and public catalog activation.

Sources: `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Flint/`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+ModelAdapter.swift`,
`provider-swift/Sources/ProviderCore/Inference/Prompting/FlintRequestPolicy.swift`,
`provider-swift/Sources/ProviderCore/Inference/Prompting/FlintTemplateNormalization.swift`,
`provider-swift/Sources/ProviderCore/Inference/Prompting/ToolChoicePromptPolicy.swift` (`prepare`),
`provider-swift/Sources/ProviderCore/Inference/Tools/ToolConstraintFactory.swift` (`make`),
`provider-swift/Sources/ProviderCore/Inference/FlintNativeProtocolConstraint.swift` (`FlintNativeProtocolConstraint`),
`provider-swift/Sources/ProviderCore/Inference/FlintNativeProtocolBoundary.swift` (`FlintNativeProtocolBoundary`),
`provider-swift/Sources/ProviderCore/Inference/FlintAnswerStops.swift`,
`provider-swift/Sources/ProviderCore/Inference/FlintAnswerStopConstraint.swift`,
`provider-swift/Sources/ProviderCore/Inference/FlintJSONContentAutomaton.swift`,
`provider-swift/Sources/ProviderCore/Inference/Prompting/FlintResponseFormat.swift`,
`provider-swift/Sources/ProviderCore/Inference/Prompting/JSONAnswerFormat.swift`,
`provider-swift/Sources/ProviderCore/Inference/Streaming/NativeToolStreamRouter.swift`,
`provider-swift/Sources/ProviderCore/Inference/Streaming/WithheldReasoningLogprobsFilter.swift`,
`provider-swift/Sources/ProviderCore/Inference/Tools/ToolConstraintValidation.swift` (`validate`),
`provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2KVQuantizationPolicy.swift`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+Production.swift`,
and [SDK notices](../../libs/mlx-swift-lm/ThirdPartyNotices/Flint.md) (Prince Canuma/mlx-vlm, MIT;
Recursive rec, Apache-2.0, immutable revisions and full license texts).

### Request validation

Three request shapes are refused with 400 before acceptance
(`RequestValidation`), each with its own refusal reason and fixed message, on
the local chat API (`LocalChatUploadResponder`) and, but for the first, which
the coordinator refuses itself, on the coordinator relay
(`ProviderLoop.handleInferenceRequest`):
- an empty `messages` (`empty_messages`);
- a `temperature` outside OpenAI's `[0, 2]` (`sampling_out_of_range`);
- a `json_schema` `response_format` whose schema is not a JSON Schema by the
  shape of its keywords (`invalid_response_schema`, `isWellFormed`): an unknown
  `type` name, a subschema, map or list of the wrong shape, a non-string
  `required` entry, a negative or fractional count, a non-numeric bound, a
  `multipleOf` that is not positive, or a `pattern` that does not compile.
  Before, such a schema reached generation and failed there as a 422.

A `max_tokens` beyond the model's window is not refused: the engine clamps it
to what the window leaves after the prompt (`EngineV2Bridge.outputTokens`).
`DARKBLOOM_STRICT_REQUEST_VALIDATION=0` serves all three as before.

Two fields are read as OpenAI defines them, on the coordinator relay and both
local APIs:
- `seed` is any integer (`SeedAnyInteger`, `DARKBLOOM_SEED_ANY_INTEGER`, on by
  default). The upstream request type reads it as `UInt64`, so a negative seed
  (`-1` is a common spelling of "random") used to fail the whole request with
  a 400. The shared repair retry (`InboundChatNormalization.normalize`) and the
  coordinator body's sampling extension (`InboundChatExtensions`) now read a
  negative seed that fits `Int64` as its two's-complement bit pattern
  (`UInt64(bitPattern:)`), so the same seed still gives the same output. A
  seed outside `Int64` and `UInt64`, or one that is not an integer, is still a
  400. Off restores the 400 for a negative seed.
- `max_completion_tokens` is an output limit (`MaxCompletionTokens`,
  `DARKBLOOM_MAX_COMPLETION_TOKENS`, on by default): alone it is the limit,
  and with `max_tokens` the smaller of the two is. The request's `max_tokens`
  becomes that limit where the body is decoded (`AliasedChatRequest`), so the
  engine's limit, `usage` and a `length` finish follow it. Before, the
  coordinator relay read it only for blind bodies, and the local chat API only
  without `max_tokens`. The coordinator copies a body's `max_completion_tokens`
  into `max_tokens` only when `max_tokens` is absent, so a relayed body that
  carries both keeps both. A value that is not a positive integer is ignored.
  A blind body's bound check reads the effective limit and
  `max_completion_tokens`, and its served limit is the smaller of the
  effective limit and the signed bound. Off restores each path's earlier
  reading.

`n` is not read: a request for several choices is served one, not refused.

### Declined reasoning and reasoning-token usage

A request that declines its reasoning (`reasoning.exclude: true` or
`include_reasoning: false`, `ChatTemplateControls.declinesReasoning`) gets
none: the model still reasons as asked, and `NativeToolStreamRouter` withholds
it from chat completions, the Responses API and the coordinator relay. Flint,
GLM-5.3 and Inkling 2 read the decline with their own rules (above); the other
families take it from `ProviderPromptContractPipeline.declinesReasoning`. The
local `/v1/responses` route reads it from the body as chat does
(`LocalResponseRequest`, `ChatTemplateControls.withDeclinedReasoning`).

The router withholds only reasoning it reads. Native channels (Qwen4, MiMo,
Diffusion Gemma, and Qwen 3.5–3.8 tool requests) already put reasoning there.
On the raw-text route, the downstream `<think>` parser (`qwen3` and
`deepseek_r1` formats, seeded with the prompt's think state) would split the
thought after the router, so the event stream splits a declined thought on the
native channel from that same seed instead
(`MultiModelBatchSchedulerEngine.declinedThoughtSeed`, in `makeEventStream`).
This covers Qwen 3.5–3.8 without tools (pair media included) and Nemotron,
wherever the prompt carries a think state. The answer is the
same either way: like a returned thought, a withheld one leaves the blank lines
after `</think>` at the start of the content. GPT-OSS and Gemma 4 are not covered:
the SDK's Harmony and Gemma 4 parsers split their reasoning after the router,
so a declined thought is still returned there. Withheld reasoning counts in
`completion_tokens` and in `completion_tokens_details.reasoning_tokens`.
`DARKBLOOM_DECLINED_REASONING_WITHHOLD=0` (forwarded by the LaunchAgent)
restores the earlier rule: only Flint, GLM-5.3 and Inkling 2 withhold.

Every chat-completions usage block, streamed or collected, carries
`completion_tokens_details.reasoning_tokens`, 0 when nothing was reasoned
(`ProviderLoop.injectReasoningTokens` on the coordinator relay,
`LocalChatUploadResponder.decorating` and `decoratedJSON` on the local API).
The count is the sent and withheld reasoning re-tokenized, clamped to
`completion_tokens`. On the coordinator relay a Qwen4-35B-A3B response (`qwen4_moe`,
`qwen4_moe_text`; Flash-Next re-tokenizes, as in build 21) counts its thought's generated token ids instead
(`ReasoningTokensFromIDs`, `DARKBLOOM_REASONING_TOKENS_FROM_IDS`, on by
default; TESTAUDIT UD-1): the bridge counts every generated id after `<think>`
(or from the start, when the prompt's last thought marker is an open one) up to
`</think>`, the markers and stop tokens excluded (`ReasoningSpanCounter`).
Re-tokenizing is exact for canonical generations but counts short when the
model sampled a non-canonical split: `\n`,`\n` for `\n\n`, or `D`+`raft` for
`Draft`, 10 ids re-encoded as 8. `0` restores the re-tokenization. On the local API the request's own usage signal
(`EngineV2RequestUsageSignal.localRequest`) carries the withheld reasoning to
the responder. A response whose reasoning cannot be counted (no tokenizer for
its model) omits the field rather than reporting 0.

## Related

- [`prefix-cache.md`](prefix-cache.md) — KV layouts, resident prefix reuse, SSD tier
- [`hardware-support.md`](hardware-support.md) — memory model and load gate
- [`components/provider.md`](components/provider.md), [`components/mlx-swift.md`](components/mlx-swift.md) — process components and pinned submodules
- [prompt-contract-sidecar.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/prompt-contract-sidecar.md) — coordinator-side contract identity
- [`../reference/configuration.md`](../reference/configuration.md) — every `DARKBLOOM_*` variable and config key with its default
- [`../reference/protocol-messages.md`](../reference/protocol-messages.md) — wire shape of capacity, timing and status fields

### Bonsai 9B release verification mode

With a validated local or catalog sidecar available, `Qwen35InlineMTPAssistant` requires
rectangular verification and `providerMTPVerificationPolicy` preserves that
mode. The 9B drafter is bounded to depth two and one speculative request.
Keep `mtp_acceptance = "exact"`; the generic automatic rectangular work-cap
selector is not used by this drafter. The existing serial environment override
remains an explicit comparison/rollback control. Unsupported cache/capture
capabilities or runtime eligibility retain the target-only path, and an absent
or invalid sidecar leaves plain generation available. This mode choice does
not establish final-model qualification.

The publisher checkpoint is publicly readable at
[revision f4e28a59531731c41b6dfac88cf271bd58f0a287](https://huggingface.co/prism-ml/Ternary-Bonsai-2-9B-mlx-2bit/tree/f4e28a59531731c41b6dfac88cf271bd58f0a287).
Its optional Q4 head and original base weights match the inspected candidate.
Public availability does not correct the sidecar layer-count declaration or
substitute for native runtime and deployment qualification.

The Eigen Labs copy is published at
[revision 98deded13e48aae1f3e27d551d0e2582a7d0cc51](https://huggingface.co/EigenLabs/Ternary-Bonsai-2-9B-MLX-2bit/tree/98deded13e48aae1f3e27d551d0e2582a7d0cc51).
This documentation revision updates the EigenLabs model card, native MTP notes
and checksum inventory; all runtime files match the original Eigen publication
`afce870aab56a267b2ab35c3e3309dcec76abd05`.
Both exact identifiers use `Bonsai9BModelPolicy`. The copy preserves publisher
weights and runtime metadata, including the sidecar layer-count declaration.
Artifact copying does not grant catalog or hosted-serving qualification.
No family-name or substring alias is accepted.

## Cluster serving and idle sleep

`ClusterService.run` acquires power protection before recovering a leftover
rank and refreshes it around supervision. `ClusterServicePowerAssertions` keeps
the inference and network assertions while saved serving intent, a child, or a
relay remains active. Failed setup reads preserve intent; failed system assertion
creation is retried without adding an owner. A leftover rank retains its PID and
start-time identity after a cleanup timeout: it remains in status, keeps power
protection and prevents replacement model loads until that exact process exits.
Clean stop and service exit release
the assertions. These types live in
`provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/` and use
the system assertion wrappers in `provider-swift/Sources/ProviderCore/System/`.
See [cluster member operation](../provider/cluster-always-on.md) for the limits
on explicit sleep and laptop lid closure.

Under its supervisor, the cluster service writes its heartbeat to the file that
`DARKBLOOM_CLUSTER_MEMBER_HEALTH_FILE` names (`ClusterServiceAgent.healthPath`,
`service-health.json`), and the supervisor's liveness guard accepts only a beat
with the service's own PID. `ClusterService.partEnvironment` gives this Mac's
part the same key with a different file (`ClusterServiceAgent.partHealthPath`,
`part-health.json`), so a coordinator-paired part never writes over the
service's heartbeat and still waits for its registration as a supervised member.
An empty or absent key is passed on unchanged.

One cluster service runs per home and build: it holds an exclusive `flock` on
`~/.darkbloom/cluster-setup/service.lock` (DevNet's in `~/.darkbloom-dev`) while it runs, and `ClusterService.running`
reports whether one holds it. `darkbloom update --rollback` takes the same lock
(`ClusterService.holdStopped`) while it swaps the installed release, so no cluster
service starts on a release that is being replaced; a service that starts then
exits as already running, and its login agent starts it again
([`darkbloom update`](../provider/cli-reference.md#darkbloom-update)).

## Whether the pair runs on this Mac

The saved start (`leadership.serving`) is only the intent: it stays on when the
other Mac stops taking part (unplugged, off, or serving on its own). Each tick,
the cluster service asks `ClusterPairWatch` whether the pair actually runs here,
from the intent, the other Mac's last real answer over the link
(`ClusterControlNode.otherAnsweredAt`, set only by a lease or an answer, never at
start) and whether this Mac's part serves (`ClusterService.partServesNow`: it
runs while the other Mac answers within the lease's time-to-live, and on rank 0
of a coordinator-paired pair its pair line says serving too). Only rank 0, which
hosts the pair's slot, writes pair lines; the other rank's link follower reports
to it over the cable, so on the Mac that follows the verdict never waits for a
line it can't write. Every start gets 15 minutes
(`ClusterPairWatch.giveUpSeconds`).

| Verdict | When | The service |
|---|---|---|
| `running` | The other Mac answered in the last 15 minutes, and the pair served since its start or is inside its first 15 minutes | Runs its part as before |
| `otherMacSilent` | No answer for 15 minutes | Stops its part, which frees the serving lock (`ClusterPairWatch.part`; a public pair's local-API solo server too, when single-Mac serving is set up here), and starts it again when the other Mac answers |
| `notServing` | The other Mac answers, but the pair never served in 15 minutes | Leaves its part to the person |

The status carries `pairRunning` and, when it is false, `pairNotRunning`: the
reason with the command to serve this Mac alone. `ClusterService.pairServesHere`
(update, watchdog) and `ClusterPairSummary.partServes` (start, stop, restart,
status) read the verdict. Nothing automatic stops a `notServing` part, whose pair
may still be loading: `ClusterService.pairKeepsLock` keeps update and the watchdog
off the serving lock while the other Mac answers, and `Start.pairStart` and
`Restart.pairRestart` act on the pair then, except for `start --solo`. A plain
`start` starts the pair in every state; only `--solo` serves this Mac alone. A
0.10.8 service publishes none; its control mode then
decides (`waiting`, `alone`, `cannotServe` and `idle` mean the other Mac isn't
taking part). A reboot of a few minutes stays `running`. The windows run on
`ClusterControlClock.awakeSeconds` (`CLOCK_UPTIME_RAW`, paused in system sleep):
`ClusterPairWatch.tick(raw:awake:...)` places each new answer from the lease clock
on the awake clock no earlier than the previous tick, so waking from a long sleep
never gives up a part by itself. `darkbloom start --solo` (and `restart` or
`update` when they serve this Mac alone) on a Mac whose pair doesn't run clears
the intent and waits for the part to end (`ClusterService.releaseForSingleMac`,
`Start.releaseLeftoverPartToServeAlone`) before single-Mac serving starts
([going back to serving on one Mac](../provider/two-mac-cluster.md#going-back-to-serving-on-one-mac)).

Single-Mac serving holds a Mac's one serving lock and never ends by itself, so
neither Mac's part starts beside it. The cluster service checks the same
instance lock as the provider (`provider.pid.lock` beside
`ProcessLifecycle.defaultPIDFile`; only a debug build moves it with
`DARKBLOOM_PID_FILE`, `LocationOverride`). Each Mac's status reports it in
`soloServing` whenever no part of its own holds the lock, and says why its part
can't start in `heldBack` (0.10.9; both nil from an older build). At each
15-second sync the leading Mac reads the other Mac's reason
(`ClusterService.heldBack(of:)`: `heldBack`, else its `soloServing`), and while
one is reported its own part doesn't start
(`ClusterControlPartChoice.waitsForOtherMac`): a part started anyway only waits
for its missing follower and ends again. The rule applies only while this Mac
leads and runs the cluster, and never to serving alone (`solo:`); a Mac that
doesn't answer reports nothing, so its absence follows the control lease.

## A part that waits for the other Mac

The cluster service starts this Mac's part again after it ends, after a restart
backoff (`ClusterControlPartChoice.restartBackoff`): 3 s after a run of 2
minutes or more, otherwise twice the last wait, from 6 s up to 30 s. While the
control leader has a member of the plan absent past the lease's time-to-live
(`ClusterControlNode.Mode.othersAway`: `waiting`, `alone`, `cannotServe`), the
pair's part (`cluster:`) can't form the pair, so its wait keeps doubling from
30 s up to 10 minutes, whatever the run's length. Inside the absence grace the
part stays wanted, and each start reads its share of the model and registers it
again: a MiMo leader whose follower slept started it every 48 s (2026-11-09).
Once the other Mac answers again (`ClusterService.otherMacAway`) the wait ends
and the part starts at the next tick. A solo server's restarts keep the ordinary
backoff. The status carries the wait (`restartInSeconds`) and, when it grew for
the absence, `restartWaitsForOtherMac`; the leader's `cluster status` then says
when the part starts again (`OnboardingLive.partWaitLine`).

## Cluster service listeners follow the cable and the pairing

Each Mac's cluster service answers the other Mac on two listeners: the setup
exchange's (`ClusterSetupLinkExchange.port`) and the control lease's
(`ClusterSetupLinkExchange.controlPort`). A listener binds the cable's port and
address as they are when it starts, and is keyed with the pairing that holds
then (`ClusterSetupLinkExchange.Responder.pairing`). It refuses every handshake
the other Mac keys with a later pairing (`handshakeRejected` there), so a
listener left on an earlier pairing refuses every lease and setup request.

At most once per `ClusterService.listenerCheckSeconds`
(`static let listenerCheckSeconds: Double = 5`) seconds for each listener,
`ClusterService.listenerChange` compares the listener with what holds now:

- a cable on another port or address restarts it there;
- another pairing restarts it with that pairing. `ClusterSetupLinkExchange.Pairing.Identity`
  compares both pins, the cluster label, the link epoch and the edge, never the
  edge secret; every ceremony derives a new link epoch, so pairing the same two
  Macs again is another pairing;
- no pairing at all stops it;
- a pairing store that cannot be read changes nothing, as an unreadable setup
  record leaves a running part alone.

Between two checks a listener can still hold a pairing that is no longer this
Mac's, and an unreadable store leaves it running. Every request it takes (the
setup answer, a delivery, a command, a lease, and each model copy's begin and
commit) first checks that the listener's pairing is this Mac's pairing now
(`ClusterService.requireCurrent`), from the pairing records alone with no
Keychain read (`ClusterSetupLinkExchange.currentIdentity`). A changed pairing,
no pairing or an unreadable store refuses the request before anything it asks
for is done. A model this Mac sends on the leader's request stops at its next
file once that pairing is no longer this Mac's (`ClusterModelCopyClient.copy`,
`proceed`). What an accepted lease carries (the serving intent, the alone
verdicts) is written only while the lease's pairing is still current and the
setup record leads with that pairing's peer, both checked under the record's
lock (`ClusterService.updateRecord(forLeaseOf:_:)`).

Each restart or stop of the exchange's listener names its reason in the service
log; the control lease's listener restarts and stops without a line. The
control node of an earlier pairing is dropped once the pairing names another
local or peer member (`ClusterService.ensureControl`).

Sources: `provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterService.swift`
(`ClusterService.listenerChange`, `ensureResponder`),
`provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterServiceControl.swift`
(`ensureControlResponder`, `ensureControl`) and
`provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterSetupLinkExchange.swift`
(`ClusterSetupLinkExchange.Responder`).

## Link control handshake (v3)

Every link control connection starts with three fixed-size records, version 3
(`LinkHandshake`, `ClusterLinkControlFraming.swift`): the listener's CHALLENGE
(a fresh nonce and X25519 key), the connector's HELLO and the listener's
ACCEPT. Each end reads the other's first eight bytes before the rest; any
other version (1 in 0.10.12, 2 in the DevNet builds that carried it) is
refused there with `protocolVersionMismatch`, with no fallback either way.

How an edge authenticates is the edge's own configuration
(`ClusterLinkControlEdge.Authentication`), never read from the wire, and a
listener or client refuses an edge whose authentication was not set:

- **Serving edges** (`DistributedInstalledLinkLeader`,
  `DistributedInstalledLinkFollower`, `DistributedMemberLinkFollower`: worker
  commands with prompts, outputs, bootstrap rounds, leases) are attested.
  Each end holds the other Mac's Secure Enclave key: for a coordinator-formed
  pair, the other member's key in the roster both members countersigned and
  the coordinator verified at registration; for `cluster local` and
  `start --local --distributed`, the key the pairing record pinned. The
  connector signs CHALLENGE + HELLO up to its signature (both pins, both
  ephemeral keys, the listener's nonce); the listener checks the pins against
  its own configuration and that signature under the pinned key, then signs
  CHALLENGE + HELLO + ACCEPT up to its signature; the connector checks it.
  Each signature also binds the role, epoch, edge and the setup's cluster ID
  (`ClusterLinkIdentity`). The signed bytes start with `0xFF`, which no other
  use of the key produces (its other signatures are UTF-8 text or start with
  an ASCII `darkbloom/…` domain). Refusals: `peerNotPinned`,
  `identityMismatch`, `peerSignatureRejected`; this Mac's own key unusable:
  `localIdentityUnavailable`, or `localIdentityLocked` until someone logs in
  once after a restart. The key is looked up at the first handshake, not when
  the edge is built (`DistributedInstalledLinkDeferredSigner`), so a member
  that starts before that login keeps running and links by itself after it.
- **Edge-key-only edges** carry no prompt: the pairing ceremony's bootstrap
  (the ceremony above it is signed and code-confirmed), the setup exchange
  and model copies, GLM calibration's paired control (calibration traffic
  under its own signed documents) and the hidden `cluster link-channel`
  qualification. They send zero pins and signatures, and an attested end
  refuses them.

On both kinds the pairing's edge key tags each record up to its tag and is
checked first, so a party without it never makes the listener verify or
sign (a connector signs once per dial, for that dial's keys only), and it
salts the session keys as a second factor. It is not what authenticates a
serving edge: the edge secret alone neither completes a handshake with an
attested end nor opens a recorded one. Session keys come from the X25519
agreement of two keys made for this connection only, salted by the SHA-256 of
all three records (pins and signatures included), one key per direction;
every reconnect makes new ones.

Sources: `libs/darkbloom-cluster/Sources/DarkbloomClusterRemote/ClusterLinkControlEndpoints.swift`
(`LinkIdentityProof`), `libs/darkbloom-cluster/Sources/DarkbloomClusterSecurity/ClusterLinkPeerIdentity.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterSecurity/ClusterLinkControlKey.swift` and
`provider-swift/Sources/ProviderCore/Inference/Distributed/LinkControl/DistributedInstalledLinkIdentity.swift`.

## Link control session ends

A link control edge has one live session at a time. When the connector
authenticates a new session, the new session supersedes the previous one.
Each session's end gives exactly one `disconnected` event on the edge's serial
event queue.

A session can end before its reader reads the other Mac's goodbye. This
occurs when the connector's record budget runs out: the connector says goodbye
with `rekey`, dials again at once, and its next session can arrive first. The
listener then shuts down only the sending side of the superseded session. A
full shutdown on Darwin discards the bytes that the reader did not read. The
old reader reads what the other Mac sent before, up to its goodbye or the end
of the stream, and drops each frame. It keeps only the goodbye's reason.

That grace is bounded: `ClusterLinkControlLimits.supersededReadTimeout` (1 s)
after the newer session took over, both directions of the superseded session
are shut down, so a peer that never says goodbye cannot keep its reader. At most
`maximumSupersededSessions` (4) superseded sessions wind down per edge; a newer
session past that is refused (`tooManySupersededSessions`) and the live one is
kept.

The superseded session's event comes after the newer session's `connected`.
Its reason is `rekey` when the session ended as a rollover (this side's record
budget, or the other Mac's goodbye), and `superseded` for all other ends. The
newer session is up, so the event never gives a loss reason. Peer liveness
(`ClusterLinkPeerLiveness`) and the leader's link observability ignore both
reasons. When the edge stops, it also ends each superseded session that is
still reading.

The listener runs at most `maximumPendingHandshakes` handshake threads. A
connection past that evicts the oldest handshake not yet authenticated, and
waits, up to the handshake timeout, for that handshake's thread to end before
its own starts (`handshakeSlotsBusy` otherwise): a slot is freed only when its
thread ends, never when its socket is shut down. A handshake that has begun to
attach is not evicted, and an evicted one never attaches.

Sources: `libs/darkbloom-cluster/Sources/DarkbloomClusterRemote/ClusterLinkControlChannel.swift`
(`ClusterLinkControlPeer.attach`, `ClusterLinkControlListener.admit`, `connectionEnded`, `close`; `LinkConnection.supersede`) and
`libs/darkbloom-cluster/Sources/DarkbloomClusterRemote/ClusterLinkControlSocket.swift`
(`LinkSocket.shutdownWrite`).

## Mode choice on a set-up pair

`darkbloom cluster` offers every mode family the planner could place for these
Macs, not only its choice (owner, 2026-11-04: tensor parallel and pipeline both
offered, the fastest measured on this pair by default, the other one keypress
away; mixed pairs are first-class).

- **Which modes:** `ClusterSetupPlanning.modes` reads the plan's own sharded
  candidates (`ClusterPlacementResult.shards`). A family is offered when one of
  its candidates runs here (verdict `chosen`, `slower`,
  `predictedFasterOnPriorOnly` or `reductionNotMeasured`); not when it doesn't
  fit, no runtime executes it, a qualification check keeps it out, or it would
  drop a feature (`dropsFeatures`). One per family (`ClusterForcedMode`): tensor
  parallel, and the pipeline family's best (plain, compact or speculative).
- **Measured speed:** `ClusterServedModes.figures` over this build's served
  records of this model on these Macs (`ClusterServedSpeedRecords.servedBy`), as
  the planner reads them: a figure from 3 served requests on. Never a
  prediction. Beside it, each mode carries the rate the latest other build
  served it at (`ClusterSetupPlanning.earlierFigures`; an earlier build, or a
  newer one after a rollback), from records that name how they were served and
  were served the way the plan will serve (through Darkbloom or locally;
  tensor parallel with Qwen's tensor assistant exactly when the plan decodes
  with it). Records name it from #1819 on (provider 0.10.11, DevNet .100):
  0.10.10's never count, so the update from 0.10.10 to 0.10.11 still ranks by
  the planner's predictions until a mode serves with 0.10.11. No safe scope can
  be read from a record that names none: equal tensor-parallel shares serve
  through Darkbloom and locally alike. The setup chooses a new model's mode with
  `ClusterOnboardingMode.automaticIndex` (tensor parallel unless it can't run
  or this build measured it slower); `ClusterOnboardingModeAdvice.advise`
  still ranks the modes by this build's figures, else the other builds', else
  the planner's predictions, but no screen shows or follows it since 0.10.12.
  The planner itself still reads only this build's records. No screen quotes
  these figures (owner, 2026-11-05: "the model and mode choice never quote
  tok/s"): the model list names no mode; `darkbloom cluster local`'s mode lines
  say what each serves in words; a re-plan's "Planned
  in the mode chosen" line gives the size, mode and shares
  (`ClusterOnboardingDeployment.choiceLine`); and the six-step developer
  wizard's model step and check show no speed (`ClusterSetupContent`).
- **The current model:** on a set-up pair the list preselects the model serving
  now (or the last one used); it keeps the mode the saved setup served in when
  the plan still lists it (`keepMode`, from `ClusterOnboardingResume.servingMode`),
  so Enter keeps it or starts it again. Where the mode question shows
  (`darkbloom cluster local`, `darkbloom start` on an Only-me pair) its cursor is
  on that mode while the Recommended tag stays on `automaticIndex`'s pick, and
  `cluster local` on a stopped pair carries the pair in (`chooseAndServe`'s
  `last:`), so `darkbloom cluster local <its model>` keeps the mode too; a new
  model gets the rule.
- **What a model's contract allows:** a family the model's features don't admit
  is never offered, and a chosen or developer-forced one is refused in the
  contract's words before any quote applies (`ClusterPlacementFlow.decide`):
  Qwen3.8 27B keeps images, video and committed-token logprobs only in tensor
  parallel (`ClusterModelFeaturePolicy`), so its list offers tensor parallel
  alone. A chosen tensor parallel is the family a tensor quote prices, so the
  singleton and assistant quotes accept it (`applySingleton`, the planner's
  assistant guard).
- **Default:** the recommended family when it is listed, else the fastest
  measured with this build, else the planner's
  (`ClusterOnboardingMode.defaultIndex`). The list names it first and a model
  named on the command line starts in it. The question's cursor starts on the
  recommendation, else on the mode the pair serves in, else on the default; a
  model started again the other way (Only me or through Darkbloom) keeps
  its mode.
- **Local Network truth:** the follower the service runs is the process that
  dials the other Mac, so its last dial decides (`ClusterService.followerRefusal`:
  the refusal macOS gave it, or a link it opened since, or a dial that failed
  another way since). The follower writes each of those phrases from the
  constant the scan reads (`localNetworkRefusal`, `followerLinkOpenedLines`,
  `followerLinkRefusedLine`). A running follower publishes that refusal as its
  `lastError` (`runningPartRefusal`: only a link follower's log is read, and only
  once it grew), and an ended part's reason reads the same last dial
  (`ClusterService.lastError`), so a stop after a link opened is a clean stop.
  Only a running follower's refusal blocks: the service's Local Network state
  (`ClusterLocalNetworkAccess.state`), whatever the probe's broadcast found, and
  the leading Mac's wait (`OnboardingLive.otherMacRefused`), which ends on it once
  its own part, which hosts the listener the follower dials, has run
  `refusalSettleSeconds` (the follower redials at most about 1.25 s apart and
  logs only a change, so a setting just turned on clears first;
  `refusalIsCurrent`). The ✗ is worded for the screen that shows it
  (`OnboardingLive.localNetworkLine`): a wait the joining Mac forwarded names
  that Mac. Its line for the refused part says only that the part can't reach
  the local network (`errorLines`' `refusalSaid`), and every ✗ line too long for
  its bound is cut at a word, never inside a parenthesis, and marked
  (`ClusterConsoleText.boundedAtWord`). `status` and `cluster status` read the
  same refusal by the same rule (`ClusterLocalNetworkAccess.Refused`): on the
  refused Mac its own service's state, on the leading Mac the other Mac's
  status, asked (`otherMacStatus`) only while the pair has been starting past
  the settle time (`otherMacRefused`). A status read keeps it across the leading
  Mac's part restarts once a part ran past that time (`refusalIsCurrent`'s
  `acrossRestarts`, from the service's `lastRunSeconds`); a start's own wait
  doesn't, so a Retry just after the setting was turned on never ends at once on
  it. They say `not_serving` in the screens'
  words, ending with the command that starts the pair again instead of the
  screen's Retry (`statusWords`, through the `then` of
  `localNetworkRefusalLines` and `localNetworkBlockedLines`). A stopped pair
  reads stopped whatever the other Mac's presence
  (`ClusterPairSummary.state(ofStatus:started:leaderMode:)`).
- **The split shown:** each mode's share names the Mac that runs it
  (`OnboardingLive.modeSplit`, "1 layer" for one), with the requests it serves
  at once (`ClusterSetupPlanSummary.Mode.concurrentRequests`, from the setup's
  `DistributedInstalledPlan.batchLanes`). It is the plan that loads when that
  mode is chosen (`ClusterSetupPlanning.offered`): the listed plan for its own
  family, and for each other family the plan `ClusterPlacementFlow.decide(chosenMode:)`
  makes from the same samples, kept with its setup
  (`ClusterSetupModelOption.familyPlans`, `Decision.familySetups`). A family
  that can't be planned shows no split. Planning a family again at the start
  would measure this Mac's speed index again, and on two Macs of one speed a
  pipeline's layers follow whichever measured faster (offered 1 / 44, loaded
  44 / 1). While a model serves it reads "decided when it loads": the list's
  plan counts that model's memory as taken, and the adopt stops it and plans
  again with its memory free.
- **The person's family:** `useMode` keeps the chosen family for every model
  (`OnboardingLive.keptFamily`), never inferred from the listing's order, which
  says nothing of the plan. `localAdopt` adopts the listed plan when it is in
  that family, else the family's own plan the list showed, and plans again only
  while a model serves or when no plan was made for it (`OnboardingLive.adoption`).
- **The scope a plan is for:** `chooseAndServe` names the scope before it plans
  the list (`ClusterOnboardingOperations.planScope`, `OnboardingLive.usePlanningScope`,
  carried in `ClusterControlRequest.scope`), and the start adopts from that list;
  the login check offers no other scope (`ClusterOnboardingDriver.localPairHint`
  names `darkbloom cluster local` instead).
- **Forwarded choices:** a choice the other Mac forwards to the control leader
  (`ClusterControlRequest`: op, index, model, scope and the mode family chosen
  on that Mac's screen, `OnboardingLive.adoptRequest`) is adopted in that family;
  a request without a mode, from an earlier build, keeps the leader's own.
- **The person's choice:** `chosenMode` places only that family the way the
  developer setting does (`policy.forcedMode`), while memory fit,
  qualification records and feature parity still decide.
  A re-plan after an update keeps the served mode unless the planner and the
  pair's served requests both find another faster (`ClusterServedModes.hold`).

Sources: `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterSetupWizardPlanning.swift`
(`ClusterSetupPlanning.modes`, `ClusterSetupPlanning.offered`),
`provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementFlow.swift`
(`ClusterPlacementFlow.decide`), and
`provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterOnboardingLive.swift`
(`useMode`, `localAdopt`, `adoption`, `screenMode`).

## A saved pairing the onboarding cannot use

`darkbloom cluster` resumes a paired Mac only when the pairing it would use can
serve. One fact ends that (`ClusterOnboardingPairingProblem`):

| Case | How it is found | What the screen offers |
|---|---|---|
| `keyChanged` | `OnboardingLive.resume` compares the pairing's local pin with this Mac's current key, read without creating, deleting or repairing one (`ClusterPairingProvider.existingPin`); no key read claims nothing. A roster names the key that paired, so the member start refuses another (`ProviderLoop.nativePairRosterNamesAnotherKey`) | **Pair again**, **Quit** (instead of the leader's list or the member's status) |

A silent other Mac is not one. Each resumed run asks the other Mac once over the
cable (`OnboardingLive.otherMacAnswers`, `answerSeconds` = `8`), which only a
Mac holding this pairing's edge secret answers; it is not asked right after
pairing, nor when the cable is on a port that is not set up. Silence cannot
tell a Mac that is only away (asleep, at its login window after a restart, its
cluster service stopped) from one that no longer holds the pairing. So the
screen names that Mac, its likely reasons and the command to run there, then,
for a Mac that left the pair (`darkbloom cluster leave`), **Start over** or
`darkbloom cluster leave` here (`ClusterOnboardingDriver.otherMacSilentLine`),
and keeps **Start over** with its question: both Macs offer **Try again**, **Start over** and **Quit** (the leader's list needs the other Mac). It never offers **Pair
again**, which does not ask.

**Start over** is in every resumed Mac's list, after one
confirmation whose default is No (`ClusterOnboardingDriver.startOver`). Reading
both Macs for the model list says each new reason the other Mac has not answered
(`reachMembers`'s `waiting`, from `OnboardingLive.localReachMembers`); on a Mac
paired before the run it ends with **Try again**, **Start over** and
**Quit**, also when it follows **Change model** in a ✗ outcome
(`ClusterOnboardingDriver.finishStart` keeps the run's `startOverRequest`).
The plan that follows needs the other Mac's report in the process that plans:
`OnboardingLive.localPlanModels` asks the other Mac again when it holds none,
as it does when its report predates the parts' last stop
(`ClusterOnboardingUpdate.reportPricesPlan`). The reading and the plan are
routed separately, so right after both cluster services start, while control
settles, they can run on different Macs. The plan used to fail there with "The
other Mac has not answered yet.", and a stopped pair's list offered only
**Start over** and **Quit** (seen on a DevNet pair after both Macs were updated
with their cluster services off).

**Pair again**, and **Start over** once confirmed, run `ClusterUnpairing.run`,
the steps of `darkbloom cluster pair --forget` (a leader tells its member, the
pairing store forgets the peer pin, the service leaves login with no pairing
left, the pair prefix records are reclaimed), then the ordinary pairing
ceremony, which stores a new record set for the current key
(`ClusterPairingStore.commit`). Nothing on the other Mac is changed beyond what
`--forget` already does: while it holds the old pairing, this Mac no longer
answers it, so it offers **Start over** (or **Pair again** when its
own key changed too).

Before a member removes a pair cache it saves the selected root, volume UUID
and, when available, root inode in its private pending-reclaim record. One
rename publishes a synced, single-link marker. A retry rechecks the marker
and syncs its directory before removing files. If unpair began with the pinned
volume detached, the first root confirmed at that path on the original volume
is bound by inode before cleanup. This identifies the first root observed on
return, not a directory that could not be observed while detached. A retry
does not act on a subsequently substituted directory or volume. A missing
pinned volume or an unverifiable lease leaves cleanup unresolved; shared
staging stays in place. A marker that cannot be used (an earlier format,
malformed, extra links or unsafe metadata) authorizes no removal and leaves a
retry unresolved; the next unpair replaces it, in one rename, with its own
intent for the current selection (a second `.cluster-*.tmp` link that an
earlier version's interrupted publication left is removed first). So does a
marker the next unpair cannot read because of an I/O error: an earlier
selection's pending cleanup is then dropped, and its files fall under the limit
for previously selected disks. While an
earlier unpair's cleanup waits for its original cache selection, a later
unpair on that Mac does not remove the current selection's pair cache; those
files follow ordinary TTL cleanup. A plan that lost its `in-use` file gets a
new one only while the member holds the cache root exclusively, so no rank is
starting there. An idle plan moves to
an inode-qualified `.retiring-…` name before its lock file goes. A later reclaim
can finish removing that identified empty directory after interruption without
treating a missing `in-use` in an ordinary plan as permission to delete it
(`ClusterMemberCacheControl.Store`, `ClusterPrefixPlanReclaim`).

Sources: `provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterOnboardingFlow.swift`
(`ClusterOnboardingDriver.pairAgain`, `startOver`, `otherMacSilentLine`, `member`, `pairScreen`),
`provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterOnboardingLive.swift`
(`OnboardingLive.resume`, `otherMacAnswers`, `unpair`) and
`provider-swift/Sources/ProviderCore/Inference/Distributed/Pairing/ClusterUnpairing.swift`
(`ClusterUnpairing`).

## The pairing's link key in the Keychain

A pairing's edge secret (the 32 bytes both Macs key their link control channel with) is a generic password in
the data-protection Keychain (`ClusterKeychainEdgeSecretVault`): `kSecUseDataProtectionKeychain`, the key epoch's
access group (`SLDQ2GJ6TL.io.darkbloom.provider.keys.e<epoch>`, DevNet's `….provider.dev.keys.e<epoch>`, the Secure
Enclave key's, `KeychainAccessGroup.currentKeys`; in debug builds `DARKBLOOM_KEYCHAIN_ACCESS_GROUP` overrides both),
`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, not
synchronisable, no access control, so the signed CLI and its LaunchAgents read it without a prompt once the Mac was
unlocked since it started. One item per other Mac: service `<install's keychain prefix>.cluster-pairing.edge-secret.<store>` (production `io.darkbloom.…`,
DevNet `io.darkbloom.dev.…`; `<store>` is 12 hex digits of SHA-256 of the store's real path, `storeTag`: the deepest existing
ancestor through `realpath`, then the rest, so the tag is the same before and after the folder exists, and two stores of
one build in two homes never share an item), account its pin, `kSecAttrGeneric` the pairing's link epoch and edge
(`ClusterPairingStore.binding(of:)`), so an item left from an earlier ceremony with the same Mac is never used; an item
without that binding reads as such an earlier one. `ClusterPairingStore.default` opens the store with that vault. A
store without one, or a process that holds no keychain access group at all (ad-hoc and local builds, tests: the
Keychain answers `errSecMissingEntitlement`), keeps 0.10.12's `edge-<pin>.secret` (one hex line, 0600); a signed build
that gets that status fails closed instead. `pairings.json` keeps each record's `link.secretFile` path, so 0.10.12
still reads the store, and that path stays the name a setup's `linkControl` gives the pairing's secret.

No build reads link keys of another key epoch (threat T-073): a build of an earlier epoch does not name a later epoch's
group, and the items earlier epochs left (the shared group `SLDQ2GJ6TL.io.darkbloom.provider`, and from epoch 3 on the
previous epoch's) are deleted at each start (`EarlierKeyRetirement`). So after an update that raises the key epoch
each Mac has a new Secure Enclave key and no link key, the roster names the keys the Macs paired with, and the Macs
pair again. Updates within an epoch keep both.

Each pairing's record is kept beside its link key too, so `pairings.json` is not trusted from the file alone: a
second item of the same service, account `record-<pin>`, holds the SHA-256 of the record's canonical encoding (sorted
keys, no whitespace) bound to the record's ceremony (`ClusterPairingStore.recordItem`). Only the signed app writes its
Keychain, so a record changed in the file (any field) no longer matches it, and `edgeSecret` refuses its key
(`ClusterPairingStoreError.recordChanged`, "the Macs must pair again"). The link key's own item keeps the binding it
always had, so a release before this one still reads it after a rollback. The first link key read after the update
gives every pairing of the store its record item (`bindLocked`; 0.10.12's files are moved in first, as before), so
existing pairs keep working, then marks the store bound with a third item, account `pairing-records-bound`, no secret;
a store's first pairing marks it once that pairing is stored. A link key is given only from a marked store.
From then on no key file is moved in any more: a made-up record with a key file of its own beside it never becomes a
pairing. A link key whose ceremony has no record item yet (one a release without them stored, before the update or
after a rollback) gets one for the record as it is then; a record item of the same ceremony that names another record
is the refusal. The last unpairing's sweep of the service keeps the mark. These reads are the link key's own: after the
Mac's first unlock, a locked screen changes nothing, and before it the link key was not readable either. A store
without a vault (unentitled builds) has no record items.

`ClusterPairingStore.edgeSecret` reads the item. With no item of this pairing, it takes `.edge-secrets.lock` in the
store (`flock`, as `commit` and `forget` do; a holder that doesn't let go within 10 s is not waited for, and each
step's own checks carry on), checks the caller's record is still the store's
(`pairingChanged` otherwise), reads the Keychain again, and moves 0.10.12's file in: add the item (create-if-absent), or
replace an earlier pairing's item; read it back and compare; then overwrite the file in place (the inode it read),
fsync and unlink. Any step may be cut short and the next read finishes it; a corrupt or unsafe file is refused and
kept; a file that vanished in between sends it back to the Keychain before it says the key is gone. A file still
beside an item of this pairing is removed only by a process started after the file was last written. A locked Keychain (`errSecInteractionNotAllowed`)
refuses with `keychainLocked` and changes nothing; `ClusterSetupLinkExchange.pairing` callers that take an unreadable
store for "nothing changed" retry it each tick, and `cluster status` says to log in once. Pairing and unpairing while
locked are refused before anything changes; unpairing deletes the item, and the last unpairing, while it holds the store's lock, every item of the store's
service. The move does not rotate the secret: a copy of 0.10.12's file (a backup, a snapshot) stays valid
until the Macs pair again.

A saved setup's `linkControl.secretFile` that names this install's `cluster-pairing/edge-<16 hex>.secret`
(`ClusterLinkControlAttachment.namesPairingSecret`) resolves through the pairing store
(`DistributedInstalledLinkSecret`: the link keying, the start's `DistributedInstalledValidation.linkSecretMetadata`;
the setup save needs no file for it). Any other name is a private file, as before.

A rollback to a release older than `ClusterLinkKeyRollback.firstKeychainRelease` (0.10.13), which reads link keys only
from files and links with the older link handshake, gets no key: `UpdateRecoveryStore.rollback` (every updater
rollback: `update --rollback`, the pair's follow-rollback, the cluster candidate recovery, the watchdog) and
`recoverInterruptedTransaction` write no `edge-<pin>.secret` for it, and only log where each pairing's key stays
(`ClusterLinkKeyRollback.keep`). Such a release then links with none of this Mac's pairs: no pair speaks the older
handshake again, the owner's own pairs included. The items stay in the Keychain, and a pair links again once both
Macs run 0.10.13 or later. A pairing an earlier release makes with its own file meanwhile (as a 0.10.12 installed by
hand, which also finds no file, asks to) is not moved in by a bound store (the record items above): the Macs pair
again on 0.10.13 or later. A rollback to a later release needs nothing.

Sources: `libs/darkbloom-cluster/Sources/DarkbloomClusterSecurity/ClusterEdgeSecretVault.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterSecurity/ClusterPairingStore.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/LinkControl/DistributedInstalledLinkSecret.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/Pairing/ClusterPairingStore+Install.swift`,
`provider-swift/Sources/ProviderCore/Update/ClusterLinkKeyRollback.swift` and
`provider-swift/Sources/ProviderCore/Update/UpdateRecoveryStore.swift`.

## The doctor after this Mac updated with its pair stopped

The cluster service sets a pair up again after an update only while the pair
runs (`ClusterService.checkForUpdate`). A pair that was stopped while its Macs
updated keeps a saved setup that pins the previous release's worker until its
next start, so `DistributedInstalledValidation.validate` fails its worker check.
`cluster doctor` reports that as a `warning`, not a failure, only when all of
these hold (`DistributedInstalledValidation.pinsEarlierReleaseWorker`):

- the installed worker differs from the pin;
- the pin is the worker in the kept rollback copy, the release this Mac updated
  from (`SelfUpdater.keptRollbackWorker`, read without the update lease);
- every other pinned file verifies, in `validate`'s order (`verifyPinnedFiles`).

A pair left stopped across more than one update pins an older worker than the
kept copy. It is a `warning` too when, instead of the kept copy's match, the
setup names this build's own worker (the one in the running app,
`ClusterBundledHelpers.defaultWorker`) and that worker is signed like this
provider: the same certificate and the worker's identifier, every architecture
strictly (`DistributedInstalledValidation.pinsAnotherBuildsWorker`,
`DistributedInstalledHelperSignature.signsWorker`). So it is neither foreign nor
changed, and the next start's re-plan, which pins the worker the setup names,
pins this release's. A setup naming another worker (a second app, `--worker`),
or a build without this project's certificate, reports the failure.

Anything else that differs stays a failure. `darkbloom doctor` shows the warning
as WARN, and `cluster doctor` exits 0
(`ClusterInstalledMetadataChecks.localInstalledMetadata`,
`ClusterDiagnosticsReport.Outcome.warning`).

## A paired cable port's own address

`darkbloom cluster link`, `darkbloom cluster doctor` and the guided setup judge
whether the cable port is isolated
([findings](../reference/configuration.md#link-setup-v2-isolating-the-cluster-port)).
`clusterSubnetInUse` blocks the isolation when another interface or route
already uses the cluster subnet `10.219/16`. Once the port's own address has
carried traffic, which pairing does, macOS reaches that address through the
loopback with a cloned host route (`10.219.13.112  <MAC>  UHLWIi  lo0`). That
route is how the Mac reaches the port's address, not a second use of the
subnet: the route reader counts a loopback host route to an address that an
interface carries on that interface
(`ClusterLinkNetworkFacts.clusterSubnetRouteInterfaces`), reading the
`ifconfig -a` text the readiness probe already took
(`ClusterLinkIsolationInspection.machine(run:interfaceListing:)`). Only interface
names leave the reader. Another interface's address in the subnet, a route into
it through any other interface, and a loopback route to an address the port
does not carry still block.

Sources: `provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkNetworkFacts.swift`
(`ClusterLinkNetworkFacts.clusterSubnetRouteInterfaces`) and
`provider-swift/Sources/ProviderCore/Inference/Distributed/Diagnostics/Link/ClusterLinkIsolationInspection.swift`
(`ClusterLinkIsolationInspection.status`).

### Which port the cable is in

A cable in a USB-C port that is not Thunderbolt brings up no RDMA port, so the
link reads `noActivePort`, the same as no cable. On a Mac Studio with M4 Max and
on a Mac mini the front USB-C ports are not Thunderbolt; every Mac Studio and
Mac mini with Thunderbolt 5 has it on the back. The `noActivePort` guidance
(`ClusterLinkReadinessState.guidance`), the guided setup's "Next:" line
(`ClusterLinkSetupFlow`) and the setup wizard's link line therefore name the
ports on the back for a Mac Studio or Mac mini. Darkbloom does not read which
physical port a cable is in.

## GLM tool-stream completion

GLM tool output uses the SDK GLM parser to validate the complete tool suffix at
end of stream. Malformed suffixes fail before residual text or any parsed call is
published, including when a valid call precedes the malformed suffix. Auto mode
returns a generation error. Forced-mode output validation maps failure to tool
noncompliance (422), but public GLM required/named admission remains unsupported;
this defense does not advertise constrained decoding. Void bridge shutdown logs
a fixed retirement-failure diagnostic without including the caught error payload.

## Finite GLM paired-control retirement

`GLM5NextCalibrationPairedControl.requireTerminalContextLocked` uses one returned
peer status value for the frozen connection identity and terminal connected or
expected-close decision. The low-level reader can update status while the ordered
disconnect callback waits for the channel condition; repeated status reads can
combine observations from either side of an expected close.

The narrow terminal path requires both validated retirements and local ownership
drain before arming an exact archive-digest acknowledgment. The application still
consumes that acknowledgment in sequence and confirms outgoing delivery. A
replacement connection, malformed acknowledgment or operational disconnect fails
the channel. Pair identity rechecks and durable archive/fence retirement remain
mandatory. See `provider-swift/Sources/ProviderCore/Inference/Distributed/Calibration/GLM5NextCalibrationPairedControl.swift`
(`exchangeTerminalAcknowledgment`, `requireTerminalContextLocked`),
`provider-swift/Sources/ProviderCore/Inference/Distributed/Calibration/GLM5NextCalibrationDispatch.swift`
(`execute`, `drainLocalOwnership`) and
`provider-swift/Sources/ProviderCore/Inference/Distributed/Calibration/GLM5NextCalibrationDispatchFence.swift` (`finish`).

## Measured tensor-parallel costs

`ClusterDecodeSplit` preserves an actual measured shard step at its measured
share, including a half that runs slower than the whole model. The nonnegative
floor/weight model is a fallback for devices without measured shares; it cannot
cap or replace an exact measured point. Equal-rank and fractional-share lookups
agree on those points. Once shares are measured, the whole model's step is no
point of the line: a shard runs other kernels on float32 partials (the M3
Ultra's 27B shard at 2/3 stepped in 32.1 ms on c38 kernels; its whole model
stepped in 26.1 ms on 2026-10-14), so a line drawn to it predicted larger
shares faster than smaller ones. Between
measured shares the step is interpolated; past them it follows the nearest
segment (one measured share: in proportion), bounded by proportion to the
nearest measured share and by that share's own step.
`ClusterServedCalibration` can therefore retain a severe observed slowdown when
the next plan compares tensor parallel with a pipeline. It scales every share
point of a device by its decode factor, not only the served share's, so the
ratio measured between the ranks stands; a share's prefill without a probe of
its own is predicted from the nearest measured share in proportion, as the half
already was. Finite, positive speed-record validation, unmeasured hardware
priors, memory gates and qualification rules are unchanged. A calibrated
estimate is not a new hardware qualification or a batch-throughput measurement.
Source:
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterTensorParallel.swift`.

## Link probe history and tensor-parallel visibility

Every load over the cable measures the link before it reads a weight
(`QwenTensorParallelLinkProbe`), and the serving leader records the probe per
unordered member pair in owner-only `~/.darkbloom/cluster/link-probes.json`
(`ClusterLinkProbeHistory`). The file keeps each pair's last eight probes from
the last 30 days. Schema `darkbloom_cluster_link_probes_v1` is unchanged:
`pairs` still names the latest probe, which carries the earlier ones in
`earlier`, newest first. A file an earlier build wrote reads as one probe, and
an earlier build reads the latest probe of a new file. Every plan of the pair,
initial setup and automatic batch replacement alike, prices the link with
`ClusterLinkCosts(measurements:)`: each figure (the reduction's fixed part and
per-byte slope, a pipeline step's records, a record's fixed part and per-byte
slope) is the median over the keyed probes, or over the plaintext ones when no
keyed probe exists. A pipeline's prefill pays one hop per chunk and cut, priced
as the bytes that cross (the chunk's rows of the residual,
`ClusterModelLayout.boundaryBytesPerToken` each) at the records' per-byte slope
plus a record's fixed part, both from the probe's 64 B and 4 MiB records
(`ClusterLinkCosts.chunkHopSeconds`). A GLM chunk carries 2,048 x 32,768 B =
64 MiB, and pricing every hop as the probe's one 4 MiB record undercounted it:
on the pair's measured probe a 32K-token prompt's 16 hops cost about 0.6 s, not
0.04 s. The saved probes give the fixed part whichever build recorded them, since
the file keeps each probe itself; link costs an earlier build encoded (the plan
tool's `--link` file) have none (`recordFixedSeconds` absent) and still price
every hop as their large record. The latest probe alone flipped the choice between loads: one pair's
sealed all-sum varied from 43 to 109 µs per reduction, and its 9B breaks even
near 70 µs. A new load moves the median by at most one place, and one odd load
does not move it. An upper quantile was rejected because it would bias every pair
against tensor parallel on top of `tensorParallelMargin`. One probe gives
exactly what `ClusterLinkCosts(probe:)` gives.

The product places tensor parallel first wherever it fits (owner rule,
2026-10-24: if tensor parallel fits it should always be faster;
`ClusterPlacementPolicy.tensorParallelFirst`, set by `ClusterPlacementFlow` and the
request router). Within each hardware group a tensor-parallel candidate ranks
ahead of every other mode, fastest split first, whatever the predictions say,
and neither `tensorParallelMargin` nor a kept mode holds it back; a group that
loads now still goes ahead of tensor parallel that would not. The reason line
then gives the rule ("Tensor parallel: the model fits, so both Macs share every
layer of every token.") unless tensor parallel is also predicted faster, when it
says the gain. Predictions are still made and reported. A family whose plan
states `ClusterTensorParallelChoice.fastest` (Gemma 4, MiMo V2.6) is exempt: it is
placed in tensor parallel only where predicted faster, on every rank's measured
share step ([Gemma tensor-parallel
placement](#gemma-tensor-parallel-placement)). A first placement, before
any load measured the link, plans tensor parallel on the keyed reduction a forced
plan assumes (`tensorParallelAssumesUnmeasuredLink`, labelled as assumed), so a new
pair's first setup is tensor parallel too: every plan made by `ClusterPlacementFlow.decide`
(the onboarding, **Change model**, the re-plan after a Darkbloom update or after two load
refusals) is a first placement in this sense. Since tensor parallel's place no
longer depends on the link's speed, the first load's keyed probe changes no
choice, and nothing has to re-plan a pair after it. A pair still serves a
pipeline when its plan had no tensor-parallel candidate that loads as the Macs
were then (a hardware group that loads now goes first), when the model or the
policy leaves tensor parallel out (its features, a private image profile, a
quote for another mode, a cross-cable check that diverged at the shape), or
under a developer's forced mode; a pipeline chosen for memory stays until the
next plan of the pair, which nothing starts when memory frees. An automatic batch replacement
(`DistributedAutomaticBatchPlanner`) never assumes a rate: it prices only the
pair's own fresh, keyed, owner-only link record, and without one it keeps the
running setup. The planner's own default, and the plan tool without
`--tensor-parallel-first`, keep the speed comparison.

The planner records a short note, which the setup's model list no longer says
(`ClusterOnboardingModelChoice.listLine`), when a model's layout has a tensor-parallel plan and the
planner splits it otherwise, for example `tensor parallel: slower here`, `about as fast`
(inside the margin), `not measured yet` (predicted faster on the device index
alone, for a family chosen only where faster), `does not fit now`, `link unmeasured`,
or `no tensor parallel for this model`. The note comes from the planner's own assessment
(`ClusterPlacementExplanation.tensorParallelNote`, carried in
`ClusterSetupPlanSummary.tensorParallelNote`). It has at most 33 characters, and
the list keeps one line per model. A model without tensor-parallel facts gets no
note. When a placement policy leaves out a whole
mode family, it can name the reason (`ClusterPlacementPolicy.modesReason`, kept
as `ClusterPlacementResult.modesReason` and omitted otherwise). The reason line
then says so instead of comparing with a mode it never placed. For example, it
says "Tensor parallel: pipeline is left out (Qwen3.8 27B keeps images, video and
committed-token logprobs only in tensor parallel)." rather than "no pipeline
placement fits these Macs". The plan tool's `plan` reads the same saved probes
when it is given no `--link`, or `--link-probes FILE`, says what it found, and
prints the reductions' cost in ms or µs. Source:
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterLinkProbeHistory.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterRequestMix.swift`
and `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterLinkProbeHistory.swift`.

## Tensor-parallel share probes

A dense Qwen tensor-parallel load times its own share before its ready record
(`QwenTensorParallelShareProbe`), with no peer traffic: the shard is loaded with
`QwenTensorParallelSwitchableReduction`, which forwards every all-sum to the
pair's group except during the probe, when it returns the rank's partial
unchanged. After the weights and the KV host, one throwaway request of 64
synthetic tokens on a one-lane KV host of its own is prefilled, then two
warm-up rounds and seven timed ones of the plain decode step (one row, one
token, as the batch path decodes it) and, when the load serves the model's
speculative head, of the verify window (one row, depth + 1 tokens, verified and
settled). The ready record carries the medians in microseconds and the rank's
share in per mille of the divided parts (`ClusterWorkerShareProbe`, omitted when
absent, so a record without it reads as before). The request is retired and its
pages freed, and the freed-buffer cache is emptied. The probe's memory is the
load's own batch ledger for a one-lane request of its size, with the loading
headroom, asked of the gate without a reclaim; the batch owner's allocation
baseline is taken before it, so the widened projection constants its forward
keeps count as a first request's would. Each phase's timed rounds stop 1.5 s
after its first timed round. The prefill and the warm-up rounds do not count
against that budget: the probe is the loaded model's first forward in its
worker process, and the kernels compile on first use. No round starts 8 s after
the probe started, prefill and warm-up included, which is less than the 10 s
deadline margin. Memory the gate does not admit, a load deadline nearer than
10 s, fewer than three timed rounds in the budget (`skipped=budget`), the 8 s
limit (`skipped=limit`) or any error gives no probe, never a failed load; only
a throwaway request that cannot be retired fails it. The Gemma probe
(`Gemma4TensorParallelShareProbe`) uses the same rounds, budget and limit
(`QwenTensorParallelShareProbe.rounds`).

The serving leader records both ranks' probes when the pair becomes ready, next
to the link probe, in owner-only `~/.darkbloom/cluster/share-probes.json`
(`ClusterShareProbeHistory`, schema `darkbloom_cluster_share_probes_v1`), by
model artifact SHA-256 and member ID: each member keeps its newest point per
share, at most eight, from one worker build (a probe from another build starts
the member again), for 30 days; at most four members per model and eight models,
the ones measured last. Every plan of the pair (`ClusterPlacementFlow.decide`:
the plan command, the setup screen and automatic batch replacement) adds each
member's points for the model to its share rates (`addingShareRates`; a load
that serves the speculative head is rated by its verify window, the window's
target positions over its step, since its rounds run windows; any other load
by one over its plain step) before served requests calibrate them; a point
already there, such as one served requests corrected, stays, and a speed known
only as a ratio takes none. A probe times decode only, so prefill predictions
are what they were without it. For a family chosen only where faster, these
points, or the shard rates requests served in tensor parallel corrected, are
what lets a plan choose tensor parallel at all ([Gemma tensor-parallel
placement](#gemma-tensor-parallel-placement)).

Measured with the same local timing on c38 kernels (27B, 2026-10-24), the M3
Ultra stepped 32.1 ms at 2/3, 24.9 at 1/2 and 22.5 at 2/5; the M5 Max 17.4 at
1/3, 26.1 at 1/2 and 29.2 at 3/5. The pair, bound by its slower rank, served
plain decode at 24.7 tok/s at 2:1, 26.5 at 3:2, 28.3 at 1:1 and 25.1 at 2:3.
With those steps as probes, the planner balances the 27B 1:1 after one load at
2:1 and keeps 1:1 after a load at 1:1 (`ShareProbeChecks`, constructed Macs).
Installed c40 (MTP depth 3) measured, at 3:2, the M3 Ultra at 31.3 ms per token
but 51.9 ms per four-column window and the M5 Max at 27.0 and 33.0 ms: per token
the M3 is faster, per window the M5 is, so balancing plain steps kept 3:2 while
the rounds were bound by the M3's windows; window rates balance them near 1:1;
memory fit still ranks first, so a split toward the M5 Max is chosen only when
its admitted memory holds that share.
Source: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelShareProbe.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterShareProbeHistory.swift`
and `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterShareProbeHistory.swift`.

## Batch-invariant tensor-parallel decode projections

Every affine projection of a Qwen tensor-parallel plain decode step, verify
window and batched row (the 9B and 27B dense rows; the attention and Gated
DeltaNet projections of the 35B A3B rows) runs through `AffineQuantizedVectors`:
one arithmetic for every vector, whatever the call's vector count, the vector's
place in it or the way the kernel divides it. MLX changes kernel with the
vector count (qmv for one vector, qmv_wide below the device's vector limit,
split-K QMM past it), so a verify window's position did not have the bits of the
plain decode step that computes the same token, and a row's bits depended on its
cohort's width. Now each window position equals that plain step byte for byte
(logits, captured hidden row and settled history, on both ranks), and each row
equals itself alone.

Products that still go through MLX's own quantized kernels keep a row's bits
at every row count through the cluster core's `MLX_QMV_BATCH_INVARIANT=1`, which
every cluster process (worker, single-Mac reference, tensor-parallel check) sets
before anything native unless its launcher chose a value
(`ClusterQuantizedRowRouting`, logged as `darkbloom-qmv-batch-invariant-v1`):
the core then runs 2 to (vector limit - 1) rows on qmv_wide, instead of the
routes MLX main added for those counts (upstream #4712: NVFP4, MXFP4 and MXFP8
at 6-16 rows; #4682: affine split-K from 8 rows), whose bits change with the
row count. One row still takes qmv, whose bits differ from qmv_wide's, so a path
that must equal a single row keeps it in a launch of single rows, as before.
Single-Mac serving leaves the switch off and keeps MLX main's kernels.

The arithmetic is one per process, resolved at start from the GPU family and the
weight's packing only, never from timing: its form (MLX qmv's scaled inputs, or
dequantized weights, each weight `s * q + b` rounded once and then one fused
multiply-add per weight and vector) and the words a lane takes per step (capped
to the weight's quantization group). The M3 Ultra (family 15) and the M5 Max
(17) take the dequantized weights at one word per lane, with layouts `a:4:4:1`
for one vector, `a:2:4:4` for two to four and `a:2:4:5` for five, and tiles of
four (`a:2:4:4`) past five. The M5 Ultra (`applegpu_g17d`, family 17) has its
own table in `architectureLayouts`, read before the family's: rows in registers
for two to five vectors (`b:2:2:4`, `b:2:2:5`) and family 17's for the rest.
On two M5 Ultra 256 GB serving the 27B pair the table cut the one-request round
from 35.3 ms (family 17's layout, same build) to 33.2 ms. Against the
`0.10.4-dev.branch.9` release (34.5 ms) it raised decode from 75.8 to 80.5 tok/s
at 256 tokens (62.7 to 66.8 at 1,024), with identical outputs.
The kernel also serves whole-cohort tiles (one tile
of eight, `b:4:4:8`, or tiles of sixteen, `b:2:4:16`, reading the weights once
for up to 32 vectors; a tile that runs past the call's end skips its missing
vectors), but no table selects them: on two M5 Ultra 256 GB serving the 27B
pair they lowered the four-request aggregate by 19 % (73.1 against 90.1 tok/s,
identical outputs). Other families take the scaled inputs and the generic
layouts. A layout (rows per SIMD group, SIMD groups, vectors per weight read,
up to 32) never changes a result. The kernel source pins the order of every operation
(contraction off, explicit `fma`, safe math), and byte-parity tests compare every
vector with its own call at rows 1-8 by columns 1-6, 2/4/8 bits, groups of
32/64/128, every layout (tiles of 1-32 vectors) and both forms. On the shard shapes, four vectors run
1.5-2.6x faster than MLX's own calls on the M3 Ultra (bf16 projections and the
FP32 row-parallel partials alike) and level to 20% faster on the M5 Max; one
vector runs level with qmv.

A row-parallel projection reads its bf16 activation directly into its FP32
partial (no widening launch, no FP32 copy of its scales), and its FP32 all-sum
is rounded by the residual step that follows it. Decode-shaped Qwen 3.5
forwards fuse, on the families measured byte-equal to the unfused operations
(15 and 17): each residual sum into the RMSNorm after it (`ResidualRMSNorm`),
the Gated DeltaNet convolution step (concatenation, depthwise convolution and
SiLU) and its q/k normalization, the attention output gate, the SwiGLU product,
and a single vector's gate, up and SwiGLU in one launch (a window keeps the two
projections: the fused kernel measured slower there). That one-launch SwiGLU
(`AffineQuantizedVectors.projectSwiGLU`) computes its sigmoid as MLX's
`Sigmoid` does, with `metal::precise::exp`; Metal's default fast `exp` rounds
the bf16 gate -6.84375 to another SwiGLU value. Only a tensor-parallel batch
session's one-row decode step takes that kernel (it needs
`Qwen35BatchDecodeScope.exactVectors`; single-Mac serving and
`darkbloom-cluster-tp-check run` never do), so with the fast `exp` a registered
27B row alone left the bits of its cohort and window steps. Tensor-parallel
serving output recorded with an earlier build differs only where such a step
met that gate, and is regenerated once.
`AffineQuantizedVectorsTests.swigluEqualsTheCompiledSwiGLUAtEveryGateValue`
compares the kernel with the two projections and the compiled SwiGLU at every
normal bf16 and f16 gate value. The convolution step's SiLU
(`GatedDeltaConvolution`) still uses the default `exp`, so it can round
differently from the unfused SiLU that prompt chunks of more than eight tokens
take (`Qwen35DecodeFusionParityTests` finds f16 and f32 differences); every
decode row count and window of up to eight columns takes that kernel, so rows
still agree. A residual stream
narrower than its norms (the Prism/Bonsai packs: FP16 packed embedding rows
under FP32 norms and projections) keeps the unfused sum that promotes it to
FP32 on every family (`Qwen35DecoderLayer.residualNorm`); the fused step
rounds a wider branch to the stream's dtype, which would keep such a stream in
FP16 and leave a producer stage's residual outside its FP32 contract. A 27B
step runs 934 non-view kernels instead of 1,862. Measured locally on the M3 Ultra's 27B shard
at 3/5 (2026-10-25, product path): the four-token verify window 24.3 ms against
37.3 ms on the c41 kernels, the plain step 16.9 against 18.2 ms. The change of
rounding means tensor-parallel references recorded before it are regenerated
once.

Each rank logs the arithmetic it resolved once per load (`darkbloom-aqv-kernel-v1
rank=... exact_vectors=on bits=... group_size=... family=... arch=...
arithmetic=... words_per_lane=... layouts=... swiglu_fused=...
residual_rms_norm=...`), and the pair binds whether the projections are
batch-invariant into its load agreement
(`qwen-tensor-parallel-decode-projections-v1`), so two ranks that resolved it
differently refuse to load rather than serve a mixed configuration; each rank's
words per lane is its own arithmetic and is not bound.
`DARKBLOOM_QWEN_TP_EXACT_VECTORS=0` keeps MLX's kernels for a diagnosis in a
developer's own process; an installed owner never forwards it to a rank (the
rank environment is an allowlist, checked by `InstalledSessionCheck`). Kernel
studies override the arithmetic and layouts through task-local values only;
no environment variable changes them.

Speculative drafts take the same kernel (`QwenTensorParallelMTPDecoder.draftsOnExactVectors`,
on by default). Every draft head call projects the rank's vocabulary shard
through `AffineQuantizedVectors` (`QwenTensorParallelMTPProjection.exactRows`),
and a round's later draft steps run all of a cohort's requests through one
assistant forward (`Qwen35InlineMTPAssistant.draftHiddens`,
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35MTPDraftRows.swift`): one
embedding, pre-FC norm pair, FC, decoder layer and final norm for the rows
together, every projection through the kernel with one vector per row, and
attention per row against that row's own pages and offset. A draft step
therefore reads each assistant and head weight once for the cohort instead of
once per row. A request drafting alone runs the same function with one row. A
round's first step keeps the request's own forward on MLX's kernels (it also
feeds the request's trusted history), with its head call on the kernel. A row
therefore proposes the same tokens alone and in a cohort of any width, byte for
byte on both ranks (`QwenTensorParallelExactDraftRowsTests`,
`QwenTensorParallelMTPHeadRowsTests`, and
`QwenTensorParallelBatchMTPTransitionTests.exactDraftRowsEqualTheirSoloRunsAndThePlainTargetAtEveryWidth`
at one to eight rows, with every proposal accepted and with proposals rejected).
This changes the drafts' arithmetic relative to MLX's kernels, so a proposal can
differ at a near-tie. Target verification decides every emitted token, so the
output stays the plain target's greedy tokens. Measured on one M5 Max rank
(2026-10-25, treatments interleaved, a thermally throttled machine), a cohort's
draft phase per round fell from 19.5 to 12.8 ms at four 27B rows and from 37.9
to 23.5 ms at eight (9B: 14.9 to 9.2 and 24.6 to 15.6 ms); one row stayed
within run-to-run noise. It covers assistants of one decoder layer with a dense
MLP whose projections are affine `QuantizedLinear` (2, 4 or 8 bits, groups of
32, 64 or 128): the 9B and 27B heads. Any other assistant drafts each row
through its own forward, as before. The pair binds the draft kernel into its MTP
load agreement (`draft-vectors=batch-invariant-affine`), so two ranks that
resolved it differently refuse to load. `DARKBLOOM_QWEN_TP_MTP_EXACT_DRAFTS=0`
keeps MLX's kernels for a diagnosis in a developer's own process; an installed
owner never forwards it to a rank. The single-Mac engine's drafts are
unchanged: it never calls `draftHiddens` and does not use the tensor-parallel
head.

Source: `libs/mlx-swift-lm/Libraries/MLXLMCommon/AffineQuantizedVectors.swift`,
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ResidualRMSNorm.swift`,
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/GatedDeltaConvolution.swift`,
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35BatchDecodeProjection.swift`
and `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelBatchSession.swift`.

## Served speed records and worker builds

The serving leader keeps a speed record of every request that computed its
whole prompt, completed, had the pair to itself and answered at least 64 tokens
(`ClusterServedSpeedRule.minimumCompletionTokens`), in owner-only
`~/.darkbloom/cluster/served-speed.json` (`ClusterServedSpeedFile`, schema
`darkbloom_served_speed_v1`, records `ClusterPairRequestTelemetry`): per setup
(model, mode, cut with any tensor-parallel shares, members in rank order) and
route, at most 32 per route and 512 in all, oldest out first. Each record names
the worker build each rank served with (`rankBuildSHA256`, rank order: the
SHA-256 of that rank's worker binary as the pair's admission identity names it,
the value share probes and the prefix SSD scope use); a record written before
builds were recorded has none and still reads. A shorter answer is
probe-sized: mostly its first token, its decode rate a handful of steps. Every
request Darkbloom sends to check a pair asks for fewer tokens (the warm-up
canary `ProviderLoop.clusterWarmupMaxTokens`, the setup's check
`ClusterSetupState.checkTokens`, the onboarding's test answer
`ClusterService.testAnswerTokens`), and readiness probes and short chats answer
fewer; such requests once set the request a plan was made for and decided the
served race between modes (2026-10-22: a pipeline decoding 39.6 tok/s was kept
over tensor parallel decoding 114.8). They stay in the telemetry, and the first
cold request a session serves on a route still warms that route whatever its
length. Every reader applies the rule again (`ClusterServedSample.fromTelemetry`,
`ClusterServedSpeedHistory.entries`, the plan tool's `--served`), so records an
earlier build kept read the same way; the request mix's 64-token floor on the
answer (`ClusterRequestMix.minimumOutputTokens`) stays for samples a plan is
given directly.

Each record also names how the request reached the pair (`serving`:
`ClusterServedScope.darkbloom` for a setup saved for coordinator pairing,
`local` for the leader's own API; `DistributedSessionFacts.serving`) and
whether the setup decoded with Qwen's resident tensor assistant
(`tensorAssistant`), and the leader keeps each combination's 32 newest apart.
A plan, the setup screen's served figures (`ClusterSetupPlanning.modes`) and the
router use only the records served the way they will serve
(`ClusterServedSpeedRecords.Setup.servedAs`): the same scope, and in tensor
parallel the assistant exactly when the plan has one. The served race reads
each mode at its fastest setup (`ClusterServedModes.figures`), so without the
split a local pair's assisted figure (a DevNet pair's Qwen: 34–36 tok/s) stood for
tensor parallel through Darkbloom without it (14–20). Served calibration skips
assisted setups: its device rates are one-token rates, and nothing there knows
the assistant's speed-up (`ClusterServedCalibration.measurements`). A record
from before these fields existed reads as before; it is an earlier build's,
which the build rule below already leaves out.

Every plan of the pair (`ClusterPlacementFlow.decide`: the plan command, the
setup screen with the other Mac's shared records, and automatic batch
replacement) and the leader's per-request router (`ClusterRequestRoutingBasis`)
turn the records into speed measurements (`ClusterServedCalibration`), and use
only those every rank of which ran the worker build the plan is for
(`ClusterServedSpeedRecords.servedBy`): each member's build as the pair
description names it, which the setups pin and every start checks the installed
worker against; the router takes the saved setup's pinned builds, and its setup
key names them. A record of another build, of two builds, or without a build
counts for no speed, and the plan says how many it left out under "Speed records
from served requests" (`N record(s) from other worker builds ignored`). The
request the plan is made for (`ClusterRequestMix`: the median prompt and answer
of the pair's served requests) still reads every build's records of the pair and
model: lengths are what clients sent, which no build changes, and without them
each update's first plan, which capacity changes then keep, would be made for
the layout's largest request instead of the pair's own. A build changes the
kernels a request runs, so a speed it served says nothing of another build's: on
the M3 Ultra + M5 Max pair (2026-10-25) the leader's records of builds before
c41, some served while the M3 Ultra was busy, kept steering the 27B's plans:
c41's first plan of it predicted about 20 tok/s (at 3:2), where c41's own share
probes predict 55.7 at 1:1. A new build therefore plans without served speeds
until it has served, from the share probes (its first load records its own,
starting each member again) and the link. The bound keeps no build apart: as the
new build serves, its records push an earlier build's out of their setup and
route, and records of a route it never serves wait, unused, for the 512 bound.
`darkbloom cluster status` counts the records by route. The plan tool reads them
only for a build it is told: `darkbloom-cluster-plan plan --served FILE
--served-build SHA256` (the capability record's `runtimeBinarySHA256`); without
`--served-build` it cannot know which build the plan is for, uses no record, and
says so. The checks replay the pair's own leader file (member and request IDs
relabeled) for the 27B with c41's share probes (`ServedBuildScopeChecks`;
through `ClusterPlacementFlow.decide` in
`PlacementSetupCheck.servedBuildRegression`): as they are, the pair's 131 speed
records of the model (87 of its 218 records answered fewer than 64 tokens) give
no speed and the plan is the one made without them, 1:1 at a predicted 55.7
tok/s for the pair's own request (96 prompt and 128 answer tokens); taken as
this build's, as every plan before the fix took them, they rescale every share
point and cut the prediction to 23.2 tok/s. The split itself
stays 1:1 there, since served tensor-parallel requests scale both Macs' share
points by one factor; the 1:3 toward the M5 Max appears instead whenever the
plan is made for the layout's largest request (8192 prompt tokens), where
prefill decides, which is why request lengths keep every build's records.
Source: `libs/darkbloom-cluster/Sources/DarkbloomClusterRemote/ClusterPairTelemetry.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterServedSpeed.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterRequestRoutingBasis.swift`
and `ClusterPlacementFlow.swift` beside it.

## Qwen3.5 routed-expert tensor parallel

The registered `qwen3.5-35b-a3b` and `qwen3.6-35b-a3b-vl-mtp-mxfp8` text targets
can use two equal tensor-parallel shares. `QwenResidentModelDefinition` advertises
the mode for these routed rows; `QwenTensorParallelVerifiedLoad.requireSupportedProduct`
checks the exact row and equal positive shares before source preparation. Vision
and the inline speculative head are not loaded for this target-only mode. The
existing whole-artifact identity, canonical inventories, pinned file reads and
memory gate still apply.

Qwen3.6's text projections and expert banks use affine4/group64. Its 80 routing
and shared-expert gate modules use affine8/group64 and remain replicated.
`QwenTensorParallelPlan.affineQuantization(forModule:)` preserves those per-module
settings during construction while every divided projection retains default
packing. The plan admits only complete routing-gate pairs for every layer;
missing, malformed, extra, non-affine or divided-module overrides are refused
before tensor reads. MXFP8 vision and MTP payloads remain outside this text path.
The existing uniform Qwen3.5 and dense packing is unchanged.

Every rank retains the routers and each expert, with half its intermediate
channels. Verified payloads fuse each expert's gate rows before its up rows:
`QwenTensorParallelPlan.disposition` assigns two ordered axis-1 ranges, and
`QwenTensorParallelSlicer.cut` gathers the same ranges from weights, scales and
biases. For width 512, rank 0 keeps `[0..<256, 512..<768]` and rank 1 keeps
`[256..<512, 768..<1024]`. The loader materializes each cut before releasing the
whole tensor; stored separate-bank diagnostic checkpoints retain their existing
cuts. A cut on an interior axis (input columns of every row-parallel
projection, expert rows, expert input columns) is copied once into a row-major
buffer: MLX's `take` on an interior axis returns a transposed view of its
gather, which every quantized matmul and expert gather copies whole to a
row-major buffer at each call (`ensure_row_contiguous_matrix`), so each decode
step used to copy every rank's expert banks and row-parallel weights. The
kernels read the same elements in the same order either way, so every product
is unchanged. The registered geometry gives each rank eight query heads, one KV head,
eight GDN key heads, sixteen GDN value heads and 256 shared/expert channels.

The expert down projection uses `Qwen35TensorParallelSwitchLinear` to compute
float32 partials and sum them before rounding, route restoration and router
weighting. The shared expert down projection's float32 partial is summed before
its sigmoid gate and the routed/shared combination. Both travel in one
collective: the sparse block computes the shared partial first
(`QwenTensorParallelRowLinear` is a `Qwen35TensorParallelPackedPartial`) and
`Qwen35TensorParallelSwitchLinear.carrying` packs it behind the expert rows of
the expert projection's collective, so a routed layer issues two collectives
(its mixer's and its MLP's) instead of three. The collective adds each element
across the two ranks on its own (one commutative float32 add, in rank order for
the sealed all-gather sum), so every expert and shared value is summed and
rounded exactly as two separate collectives would: logits and tokens are
bit-identical to the earlier schedule. Adding the routed and shared partials on
each rank before one hidden-width sum is not equivalent: the summed expert rows
are rounded to BF16 before router weighting and the shared row before its gate,
so a local pre-sum would weight unrounded partials and reassociate float32
additions, a different arithmetic contract. The pre-load agreement binds
`qwen-moe-down-projections-f32-sum-before-weighting-packed-v3`, so peers with
the separate collectives (`...-v2`) or the earlier combined-block reduction
refuse to load together; `darkbloom-cluster-tp-check` launches carry
`darkbloom-tp-launch-v5` for the same reason. Routed rows require float32
partials. Dense projections keep their existing arithmetic, collectives and
agreement fields. The routed path retains existing kernel eligibility; a
half-width projection can use a general kernel.
The MoE collective retains selected-expert vectors until weighting, so its
payload is chunk tokens times (top-K + 1) times hidden width times four bytes;
its two source partials exist beside the packed copy while it is built and are
charged separately (`QwenTensorParallelRequestBudget.packingBytes`). Placement
charges each collective by its own rows: a routed layer's
`layerPartialBytesPerToken` is one mixer row plus the top-K + 1 packed rows, so
the top-K rows are charged once a layer rather than the largest payload on every
collective (`ClusterTensorParallelFamilyPlan.decodeReductionSeconds`,
`prefillReductionSeconds`; families without per-layer bytes keep the scalar
charge exactly).
The Qwen placement and native LOAD paths share `QwenTensorParallelRequestBudget`:
full-model conservative state, canonical fused projections, retained float32
projection scales and offsets, the packed MoE payload's source partials,
attention workspace, three logits arrays, and eight individually
allocator-bounded authenticated
frames. The native path also checks its state, fusion and transient totals
against both admitted pipeline stage ledgers. This quote is a conservative
reservation floor, not a measured whole-process peak.
These structural cuts do not establish numerical acceptance or a speedup:
qualification must retain the existing comparator and near-tie rules.
Widening a row-parallel input to float32 also changes the arithmetic inside
MLX's quantized kernels: weights are dequantized in float32 (or TF32 on the M5's
neural-accelerator path, which `MLX_ENABLE_TF32` admits) instead of the single
Mac's bfloat16, so a tensor-parallel run is not the single-Mac arithmetic merely
reassociated. On the registered Qwen3.6 16,384-token qualification request this
precision change alone (the whole model on one M5, no split) moves step 10's
top-two margin from +1.0 to -0.125 logits, the choice the M3-leading pair made;
which rank's shard runs in TF32 decides the sign. Placement
uses measured keyed link costs and native rates and may select pipeline.

Code: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Resident/QwenResidentModelDefinition.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelVerifiedLoad.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelPlan.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelLinear.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelResidentRuntime.swift`,
`libs/mlx-swift-lm/Libraries/MLXLMCommon/TensorParallelSwitchLinear.swift`
(`TensorParallelSwitchLinear`, still also named `Qwen35TensorParallelSwitchLinear`),
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35.swift` (`Qwen35SparseMoeBlock`).
See [focused cluster tests](../developer/test.md#focused-qwen35-moe-tensor-parallel-checks).

## Gemma 4 tensor-parallel foundation

Gemma 4 26B A4B (`gemma-4-26b-qat-4bit`, `gemma-4-26b-8bit`) has a two-rank
tensor-parallel plan, SDK hooks, a resident runtime and one-Mac oracles.
`Gemma4ResidentAdapterDefinition` advertises `tensor_parallel_v1` beside the
pipeline, and the worker loads it into `Gemma4TensorParallelResidentRuntime`.
The planner places a Gemma pair in tensor parallel only where it predicts it
faster than the pipeline ([Gemma tensor-parallel placement](#gemma-tensor-parallel-placement)).

`Gemma4TensorParallelPlan` (`gemma4_heads_and_expert_channels_v1`) gives every
stored text tensor of both registered artifacts one cut and refuses unknown,
misaligned, untied-head and vision tensors:

| Part | Cut per rank | Collective |
|---|---|---|
| `q_proj`, `k_proj`, sliding `v_proj` | Rows of 8 query heads and their KV heads (4 sliding, 1 full); full layers keep K=V | — |
| `o_proj` | Input columns of those heads | FP32 partial summed before `post_attention_layernorm` |
| Dense MLP (2,112 = 33 groups) and every expert (704 = 11 groups) | Gate/up rows of half the channels; down input columns widened to whole groups | One packed collective per layer: every selected expert's FP32 row and the dense row, each summed before rounding, router weighting and its branch's post-norm |
| Router, norms, `layer_scalar`, embedding | Replicated | — |
| Tied head | This rank's half of the vocabulary rows (views of the embedding) | One per selection |

An odd group count cannot split evenly, so both ranks store the middle group.
Each rank's gate and up projections carry zero rows (zero words, scales and
offsets) for the other rank's half of that group. Those channels are exactly
zero, the shared down columns add nothing on the rank that does not own them,
and both ranks hold 1,088 dense and 384 expert channels: equal shares.
A layer issues two collectives and a decode step 61.

The registered QAT build is the catalog's QAT lattice revision
`2026-11-13-qat-lattice8-r1` (`Gemma4RegisteredSpecification`,
`Gemma4QuantizationLayout.qatLattice`): its routed experts are 4-bit in groups
of 32, and attention, the dense feed-forward, the router, the tied embedding and
the vision embedding 8-bit in groups of 64, each named in its quantization table.
The plan cuts each tensor at its own bits and group size
(`Gemma4TensorParallelPlan.groupSize(forModule:)`), but both channel splits
widen to the table's default groups of 64, the unit `Gemma4TensorShard` builds a
rank's local widths in: the experts still split 384 and 384, with the expert
down projection cut on its groups of 32 inside them, and a rank holds
9,465,661,500 bytes. A down projection grouped coarser than that unit is
refused. Before that, the plan split the experts in their own groups (352 a
rank), and `installTensorParallel` refused the rank's model (a DevNet pair,
2026-11-15).

`Gemma4TensorShard` builds each rank from the SDK's own modules with half the
heads and the local widths. `Gemma4TextModel.installTensorParallel` then sets
three things: the `o_proj` sum, the packed feed-forward
(`TensorParallelSwitchLinear.carrying`, generalized from Qwen's), and the
vocabulary-split head. A model without it runs the unchanged single-Mac path.
`Gemma4TensorParallelSelection` chooses across ranks:

- greedy: a two-value argmax collective;
- top-k logits and log probabilities: one gather of each rank's top-k and log-sum-exp;
- the whole row: `-0` padding, every bit kept, so the product's sampler draws the single-Mac token on every rank.

Oracles run on synthetic checkpoints with the 26B's structure scaled down:

- `simulated`: both real shards in one process, summing FP32 partials. Two
  ranks over the sealed loopback ring equal it bit for bit.
- `split-sum`: the whole model with each row-parallel projection replaced by
  two FP32 partials. It is the decomposition's oracle, bitwise equal to the
  ranks on the CPU. On an M5 Ultra GPU, a 1,024-row full-attention `k_proj` at
  prefill width rounds some rows unlike its 512-row half.

`tp-check gemma run --path paged` runs `full`, `simulated` and `tp` through the
resident runtime's own request path instead of the SDK's legacy caches;
`--layer-stride N` submits each decode step every N layers instead of the
product's `decodeLayerStride` (1), so a pair can measure the stride before the
product's changes (Qwen's measured choice is 8, `QwenTensorParallelLaunch`).
`--prompt-parts N` (shard or tp, paged) runs each prompt chunk's work after
attention in N row parts whose sums are issued as built
(`Gemma4TensorParallelPromptParts`; the product keeps 1): bit-identical to the
whole chunk on the GPU for two ranks while every op after attention is per-row,
not on the CPU backend, not exact with more than two ranks, and not enforced,
so it stays a bench option (two M5 Ultras: 4 parts, +13 % at 9,651 tokens).
`tp-check gemma lanes` serves several requests together through the batch
driver and checks each against itself alone.

### Resident runtime

`Gemma4TensorParallelResidentRuntime` serves over a keyed, authenticated data
plane, and every collective is the sealed all-sum. It serves the width its
setup saved ([tensor-parallel lane widths](#tensor-parallel-lane-widths)) as
batch lanes (`DARKBLOOM_CLUSTER_BATCH_LANES`, bound into the load agreement),
through the shared batch driver (`QwenTensorParallelBatchDriver`, with a Gemma
executor), which carries joins, stops, cancellations and retirements. A setup
saved without a width serves one request at a time.

- Load. `Gemma4TensorParallelVerifiedLoad` first verifies the whole artifact,
  as a pipeline load does (`prepareGemma4ResidentSource`). It then checks both
  pipeline stages' storage commitment and requires every text tensor to have
  the plan's shape, refusing anything else before a byte is read. Each tensor
  is one verified read, asked of the host memory gate first, cut to this
  rank's part and materialized at once.
- Agreement. `Gemma4TensorParallelLoadAgreement` binds the registered row's
  fingerprint, the mode's and the plan's terms, the prompt policy, the
  selection, the lanes, the KV storage and the prefix cache (on in this build,
  `Gemma4ResidentAdapterDefinition.tensorParallelKeepsPromptPrefixes`; off only
  by the diagnosis switch `DARKBLOOM_CLUSTER_PREFIX_CACHE=off`). A rank started
  with any other value refuses its peer before reading weights.
- Probes. The load measures the link (`QwenTensorParallelLinkProbe`) and this
  rank's own decode step with every sum local
  (`Gemma4TensorParallelShareProbe`). The ready record carries both.
- Request state. Each rank keeps its own KV heads of every layer (4 sliding,
  1 full on the 26B) on a paged host
  (`CBv2RequestGeometry(gemma4TensorParallelKinds:)`); pages grow with the
  request.
- Prompt. Each chunk runs through the product's CBv2 entry
  (`Gemma4TextModel.cbv2Prefill`, whose last layer keeps only the row it
  projects) under the registered prompt policy (`Gemma4PrefillProjectionScope`),
  on the request's chunk grid. A rank computes the chunk's experts in one shared
  dispatch per projection (`SwitchGLU.expertRowsByRow`: gathers never hinted as
  sorted, so each (token, expert) pair stays the M=1 product its own call
  computes) before the same packed collective of all 9 rows per token.
- Decode. One evaluation per step, with 100-operation command buffers. The
  step is submitted layer by layer as the host builds it
  (`Gemma4LayerSubmission`; evaluation order only). Lanes decode in one
  forward under the explicit batch decode scope (`Gemma4BatchDecodeScope`), so
  each row equals its request's own step bit for bit.
- Choice. Each step's token is agreed inside the step's own evaluation
  (`Gemma4TensorParallelChoice`):
  - greedy: the vocabulary-split argmax, carrying both ranks' stop flags in
    its one collective;
  - sampled: the whole row gathered to every rank, rank 0's draw with the
    product's sampler, and one small collective for the token and flags;
  - logprobs: a greedy request's from the vocabulary-split top-k gather, a
    sampled request's from the product's sampler on rank 0. The greedy
    token's logit is the row's maximum, agreed with the token, so its logprob
    is the gather's first even when an exactly tied ID leads the gather (which
    of a rank's tied IDs the partition keeps is not the argmax's rule). A
    gather that does not lead with that logit is refused on both ranks.

  A stop on either rank (cancel, deadline, memory, the owner's stop, pages
  that could not grow) ends both after the same step
  (`Gemma4TensorParallelRequestLoop`). A rank that stopped commits nothing
  more, but still ends at a stop token its peer commits.
  A greedy request's steps are built one ahead, in GLM tensor parallel's step
  order (`TensorParallelOneTokenLoop`): step k+1 is built on step k's lazy
  agreed token and submitted (`Gemma4TensorParallelPagedSession.submitDecode`,
  `CBv2OwnedRequestState.submit`, which commits the step on host-held
  frontiers and leaves native errors to the evaluation that reads it) before
  the host reads step k, answers the owner and commits, so the GPU and the
  collectives run while the host works. On two M5 Ultras GLM's pipelined step
  took 12.0 ms against 13.4 ms read-then-build; Gemma's pair has not been
  measured. The tokens are the read-then-build path's, with one exception, as
  in GLM's loop: a rank's own stop (cancel, deadline, memory) and a refused page
  growth ride one step later. So when rank 1 stops on its own or its pages run
  out, rank 0 may stream one token that the final count drops (the request then
  errors on both ranks: rank 0 refuses the peer's stop, and the worker session
  refuses a length finish short of the output count). And a refused growth, which
  still keeps the margin's rows, ends the request one token later than before.
  Never a token past a stop token, a length end or the owner's stop. Sampled
  requests, and greedy ones with logit bias or penalties (they draw through the
  sampler), are built ahead too: rank 0's draw is
  `QwenStageTokenSampler.sample`, the product's `CBv2DefaultSampler`, which
  advances its penalty counts with each drawn token on the device and its keyed
  step index with each draw, so a draw built before the previous token is read
  is still the draw at its output index with the history up to it; each step
  keeps its own lazy logprob gather (`takePendingStepLogprobs`). Greedy
  requests asking for logprobs read each step first: their vocabulary-split
  top-k gather is a collective evaluated on the host after the token is
  agreed, which would wait for the step built ahead.
- Prompt prefixes. Each rank keeps its own heads' state at a prompt's chunk
  boundaries as the Gemma pipeline keeps a stage's, in the pipeline's memory
  tier and the owner's encrypted SSD tier (`Gemma4TensorParallelPrefix`). A
  request restores the deepest boundary both ranks hold after one sealed vote
  and one sealed confirmation, or neither restores it, and then runs the rest
  of the prompt on the same chunk grid: a restore equals the cold prefill bit
  for bit. Solo requests and lanes alike
  ([Gemma TP prompt prefixes](prefix-cache.md#gemma-tp-prompt-prefixes)).

Memory is charged per rank (`Gemma4TensorParallelRequestBudget`; see
[hardware support](hardware-support.md#gemma-4-tensor-parallel-rank-memory)):
each request its own KV heads, attention transient, FP32 partials, vocabulary
rows and its own prompt's prefix capture; each rank once the conservative
activation floor, the freed-buffer cache and eight sealed frames. The transient
and the partials are a prompt chunk's, or a decode step's one row on every
layer where that is more: a step is submitted layer by layer in 100-operation
buffers, so several layers' temporaries are alive at once. Only requests
shorter than 30 tokens, prompt and output together, pay more (at most about
6.2 MB a rank); the LOAD quote is unchanged. The prefix memory tier lives in
measured free room, measured beside every lane's charge, and is not charged. A
lane is gated with every held lane's charge, the new one and the rank's
reserve. LOAD reserves the saved width: the allowance (one request and the
rank's reserve) and one more request's whole charge for each lane after the
first (`Gemma4TensorParallelRequestBudget.reservedBytes(lanes:)`), the figure
the planner priced the width at. Speculative decoding, media and a measured
activation floor are not built yet.

### Gemma tensor-parallel placement

`Gemma4PlacementFamily` states the plan's facts, so Gemma layouts list
`tensor_parallel_v1` and carry `tensorParallel`:

| Fact | Value | Source |
|---|---|---|
| `plan`, `ranks` | `gemma4_heads_and_expert_channels_v1`, `[2]`, equal shares | `Gemma4TensorParallelPlan.name` |
| `reductionsPerLayer`, `reductionsPerStep` | 2 (attention, packed feed-forward), 1 (vocabulary-split selection): 61 a decode step | `Gemma4TensorParallelPlan.reductionsPerLayer` |
| `partialBytesPerToken`, `layerPartialBytesPerToken` | 101,376 (the dense and 8 expert FP32 rows), 112,640 (with the attention row) | `feedForwardPartialBytesPerToken`, `layerPartialBytesPerToken` |
| `stateDividesByHeads` | true: each rank keeps its own KV heads | `Gemma4TensorParallelPlan.kvHeadsPerRank` |
| `requestAllowance` | the rank's reserve at the memory plan's longest request (32,768 + 32,768), where the allocator's bound is known | `Gemma4TensorParallelRequestBudget` |
| `choice` | `fastest_v1` | `ClusterTensorParallelChoice` |

Each stored tensor's cut is the plan's (`tensorParallelCut(ofStoredTensor:)`).
Both ranks store the down projections' middle quantization group and pad gate
and up with zero rows (`tensorParallelOverlapBytes`), so the layout counts those
bytes replicated and a rank's share is its exact cut: 9,465,661,500 bytes for
the QAT lattice revision (8,040,450,108 for the earlier QAT build),
14,915,635,260 at 8-bit, the bytes the worker's load gate admits
(`Gemma4TensorParallelVerifiedLoad.shardEntries`). The tied embedding is listed
at both ends of a layout; a rank holds it once and its head reads half of its
vocabulary rows, so each end counts as divided. The family also states its
routing, 8 of 128 experts (`expertRouting`, `isRoutedExpert`), so the hardware
prior reads 3,437,619,260 weight bytes per QAT lattice token.

**Prefill schedule.** A tensor-parallel candidate prefills serially
(`ClusterPrefillSchedule.planned`): every tensor-parallel runtime, Gemma's and
MiMo's included, admits only `serial_v1`, while a pipeline of the same model
takes the one-chunk lookahead. Planned with the lookahead, a Gemma or MiMo pair
in tensor parallel saved a setup its runtime refused at load (2026-11-03).

**The fastest-plan rule.** `ClusterTensorParallelChoice.fastest` exempts a
family from `ClusterPlacementPolicy.tensorParallelFirst`: its tensor-parallel
candidate is ranked by the planner's own comparison, which chooses it only when
it is predicted at least `tensorParallelMargin` faster than the best other
placement, and a kept mode holds it back as it holds any other mode. The
comparison reads the pair's measured link (`ClusterLinkProbeHistory`, the median
of its recent probes) and each Mac's share probes
(`ClusterShareProbeHistory`), else the hardware prior. Before any load measured
the link, a first placement prices tensor parallel on
`ClusterTensorParallelChoice.assumedReduction` (0.1 ms per sealed all-sum and
2.5 GB/s, the slow end of what pairs measured) and the pipeline's transfers as
free; an automatic replacement assumes no link and keeps the pipeline. Qwen and
GLM state no choice and keep tensor parallel first. Gemma states it because one
decode step is mostly a per-token floor that two ranks do not halve, while 61
sums cross the link: about 0.67-0.93x one M5 Ultra's decode, unmeasured
[INFERENCE].

**Feature parity before tensor parallel.** The guided step plans a `fastest`
family's tensor parallel only where it keeps every feature and caching behavior
of the mode it would replace (owner, 2026-11-01). Each mode's features come from
the worker's capability record (`ClusterRuntimeCapability.modeFeatures`, one
`ClusterServingFeatures` a mode), which the adapter declares beside its modes
from the facts its loads bind; the provider keeps no table of them:

| Feature (`ClusterServingFeatures`) | Gemma 4 pipeline / tensor parallel | MiMo V2.6 plain pipeline / `pipeline_mtp_v1` / tensor parallel |
|---|---|---|
| `promptPrefixReuse`, resident | yes / no | no / no / no |
| `ssdPrefixTier` | yes / no | no / no / no |
| `speculativeRounds` (MTP) | no / no | no / yes / yes |
| `maximumLanes` | 8 / 8 | 8 / 1 / 1 |
| `requestMedia` | none / none | none |
| `penaltiesAndLogitBias`, `stopHandling` | yes / yes | yes |
| `logprobs` (committed tokens) | no / yes | no / no / yes |

Gemma's come from `Gemma4ResidentAdapterDefinition.servingFeatures`, whose
`tensorParallelKeepsPromptPrefixes` its tensor-parallel load agreement binds
(`Gemma4TensorParallelLoadAgreement`). MiMo's come from
`MiMoResidentCapabilityMetadata.servingFeatures`: the widest lanes and paged
histories `MiMoBatchSettings` gives each mode, and
`MiMoTensorParallelResidentRuntime.servingFeatures`, whose lanes and prefix
setting its serving agreement binds and whose rounds are the depth the installed
owner launches every MiMo tensor-parallel worker with
(`ClusterMiMoTensorParallel.speculativeDepth`, bound by the speculative
agreement fields; [rounds](#mimo-tensor-parallel-speculative-rounds)). A record
without features (`ClusterRuntimeCapabilityCodec` writes no `modeFeatures`)
keeps its bytes.

`ClusterModeParity`, in `ClusterPlacementFlow.decide` beside
`ClusterModelFeaturePolicy.admissibleModes`, applies the rule before the planner
ranks anything:

1. The mode tensor parallel would replace is the one the plan chooses without
   it: the same policy with its tensor-parallel modes left out. Where no other
   mode places, every other mode is compared.
2. Tensor parallel must keep every feature of that mode
   (`ClusterServingFeatures.dropped(by:)`). What it adds (logprobs, wider lanes)
   never counts against it.
3. Otherwise its modes leave the policy, so no ordering (the margin, the
   evidence hold, a kept mode, a better hardware group) brings it back. The
   assessment's verdict is `dropsFeatures` (`ClusterPlacementPolicy.tensorParallelHeldForFeatures`),
   the plan's line says, for example, "Pipeline: tensor parallel would drop
   batch lanes up to 8 (it serves 1) that the pipeline keeps; held back until it
   keeps them.", and the model list says `tensor parallel: drops a feature`.
4. Where tensor parallel is the only mode that places, the plan refuses rather
   than save a reduced setup: "Only tensor parallel fits these Macs, and it would
   drop ... No reduced-feature setup was saved." The result's `modesReason`
   carries it to the setup screen.
5. The developer's forced mode (`DARKBLOOM_CLUSTER_FORCE_MODE`, debug builds)
   still places tensor parallel, and the plan says exactly what it drops.
6. A `fastest` family whose record declares no features keeps tensor parallel
   back: nothing shows it keeps them.

Gemma's tensor parallel keeps every feature of its pipeline, prompt prefixes
included, resident and on the SSD tier (`Gemma4TensorParallelPrefix`), so the
evidence rule below decides for it. MiMo's tensor parallel decodes in speculative rounds, so it keeps every
feature of the speculative pipeline (and of the compact-decode pipeline and the
phase split), and the evidence rule below decides wherever one of those is the
mode it would replace. It is held back only where the plain pipeline is: that
pipeline declares 8 batch lanes and tensor parallel serves one ("Pipeline: tensor
parallel would drop batch lanes up to 8 (it serves 1) that the pipeline keeps;
held back until it keeps them."). On equal idle Macs in the placement checks'
device model, with MiMo's rounds credited and the heads priced, that is 106 GB
for 128 + 128 and 118 GB for a fresh pair's 32,768 + 32,768; from 104 GB
(where tensor parallel first fits) every other size replaces the speculative
pipeline, and no size fits tensor parallel alone (a planner scan on 2026-11-01,
the measured 29 µs link) [INFERENCE: the checks' device model, not measured
Macs]. The tensor-parallel-first families (Qwen, GLM) declare no features and
are not gated. Applied to them, the rule would leave GLM unchanged (its tensor parallel
keeps prompt-prefix and SSD reuse and adds rounds, up to eight lanes, images, video
and logprobs) but would move Qwen3.5 9B from tensor parallel to its
speculative pipeline, which its records credit 1.74x: Qwen tensor parallel
decodes in rounds only with the explicitly quoted assistant
(`QwenTensorParallelMTPPolicy`, `ClusterQwenTensorAssistantPolicy`). Whether
they adopt it is the owner's decision.

**Evidence before tensor parallel.** A `fastest` family takes tensor parallel
only when every rank of the placement has a measured share step
(`ClusterDecodeSplit.measured`): a share probe of this model on that Mac
(`ClusterShareProbeHistory`; a speed record of this model's shard rates counts
for every Mac of its chip and OS build), or the shard rates that requests this
worker build served in tensor parallel corrected
(`ClusterServedCalibration.tensorParallelMeasurements`). Before that, a Mac's
share step comes from its device index (`ClusterHardwarePrior.weightSeconds`).
The index times each operation with its launch latency inside, so it overstates
the weight time a rank halves: for Gemma about 5.3 ms of an M5 Ultra's 11.1 ms
QAT 4-bit step, where the plan behind the rule infers 1.4-2.0 ms [INFERENCE]. A
tensor-parallel placement predicted faster by the margin on that prior alone
goes behind the best placement in another mode of its hardware group
(`holdingTensorParallelWithoutEvidence`). The assessment reports it as
`predictedFasterOnPriorOnly`, with the prediction, and its `evidence` says
`measured` or `priorOnly`; it is omitted for every other family. The plan's
"Tensor parallel or pipeline" line says, for example, "Pipeline: tensor parallel
is predicted 18% faster for requests of 128 prompt and 128 answer tokens (...),
but from the device index, not its own measured step; it can be chosen once its
step is measured on both Macs (a share probe at a tensor-parallel load, or requests
this build served in tensor parallel)." A plan that chooses tensor parallel on
measured steps adds ", on its own step as measured on both Macs". The setup's
model list says `tensor parallel: not measured yet`.

**A pipeline's step on an estimated whole model.** A pipeline decodes one whole
step across its Macs, each Mac its layers at its whole-model rate. Where that
rate is an estimate (`ClusterDeviceSpeed.wholeModelEstimated`: the device
index's, which is the weights' read time with no per-token floor, or the one a
tensor-parallel served record carries beside its measured shard rates) and a
share of this model was measured on the Mac, the planner takes the whole step as
at least that share's measured step plus the rest of the divided weights at the
index's rate (`wholeStepSeconds`): a larger share never steps faster. A
whole-model measurement is used as it is. On two M5 Ultras 256 GB the index put
Gemma 4 26B's whole step at 5.5 ms beside a measured half step of about 7 ms, so
the pipeline was predicted at about 170-183 tok/s against 107 in tensor parallel,
and the question recommended it; 59.9 and 105.1 tok/s were served. With the
measured half step the pipeline is predicted at about 95-100 tok/s, below tensor
parallel. The remaining gap to 60 is the pipeline's per-step cost between the
Macs, which the plan still prices as two small link records [INFERENCE].

The rule changes nothing else:

1. A tensor-parallel placement in a better hardware group (it loads now, no
   other mode does) still goes first, and a policy that leaves only tensor
   parallel places it.
2. The developer's forced mode (`ClusterForcedMode`) places it with nothing
   measured.
3. A kept mode is applied after the rule (`ClusterPlacementPolicy.keptMode`):
   tensor parallel that the pair served before a Darkbloom update is kept on
   the prior, as it is kept over any prediction, and a kept pipeline holds back
   measured tensor parallel.
4. Families without a choice (Qwen, GLM) ask for no evidence, under the
   provider's tensor-parallel-first rule or the plain comparison alike.
5. `rankQuoted`, which no `fastest` family uses, is unchanged.

Only a tensor-parallel load records share probes, so a pair first gets evidence
from such a load:

- the developer's forced mode (`DARKBLOOM_CLUSTER_FORCE_MODE=tensor_parallel_v1`,
  debug builds only);
- the morning real-pair A/B, when its tensor-parallel loads run through the
  installed session, whose leader records both ranks' probes
  (`DistributedInstalledSession`);
- a qualification run that loads tensor parallel through the installed
  session. Nothing else records probes: a `darkbloom-cluster-pair-check` run
  writes no history.

The probes are kept per model and member for 30 days, whichever worker build
recorded them, so a later plan of the same pair uses them. Gemma's
tensor-parallel load times a rank's share (`Gemma4TensorParallelShareProbe`)
before its ready record, which carries it to the leader. Served records count
only for the build that served them (`ClusterServedSpeedRecords.servedBy`).

On the planner's own figures (`PlacementChecks`, `GemmaTensorParallelChecks.swift`),
the comparison and the evidence rule choose as follows; the guided step's feature
parity then keeps the pipeline in every row until Gemma's tensor parallel keeps
prompt prefixes:

| Pair | Link | Request | Chosen |
|---|---|---|---|
| 2x M5 Ultra 256 GB | default (unmeasured) | 8,192 + 128, 1,024 + 128, 128 + 128 | pipeline |
| 2x M5 Ultra 256 GB | measured 29 us sums | 1,024 + 128 | pipeline |
| 2x M5 Ultra 256 GB | measured 29 us sums, no share probe | 128 + 128 | pipeline: tensor parallel predicted 1.25 s against 1.48 s on the prior alone |
| 2x M5 Ultra 256 GB | measured 29 us sums, share probes at 10.3 / 7.0 ms a half step | 128 + 128 | pipeline (1.63 s against 1.48 s) / tensor parallel (1.21 s) |
| 2x M5 Ultra 256 GB | measured 29 us sums, served in tensor parallel at 80 / 110 tok/s | 128 + 128 | pipeline / tensor parallel |
| 2x M5 Ultra 256 GB | measured 5 us sums, no share probe | 1,024 + 128 | pipeline: tensor parallel predicted faster on the prior alone |
| 2x M4 Pro 32 or 48 GB | default | 128 + 128 | pipeline: tensor parallel predicted 2.69 s against 3.05 s on the prior alone; on the 32 GB pair with share probes at 12 ms a half step, tensor parallel (2.82 s) |
| 2x M4 Pro 32 or 48 GB | default | 8,192 + 128 | pipeline |
| 2x M4 Pro 32 GB | measured 29 us / 109 us sums | 1,024 + 128 | pipeline (tensor parallel predicted faster on the prior alone) / pipeline |

A family opts in by passing `choice: .fastest` where it builds its
`ClusterTensorParallelFamilyPlan`; its layouts then encode `"choice":"fastest_v1"`
and its golden layouts must be regenerated. Nothing in the planner names a family.

Code map:

- `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Gemma4/TensorParallel/`
- `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4TensorParallel.swift`
- `libs/darkbloom-cluster-worker/Sources/TensorParallelCheck/GemmaCheck.swift`
- `libs/darkbloom-cluster-worker/Sources/DarkbloomClusterWorker/Execution/NativeWorkerRuntime.swift` (routes Gemma `tensor_parallel_v1` loads)

See [focused Gemma 4 tensor-parallel checks](../developer/test.md#focused-gemma-4-tensor-parallel-checks).

### Gemma 4 native context on a pair

A Gemma 4 26B pair serves the model's declared context, as one Mac serving it
does, in tensor parallel and in the pipeline: prompts up to 262,143 tokens and
up to 32,768 output tokens (the catalog's `max_output_length`) within 262,144
(`Gemma4ResidentAdapterDefinition.contextLimits`,
`QwenResidentContextLimits.Ceiling.native`). Before, the pair advertised
65,536. On a DevNet pair (2026-11-08) a streamed prompt longer than 32,768 tokens to
the leader's local API got a 200 and then "Response generation failed", and a
`max_tokens` above 32,768 got a 400 `output_too_long`.

LOAD, every quote and the planner still size the pair for the standard
request, 32,768 prompt plus 32,768 output tokens (`memoryProfile`). The
placement family plans it, and both ranks bind it into their load agreement,
so placement and LOAD are unchanged. A longer request is charged at its own
context when it is reserved, and each rank's live gate admits it or refuses
it alone:

- Tensor parallel: `Gemma4TensorParallelRequestCharge` takes LOAD's terms
  (`Gemma4TensorParallelRequestBudget`) at the request's context: this rank's
  own KV heads (10 KiB a token on the five full layers), the attention
  transient over its 8 query heads, the partials, the vocabulary rows and the
  prompt's prefix capture. At 262,144 tokens that is 10.4 GB a rank (3.2 GB of
  state, a 4.3 GB transient, a 2.8 GB capture), against LOAD's 2.6 GB at the
  standard request, beside the rank's 7.4 GB reserve and its 8.0 GB of QAT
  4-bit weights. READY's request capacity is the larger of LOAD's quote and
  one request at 262,144 tokens, a ceiling and never a grant. READY,
  and every keep-warm answer while no request or lane is held, carry the
  longest context the reservation gate admits now (`servingContextTokens`,
  `refreshServingContext`; kept prefix entries count as room). The paged
  host's bound is the profile's (`hostBound`); pages grow with each request.
- Pipeline: the adapter says whether its stages serve the whole profile
  (`ClusterRuntimeAdapter.pipelineServesWholeProfile`; the memory plan for
  every other adapter). The worker's stages
  (`LayerStageResidentAdmission.servedProfile`) and the provider
  (`ClusterModelFeaturePolicy.servedProfile`) both read that one rule, so a
  pair never advertises a context its ranks refuse. Gemma's pipeline serves
  its whole profile. Each stage charges the whole model's ledger
  (`Gemma4StateBudget`) at the request's context and, on a stage with a
  full-attention layer, one prompt frame's FP32 scores over the whole
  context: 6.4 GB and 8.6 GB at 262,144 tokens, against 2.0 GB and 2.2 GB at
  the standard request. Its lookahead frame does not grow with the prompt.
  READY's capacity covers the longest request
  (`QwenResidentRuntime.stageRequestCapacity`: the larger of the memory plan's
  planned bytes and one 262,144-token request with its prompt's prefill), each
  stage's KV host is bounded by that request, 262,144 tokens in 512-token
  chunks (`stageKVHostBound`), and each stage's serving context is searched up
  to 262,144; the pair serves the smaller of its two stages' contexts. `load`
  takes a stage's READY capacity and host bound from these functions, and a
  tensor-parallel rank's from `capacityBytes` and `hostBound`, so the tests pin
  them per stage and per rank
  (`ResidentAdmissionGemma4Tests.eachStageHoldsAndCoversTheLongestRequestItServes`,
  `Gemma4NativeContextTests.aRankHoldsAndCoversTheLongestRequestItServes`).
  A pipeline with lanes keeps its READY figure, as every lane owner of the
  stage modes does. A Gemma pipeline that keeps the
  one-chunk lookahead (the default) serves one request at a time: its
  prompt capture is charged and capped, and its running check asks only for
  what the request still needs (`requireContinuing`). One whose setup
  prefills serially serves the width it saved (one lane without a width), and
  a long lane needs more than its reservation asked. The lanes' running check
  (`QwenResidentRuntime+Batch.swift`, `memoryRefused`) asks on every pass for
  the first lane's whole charge, the others' state and the loading headroom,
  with no credit for what the lanes already allocated (tensor parallel's
  lanes give it). With the request prefix cache on, a lane's prompt capture
  is outside its charge: at most the cache's 32 frontiers per prompt, as on
  the one-request path, each with its own copy of every sliding-window
  layer's window (about 0.1 GB a stage), and one copy of the full-attention
  rows. Before that cap a lane kept every 512-token frontier: on the
  M5 Ultras (2026-11-10, four lanes) a 73,128-token lane grew 17.5 GB and a
  127,205-token lane 30.4 GB against charges of 4.6 and 7.6 GB. Capped, a
  lane grows at most about its charge plus 3 to 4 GB. It runs to its end
  with about twice its charge, plus the headroom, plus 4 GB admissible:
  about 24 GB at 131,072 tokens and 38 GB at 262,144 on a Mac of 96 GiB or
  more, where it is admitted with 12.1 and 19.3 GB (a stage's charge is
  7.8 and 15.0 GB; the headroom 4.3 GB, 2.9 GB at 64 GiB, 2.2 GB at 48 GiB).
  Those figures are the measured footprint less the frontiers the cap
  drops, not yet measured with it. In between, the lane gets the memory 503
  partway through its prompt, for that request alone and never a worker's
  end: the check refuses while the lane's charge and the headroom are still
  admissible. With about 20 GB of a Mac held by macOS, the provider and the
  stage's weights, an idle Mac of 64 GB or more runs a 262,144-token lane to
  its end. A 48 GB Mac refuses a lane past about 190,000 tokens and a 36 GB
  Mac past about 85,000, as does any Mac whose other work holds the
  difference: the serving context the pair advertises prices only the
  reservation. The M5 Ultras (256 GB) don't meet it. A stage whose memory
  refuses a request while it runs ends that request alone, on both ranks
  ([a pipeline stage's memory refusal](#a-pipeline-stages-memory-refusal-ends-that-request-alone)),
  as tensor parallel's ranks do.

The provider holds a request to what its mode serves
(`ClusterModelFeaturePolicy.servedProfile`: Gemma's whole profile in both
modes) as one Mac holds a request to its window. A `max_tokens` past the
output limit, or past what the prompt leaves of the context, is cut to fit
(`EngineV2Bridge.pairServedLimits`, by the rule that cuts one Mac's to its
window). A prompt that fills the context is refused with one Mac's 400,
`context_length_exceeded`, in one Mac's words
(`DistributedRequestRefusal.contextLengthExceededMessage`, one text for both).
A request longer than the context both Macs admit now gets one Mac's memory
503. Each refusal is thrown before a stream exists, so a streamed request gets
its status on the leader's local endpoint as on the pair's own API.

Fingerprints: Gemma's profile fingerprint changes, and with it the capability
record's `profileFingerprint`, both modes' load agreements, the installed
start's `profileSHA256` and request fingerprints. Bundled pair qualification
records do not bind it. Gemma setups re-plan after the update, as for any
worker change.

Sources: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Gemma4/Resources/Gemma4TensorParallelRequestCharge.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Gemma4/TensorParallel/Gemma4TensorParallelResidentRuntime.swift`
(`refreshServingContext`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Gemma4/Resident/Gemma4ResidentAdapterDefinition.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/LayerStageResident.swift`
(`servedProfile`, `requireWithinServedProfile`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterProtocol/ClusterRuntimeCapability.swift`
(`pipelineServesWholeProfile`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Resident/QwenResidentRuntime+Load.swift`
(`stageKVHostBound`, `stageRequestCapacity`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Gemma4/Resident/Gemma4ResidentFamily.swift`
(`Gemma4ResidentLoadedStage.requestAllowance`)
and `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Submission.swift`.

## A GLM pipeline pair serves its owner 262,144 tokens

A GLM-5.3-Flash pipeline pair serves the owner's own requests (the leader's
local API, `darkbloom cluster local`) up to 262,144 tokens: 262,143 prompt and
65,536 output tokens within that context. Requests through Darkbloom, the
slot's `request_limits` and the qualification envelope keep the memory plan's
32,768 + 32,768. Tensor parallel serves both the whole profile, as before.

- One rule, read by both sides: `ClusterRuntimeAdapter.pipelineOwnerContextTokens`
  (GLM's: 262,144; nil for every other adapter).
- Provider: `ClusterModelFeaturePolicy.ownerServedProfile` cuts the profile to
  it (`ClusterWorkerProfile.scope(contextTokens:)`), stored as
  `DistributedResidentExecutionProfile.ownerServed` beside `served`. The
  owner's request carries `DistributedRequestDeadlineContext.ownerRequest`
  (the bridge sets it for a request the local API binds `OwnerMemoryWait` to;
  a restriction of its deadlines keeps it). The engine's and the pipe owner's
  refusals, the bridge's cut of `max_tokens` (`pairOwnerLimits`), the refusal's
  words and both local `/v1/models` lists read `ownerServed` for it; the
  heartbeat (`requestLimits`) reads `served`.
- Worker: LOAD still reserves nothing for a request and the memory plan stays
  32,768 + 32,768. A serving pipeline rank admits on arrival up to its
  `GLM5NextResidentDescriptor.arrivalProfile` (the profile up to the owner
  context): `GLM5NextResidentAdmission.request`, the on-arrival charge
  (`budget(descriptor:contextTokens:)`) and the serving-context search
  (`servingContext`) read it. A rank whose LOAD reserves the request (tensor
  parallel's stage quotes, calibration) keeps the memory plan's.
- Charge: the geometric history charge (three copies of `max(256, 2N)`
  columns), plus the DSA indexer's FP32 prefill scores of one chunk over the
  context's pools beyond those of the memory plan's context
  (`GLM5NextRequestStateBudget.indexScoreBytes`, 0 within it), on a rank with
  a DSA layer. On two 256 GB Macs at cut 22, about 49 GB on the larger rank at
  262,144 tokens beside its 99 GB of weights.
- READY's request capacity is the rank's quotation at its arrival context
  (`GLM5NextServingResources.envelope`), so the pair's reservation limit holds
  the longest request. The pair's slot telemetry reports that sum as its
  `kv_bytes_capacity` (about 85 GB for two 256 GB Macs at cut 22, against about
  45 GB at the memory plan's request); the coordinator reads it for
  observation only, and a pair reports no token budget (`kv_bytes_per_token`
  0), so no public routing reads it. While an owner's request runs, the
  slot's `active_token_budget_used` (prompt plus `max_tokens`) may show up to
  262,144. A GPU whose working set can't hold the arrival quotation (below
  about 50 GB; no Mac that holds a GLM stage) fails its LOAD there.
- The private GLM image candidate's pipeline shares the adapter, so it takes
  the same 262,144 tokens on both sides.
- The serving-context log line (`darkbloom-serving-context-v1 ... profile=`)
  names the arrival context.
- Qualification: `darkbloom-cluster-pair-check` holds a GLM request to the
  limits its runtime serves (`QualificationLimits.servedLimits`: 1,048,575
  prompt and 65,536 output tokens at a 2,048-token chunk: tensor parallel's
  bound; a pipeline rank refuses a longer request than 262,144 on arrival),
  not the standard request, and its request files hold such a prompt's token
  IDs (`QualificationRequest.maximumFileBytes`, 16 MiB). A pipeline pair is
  qualified at 262,144 tokens and tensor parallel beyond. The product's pair
  chunk stays what its records chose (512 for GLM today); the charge assumes
  the profile's 2,048.

Sources: `libs/darkbloom-cluster/Sources/DarkbloomClusterProtocol/ClusterRuntimeCapability.swift`
(`pipelineOwnerContextTokens`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Resident/GLM5NextResidentAdmission.swift`
(`arrivalProfile`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Metadata/GLM5NextRequestStateBudget.swift`
(`indexScoreBytes`),
`provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterModelFeaturePolicy.swift`
(`ownerServedProfile`),
`provider-swift/Sources/ProviderCore/Inference/Distributed/DistributedResidentExecution.swift`
(`ownerServed`) and
`libs/darkbloom-cluster-worker/Sources/DarkbloomClusterQualification/QualificationLimits.swift`
(`servedLimits`).

## A pipeline stage's memory refusal ends that request alone

A layer-stage pipeline (the Qwen and Gemma 4 stages, GLM's, MiMo V2.6's and
GPT-OSS's) checks each running request against its rank's live memory gate, at
most every 250 ms:
kept prompt prefixes give way first, then the request's own prefix capture
(`QwenResidentRequestExecution.checkRunning`; the gate is
`QwenResidentRequestAllowance.requireContinuing`, GLM's `requireResources`,
MiMo's and GPT-OSS's `requireLive`, which share one gate,
`ClusterLiveMemory.requireStageRequest`).
Every running gate, in every mode, asks power and thermal state first (a
refusal there is untyped and fails the worker), then judges memory only inside
its typed block, so every memory refusal is a `QwenResidentMemoryRefusal`.
None asks the load's entry check (`QwenDenseStageLoadResources.requireInitial`)
first: its floor is one the gate asks on its own sample anyway, and its refusal
is untyped, so it would end the worker before the typed check ran.
Before 0.10.12 a refusal that remained was thrown from the request's `check`,
which also runs inside every transfer. The refusing rank left the data plane
mid-exchange and its worker exited (the worker coordinator's failure path), the
other rank lost its input, the client got an untyped 500 and the pair stopped
serving for about a minute (journey 3, D6). Now the refusal ends that request
on both ranks, and nothing else:

- **The stop latch.** The memory check moves out of `check` into a
  per-request latch (`QwenStageAbort`), polled where the rank owes its peer
  its next message or is about to run a forward: in each send and each owed
  acknowledgement of `QwenLayerStageGenerationTransport`, at rank 0's frame
  start (before its forward), before rank 1 consumes a boundary (before its
  forward), and in rank 0's one-chunk lookahead, which then prepares no next
  chunk. Only a memory refusal latches (`QwenResidentMemoryRefusal`). Power,
  thermal, native errors, the deadline and a cancel still throw. A recording
  (benchmark) request keeps the memory check in `check`. The gate is now asked
  at those points (still at most every 250 ms), about once per prompt chunk on
  the rank prefilling, where `check` used to ask it every 250 ms from inside
  the transfers: a refusal is acted on up to one chunk later.
- **The marker.** The stages' messages strictly alternate, so a rank that must
  stop owes exactly one next message, and its peer is already waiting for it.
  The rank sends a marker in that message's own record (type, label and size,
  so the keyed data plane counts and authenticates it as it would the
  message): length word `0xFFFF_FFF1` in a length-prefixed slot (boundary
  header, token, decision), an acknowledgement of phase `abortedMemory` in an
  acknowledgement slot, and a `qwen_stage_generation_abort_v1` packet as the
  body of a fixed frame (compact decode's frames, relays, the hand-off header,
  MTP rounds). Each is a value the message it replaces never takes
  (`QwenStageAbortWire`). A rank never stops in an array slot (a residual
  payload, a hand-off segment, an MTP window): an array always follows its own
  handshake, so the rank sends it and stops at its next control slot. Rank 0
  replaces only a decision to go on; one that ends the request anyway (end of
  sequence, length, the owner's stop) is sent as it is.
- **The handshake.** The peer receives the marker in the receive it was
  already in, answers with one confirmation (`abortConfirmed`, on a record of
  its own) and stops too. Both cancel the request's session (its KV, capture,
  MTP head history and any prepared lookahead boundary), return MLX's freed
  buffers (`Memory.clearCache()`), confirm each other's retirement
  (`exchangeAbortRetirement`: `requestRetired`, bound to the abort) and report
  the abort with the refusing rank. Neither transport is failed and no record
  is left in flight, so the next request runs on the same workers, data plane
  and prefix caches. Nothing of the aborted request is stored; kept prefixes
  stay on both ranks.

| State | Where a stop goes |
|---|---|
| Prefill | Rank 0 at the next boundary header, before its forward; rank 1 in place of `boundaryReady`, or of `boundaryConsumed` with its forward skipped (D6 was rank 1 here) |
| One-chunk lookahead | A latched rank 0 prepares no next chunk, reads `boundaryConsumed` (or rank 1's marker there), then stops at the next header |
| Decode, plain or compact | The token frame's header, token, `tokenAccepted`, decision and `decisionAccepted` slots; compact decode's boundary, token and decision frames |
| A published token | Rank 0 publishes a token and waits for the owner's answer before it decides, so a stop never crosses an answer; the client keeps the tokens it has |
| Pipeline MTP | Rank 1 at its round (before it drafts) or its result (before it verifies); rank 0 at its round decision, after the window it was sent |
| Phase split, alone route | Rank 0 at the hand-off header; rank 1 at `handoffReady` or `handoffAccepted`. After the hand-off, rank 1 at its next relay and rank 0 at a relay decision. On the alone route, rank 1 prefills the whole prompt by itself, so it takes a stop point before each of its frames, in the slot of the prompt digests it owes rank 0 next (`prefillAlone`, a prompt of more than one frame), and at those digests |
| Before the first frame | No stop point: the reservation's own gate admitted the request just before, and a refusal is caught at the first frame |

**Batch lanes** (`QwenResidentRuntime+Batch.swift`, wire v3; MiMo's and
GPT-OSS's `IndependentHistoryBatchDriver` on the same wire). A refusal
stops one lane, the newest still running (`QwenBatchMemoryStop`), never the
batch. Rank 0 polls before it builds a step's header, and rank 1 before its
reply, which names its lane in `memoryMask` (word 6). Rank 0 lets the lane
leave once it owes the owner no answer, with disposition 5 and the refusing
rank (slot word 27). Both ranks retire it as a cancelled lane is retired and
publish its abort. Neither polls again until that lane has left; the other
lanes run on.

**The worker, the owner and the client.** The runtime's `start` throws
`ClusterResidentRequestAbort` after its request scope ended cleanly. The worker
publishes `aborted(memory, rank)` then `retired(aborted)` (a lane through its
lane host), keeps its model and begins no forced exit (`WorkerCoordinator`).
The worker sessions accept `aborted` only for a running request, and on rank 0
only once the owner answered its last token. The owner
(`ClusterWorkerRequest.run`) reads both ranks' aborts, which must agree. It
cancels, fences and invalidates nothing, and counts the abort
(`ClusterWorkerPair.requestsAborted`); a cancel that crosses it changes
nothing. The owner's lease state retires it without quarantine
(`ClusterOwnerLeaseState.observeRetired`). The provider's lease ends the
request with the pair's capacity refusal (`DistributedMemoryAbort`:
`token_budget_exhausted: request requires N context tokens but only M available
on this cluster pair now (rank r's memory refused it while it ran)`). On the
pair's local API a request that isn't streamed then gets one Mac's memory 503,
and a streamed one its tokens, then an error chunk with `code`
`request_exceeds_node_budget` and the 503's words
(`DistributedHTTPEventStream.memoryFailureFrame`). Coordinator traffic gets
`capacity` (503) with `request_exceeds_node_budget`, as for the pair's refusal
at reservation. The worker's side of this path (a request or a lane aborted
for memory ends alone and the worker serves the next) is covered by its own
`WorkerTests` and `WorkerLaneTests`
(`libs/darkbloom-cluster-worker/Tests/LifecycleChecks/run.sh`), which CI runs
in shard 6 of Cluster Runtime Tests.

**Tensor parallel.** The ranks already stop a request after the same step
when either rank's own check asks (the stop slot each step's agreement
carries). Rank 0 then threw "The peer rank stopped …", and the Qwen and Gemma
batches failed whole on a refusal, so the worker exited either way. Now:

- **One request** (Gemma 4, GLM, MiMo): each rank records whether its stop was
  its memory gate's (`QwenResidentMemoryRefusal`, from
  `ClusterLiveMemory.requireTensorParallel`). The end-of-request agreement,
  which both ranks always reach, carries rank 0's count, finish and owner stop,
  and each rank's memory stop (`QwenTensorParallelStopRule.endWords`,
  `readEnd`; MiMo's one extra exchange). A local stop with a memory stop is an
  abort naming that rank on both ranks; a stop token, the length or the owner's
  stop end the request as before. Gemma's and GLM's steps (and GLM's MTP
  rounds) are built one ahead, so rank 1's flag rides the step after the one
  already built. When rank 0 ends the request in that step, at its stop token
  or its length, rank 1's stop came too late to change what the client gets:
  rank 1 reports rank 0's finish with the tokens it committed
  (`QwenTensorParallelStopRule.reconcile`), and both end cleanly. Two finishes
  that differ would fail the request on the owner, and the pair with it.
  Rank 1 likewise reports rank 0's client stop, with rank 0's tokens, when its
  pages could not grow as the owner stopped the request (within a step or two,
  so rank 0 heard the owner first). (MiMo reads a round's stops before it
  commits, and its plain decode reads each step before it builds the next, so
  its stop is never late.)
  An aborted request's state retires normally and nothing of it goes to the
  SSD tier. Gemma withdraws the prompt's capture. GLM stores a prompt's kept
  boundary when the prefill frame that reaches it finishes, so the rank that
  didn't refuse keeps that entry until it is evicted (the refusing rank's gate
  dropped all of its own), and a restore needs both ranks. The check runs
  after each committed token, as before.
- **A prompt's prefill** (one request: Gemma 4 and MiMo by default, GLM with
  one lane) runs its chunks without a check, as before, so a refusal is acted
  on at the first committed token. Meanwhile nothing the request allocates
  passes its reservation: the gate admitted its whole charge at its context
  (its state there, the largest frame's transients and, on a paged rank, the
  pages it grows chunk by chunk). What can change is the rest of the Mac, which
  the first check sees. A check per chunk would need both ranks to agree per
  chunk, an evaluated all-sum that ends the prefill's overlap of host and GPU
  work. Lanes need none: every prompt frame or slice is a step, and the check
  runs between steps.
- **Batches** (Qwen 3.8 27B in every width, its one-request singleton and its
  assistant lanes, and Gemma 4's lanes: `QwenTensorParallelBatchDriver`): the
  memory check leaves `check` for `memoryRefused`, polled at a step boundary
  (rank 0's plan, rank 1's report, and each build-ahead decision, which then
  asks for a barrier). A refusal stops the newest running lane alone, as the
  pipeline's batch does: rank 1 names it in its report's `memoryMask`, rank 0
  plans it to leave with disposition 5 once it owes no answer, both retire it
  as a cancelled lane, and it is published as aborted. The singleton host
  returns the abort as its completion.
- **GLM's lanes** (`GLM5NextTensorParallelLaneLoop.run(memoryRefused:check:)`):
  the same at each step's start. Rank 1 names its lane with 2 in that slot's
  leave word (`Report.memoryWanted`); rank 0 stops it running and publishing
  and lets it leave, once it owes no answer, with `abortedRank0` or
  `abortedRank1` (leave words 5 and 6).

Every pair mode is covered: pipeline and tensor parallel, one request or
lanes, MTP and assistant lanes, for every family that serves in it. Native
errors, protocol violations, a peer that doesn't confirm within the progress
limit, the deadline and power or thermal refusals fail the worker as before.

**The dev memory fault.** A dev or DevNet install can make a rank's memory
read as taken from the next request's Nth gate pass on (`ClusterMemoryFault`,
the file `~/.darkbloom-dev/cluster-setup/memory-fault`, read and deleted when a
request starts, never read in a production install). It changes only the
sample the host memory gate judges (`QwenDenseStageLoadWatch.admits`): no free
page and no file cache, as once another process has taken them. The policy
refuses that sample with its own sentence, so the first check that judges it
throws, as on a real Mac: a running gate's typed check, or a check outside it,
which would end the worker on a real Mac too. See
[the test guide](../developer/test.md#a-memory-refusal-on-a-real-pair-dev-memory-fault).

**Builds.** A pair forms only between Macs on the same build
(`ClusterConfiguration.peerBuildDiffers`), and each request's agreement binds
both ranks' builds (`rankBuildSHA256`). An older rank would refuse a marker as
a malformed message, and both workers would fail as they did before this
change. The worker protocol version and the coordinator are unchanged.

Sources: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Generation/QwenStageAbort.swift`
(`QwenStageAbort`, `QwenStageAbortWire`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Generation/QwenLayerStageGenerationTransport.swift`
(`stopIfLatched`, `exchangeAbortRetirement`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Generation/QwenLayerStageGenerationDriver.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/MTP/QwenPipelineMTPGeneration.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Resident/QwenResidentRequestExecution.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Resident/QwenResidentRuntime+Batch.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Generation/GLM5NextPipelineGeneration.swift`,
`libs/darkbloom-cluster-worker/Sources/DarkbloomClusterWorker/Execution/WorkerCoordinator.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterProcess/ClusterWorkerRequest.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/DistributedPipeExecutionOwner.swift`
and `provider-swift/Sources/ProviderCore/Server/Distributed/DistributedHTTPEventStream.swift`.

## MiMo V2.6 tensor parallel

MiMo V2.6 Flash (`mimo-v2.6-flash-mopd`) has a two-rank tensor-parallel plan,
SDK hooks, a one-lane resident runtime and one-Mac oracles. The registered row
lists `tensor_parallel_v1` (text only; the private image candidate stays a
pipeline candidate), and the worker serves it when a launch asks for it. The
planner chooses it only where it predicts it faster than the pipeline
([MiMo tensor-parallel placement](#mimo-tensor-parallel-placement)).

`MiMoTensorParallelPlan` (`mimo_v26_heads_and_expert_channels_v1`, CPU metadata)
disposes of every name in the registered 1,732-tensor inventory. The 1,103 text
tensors are divided or replicated; the 629 MTP, vision, audio and speech tensors
are excluded by name and refused as text, as is any unknown or misaligned name:

| Part | Cut per rank | Collective |
|---|---|---|
| `q_proj`, `k_proj`, `v_proj`, sliding sink bias | Rows of 32 query heads and the KV heads they read (2 full, 4 sliding); head dims 192/128 as stored | — |
| `o_proj` | Input columns of those heads (4,096) | FP32 partial (its BF16 input widened exactly), summed in FP32, rounded once, before `post_attention_layernorm` |
| Dense layer 0 (16,384) | Gate/up rows, down input columns (8,192) | Same contract as `o_proj` |
| Routed experts (`[256, out, in]` banks) | Gate/up axis 1, down axis 2: 1,024 channels, 32 MXFP4 groups | Each rank's 8 expert rows from the stock banks and decode kernels, stored as FP32, combined locally in FP32 with the router's weights; one FP32 row summed, rounded once |
| Router, norms, embedding | Replicated | — |
| Untied `lm_head` | This rank's 76,288 vocabulary rows | One per selection |

Every equal half lands on whole quantization groups and packed words, so no
rank stores padding: 84,013,770,176 B of text weights per rank. A layer issues
two collectives of one 16,384 B row per token, and a decode step 97. Decode runs
in MTP rounds by default, the three heads replicated whole beside the shard
([speculative rounds](#mimo-tensor-parallel-speculative-rounds)).

The routed experts' partial is not the Qwen and Gemma one, which sums every
selected expert's FP32 row across ranks (`TensorParallelSwitchLinear`). A
MiMo rank keeps the stock half bank, so decode stays on the MXFP4 expert
kernel (`MiMoV26DecodeExperts` takes only a plain `QuantizedSwitchLinear`),
and one FP32 row crosses per token instead of eight: 16,384 B instead of
131,072 B per routed layer at the registered width.

Every row-parallel product takes an exact FP32 widening of its BF16 input, so
its partial is stored as FP32 and the only rounding is the one after the
cross-rank sum. This is arithmetic contract v2
(`MiMoTensorParallelPlan.arithmeticAgreementFields`, in the load agreement and
the plan fingerprint); v1 stored each partial as BF16 first, and ranks on
different contracts refuse each other.

- Expert rows: `SwitchGLU.float32ExpertRows`, through the decode-expert
  kernel's FP32-output twin (`MiMoV26DecodeExperts`, `float32Rows`) or MLX's
  FP32 gather.
- `o_proj` and the dense `down_proj`: MLX's FP32 qmv and qmm
  (`MiMoV26DecoderLayer.attentionOutput`, `MiMoV26DenseMLP.tensorParallelPartial`).
  `MiMoV26TensorParallelContext.sum` takes nothing but an FP32 partial.

FP32 holds every BF16 value exactly, and MLX's FP32 MXFP4 and affine kernels
accumulate in FP32 as the BF16 ones do. On M5 the NAX path runs FP32 inputs at
TF32 (`MLX_ENABLE_TF32=1`, which `MiMoArithmeticEnvironment` requires). Its 10
mantissa bits keep a BF16-sourced activation and an MXFP4 weight exactly, and an
affine 8-bit weight at least as precisely as the BF16 kernel's BF16 weight tile.
So no rank rounds more than one Mac. A rank never rounds its expert rows: their
combined row is rounded once, after the sum, where one Mac also rounds each
expert's whole projection to BF16 before its combine. Ranks are still not
bit-exact with one Mac, because the halves reassociate the FP32 sums and a near
tie can flip a route. Comparisons against one Mac read `tokensEqualLogitsDiffer`
or `divergedAtNearTie`. `MiMoTensorParallelFloat32PartialTests` checks on the
GPU that two ranks' rows add up bit for bit to the exact full-width row that one
Mac rounds once, and that no `o_proj` or dense partial was rounded to BF16
before its sum.

`MiMoV26TensorShard` derives each rank's configuration (half the heads of both
layer kinds and both channel widths, no MTP heads or towers) and cuts stored
tensors, including the 3-D expert banks, by slice or by byte runs.
`MiMoV26TextModel.installTensorParallel(reduce:vocabularyRows:)` adds the two
sums and makes `lm_head` this rank's rows before the weights load. A model
without it runs the unchanged single-Mac path. The CBv2 owner still requires
the whole vocabulary's readout and refuses a rank; the MTP drafter reads a
rank's rows through one cross-rank argmax sum; the independent-history pages
serve a rank one row, or one row-exact verify window, at a time. Selection reuses the model-neutral
vocabulary-split head (`Gemma4TensorParallelSelection`): greedy argmax, top-k log
probabilities and the bit-exact whole-row gather for the product's sampler.

`MiMoTensorParallelResidentRuntime` is the worker's owner for the mode, with GLM
tensor parallel's executor contract and one lane:

- Load. The load agreement (the admission's fingerprint, the plan's fingerprint
  and arithmetic contract, the serving contract, the mode, the link probe and the
  data plane) is bound into the keyed exchange and compared before any read. The
  link is measured as the mode uses it (`QwenTensorParallelLinkProbe`). Every
  artifact file is hashed against the registered manifest, and then only this
  rank's byte runs are read (`MiMoTensorParallelVerifiedLoad`: the plan disposes
  of each indexed name; the runs equal the SDK shard's `byteRuns`; any difference
  refuses). Runs less than a page apart are read together, up to one 8 MiB
  scratch read, and copied out exactly (`CheckpointAlignedReader.read(…stride:count:)`):
  the expert `down_proj`, divided on its inner axis, is about a million runs of
  512 or 32 bytes per tensor, which one uncached read each took over an hour per
  rank to load, past the pair's startup deadline. Both ranks compare what they
  loaded before either is ready.
- Requests (`MiMoTensorParallelDecoding`). Request-owned 64-token paged
  histories at the rank's geometry (full layers: 2 KV heads at widths 192/128;
  sliding layers: window 128 and the rank's 32 sink biases). Decode runs under
  100-operation command buffers, with sealed sums only. Each step takes one small
  agreement sum per rank of `[value, token, stop, position]`: the
  vocabulary-split argmax, or rank 0's draw from the gathered row with the
  product's sampler. A stop on either rank ends both after the same step, and
  positions that differ end the request. Both ranks read a step's stop flags
  before either commits its token, and rank 0 hears each owner answer before
  the next step is built, so neither rank commits a token its peer skipped.
- Logprobs. A greedy row that asks for them takes the split top-k gather,
  whose first logprob is the greedy token's even when an exactly tied token
  leads it; a sampled row publishes the product sampler's own logprobs from
  the gathered row.
- Speculative rounds at depth 2, on by default: the installed owner launches
  every MiMo tensor-parallel worker with `--mtp-depth 2` (see below).
- Not yet: lanes, prompt-prefix reuse, 2,048-token prefill frames and
  micro-batches, building decode steps one ahead.
- Memory. One formula, `MiMoTensorParallelRequestBudget`, gives the LOAD
  gate, each reservation's charge and the placement's `requestAllowance`
  ([rank memory](hardware-support.md#mimo-v26-tensor-parallel-rank-memory));
  nothing has measured a MiMo tensor-parallel rank.
- Logprobs reach the provider: `ClusterModelFeaturePolicy.capturesLogprobs`
  is true for MiMo tensor parallel, so a MiMo tensor-parallel pair admits
  `logprobs` requests and a MiMo pipeline pair refuses them. The installed plan
  forwards no lane width to a MiMo tensor-parallel rank
  (`DistributedInstalledPlan.defaultBatchLanes`), and its arithmetic
  environment is the pipeline's (`MiMoArithmeticEnvironment`, nothing added).

Oracles run on synthetic checkpoints (`kernel`: hidden 1,024, 16 experts top-8,
512 expert channels per rank, so every per-rank decode shape takes the
production MXFP4 expert, router and norm kernels; `tiny`: below those gates).
`simulated` runs both real shards in one process, and two ranks over the sealed
loopback ring or socket equal it bit for bit, caches included, on the
foundation's ordinary caches and on the resident runtime's paged path
(`--path paged`). There each rank reads exactly its shard's bytes, and paged runs
equal ordinary ones bit for bit. A route-set diagnostic (`--record-routes yes`,
through the SDK's observation-only `MiMoV26TextModel.observeRoutes`) reports
where a tensor-parallel run first routes a token to other experts than the
whole model. With random synthetic routers that already happens in the
prompt, well before the first token differs. Real-weight qualification remains
the gate.

### MiMo tensor-parallel speculative rounds

A MiMo tensor-parallel worker launched with `--mtp-depth N` (1 to 3; MiMo's
`MiMoMTPTerms`) decodes in `pipeline_mtp_v1`'s rounds through the
tensor-parallel sums. It is on by default: the installed owner passes both ranks
`--mtp-depth 2` (`ClusterMiMoTensorParallel.speculativeDepth`, the depth MiMo's
pipeline measured fastest) wherever the worker's capability record declares
tensor parallel's rounds (`DistributedInstalledGenerationSelection`), which this
build's record does (`MiMoTensorParallelResidentRuntime.servingFeatures`), and
the cluster status reports the head as decoding (`DistributedInstalledSpeculation`).
A worker launched by hand without the depth decodes one token a step. The
planner prices the rounds' memory and credits them no speed-up (placement,
below).

- **Heads.** Both ranks hold the three trained BF16 heads whole
  (3 × 658,546,816 B), named by the pipeline's head inventory
  (`MiMoMTPHeadInventory`) and read through the verified checkpoint beside their
  shard (`MiMoTensorParallelDraftHead`); both ranks compare the inventory's
  digest before either is ready. A round's k-th draft runs the k-th head
  (`MiMoV26MTP.forwardTrusted`), so at the installed depth 2 the third head is
  held and charged but never runs. The drafter is the product's
  (`MiMoV26MTPAssistant`); its target is a one-layer shell that lends it this
  rank's embedding and vocabulary rows. A proposal is the whole vocabulary's
  argmax from one small sum (`MiMoV26TextModel.readoutArgMax`), so both ranks
  propose the same tokens with the single-Mac drafter's arithmetic. Splitting the
  heads like the main layers would read about 30% fewer bytes per proposal and
  hold 0.83 GiB less, but adds new BF16 partials and two sums per proposal.
- **Windows.** A round runs `[last, d1 … dk]` through every layer's two sums at
  once (`MiMoV26TextModel.forwardVerifyWindow`). Each row takes one-row decode's
  arithmetic: the row-exact affine 8-bit projections for queries, keys and values
  (`MiMoV26RowExactProjection`), per-row RoPE and router, full-attention rows
  reading their own prefix and sliding layers taking one ring update and one
  attention per row. The row-parallel partials follow contract v2 (FP32 until the
  sum, [above](#mimo-v26-tensor-parallel)): `o_proj` is one FP32 product per row
  (`MiMoV26RectangularDense.tensorParallelProjection`, the one-token step's M=1
  product; the row-exact kernel is BF16/F16 only), the dense layer's `down_proj`
  runs row by row (`MiMoV26RectangularDense.tensorParallelPartial`), and the
  routed layer combines each row's FP32 expert rows (`float32ExpertRows`) as its
  one-row step does. So each window row is the one-token step's bits, partials
  included, and rounds are lossless against the one-token path, not only close
  to it. NAX has no kernel for 2 to 4 rows (MLX's NAX attention needs more than 8
  queries), so windows stay on these kernels; prefill is unchanged.
- **Agreement and acceptance.** One sum per round carries, per rank, every
  column's maximum and token (or rank 0's keyed target sample over the gathered
  rows, `QwenStageTokenSampler.verifyRound`), the stop slot and the position.
  `MiMoMTPAcceptance.kept` keeps drafts while each equals the target before it,
  then the target, cut at a stop token and the output limit. Column j's target
  sample is keyed at output index `next + j`, the key the one-token path uses
  there, so sampled rounds draw the one-token path's tokens too (bit for bit
  on the synthetic checks). Greedy requests, with or without logprobs, always
  draft. A gathered-row request drafts only when its sampler admits verification
  (`ClusterWorkerSampling.admitsSpeculativeVerification`). Penalties, a logit
  bias, or a sampled request's logprobs make it decode one token a step, as in
  the pipeline's rounds.
- **Rollback.** Each cache takes a checkpoint before the window (pages are
  immutable arrays). Unless every row is kept, the cache returns to it and
  replays the kept rows' keys and values as one-token appends
  (`MiMoV26VerifyWindow.settle`), so sliding rings keep their physical order.
- **Stops.** A round's stop slots are read before either rank commits any of its
  tokens. A client stop inside a round stops rank 0's commits and rides the next
  round's agreement; when that round already ends the request, rank 1 adopts rank
  0's count and finish in the end agreement (`QwenTensorParallelStopRule.reconcile`).
- **Logprobs.** A greedy request takes one vocabulary-split top-k gather per
  kept column, led by the column's agreed maximum. The rows are the one-token
  step's, so the published logprobs are the one-token path's. A sampled request
  with logprobs decodes one token a step, so its logprobs are the step path's.
- **Memory.** Before anything is read, the LOAD gate adds the heads' bytes and,
  at the profile's longest request, the drafter's bounded request state and the
  window's extra rows (`MiMoTensorParallelResidentRuntime.speculativeRequestBytes`,
  from the configuration alone). READY's capacity and each reservation add the
  same two per-request terms, and the placement quote prices the same
  (`MiMoTensorParallelResidentRuntime.placementRounds`, below). The activation
  floor stays the conservative default.
- **Agreement.** The load agreement adds the depth, the verification rule and
  the head and window contracts (`speculativeAgreementFields`; the window's is
  `windows=row-exact-one-token-float32-partials-v2`); a load without a depth
  keeps its agreement unchanged.

Code map: `MiMoTensorParallelRounds.swift` (rounds, agreement, end
reconciliation), `MiMoTensorParallelSpeculation.swift` (heads, drafter,
scripted oracle proposals), `ClusterMiMoTensorParallel` (the installed depth),
the SDK's `MiMoV26IndependentHistory.swift`, `MiMoV26RectangularDense.swift` and
`MiMoV26TensorParallel.swift`.

### MiMo tensor-parallel placement

`MiMoPlacementFamily` states the plan's facts for the text row, so a MiMo
layout carries `tensorParallel`; the image candidate's layout carries none:

| Fact | Value | Source |
|---|---|---|
| `plan`, `ranks` | `mimo_v26_heads_and_expert_channels_v1`, `[2]`, equal shares | `MiMoTensorParallelPlan.name` |
| `reductionsPerLayer`, `reductionsPerStep` | 2 (attention, feed-forward), 1 (vocabulary-split selection): 97 a decode step | `MiMoTensorParallelPlan.reductionsPerLayer` |
| `partialBytesPerToken` | 16,384 (one FP32 hidden row); no `layerPartialBytesPerToken` | `MiMoTensorParallelPlan.partialBytesPerToken` |
| `stateDividesByHeads` | true: each rank keeps its own KV heads | `MiMoTensorParallelPlan.kvHeadsPerRank` |
| `requestAllowance` | the rank's reserve at the profile's longest request (65,536 tokens), with each request's speculative charge beside it, where the allocator's bound is known | `MiMoTensorParallelRequestBudget`, `allowance(speculativeRequestBytes:allocationBound:)` |
| `speculativeHead` | depth 2; `requestBytes` = one request's speculative charge (the drafter's declaration and the window's rows: 438,426,984 + 36,347,904 B at exact sizes); `decodeSpeedup` 1, credited nothing; the three heads are the layout's `speculativeHead` part (42 tensors, 1,975,640,448 B), held whole on every rank in whole pages | `MiMoTensorParallelResidentRuntime.placementRounds` |
| `choice` | `fastest_v1` | `ClusterTensorParallelChoice` |

Each stored tensor's cut is the plan's disposition
(`tensorParallelCut(ofStoredTensor:)`). The split pads nothing, so the family
needs no `tensorParallelOverlapBytes`: a rank's share is 84,013,770,176 bytes,
the plan's cut and the verified load's shard bytes. The family states its
routing, 8 of 256 experts (`expertRouting`, `isRoutedExpert`, the same
definition as the pipeline's), so the hardware prior reads 10,767,036,288
weight bytes per token, 99.1 % of them divided.

The rounds are priced as the LOAD gate charges them, so the planner admits only
pairs the rank's gate admits: each rank's weights gain the heads in whole pages,
and its quoted reserve gains each request's speculative charge (the product
layout computes it with the SDK's drafter declaration at the allocator's bound;
`placementQuotesWhatTheLoadGateChargesWithRounds` pins it to the LOAD gate's
sum). Metadata-only layouts, such as the recorded golden one, carry neither, as
they carry no `requestAllowance`. Two 128 GB Macs still fit: in the placement
checks the planner asks 99.9 GiB of an idle 128 GB Mac, the rank's LOAD gate
([rank memory](hardware-support.md#mimo-v26-tensor-parallel-rank-memory)) plus
its tensors' page padding. No speed-up is credited until
records measure the rounds: when a pair has served MiMo tensor parallel with and
without them on the same build, a measured table (as GLM's
`GLM5NextServingMetadata.measuredTensorParallelDecode`, depth 0 against depth 2)
sets `decodeSpeedup` to their ratio. Until then served records, which run with
the rounds, correct the shard rates directly (`ClusterServedCalibration`), so the
evidence rule weighs what was served.

MiMo opts into the fastest-plan rule
([Gemma tensor-parallel placement](#gemma-tensor-parallel-placement)): 97 sealed
sums a step cross the link, and the pipeline it competes with decodes in
speculative rounds (`pipeline_mtp_v1`), as tensor parallel now does, uncredited.
The guided step credits the pipeline's rounds the decode speed-up MiMo's passing
qualification records measured, 1.37x (59.18 against 43.05 tok/s;
`ClusterPairServingGrants.recordedPipelineSpeculativeFactor`), and a fresh pair
plans for the layout's longest request, 32,768 + 32,768 tokens. On the
planner's own figures (`PlacementChecks`, `MiMoTensorParallelChecks.swift`;
constructed Macs: M5 Ultra 57 tok/s, the M5 Max 128 GB from its stage probes at
40 tok/s; tensor parallel priced with its rounds), the comparison and the
evidence rule place MiMo as follows. Tensor parallel keeps every feature of the
speculative pipeline, so the guided step's feature parity holds none of these
rows back:

| Pair | Link | Request | Chosen |
|---|---|---|---|
| 2x M5 Max 128 GB (neither holds MiMo alone) or 2x M5 Ultra 256 GB | default (unmeasured) | every request, 128 + 128 and 32,768 + 32,768 included | speculative pipeline (tensor parallel 43.6 against 55.0 tok/s on 2x M5 Max, 52.1 against 78.3 on 2x M5 Ultra) |
| either pair | measured 29 us sums, nothing served in tensor parallel | decode-heavy, 32,768 + 32,768 included | speculative pipeline: tensor parallel predicted faster on the prior alone (32,768 + 32,768: 553 s against 646 s on 2x M5 Max, 405 s against 444 s on 2x M5 Ultra) |
| 2x M5 Ultra / 2x M5 Max | measured 29 us sums, served in tensor parallel at 70 or 95 / 45 or 70 tok/s | 128 + 128 | speculative pipeline / tensor parallel |
| either pair | measured 29 us sums | 8,192 + 128 | speculative pipeline (the prompt's FP32 sums) |
| either pair | measured 109 us sums | 32,768 + 32,768 | speculative pipeline |

Against the plain pipeline (a capability without `pipeline_mtp_v1`, or no
passing record of the rounds), tensor parallel would drop the plain pipeline's
eight batch lanes (it serves one), so feature parity keeps the pipeline there,
whatever the evidence. On speed alone, two M5 Max are predicted faster in
tensor parallel even on default link costs for decode-heavy requests (128 +
128: 3.17 s against 3.50 s), on the prior alone, so they keep the pipeline too,
as they do inside the 5 % margin (1,024 + 128) or for long prompts; two M5
Ultra keep the pipeline on default link costs, where 97 sums cost about 10.3 ms
a step, more than the weight streaming a half saves.

Every tensor-parallel prediction here without served records rests on the
hardware prior: the M5 Ultra's device index puts the whole 17.5 ms step in
weights, so a rank is predicted to save half of it, although it still pays the
step's dispatch floor [INFERENCE]. The evidence rule therefore keeps the
pipeline ([Gemma tensor-parallel placement](#gemma-tensor-parallel-placement)).
MiMo's runtime takes no share probe, so only requests a pair served in tensor
parallel with the same worker build give it evidence
(`ClusterServedCalibration`). Only the developer's forced mode, in a debug
build, serves MiMo tensor parallel before that; a release build cannot force it,
so release builds keep MiMo on the pipeline until MiMo gets a share probe. The
recorded golden layout
gains the facts and routed experts beside its recorded bytes; its golden plans
keep their placements (pipeline, cut 41 and cut 24), and their tensor-parallel
verdict reads `notExecutedByRuntime` because the recorded mode list predates
`tensor_parallel_v1`.

Code map:

- `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/MiMo/TensorParallel/`
- `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/MiMo/Metadata/MiMoPlacementFamily.swift`
- `libs/mlx-swift-lm/Libraries/MLXLLM/Models/MiMo/MiMoV26TensorParallel.swift`
- `libs/darkbloom-cluster-worker/Sources/TensorParallelCheck/MiMoCheck.swift`
- `libs/darkbloom-cluster-worker/Sources/DarkbloomClusterWorker/Execution/NativeWorkerRuntime.swift` (routes MiMo `tensor_parallel_v1` loads)

See [focused MiMo V2.6 tensor-parallel checks](../developer/test.md#focused-mimo-v26-tensor-parallel-checks).

## Exact-quote placement

`ClusterPlacementPlanner.rankQuoted` is the model-independent decision seam for adapters that provide exact simultaneous native/host peaks and current bounds. It filters infeasible shapes and unsupported modes, then uses the same hardware-only ordering as `plan`: candidates whose every range fits its Mac's hardware (`ClusterDeviceProfile.hardwareFits`: buffer and allocator limits, the GPU-resident part (`ClusterPlacementRank.gpuResidentBytes`, the `withinGPUWorkingSet` figure) within the GPU limit, and the whole need within the at-rest admissible memory `atRestAdmissibleBytes`, physical memory less what macOS wires, because the load gate counts every file-backed page), then predicted request time, ties and the tensor-parallel margin. Live free memory and file cache never order candidates; each rank's live fit is reported and the load gate still decides each load. A supported TP adapter must supply TP layout facts and keyed reduction measurements. Neither resource balance nor chip-name rules replace request-time scoring; balance only breaks ties. Candidates whose predicted times differ only by rounding (relative 1e-9, as every serial pipeline cut does on identical Macs) are ordered by `capacityBalance`, the smallest share of a rank's hardware capacity (`min(residentCapacityBytes, atRestAdmissibleBytes)`) left beyond its need, before the lower cut, so identical Macs split evenly and live free memory cannot pick the cut. Every structural boundary, including one layer on a slower member, remains available when its adapter quotes fit. A candidate is `possible` when every rank fits the hardware, or the live gate admits it now and its GPU part is within the limit: a split the GPU cannot keep resident is never offered because memory happens to be free. `ClusterPlacementMemoryVerdict.assess` runs the caller's planning step on the Macs as they are and, when nothing fits, with each GPU limit Darkbloom raises lifted to `ClusterGPUMemoryLimit.ceilingBytes` (physical memory less 16 GiB, or a sixteenth from 512 GB): `fits`, `needsGPULimitRaise` (each Mac's GPU need, limit now and ceiling, with `ClusterGPULimitRaise.question`) or `doesNotFit`. Only Macs `ClusterGPUMemoryLimit.raisedByDarkbloom` names (Apple silicon, any M generation, with 128 GB or more) are lifted (`ClusterDeviceProfile.withGPUMemoryLimitRaised` is nil elsewhere), so an Intel Mac or a Mac under 128 GB is held to the limit macOS keeps. `darkbloom cluster` never raises the limit itself. The one command that does is `darkbloom cluster gpu-limit`, which its owner runs on such a Mac, with consent and macOS's administrator prompt, to the same ceiling (`GLM5NextGPULimitEligibility` delegates to the same rule; see [GLM pair admission](#glm-pair-admission)). When no placement fits a pair as its Macs are, the setup's model row (`ClusterSetupPlanning.decide`) plans again with those Macs lifted: if a placement fits then, the row is blocked with that step (`ClusterSetupPlanning.gpuLimitSteps`: each Mac whose part needs more GPU memory than macOS allows, the need, the limit and the raised limit); otherwise it says "Needs more memory" with the reason (`refusalWords`: the GPU limits when every part fits its Mac's memory at rest, else the model's size). Nothing is offered that would load and then fail. `ClusterDeviceMemory.fit` reports `gateCountsLess` only on a sample whose gate counts file cache; above normal pressure, where the gate counts none, the answer is `afterApplicationsRelease`. A rank's live fit is the gate's decision on one sample, so it cannot foresee the gate withdrawing the file cache during the load once compression or swap-out since the load's first sample passes its limits (`QwenDenseStageLoadPolicy.maximumCompressedSinceFirstSampleBytes`, described above); the at-rest ceiling assumes the share loads into free pages, not into a file cache full of the model's own files.

GLM's placement family (`GLM5NextPlacementFamily`, `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Metadata/GLM5NextServingMetadata.swift`) offers the two-rank plan `glm5_next_heads_and_expert_channels_v1` whenever the registered row lists `tensor_parallel_v1` and the geometry halves. Each text-layer tensor is divided or replicated exactly as the SDK's `GLM5NextTensorShard.splitAxis` loads it; the embedding, final norm and head are replicated, and the NextN layer and vision tower belong to no text range. Every rank decodes in speculative rounds with the NextN layer, which it holds whole beside its share, so the plan states it (`ClusterTensorParallelFamilyPlan.speculativeHead`, `GLM5NextPlacementFamily.tensorParallelSpeculativeHead`): the planner charges each tensor-parallel rank the layout's `speculativeHead` part (4,183,320,576 stored bytes, each tensor in whole pages, as `mtp_bytes` on the worker's load line) and the request memory the rounds add at the memory plan's context (the larger of the contiguous and the paged NextN charge of `GLM5NextTensorParallelRequestCharge`), and divides a token's predicted decode step by the speed-up the pair measured at the runtime's depth over one token per step (76.0 against 62.6 tok/s at depth 2, `GLM5NextPlacementFamily.measuredTensorParallelDecode`). Served tensor-parallel requests are taken back to one-token steps by the same speed-up before they correct the shares (`ClusterServedCalibration`), so the next plan predicts what was served. Without it the plan priced no NextN bytes and one token per step: it could admit a pair the load gate then refused, and it predicted decode too slow. Three terms of the load gate are not in the plan yet: the vision tower rank 0 holds for media (1.13 GB), the freed-buffer cache (`GLM5NextTensorParallelResidentRuntime.freedBufferCacheBytes`) and the bulk prefill's further workspaces and sealed sums' buffers (`bulkPrefillChunkTokens`). On two M5 Ultra 256 GB, adding them to the planner's estimate as it stands would put each rank's need above the at-rest ceiling (`ClusterDeviceProfile.atRestAdmissibleBytes`), so the pair would no longer plan tensor parallel; they wait for the gate's own charge to replace the estimate rather than be added to it. The plan sums two partials of the 4096-wide residual per layer and one per step (91 per decode step); the partials are the row-parallel projections' bfloat16 outputs, sent as they are and added in float32 with one rounding (`GLM5NextTensorParallelResidentRuntime.partialsTransport`, bound into the load agreement). That is bit-identical to widening them to float32 before the link, as `ClusterTensorParallelTerms.current` (`partialsDType` float32) describes, with half the bytes: GLM's projections never kept float32 partials (flagged for platform review) and holds request state whole on each rank, since the DSA latent cache is replicated. The pipeline's private image profile stays pipeline-only, in both the layout and the capability; tensor parallel serves media under the text profile (below). The hardware prior (`ClusterHardwarePrior.decodeBytesPerToken`) counts a mixture of experts' routed experts at the fraction a token is routed to (`ClusterRoutedExperts`; 8 of GLM's 288), not every expert byte. Of the bytes a step reads, a tensor-parallel share divides only the plan's divided bytes (`dividedDecodeFraction`), because every rank reads its replicated bytes whole. On two identical M5 Ultra 256 GB with GLM measured alone the product's rule (tensor parallel first wherever it fits) places tensor parallel on equal shares with the NextN layer priced, both on a new pair before any load measured the link and after the first load's keyed probe; the planner's own speed comparison (the plan tool without `--tensor-parallel-first`) chooses tensor parallel once the keyed link is measured and a pipeline before (`GLMTensorParallelChecks`; through `ClusterPlacementFlow.decide` in `PlacementSetupCheck.glmTensorParallelPair`). The pair serves as many requests at once as both Macs admit now under GLM's lane charge, up to eight, sized when it is set up and reserved when it loads, and one at a time where only one fits ([tensor-parallel lane widths](#tensor-parallel-lane-widths)).

A chosen GLM tensor-parallel placement is served by `GLM5NextTensorParallelResidentRuntime` (`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/TensorParallel/`). Each rank verifies the whole artifact, loads every layer's share through `GLM5NextTensorShard`, and sums each layer's attention and feed-forward partials (bfloat16, added in float32) over the sealed all-sum (AES-256-GCM on the keyed JACCL data plane; a peer piece that does not open fails the request). On the JACCL mesh the sum is streamed in one CPU-stream task: each 256 KiB sealed piece carries its own tag, crosses as soon as it is sealed and is opened and added as soon as it lands, so only the first and last pieces wait for crypto (`SealedAllSum`, `sealed_stream.h`); other groups seal and gather the whole frame. Prefill runs 4,096-token chunks on both ranks (`prefillChunkTokens`: the M5 neural accelerators reach ~94 TFLOPS on 4,096-row NVFP4 matmuls against ~62 at 2,048; charged as a second request workspace), each chunk as two micro-batches whose sums are issued as soon as their partials exist, so one computes while the other's sum crosses the link (`GLM5NextTextStage.tensorParallelMicroBatches`; 2,532 against 1,767 tok/s whole); greedy and sampled requests then decode in MTP rounds (below). A tensor-parallel worker lifts MLX's per-command-buffer input-size bound before anything native starts (`WorkerCommandBufferBudget`, `MLX_MAX_MB_PER_BUFFER`; a launcher value is kept): every MoE launch takes a whole expert bank as input, so decode committed ~88 buffers a step instead of ~22 (measured 19.0 -> 16.8 ms a step; the 50-operation bound stays). Decode steps, MTP rounds and lane rounds encode with at most 100 operations a buffer on the thread that encodes them (`GLM5NextTensorParallelResidentRuntime.decodeCommandBuffers`), above the owner's 16-operation rank guard, which prefill keeps: each further buffer is a GPU gap of about 10 µs (13.24 -> 12.56 ms a step, tokens identical). An MTP round submits its NextN priming and proposals as soon as they are built, so the GPU runs them while the host builds the verification forward (`GLM5NextTensorParallelSpeculation.EarlySubmission.proposals`; before, the whole round's graph, about 1.8 ms of host work, was built with the GPU idle): a depth-2 round 23.06 -> 21.64 ms (95.9 -> 102.7 tok/s), two lanes 115.2 -> 121.6 tok/s, tokens and top logits identical. A greedy round reads out half the head's vocabulary rows on each rank and agrees on every window token through the round's existing agreement sum: each rank's slot carries its half's maximum and argmax, and the larger maximum wins, rank 0's lower index on a tie, which is the whole head's argmax (`GLM5NextTensorParallelSpeculation.splitsVocabulary`, `GLM5NextTextStageReadout.allTokensVocabularyPart`): 21.32 -> 21.05 ms a depth-2 round, tokens identical; sampled rounds keep the whole head. A GLM tensor-parallel worker lets the hyper-connection site that reads a sum wait for it itself (`WorkerFenceFusion`: `MLX_METAL_FENCED_INPUTS`; a launcher value is kept), one dependent dispatch fewer on each of a step's 90 sums. The core's fused fence update (`MLX_METAL_FUSED_FENCE_UPDATE`) stays a launcher's choice: above 32 KB a partial's update is split over several threadgroups and that path never signals the CPU, so two batched lanes (six verification rows) stalled every round about 0.7 s. The load gate charges the shard, the NextN layer, both pipeline ranks' request budgets plus speculative decode's request state, and a 4 GiB freed-buffer cache (the load runs with MLX's cache at zero; serving with it at zero halves prefill and decode). READY names the installed partition's plan hash, as a pipeline rank does. Prompt prefixes are reused as under Qwen tensor parallel: each rank keeps its own stage cache (its heads' KDA state and the replicated DSA latents) at a prompt's last whole chunk boundary in memory (`GLM5NextTensorParallelPrefixCache`, at most 8 GiB), and a request restores the longest boundary both ranks hold after one sealed vote, or neither does; entries give way first under memory pressure and every failure drops them. Each request's entries are its own partition's (`GLM5NextTensorParallelResidentRuntime.prefixScope`, see [tenant partitions](prefix-cache.md#cluster-prefix-tenant-partitions)): a tenant's boundaries are voted, restored and kept for that tenant alone, and a request whose cache is off votes and keeps none, on a cache-on request's frames. Each rank also keeps a cleanly retired request's boundary in the encrypted SSD tier, read from the memory entry's pages behind serving; the vote counts those records, and a boundary taken from one is restored into the request's own pages only after a second sealed exchange confirms both ranks have it, in the same partition (`prefixDiskScope`), so a restarted pair restores what the last one kept ([GLM TP prefix SSD tier](prefix-cache.md#glm-tp-prefix-ssd-tier)). The link probe that prices the reduction (`QwenTensorParallelLinkProbe`, recorded by both pipeline and tensor-parallel loads) times the sealed all-sum after one unmeasured pass with the same bounded cache, so the planner prices what a ready rank pays (a cold probe read 16.9 ms per 32 MiB against 5.8 ms ready).

Greedy requests under GLM tensor parallel decode speculatively with the model's own NextN (MTP) layer (`GLM5NextTensorParallelResidentRuntime.mtpDepth`, depth 2; `GLM5NextTensorParallelSpeculation`). Every rank loads the layer whole beside its shard (about 4.2 GB; it shares the replicated embedding and head and needs no sums), so both ranks propose the same tokens from the same inputs. A round proposes up to `mtpDepth` tokens (step 0, then index-shared continuations for depth 2 and 3), verifies the last committed token and the proposals in one stage forward (`GLM5NextTextStage.prepareVerification`: a `[1, 1 + depth]` window through the same 91 sums), and keeps the longest prefix of proposals equal to the target's greedy tokens, plus the target's next token. Each KDA layer adopts the state it captured after the last kept token and each DSA history drops the rest (`GLM5NextTextStageCandidate.commit(afterEvaluating:keeping:)`), so a rejected proposal costs no replay forward. The round's one sealed reduction carries each rank's target tokens, proposals and stop flag: tokens or proposals that differ end the request, and a stop flag on either rank ends both after the same round. Rounds are not pipelined; each reads its agreement before the next is built, but a round's tokens are committed while the next round runs (`GLM5NextTensorParallelSpeculation.round`, `whileRunning`), unless they end the request. The NextN history is primed from the prompt's hidden rows (history only: no attention, MoE or readout) and afterwards only from verified pairs, and prompt-prefix entries keep it at their boundary. Tokens leave one at a time through the same stop and length rules. The output is the target's greedy tokens, computed in windows of up to `1 + depth` rows instead of one-row steps. MLX runs a one-row quantized projection (and the head) as `qmv` and a multi-row one as `qmv_wide`, which reduces K in a different order, so every window rounds differently from a one-token step and the KDA and DSA histories carry that forward: a long speculative decode drifts from one-token greedy decode and can choose a different token after tens to hundreds of tokens, not only at near-ties (measured on the 3,931-token prompt: first difference at output 104 for depths 1 and 2, and at 89 for depth 3; `qmv_wide` rounds a row the same in two- and three-row windows). The ranks never differ, and a one-token window is bitwise an ordinary step (`darkbloom-cluster-tp-check glm --mtp-check one-token`; `keep-first` decodes one token per round through full windows to separate this arithmetic from acceptance and rollback). On the pair (sealed, 256 tokens) decode measured 62.6 tok/s one token per step, 68.7 at depth 1, 76.0 at depth 2 (2.24 tokens a round) and 71.8 at depth 3. Sampled requests decode in rounds too: each proposal is drawn with the request's own sampler and the keyed noise of the output index it is for (coupled drafting, `GLM5NextTensorParallelResidentRuntime.coupledDraftSharpness`), and every committed token is the target's draw from its window logits; the sampler moves only acceptance. The load agreement binds the depth (`glm5-next-tp-mtp-v1`). The planner prices the rounds and the NextN layer as described above (`ClusterTensorParallelSpeculativeHead`).

The proposals a round verifies can follow the pair's load (`GLM5NextTensorParallelDecodePolicy`, `DARKBLOOM_GLM_TP_MTP_DEPTH_POLICY`): `fixed` (the default) verifies up to `mtpDepth` proposals every round; `load` verifies one while `DARKBLOOM_GLM_TP_MTP_LOAD_LANES` (2 through 8, default 3) or more lanes decode in the step and `mtpDepth` otherwise, so a busy pair verifies fewer rows per accepted token (pair sweep, c40: c4 143.6 tok/s at depth 1 against 132.1 at depth 2). Each window follows agreed state only: the lanes decoding in the agreed step plan (rank 1 checks every unit's window against its own count) and the request's agreed tokens. It is meant to be lossless, which needs a verification row's bits not to depend on its window's width or its column, but it is not yet: on the pair's endpoint (candidate c49, `cn_equal`, staggered lanes and short histories) requests decoded under `load` at 4, 8 and 16 concurrent differed from their solo decode (c4: 2 of 4, c8: 2 of 8, c16: 7 of 16) while gaining 11 % aggregate, so `load` stays an opt-in for diagnosis and the default is `fixed`. On the pair (real model, c48, 4,096-token prompt, 256 tokens) depth 1 decodes the same tokens and top logits as depth 2, and so does depth 2 keeping only each round's first token, so two- and three-row windows are one arithmetic class. One row is another class (one-row `qmv` and the one-token dense and KDA kernels; plain decode differs at output 65), and so were four rows (depth 3 differed at output 12): the absorbed MLA query product is a quantized `x @ w`, which MLX runs as `qvm` below four rows and as `qmm` from four. The width-invariance switch (`DARKBLOOM_GLM_TP_WIDTH_INVARIANT=1`, implied by `load`; `GLM5NextTensorParallelDecodePolicy.widthInvariant`) removes every such place: a request's last round at its output limit (no proposal) verifies its token beside a padding row, the NextN step-0 proposal the round computes anyway, and keeps only its token (`GLM5NextTensorParallelSpeculation.padsSingleRowWindows`); every DSA layer absorbs a decode step's queries in products of at most three rows, takes the dense history attention in blocks of at most three, and projects a window straddling the dense-to-sparse switch at 2,048 tokens of history in one product instead of one per part (`GLM5NextTextStage.widthInvariantWindows`). Off, every product is today's bit for bit; on, the rows those places computed round as window rows: a request's last token when its last round had none, a straddling window's rows when a part had one row, and every row of a four-row window. On the synthetic stage at GLM's widths, whole and as rank 0 of the two-rank split, windows of two to four rows then give every position the same logits and every layer the same cache state at any column (`GLM5NextTensorParallelWindowCensusTests`, histories 40, 63, 2,045 and 2,061), and a request decodes to the same tokens, per-token logits and caches at depth 1, 2 or 3, with forced kept patterns, a pseudo-random depth per round, and beside staggered lanes under `load` (`GLM5NextTensorParallelDepthInvarianceTests`). Both ranks bind the policy into their load agreement (no fields for the default) and log it on the load line (`mtp_policy`, `mtp_load_lanes`, `width_invariant`); the installed owner forwards the three switches from the cluster service's environment to its worker (`ClusterGLMTensorParallel.decodeSwitches`, `DistributedInstalledPlan.nativeEnvironment`), so both Macs' services must set the same values. `darkbloom-cluster-tp-check glm` takes `--mtp-depth-policy`, `--mtp-load-lanes`, `--width-invariant` (each defaulting to the switch in its environment), `--mtp-depth-schedule random` (1 to `--mtp-depth` proposals a round, pseudo-random by round) and, with `--lanes`, `--lanes-check-solo yes` (each lane's prompt decoded again alone and its tokens compared); its run line prints the policy, the rounds by window and `lanes EQUAL solo` or the first difference.

GLM image and video input under tensor parallel (`ClusterGLMMedia`, contract `glm53_tp_media_v1`) is the single-Mac product's media path split across the leader and rank 0. The leader runs the product's code up to the vision tower (`DistributedGLMMediaIngress`), inside a host-memory reservation it takes on the process's shared media ledger (`DistributedMediaHostBudget`, which the Qwen pair's leader charges too) before anything decodes: the product's preparation price without the tower, from each image's header and each video's container (`GLM5NextVisionBudget.hostPreparation`), or from the header-priced decode and the processor's ceilings when a part can't be read that way, plus the encoded bytes and their envelope (`DistributedGLMMediaHostMemory`). A request that doesn't fit is refused there as `mediaMemoryUnavailable`, as the single-Mac media gate refuses it; the reservation is given back once the preparation's buffers are gone. Within it, `EngineV2VisionPrefill.glm5NextUserInput` (the bounded `MediaIngest` decode and every product cap) and `GLM5NextProcessor.prepareDetailed` with the artifact's processor budgets and the thinking-off tokenizer, on the CPU device, so the expanded prompt, its spans and its patches are the product's; it checks them as `buildGLM5NextSubmission` does and describes each part: its encoded bytes' digest, an image's stored size from its header (`ClusterGLMMedia.SourceSize`, on rank 0's copy only), grid, per-pair token offsets, the product's tower limits for one frame (`VisionTowerBudget.glm5FrameLimits`) and a SHA-256 of its prepared patches. Rank 0's reservation carries the encoded bytes as well (at most 32 MiB, the one worker command above the 8 MiB command bound: `ClusterWorkerLimits.mediaCommandBytes`); rank 1's carries the digests only, and both bind the envelope's fingerprint into the request digest. Rank 0 holds the vision tower (1.13 GB of bfloat16 weights, charged at load). Rank 0's request charge covers every image's decoded source raster at that size (`GLM5NextTensorParallelMedia.sourceRasterBytes`, 16 bytes a pixel, as the product's decode overhead prices it) beside the processor's capped decode, and rank 0 decodes an image only once its header states the size it charged. From the reservation on, off the executor and without MLX, rank 0 rebuilds the ingest's media values, prepares them with the SDK's `GLM5NextProcessor.prepareMediaValues` (the media half of `prepareDetailed`, as host values) and requires every grid and patch digest to equal the leader's; the reservation itself returns at once. When the request opens, after the digest agreement, both ranks exchange small sealed sums carrying that preparation's status and each rank's stop until it ended (a stop ends the request on both ranks before anything is made; a failed or different preparation is an agreement failure on both). Rank 0 then runs the tower once per temporal pair with the leader's limits on the default GPU stream, as the product does, and one sealed all-sum per frame carries the features to rank 1, which adds negative zero (the additive identity for every value, signed zeros included, rounded once); rank 0 checks each result bit for bit and a last small sum carries its verdict, so both ranks end together on a difference. Every one of these sums is evaluated alone. With batch lanes a media lane runs the same open, frames and rounds: rank 0 joins it only once its preparation ended (`GLM5NextTensorParallelLaneReservation.joinable`), a cancelled one too, so the running lanes never wait for a decode, and its media charge is held with its lane state until then. A media request withdrawn or released before it started stays charged on rank 0 while its preparation still runs (`GLM5NextMediaDrain`), beside every reservation admitted meanwhile. A prefill frame that holds media positions replaces their embedding rows with the features by concatenation (the product's `spliceEmbeddings`) and runs from those embeddings through the same chunks and micro-batches (`GLM5NextTextStage.prepareForward(embeddings:cache:segments:readout:snapshotAfter:)`), so a frame merging several chunks stays bitwise for media rows as for text; every other row and frame is the text path's, on tensor parallel's own chunk grid. Unlike the single-Mac product, which decodes media requests target-only, a media request here decodes speculatively as text does: the NextN history is primed with the same input rows, so a media position's next input is its feature row (`GLM5NextMTP.primeHistory(shiftedEmbeddings:)`, as a multimodal target's drafter is fed). It neither restores nor stores prompt prefixes. Workers advertise the contract at READY (`ClusterWorkerReady.media`) with a request capacity that covers one media request beside its images' source rasters (`GLM5NextTensorParallelMedia.capacityBytes`); a request whose rasters pass that ceiling is refused, and a text request is still charged only its own context. The leader binds media only when both ranks advertise it, and the pipeline's private image profile is unchanged.

Rank 0 hands each committed token to its owner and reads the owner's answer late (`ClusterCommittedTokenChannel`, `WorkerRuntime.start(_:tokens:)`): it publishes the token at once, and reads the answer after the next step or round was submitted, before it publishes the next token. The protocol's token credit is unchanged (`ClusterWorkerSession` still refuses a token before the answer to the one before, and anything after a stop), but the answer's round trip through the owner (pipes, the provider's token callback and detokenizer; about 0.7 ms a token measured at the endpoint; greedy decode went from 73.5 to 76.8 tok/s through the API, matching the bench) now overlaps the next step's encoding and GPU time instead of sitting between steps. A stop answer takes effect one step or round later; that work is computed and never published, and its flag reaches the peer in the next submitted sum as before. A rank that stopped commits nothing more, but still ends at a stop token its peer commits, so both ranks leave after the same round or step: in MTP rounds, and in the one-token steps a build without the NextN layer runs (`GLM5NextTensorParallelStepLoop`, `ClusterGLMTensorParallel.speculativeDepth` 0). Rank 0's count and finish then cross in one small agreement, and rank 1 adopts them unless it stopped on its own (`QwenTensorParallelStopRule.reconcile`). Other runtimes publish and wait as before (the protocol's default implementation).

GLM's decode and prefill kernels changed only in ways that keep every output bit for bit (they serve one Mac and the cluster alike). Decode: each hyper-connection site is one launch whose last threadgroup finishes the Sinkhorn and collapse (`GLM5NextHyperConnectionNormFusion`, `SplitForm.oneLaunch`); the MoE decode router spreads each expert row over 8 SIMD groups and replays top-K with `simd_max`/`simd_min` in the same order (`GLM5NextMoEDecodeKernel`); DSA decode uses smaller, more numerous threadgroups, a 1,024-thread top-k and a two-launch cache append that writes fresh buffers (`GLM5NextSparseDecodeKernel`, `GLM5NextTextCache`); per-call constants are cached and dead KDA nodes are no longer built. Prefill: the MoE gathers decode a packed NVFP4 word at a time (`GLM5NextMoEPrefillKernel`) and DSA's absorbed queries run beside the first index-score block. A prefill hyper-connection site that folds the previous expand (89 of a forward's 90) computes each expanded value inside the mix fragment that multiplies it and stores it there, so the expand's memory traffic overlaps the matrix products and no barrier precedes the mix, and its rows' collapses share one barrier (`GLM5NextHyperConnectionKernel.fusedExpandPrefillSource`; `GLM53_HC_FUSED_EXPAND=0` keeps the two-pass site): every per-element expression and sum order is the two-pass kernel's, 0.61 -> 0.56 ms a site at 4,096 rows on one M5 Ultra rank, about 5 ms per 4,096 prompt tokens per rank. Host: MLX shares generated kernel sources, resolves pipelines once and binds repeat launches without rebuilding names or keys. Core's fused fence update and fenced custom-kernel inputs (`MLX_METAL_FUSED_FENCE_UPDATE`, `MLX_METAL_FENCED_INPUTS`) are off by default; a GLM tensor-parallel rank turns the fenced inputs on (`WorkerFenceFusion`) and leaves the fused fence update to its launcher. Measured on two M5 Ultra (sealed TP2, MTP depth 2): plain decode 14.45 -> 12.43 ms a step, an MTP round 27.8 -> 23.9 ms, 15.7K-token prefill 3,819 -> 3,917 tok/s, tokens and top logits identical. Changes that only reorder sums were measured with a teacher-forced full-model perplexity bench and rejected (KDA paired order, DSA absorbed product on the tensor units, the tensor-unit prefill router, INT8 activations: +0.4 to +5.6 % perplexity, about 79 % top-1 agreement against a 99.4 % noise floor of the product's own chunking).

What a tensor-parallel setup served corrects only its shard rates (`ClusterServedCalibration.tensorParallelMeasurements`); the whole-model rates it carries are the estimate it started from. `ClusterSpeedEstimator` therefore takes a device's whole-model rates from its best other measurement (a probe, or what a pipeline or one Mac served) and lays the served shard rates on top (`ClusterSpeedMeasurement.correctsShardRatesOnly`). Before, the tensor-parallel record, being nearest the request mix, replaced a pipeline's served rates with the prior and priced a serial pipeline as fast as one Mac.

Each sealed sum is a GPU -> CPU -> GPU chain. With `MLX_METAL_FAST_SYNCH=1` the GPU waits for the CPU result in a spinning kernel; the core now orders that kernel's pass after every pending pass on its queue (`CommandEncoder::wait_for_all_pending`), because Metal could otherwise start it before an earlier pass the CPU work depends on and spin forever.

A Qwen tensor-parallel rank waits for each all-sum the same way GLM's does: the residual step (`ResidualRMSNorm`, which reads the FP32 all-sum of every row-parallel projection) declares the sum a fenced input, and the worker turns `MLX_METAL_FENCED_INPUTS` on for every tensor-parallel family whose kernels read their sums that way (`ClusterResidentModelCatalog.Family.tensorParallelSumsAreFencedInputs`: GLM and the Qwen dense family; a launcher's own value is kept, and the fused fence update stays its choice). The kernel then waits for the CPU itself instead of a separate spinning launch before it: 128 fewer launches in a 27B verify window, two a layer. MLX consults the setting only for inputs a kernel declares fenced, so every other launch, including other rows of the family, is unchanged, and only where the GPU waits changes, never a value (GPU checks compare each fenced residual step, and a 128-step chain of CPU hops, bitwise with the unfenced result, with and without the setting). Each rank logs the choice (`fenced_sums=` in `darkbloom-aqv-kernel-v1`) and binds it into the load agreement (`qwen-tensor-parallel-fenced-sums-v1`). Source: `libs/mlx-swift-lm/Libraries/MLXLMCommon/ResidualRMSNorm.swift`, `libs/darkbloom-cluster-worker/Sources/DarkbloomClusterWorker/Startup/WorkerCollectiveSynchronization.swift`.

The GLM finite-calibration adapter samples each Mac locally and reuses `GLM5NextQualificationPlacement.evaluateLocal`. It supplies serial PP only; TP, lookahead and speculative execution are not part of that calibration seam. The cost layout leaves public admitted cuts empty. Existing keyed measurements feed `ClusterSpeedEstimator`; absent measurements remain priors, and the uniform layer-cost and unmeasured-link assumptions are reported. Predicted fastest is not measured-best pair throughput. Experimental workspace allowances never become measured or calibrated serving evidence.

The installed run command recomputes the decision from both snapshots, binds it to the unchanged local template, and then invokes the existing signed quotation/owner path with the chosen cut. Local and peer quotes must still agree, and current-device/load/reserve/start checks retain authority. Public endpoint activation, automated calibration scheduling and a MiMo adapter for this exact-quote seam are separate integrations.

### Planning stack

Both planning entry points run on a thread of their own with a 16 MiB stack
while their caller waits (`ClusterPlanningStack`): `ClusterPlacementFlow.decide`
(the plan command, the automatic replacement's planner and every plan of the
guided step) and the guided step itself (`ClusterSetupPlanning.decide`). Their
callers run on 512 KiB stacks: the onboarding's and the cluster service's
planning threads, the automatic replacement's task, `darkbloom cluster plan`'s
task and every Swift Testing test. A debug build's planner frames are large. On
2026-11-10 `decide` used 387 KiB of a test's stack planning a tensor-parallel
width, of which its own frame was 99 KiB, and the guided step used 692 KiB. A
test whose own frames left 20 KiB died of SIGBUS once a merge grew `decide`'s
frame by 23 KiB. A release build used about 120 and 220 KiB. The planning thread
inherits no task-local value, so it binds again the one planning reads
(`ClusterPublicModels.declarationOverride`, which only tests set).

## Pipeline decode command buffers

The pipeline stages of the Qwen catalog (dense, routed-expert and Prism rows),
Nemotron, Gemma 4, GPT-OSS and GLM encode decode work as GLM's and Qwen's
tensor-parallel decode do: up to 100 operations a Metal command buffer with no
input-size bound (`QwenLayerStageSession.decodeCommandBuffers`), on the thread
that encodes it. The rank's own limits are the worker's 16-operation guard
(`ClusterWorkerEnvironmentGuards`) and MLX's per-chip size bound, which counts
the distinct input elements of a buffer: a routed-expert launch takes a whole
expert bank as input, and banks above the bound (the 35B A3B rows, Nemotron,
Gemma 4 and GLM) commit a buffer at every launch. Prefill frames keep the
rank's limits. MiMo's pipeline is not covered here.

| Work | Where the limits apply |
|---|---|
| Plain and compact decode frames, phase-split and alone-route decode (Qwen catalog, Nemotron, Gemma 4) | `QwenLayerStageSession.decode` |
| Lane steps | `QwenLayerStageSession.decodeBatch` |
| `pipeline_mtp_v1` rounds: drafts, verify windows on both ranks, settlement | `QwenPipelineMTPGeneration.runProducer`, `QwenPipelineMTPGeneration.runConsumer` |
| `phase_split_mtp_v1` rounds on the decoding rank | `QwenMTPDecoder.step` |
| GPT-OSS decode frames and lane steps | `GPTOSSLayerStageSession.decode`, `GPTOSSLayerStageSession.decodeBatch` |
| GLM decode frames | `GLM5NextStageSession.forward`, decode phase only |

Only the commit points move: every kernel, input and rounded value is the same,
so load agreements and arithmetic contracts are unchanged.
`PipelineDecodeCommandBufferTests` compares every output row, verify window and
cache or state array byte for byte under each family's guard and under the
decode limits, on synthetic stages.

MLX keeps up to ten command buffers in flight (`MLX_MAX_ACTIVE_TASKS`) and frees
a buffer's temporaries when it completes, so under the decode limits a whole
stage step's temporaries can be alive at once. Each request charge therefore
prices every attending layer's decode rows together, and never less than one
prompt frame's:

| Family | Charge | Decode rows priced together |
|---|---|---|
| Qwen catalog, Nemotron | `QwenResidentPrefillTransient.bytes` (`decodeRows`), from `QwenResidentRequestAllowance.derive` | One a layer, or the verify window's `depth + 1` (`LayerStageDecodeShape`), on the rank's stage; on every layer on a phase split's decoding rank; none on its other rank, which hands its prompt state over |
| Gemma 4 | `Gemma4PrefillTransient.bytes` (`decodeRows`, `decodeLayers`) | One on each layer of the stage, sliding layers over their window |
| GPT-OSS | `GPTOSSRequestStateBudget` workspace | One a full-attention layer |
| GLM | Unchanged (`GLM5NextRequestStateBudget.estimate`): every DSA layer of the stage is charged three float32 copies of twice the context the request is charged for, and every request the conservative 5.5 GiB workspace | None added: a step's pages and reads on every layer at once stay well inside that charge (below) |

The LOAD quotes are unchanged: they are computed at the largest prompt chunk,
512 rows, and a decode step prices at most 80 rows (5 on each of 16 attending
layers; one on each of Gemma's 30). Only requests whose prompt frames are
shorter than their decode rows are charged more, and only on a rank that
decodes. The rows are priced as float32 score rows over the whole context.
The Qwen, Nemotron and Gemma 4 stages keep their keys and values in the paged
stage KV (`CBv2StageKVHost`). There, decode steps, lane steps and verify
windows (one decode row a window column, `CBv2OwnedRequestState.buildingWindow`)
attend through the paged decode kernel (`PagedAttentionKernel.decode` in
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedAttentionKernel.swift`).
Its float32 partials take `heads × ceil(keys / 256) × (head width + 2) × 4`
bytes a row: about one score row at head width 256, two on Gemma's full layers
(width 512) and half on Nemotron's (width 128, whose charge prices only the
output). GPT-OSS attends through MLX's attention, whose vector kernel on Max
and Ultra GPUs at 1,024 keys or more keeps float32 partials that exceed a score
row by at most about 4 MiB a layer (`sdpa_vector_2pass` in
`libs/mlx-swift/Source/Cmlx/mlx/mlx/backend/metal/scaled_dot_product_attention.cpp`).
The excess over the priced rows is not charged; [INFERENCE] it is at most tens
of MiB a request, times the lanes.

GLM needs no decode term. Each DSA layer of a GLM stage is already charged
three float32 copies of twice its context
(`GLM5NextRequestStateBudget.HistoryBound.geometric`: 18,438 bytes a token at
the registered widths). A decode step keeps that layer's history in bfloat16
pages (1,537 bytes a token) and reads at most one gathered copy of it, only the
index planes (513 bytes a token) once the history passes 4,102 tokens, so every
layer's reads alive at once stay well inside the term at any context. The rest
of a step, mostly each linear-attention layer's next 4.4 MB state, is inside the
conservative 5.5 GiB workspace every request is charged
(`GLM5NextServingResources.workspaceNativeBytes`). On a synthetic stage at the
registered widths (three DSA and three linear-attention layers, bfloat16
pages), a decode step held 16 MB above its baseline at a 20-token context and
136 MB at 65,520 tokens of history, the same under these limits as with the
whole step in one buffer (131 MB under the rank's guard), against 6.0 and
11.1 GB charged at those contexts. The decode speed effect and peak memory on
registered models are not measured yet.

## GLM pair admission

A serving GLM pipeline rank reserves no request at LOAD
(`GLM5NextResidentResourceEnvelope.admitsRequestsOnArrival`, which only
`GLM5NextResidentRuntime.serving` asks `GLM5NextServingResources.envelope` for).

1. **LOAD** holds, and is gated on, the stage's weights at their allocator
   bounds plus what only loading holds: construction copies, host read buffers
   and metadata (`GLM5NextResidentResourceEnvelope.quote`). That sum must fit the
   rank's load capacity, the GPU's recommended working set, and the live host
   gate with its floor and loading headroom. The stage gate reserves no request
   state or workspace (`GLM5NextStageLoadGate`, `reservesRequest: false`).
2. **Each request** is charged at its own context: the memory plan's scope cut
   to it (`GLM5NextResidentResourceEnvelope.budget(descriptor:contextTokens:)`).
   The existing reservation gate admits it (`GLM5NextResidentRuntime.reserve`):
   - the host memory gate with its floor and loading headroom;
   - the allocator limit;
   - the GPU's working set beside the loaded stage (`requireMemory`).

   The activation floor is part of every charge. Kept prompt prefixes give way
   first. A request that still does not fit is refused cleanly, and the running
   request is rechecked as it runs.
3. **READY and every keep-warm answer** report the longest context that fits
   now (`GLM5NextResidentRuntime.servingContext`, `refreshServingContext`). The
   pair refuses a longer request before asking either rank. The value is 1 when
   nothing fits, until memory frees.

The planner places such a rank on what loading needs. It requires the GPU to
hold the weights with the memory plan's whole request, and reports each rank's
serving context (`ClusterModelLayout.requestsOnArrival`,
`ClusterPlacementRank.servingContextTokens`). Its estimate of one Mac holding
the whole model alone keeps the full quote, as that Mac's own engine loads it. When a GPU limit binds, the plan
names it, and the command that raises it on the Macs that command runs on
(`ClusterPlacementRank.gpuWorkingSetShortBytes`, `ClusterPlacementFlow.gpuLimitLines`,
`GLM5NextGPULimitEligibility`).

A quote above a capacity refuses with the rank, the cut, and each term against
that capacity (`GLM5NextResidentResourceEnvelope.capacityRefusal`).

Tensor parallel's quotes of the two stages, the staged reference and
calibration envelopes still reserve the whole request at LOAD.
[GLM-5.3-Flash pairs on 128 GB Macs](hardware-support.md#glm-53-flash-pairs-on-128-gb-macs)
has the figures for two M5 Max.

## GLM cluster prefill bounds

The registered NVFP4 GLM cluster candidate admits a maximum prefill chunk of
2048 tokens. This model-local cap leaves the shared Qwen and phase-split defaults
unchanged (`GLM5NextRegisteredSpecification.profile`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Metadata/GLM5NextRegisteredSpecification.swift`;
`QwenResidentContextLimits`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Resources/QwenResidentContextLimits.swift`).
The enlarged scope requires qualification of the composed binaries, memory peaks
and paired serving. Existing public qualification records remain unchanged; an
earlier short-prompt pass does not qualify this larger chunk.

Each BF16 boundary carries four 4096-wide residual streams. A full chunk is a
bounded logical array transferred as authenticated records; it is not one raw
native or socket frame. `GLM5NextPipelineGeneration` requires an active encrypted
data plane when the actual boundary exceeds the raw limit. A later data-plane
failure refuses the request rather than falling back to raw transport.

| Bound | Compiled value | Enforcement |
|---|---|---|
| Whole authenticated array | `64 * 1024 * 1024` bytes | `CollectivePointToPointShape.authenticatedArray`, `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Transport/CollectivePointToPointShape.swift` |
| Raw native/socket frame | `16 * 1024 * 1024` bytes | `CollectivePointToPointShape.hardByteLimit`, same source |
| Record plaintext | `8 * 1024 * 1024` bytes, or the smaller negotiated plaintext limit | `CollectiveAuthenticatedRecords.chunkBytes`, `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Transport/CollectiveAuthenticatedRecords.swift` |

A full boundary uses eight records at the default plaintext limit. Ciphertext,
authentication and framing overhead remain within the raw frame bound.
`CollectiveAuthenticatedRecords` checks the operation before reserving plaintext
assembly capacity and validates each record before native reconstruction.
`GLM5NextRequestStateBudget` charges whole boundary buffers, chunk-dependent
transaction state and plaintext host buffers separately from bounded wire
records. Native readout keeps only the required logit row, while the request
quotation retains its conservative whole-chunk logit allowance.

KDA transaction state uses compact current/rollback buffers after the SDK's
fence evaluates and joins every retained state root. Each separately rounded
convolution/recurrent buffer includes the native contiguous operation's 16 KiB
sharing allowance. Six state pairs remain reserved without relying on donation
or aliases, plus two full FP32 K+chunk histories per layer for pending history
and cast storage. The shared linearTransactionBytes geometry is used by
placement and allocator-aware request admission. This bound applies to the
single-candidate serial owner; prefix snapshots and opaque graph/kernel scratch
retain their separate reservations. Creating a lazy compact operation alone is
not a reclamation or whole-peak proof.

The additional workspace remains conservative: native
`11 * 1024 * 1024 * 1024 / 2` bytes and host `1024 * 1024 * 1024` bytes.
These are not measured GLM2048 peaks. Qualification must bind the artifact,
policy, rank/layers, request scope, device and compiled environment, measure the
actual serving MoE/KDA/DSA graph and transport lifetime, and retain all load,
request and per-buffer admission checks. Text measurements do not qualify the
private image profile or MTP; no throughput or production-readiness claim follows
from the larger cap. See [test gates](../developer/test.md#glm-cluster-prefill-gates).

Sources:
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Generation/GLM5NextPipelineGeneration.swift`
(`init`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Generation/GLM5NextStageSession.swift`
(`forward`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Metadata/GLM5NextRequestStateBudget.swift`
(`estimate`), and
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Metadata/GLM5NextServingMetadata.swift`
(`GLM5NextServingResources`).

## Bounded GLM cluster still images

Only the explicit `ClusterGLMImageCandidate.profileID` accepts one inline PNG
within the bounds of `ClusterStillImages`; video remains unqualified and audio is
refused. Ordinary GLM text profiles reject media before request reservation and
do not construct image ingress or load a vision tower. The local qualification
selection binds the candidate profile through planning, worker startup and LOAD;
coordinator grants reject it and it never falls back to solo serving.
`DistributedGLMImageIngress` preserves native GLM tool/history normalization
and expands image tokens on the host without constructing pixels or MLX arrays.
`ClusterWorkerReservation.stillImages` carries encoded bytes, immutable config
identity and causal spans through the existing authenticated request channel.
Both ranks inspect image metadata and bind the envelope commitment into their
generation agreement before rank 0 runs the native `GLM5NextVisionTower`.

```mermaid
flowchart LR
  A[Authenticated image request] --> B[Host token and PNG inspection]
  B --> C[Both ranks agree source and spans]
  C --> D[Rank 0 native image tower]
  D --> E[Chunked text embeddings]
  E --> F[Four residual streams to rank 1]
  F --> G[Paired token commit and retirement]
```

The tower shares the verified resident loader, construction roots and process
lease with rank 0's text stage. LOAD quotes source allocations, constructor and
layout copies; `GLM5NextImageBudget` adds bounded pixel, feature, tiled-attention,
splice and conservative kernel scratch charges beside text request state.
Media requests bypass prefix reuse and capture on both ranks. Fault/cancel
paths retain the active driver and image roots until checked local drain and
peer retirement/fencing. Full-model parity, peak memory, fault injection,
real CLI/HTTP serving and paired cancellation remain qualification gates;
this source slice does not advertise a new catalog modality.

Sources: `provider-swift/Sources/ProviderCore/Inference/Distributed/Requests/DistributedGLMImageIngress.swift`
(`DistributedGLMImageIngress`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Resident/GLM5NextStageVision.swift`
(`GLM5NextStageVision`, `GLM5NextStageImageFeatures`), and
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Resident/GLM5NextResidentRuntime.swift`
(`run`, `shutdown`).

Background cluster control depends on the app's macOS Local Network identity.
`ClusterServiceAgent.job` reads the enclosing app and records its identifier in
the login agent; this keeps the service and its follower attributed to the app
after the setup terminal exits. A one-way connection failure can expire the
control lease even while an established native session still runs. Setup lease
diagnostics retain the dial failure; the lease timeout and election rules stay
unchanged. See [cluster permissions](../provider/cluster-always-on.md#permissions-asked-once).


## Cluster stage KV precision

A cluster stage's attention rows live on the provider's own pool, built one
way for both: `PagedKVBackend.segmented` (64 MB segments that follow the
admitted grant; the single-Mac pool also retains free segments,
`DARKBLOOM_TTFT_SEGMENT_RETENTION`, which a stage pool does not) at the live
precision the single-Mac engine would use for the same public model
(`PagedKVQuantizationSelection`, default native). The
selection type, its resolution (`PagedKVQuantizationPolicy`), the pool builder
and the kernel preflight core (`PagedKernelSmokePlan`) live in
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/`; the
provider keeps reading its settings and runs the same plan in a child process
first (`PagedKernelPreflight`).

```mermaid
flowchart LR
    S["provider.toml engine_v2_kv_quantization (+ by model)"] --> O["cluster worker-owner (each Mac)"]
    E["DARKBLOOM_CBV2_KV_QUANTIZATION"] --> P["provider"] -->|forwarded switch| O
    O -->|resolved name, nothing for native| W["native rank"]
    W -->|load agreement field| A{"both ranks equal?"}
    A -->|no| R["both refuse to load (agreement differs)"]
    A -->|yes| H["CBv2StageKVHost: preflight, packed pool, packed price"]
```

- **Launch.** Each Mac's `cluster worker-owner` installs the resolver from the
  saved configuration (`DistributedInstalledKVQuantization.installProduct`):
  the switch, then the per-model setting, then the global setting, as
  `EngineV2KVQuantizationPolicy.resolve` resolves them. The provider forwards
  its own switch to the owner it starts. The rank gets the resolved name
  (`DARKBLOOM_CBV2_KV_QUANTIZATION`), nothing for native; a setting main would
  refuse arrives as a bounded name the rank refuses by name.
- **Agreement.** A packed precision adds `cluster-stage-kv-quantization-v1`,
  its name and format identity to the load agreement of the stage runtime and
  of every Qwen tensor-parallel row; native adds nothing, so a native load keeps its
  agreement bytes. Peers told different precisions stop at the first exchange
  (the load agreement differs); each Mac reads its own settings.
- **Host.** A packed host passes main's in-process kernel preflight, builds its
  pool with the selection's format, and prices each request at the pool's real
  bytes per token (`PagedKVGroupKey.bytesPerToken`: packed rows and their FP32
  scales and offsets). Each request's original-precision recent rows are
  priced as main's admission prices them (`nativeRecentBytesPerRequest`) and
  stay inside the stage's resident request allowance and the tensor-parallel
  batch quote (`CBv2StageKVAllowanceTests`, `QwenTensorParallelBatchBudgetTests`,
  `Gemma4StagePagedSyntheticTests`).
  A layout main does not pack refuses the load with main's refusal.
- **Steps.** A refused packed write fails its step after the graph is built
  and before it is evaluated (`PagedKVBackend.checkOwnedStepWrites`), as main's
  engine checks. After every confirmed step (a speculative window once, after
  its settlement) the host completes packed storage's step as main's engine
  does (`PagedKVBackend.finishOwnedStep`): step scratch retired and each row's
  native band compacted. Windows write inside main's row transaction
  (`beginSpeculativeWrite`/`commitSpeculativeWrite`), and no step completes
  while another request's window is open on the host. A failed request
  discards its step and clears the latch after its rows are released. Native
  hosts keep every step and byte they had.
- **Prefixes.** Packed rows have no exact snapshot, so a packed stage keeps no
  prompt prefixes (memory or SSD) and refuses adopted arrays, as main keeps no
  snapshot prefixes for packed storage; main's packed complete-checkpoint codec
  is not ported. A phase-split hand-off refuses a packed precision. With native
  live rows, the pair's SSD records follow main's separate checkpoint
  precision ([SSD prefix record encoding](#cluster-ssd-prefix-record-encoding)).
- **Other paths.** GPT-OSS stage storage and GLM (native FP32 payload KV)
  refuse a packed precision by name; MiMo resolves native as on one Mac. A
  packed tensor-parallel step is evaluated whole rather than layer by layer, so
  its refused writes are still checked before any of it runs.

`DARKBLOOM_CLUSTER_KV_BACKEND` is removed: `paged` is accepted, `contiguous`
stops the load. Contiguous host storage remains only as the in-process reference
for tests. Sources: `CBv2StageKVHost.swift` and `CBv2OwnedRequestState.swift` in
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/State/`; tests
`CBv2StageKVQuantizationTests` and `CBv2PagedQuantizedStageTests` (a stage's
packed decode equals main's engine on the same packed pool, synthetic model).

## Cluster SSD prefix record encoding

Each rank of a pair keeps its prompt prefixes on its Mac's encrypted SSD tier
(`QwenStagePrefixDiskTier`). Attention rows in those records are stored at the
single-Mac product's checkpoint precision for the pair's public model
(`engine_v2_kv_checkpoint_quantization`, default `balanced`), through the row
codec main's complete checkpoints use; live KV stays native. `native` keeps
records byte-exact. Records are sealed with the owner's key: a random key of
that Mac's `cluster worker-owner` process, held only in memory and never
written, so its records last one pair session and the pair's caches start cold
each time it starts (`DistributedInstalledPrefixSSD.ownerKey`). The pair may
serve other people's prompts, so no owner opens or derives from the persistent
Secure Enclave-rooted KEK, whose storage and unwrapping depend on system
services outside the process. Each rank seals only its own Mac's records, so
the two owners' keys need not agree and no key crosses the link. A key file an
earlier build wrote is deleted. The record format is in the
[SSD reference](../reference/ssd-kv-cache.md#cluster-prompt-prefix-records).

```mermaid
flowchart LR
    S["provider.toml engine_v2_kv_checkpoint_quantization (+ by model)"] --> O["cluster worker-owner (each Mac)"]
    E["DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION"] --> P["provider"] -->|forwarded switch| O
    O -->|"DARKBLOOM_CLUSTER_PREFIX_SSD_QUANTIZATION"| W["native rank"]
    W -->|load agreement field| A{"both ranks equal?"}
    A -->|no| R["both refuse to load"]
    A -->|yes| T["SSD tier: directory and sealed header name the encoding"]
    T --> C["persist: older rows encoded, newest 128 native"]
    T --> D["restore: decode into native arrays, adopt unchanged"]
```

- **Launch.** `cluster worker-owner` installs the checkpoint resolver from the
  saved configuration (`DistributedInstalledKVQuantization.installProduct`):
  the switch, then the per-model setting, then the global setting, as
  `EngineV2KVQuantizationPolicy.resolve` resolves the `.checkpoint` purpose.
  The provider forwards its own switch to the owner it starts. While the
  prefix cache is on, the rank gets the resolved name in
  `DARKBLOOM_CLUSTER_PREFIX_SSD_QUANTIZATION`; that variable in the owner's
  own environment is a diagnosis override. The rank parses it as main parses a
  checkpoint precision (`QwenStagePrefixDiskEncoding.fromEnvironment`; absent
  is `balanced`) and refuses any other value by name. The leader does not sync
  the precision: both Macs default to `balanced`, and a Mac set to another
  precision makes the pair refuse to load (the ranks' load agreement differs)
  rather than serve with records the other Mac would write differently; that
  is the expected, fail-closed behavior.
- **Profile.** `balanced` is 4-bit keys and values in affine groups of 64 with
  FP32 scale and offset, keys in a normalized signed Hadamard basis (block 128,
  or the key width's largest power-of-two divisor when smaller); `k8v4` and
  `k8v8` widen keys or both to 8 bits (`PagedKVQuantizationSelection`). Rows
  pass through `CBv2CheckpointRowCodec`, so a record's encoded row is the row
  main's complete checkpoints store. Recurrent, convolution and
  speculative-history state stays native.
- **Eligibility.** `QwenStagePrefixDiskFamily` decides which attention slots
  may be encoded; the tier's `QwenStagePrefixDiskEncoding.nativeLayers` keep a
  speculative head's history native where a record stores it as an attention
  entry (a NextN history); the codec's geometry check (width a multiple of 64,
  at most 512; FP16, BF16 or FP32) decides the rest. Every attention entry is
  laid out in one place (`QwenStagePrefixDiskJob.prepare`), and a unit read
  row by row from a history encodes to the bytes of the same rows sliced from
  an array (`QwenStagePrefixDiskEncodedRows.encode(unit:heads:first:rows:)`):

  | Family | Encoded | Native |
  |---|---|---|
  | `qwenAttention` (Qwen 3.5 9B, 3.8 27B, 3.5 and 3.6 35B A3B, Bonsai; tensor parallel and pipeline) | Full-attention keys and values | Linear-attention convolution and SSM state, assistant history |
  | `glm5NextDSA` (GLM-5.3-Flash pipeline stage and tensor-parallel rank) | DSA latents (`keys` slot, `kv_lora_rank` 512) | Index keys and pool gates (`values` slot): they choose each query's top-k rows, and an approximate index key can choose another row; KDA state; the NextN history, which a tensor-parallel record keeps as an attention entry under its own layer (`GLM5NextTensorParallelPrefixDisk.encoding` names that layer native) |
  | `native` (MiMo, as on one Mac; Gemma 4; Nemotron; any tier that names no family) | Nothing | Everything |

- **Frontiers.** A record holds rows `[0, N)` of the prompt's deepest kept
  frontier and serves every kept frontier `f` with rows `[0, f)`. Rows below
  `N - 128` are encoded; rows `[N - 128, N)`, the record's newest, are stored
  native (`QwenStagePrefixDiskEncodedRows.nativeFrom`). The deepest frontier
  therefore restores its newest 128 rows exactly; a shallower frontier reads
  approximate rows except those inside that band. Restored older rows are
  approximate by contract: a request after a restore from an encoded record is
  not byte-equal to the same request computed from zero, and tokens can
  diverge. Each rank restores from its own tiers, memory first, and a state
  read from disk becomes resident as decoded, so one rank can restore exact
  rows from memory while its peer decodes approximate rows from disk. Under
  GLM tensor parallel each rank holds its own copy of the replicated DSA
  latents, so the two copies can then differ; the index keys and pool gates
  are exact on both, so both ranks choose the same top-k rows. That mix is
  accepted for the encoded precisions, which are lossy by contract; `native`
  records keep every restore byte-exact on every family.
- **Re-encoding.** Decode then encode is not idempotent on the codec's own
  output: a key row is rotated before it is quantized and rounded to its dtype
  after it is decoded, so encoding a decoded row again stores other scales and
  offsets and its decode moves (in every dtype, at every profile); FP32 value
  rows move too, while FP16 and BF16 value rows came back bit for bit on every
  row tested (`NativeCheckpointRowCodecTests`), which is not a proof. Each
  restore-and-write cycle would move such rows again. So a record written from
  a request that was itself restored keeps the restored rows' first encoding:
  the writer takes the record holding the deepest kept prefix of the same
  prompt on this rank, pins it until the new record is written, and stores
  every row whose native bytes equal the decode of that record's bytes for it
  as those bytes (`QwenStagePrefixDiskVerbatimSource`); other rows, computed
  rather than restored, are encoded as usual. Restore, extend and write
  therefore return the same restored rows bit for bit through every
  generation. If that record cannot be read when the new one is written, the
  new record is dropped rather than encoded again. Only a request whose
  source record has left this rank before its own record is written (evicted
  or expired, although memory hits keep it recent) has its decoded rows
  encoded once more.
- **Binding.** The encoding names the tier's directory (`planScopeSuffix`, so
  records of another encoding are never offered and stay as another plan's
  within the byte budget until they expire), is sealed in every record header
  (`QwenStagePrefixDiskHeader.encoding`; a record of another encoding, or with
  entries other than this encoding writes, is refused and deleted), and enters
  the load agreement as `cluster-prefix-ssd-records-v1`, the selection, the
  profile identity and the family. An encoding that encodes nothing adds
  nothing to any of the three. Qwen tensor parallel binds it while the prefix
  cache is on, the Qwen pipeline while it keeps prefixes, the GLM pipeline
  stage and GLM tensor parallel while their caches are on. Native layers bind
  nothing of their own: the
  model and the build fix them and both name the directory, and a record whose
  entries were encoded under another set is refused at restore.
- **Size.** From the record layout: a Qwen 3.8 27B tensor-parallel rank (two
  key/value heads of 256 per full-attention layer, BF16) stores 160 bytes per
  encoded row against 512, so its attention rows are 3.17 times smaller at
  32,768 tokens; a GLM-5.3-Flash DSA layer is 1.85 times smaller with BF16
  latents and 2.28 times with FP32 latents, its index keys and gates
  unchanged. Recurrent state and assistant history keep their size, so a whole
  record shrinks less [INFERENCE: about 2 times for a 27B rank's 32,768-token
  record with its MTP history, whose 5,120-wide BF16 rows cost as much as the
  encoded attention].
- **Cost.** Encoding runs behind serving on the tier's writer, on
  `QwenStagePrefixDiskIO.encodingWriters` threads for a record with encoded
  entries; restore decodes rows inside its parallel unit reads, into the
  page-aligned buffers the arrays then own. The serving thread only borrows
  the captured arrays, as for a native record.

Failure modes: an unparsable precision refuses the load by name; Macs that
resolved different precisions refuse to load (the agreement differs); a row
the codec refuses (non-finite, or a reconstruction outside the dtype) drops the
record (`persist-dropped reason=write_failed`); an earlier record the writer
would keep restored rows from that cannot be opened drops the new record
(`persist-dropped reason=verbatim_source_unreadable`; a unit of it that fails
authentication mid-write gives `write_failed`); a changed, truncated,
foreign-encoding or undecodable record restores nothing, is deleted, and both
ranks prefill from zero. The tier's `persist` line logs `verbatim_rows`, and
`QwenStagePrefixDiskTier.Statistics.verbatimRows` counts them.

Measurement on real weights: `darkbloom-cluster-tp-check run --prefix-records
native|balanced|k8v4|k8v8` (full, simulated or tp) puts the prompt's state at
its last whole chunk through a record of that encoding in memory, with the
writer's and reader's unit code (`QwenStagePrefixDiskMeasurement`), and
continues from the restored state: the report adds each layer's largest, mean
and RMS error and bytes against a native record, and, unsharded, the prompt
tail teacher-forced from the captured and the restored state (mean NLL, greedy
agreement, largest logit difference). `native` reproduces the plain run's
tokens bit for bit. `darkbloom-cluster-pair-check --prefix-ssd-quantization`
selects the workers' encoding; the tier's `persist` lines log
`attention_bytes` and `native_attention_bytes`.

| Concern | Code |
|---|---|
| Encoding, family eligibility, row layout | `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Prefix/QwenStagePrefixDiskEncoding.swift` (`QwenStagePrefixDiskEncoding`, `QwenStagePrefixDiskFamily`, `QwenStagePrefixDiskEncodedRows`) |
| Record writer and reader | `QwenStagePrefixDiskRecord.swift` (`QwenStagePrefixDiskJob`, `QwenStagePrefixDiskRestoreWork.place`) and `QwenStagePrefixDiskTier.swift` in the same directory |
| Restored rows kept verbatim | `QwenStagePrefixDiskVerbatim.swift` there (`QwenStagePrefixDiskVerbatimSource`); `QwenStagePrefixDiskEncodedRows.encode(source:heads:committed:first:rows:verbatim:)`; the source chosen and pinned in `QwenStagePrefixDiskTier.persist` |
| Measurement | `QwenStagePrefixDiskMeasurement.swift` there; `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelPrefixRecordCheck.swift` |
| GLM tensor parallel | `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/TensorParallel/GLM5NextTensorParallelPrefixDisk.swift` (`GLM5NextTensorParallelPrefixDisk.encoding`; its records' rows read through `QwenStagePrefixDiskRows`) |
| Row codec | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/NativeCheckpointRowCodec.swift` (`CBv2CheckpointRowCodec`) |
| Owner resolution | `provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledKVQuantization.swift` (`recordsEnvironment`), `provider-swift/Sources/ProviderCore/Inference/Distributed/DistributedInstalledKVQuantization+Product.swift` (`recordsResolver`) |

Tests: `PrefixDiskEncodingTests` (with
`restoredRowsKeepTheirFirstEncodingThroughLaterRecords`: three generations of
records at every precision and dtype),
`QwenTensorParallelBatchSessionTests.ssdBalancedRecordsAdoptOnBothRanksWithAnExactBand`
(both ranks adopt a balanced record; the band equals a cold prefill),
`GLM5NextTensorParallelPrefixRecordEncodingTests` (a GLM tensor-parallel rank's
record read row by row: only the DSA latents encoded, it adopts, and a
deeper record keeps the restored latents' bytes),
`NativeCheckpointRowCodecTests.testReencodingDecodedRowsIsIdempotentOnlyForHalfPrecisionValues`
in the SDK and, with `GLM53_PREFIX_SSD=1`,
`GLM5NextTensorParallelPrefixRestoreTests.aServingStageRestoresFromABalancedRecord`
(the serving-width stage's paged histories through a balanced record).

## GPT-OSS cluster paged KV

The GPT-OSS layer-stage runtime stores full and sliding attention histories in
request-owned 64-token pages. Pages are allocated as tokens arrive; constructing
a request cache allocates no KV buffers. Full attention appends pages. Sliding
attention preserves `RotatingKVCache(keep: 0)` physical ring order for decode and
its chronological window-minus-one prefix for a multi-token chunk. Absolute
RoPE offsets, masks, key/value dtypes and learned per-head sinks retain the
SDK's behavior. The cache gathers a temporary attention view for the existing
SDPA call; this change does not introduce a paged attention kernel or change
MXFP4 projections, expert routing, activation functions or residual math.

`GPTOSSPagedKVLayout` binds this policy into the GPT-OSS peer load agreement.
`GPTOSSLayerStageSession` evaluates page roots with each completed forward and
synchronizes before dropping request caches on completion or failure. Copies
share immutable old pages; a later write replaces the affected page handle.
Sliding histories release old pages when they repack or enter the fixed ring.

Sliding pages also keep the ring's wrapped flag: a one-token write that rotates
sets it, and a chunk or trim clears it. Their `metaState` is the seven values the
pinned SDK writes for `RotatingKVCache(maxSize: window)` in the same state: keep,
window, step, offset, write index, capacity origin and wrapped flag
(`GPTOSSSlidingRing`). Restoring accepts only that layout for the cache's window,
and only with the rows that ring holds: its first `index` rows, or the whole
window once wrapped. It refuses the five-value legacy layout, a rewind reserve, a
kept prefix, and any other step, window or capacity origin. It also refuses an
unwrapped ring that has evicted rows but holds fewer than `window - 1`, which the
SDK's `trim` after eviction can leave: pages cap masks and trims by the offset,
the SDK by the rows it holds. GPT-OSS serving never reads or restores this
metadata.

`GPTOSSRequestStateBudget` keeps the existing full-request admission scope and
never lowers its previous contiguous allowance. It also charges each page's
allocator bound separately, the gathered attention view, and partial-page
copies; sliding repacking includes old and new page versions. Physical
allocation is demand-grown even though the request is admitted conservatively
for its whole declared scope. LOAD and live-memory gates remain authoritative.
CPU parity against the actual SDK caches covers ring/page/chunk boundaries,
metadata, restores and sinks. Real two-Mac numerical acceptance, resource release
and performance remain separate qualification gates.

Code: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GPTOSS/Generation/GPTOSSPagedKVCache.swift`
(`GPTOSSPagedKVCache`), `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GPTOSS/Generation/GPTOSSSlidingRing.swift`
(`GPTOSSSlidingRing`), `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GPTOSS/Metadata/GPTOSSPagedKVLayout.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GPTOSS/Metadata/GPTOSSRequestStateBudget.swift`, and
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GPTOSS/Resident/GPTOSSResidentAdmission.swift` (`loadAgreementFingerprint`).
See [focused cache checks](../developer/test.md#gpt-oss-cluster-paged-kv-checks).

## GPT-OSS native residual dtype

The registered GPT-OSS checkpoint stores its floating parameters in BF16. The
pinned SDK clips expert activations with scalar limits, preserving BF16 through
the residual stream, KV state and output head. The cluster profile and loaded
stage therefore declare BF16; the session refuses a differing native result.
No forward cast is added. Profile fingerprints bind the dtype, so workers using
the obsolete float32 promotion contract cannot silently pair with this one.

Placement charges the actual two-byte residual on the wire. Request-state,
boundary-buffer and score-workspace memory allowances retain their conservative
four-byte estimates. Exact configuration, manifest and tensor inventory pins,
MXFP4 experts, affine projections and GLM behavior remain unchanged. Small CPU
model tests establish the dtype and split-forward behavior; exact-artifact
hardware numerical acceptance remains a separate qualification gate.

Code: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GPTOSS/Metadata/GPTOSSRegisteredSpecification.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GPTOSS/Loading/GPTOSSStageLoading.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GPTOSS/Generation/GPTOSSLayerStageSession.swift`, and
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GPTOSS/Metadata/GPTOSSPlacementFamily.swift`.

### Gemma ordinary batch decode arithmetic

`Gemma4LayerStageModel.layerStageForward` explicitly enables
`Gemma4BatchDecodeScope` only for decode frames containing 2–8 independent
one-token requests. Ordinary affine 4/8-bit group-64 projections retain native
matmul `M=1` through leading weight views; custom and floating modules retain
their original per-request forward method. The unscaled value RMS reduction
retains singleton request shapes. The rows' routed experts share one call
that keeps each row's singleton bytes
([Gemma prompt projection reductions](#gemma-prompt-projection-reductions)).
The scope owns no cache, changes no shared MLX dispatcher, and is disabled for
singletons, prefill and speculative rectangles.

Both ranks bind `gemma4-batch-row-m1-v1` and the lane count before loading
weights (`Gemma4BatchArithmeticAgreement`). Other families and singleton
agreement bytes remain unchanged. Existing cache ownership, admission,
fences and retirement remain in the stage session. The projections broadcast
weight views without replicating checkpoint arrays. No persistent request state
or allowance changes; full-artifact peak memory remains a hardware check.

The implementation is in
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4BatchDecodeProjection.swift`,
`Gemma4Text.swift` beside it, and
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Gemma4/Model/Gemma4LayerStageModel.swift`.
Tiny seeded BF16 fixtures exercise the actual Gemma decoder and contiguous
ring/full caches, mixed quantization, differing histories, reordered membership
and leaving/rejoining rows. Their CPU checks require identical native logits
and all live KV values. This is not full-artifact GPU, pair or throughput
qualification; those checks remain required.

### Gemma pipeline lanes

A Gemma 4 pipeline serves several requests at once (lanes) only with serial
prefill, since lanes read prompts one frame at a time. Guided placement keeps
the one-chunk lookahead and serves one request at a time (owner, 2026-11-10):
`darkbloom cluster` and `darkbloom cluster plan` keep the placement chosen for
one request (`ClusterPlacementFlow.decide`), which for a layer split takes the
lookahead where the model has it (`ClusterPrefillSchedule.planned`), and save
no width. On the M5 Ultra pair (2026-11-10), serial prefill gave every lane its
request's solo tokens at 1, 2, 4 and 8 lanes, and 8 lanes served 182.3
tokens/s in all against 48.2 at one. But a lone prompt's first token came 1.84
to 1.94 times later at 8K to 64K tokens than with the lookahead.

A Gemma pipeline serves a width (`batchLanes`) only where its setup chooses
serial prefill and saves one:

- both Macs' setups saved with `serial_v1` and a width of 2, 4 or 8
  (`ClusterConfiguration.validate`), until the pair is planned again;
- a local pair's [automatic replacement](#automatic-local-cluster-batching)
  under queued requests, which plans its width with serial prefill
  (`ClusterPlacementBatchScope`).

LOAD admits a saved width whole (`QwenResidentRuntime`'s load). Every lane at
the memory plan's request is charged as the lane book charges lanes held at
once: the newest lane's whole allowance, and each other lane its state
(`QwenBatchLaneBook.reservedBytes`).

- A Mac that cannot hold that now refuses the load: "Resident load refused: N
  requests at once, each of C context tokens, do not fit on rank R now".
- Each lane is still admitted against live memory when it is reserved.
- Each rank logs `darkbloom-resident-lanes-v1 rank=… lanes=… context=…
  reserved=…`.
- The check is the runtime's, not Gemma's alone: every pipeline stage the Qwen
  resident runtime serves with lanes is admitted this way, a Qwen 3.5 row's
  width saved by an automatic replacement included. That width was priced at
  the same request (`ClusterPlacementBatchScope`).

A Gemma setup saved without a width serves one request at a time under either
schedule, as every pipeline lane adapter does
(`DistributedInstalledPlan.defaultBatchLanes`): nothing priced a width for it.
Until 0.10.12 a serial one defaulted to four lanes. A saved width or the
owner's `DARKBLOOM_CLUSTER_BATCH_LANES` overrides the default.

Guided placement sizes the plain pipeline only for a family listed in
`ClusterPlacementPipelineWidth.qualifiedLanesByFamily`, up to its entry. No
family is listed; listing Gemma 4 (`.gemma4LayerStage: 8`) sizes its guided
setups again:

1. The placement is chosen for one request: its mode, its leader and, for a
   layer split, the one-chunk lookahead.
2. When that is the plain pipeline, `ClusterPlacementPipelineWidth.size`
   plans it again at 8, 4 and 2 lanes in turn, up to the family's entry. Each
   plan keeps the same leader, uses serial prefill, and takes the cut that
   serves fastest at that width.
   - Each lane is priced at the standard request, whatever request the speed
     is predicted for (`ClusterPlacementPolicy.pipelineLanes`).
   - Every rank holds each lane's whole state: the layout's whole-model
     request charge, or the rank's own state where that is larger. Beside it
     sits one prompt frame's transient at that context, since lanes read
     prompts one frame at a time.
   - The first width both Macs admit now (`ClusterPlacementCandidate.admitted`)
     is saved, with `serial_v1`. The plan keeps the reasons its mode was
     chosen for one request, and predicts one request's speed with serial
     prefill.
3. When no wider width fits, the placement chosen for one request stands: no
   width, the one-chunk lookahead, and one request at a time.

Pipeline widths are 2, 4 and 8 (`ClusterPlacementBatchScope.pipelineWidths`),
so a pair that fits six but not eight saves four.

| Property | Basis |
|---|---|
| A lane costs no request its own tokens | Decode rows keep their one-request arithmetic ([batch decode](#gemma-ordinary-batch-decode-arithmetic)); each prompt frame runs alone on its request's own chunk grid (`QwenBatchSettings`) |
| Memory | LOAD admits the width whole at the memory plan's request, then each lane is admitted against live memory. Nothing is allocated at load for the width, and the activation floor is unchanged ([Gemma paged cluster lanes](hardware-support.md#gemma-paged-cluster-lanes)) |
| Cancellation | A cancelled lane retires alone (`DistributedInstalledPlan.lanesRetireAlone`) |
| One-chunk lookahead | Lanes prefill serially: a width is saved only with `serial_v1`, and a setup saved with `one_chunk_lookahead_v1` keeps its schedule and one lane (`ClusterConfiguration`). With serial prefill, a long prompt alone starts its answer later than with the lookahead |

Both owners derive the width from the same saved setup and bind it into the
load agreement (`Gemma4BatchArithmeticAgreement`).

A pair saved for coordinator pairing keeps its width for the life of the setup,
as a [Qwen TP width](#qwen-tensor-parallel-saved-width) does: no approval
digest names a width. The approval does name the prefill schedule. The re-plan
after an update plans the pair as guided placement does, so a pair approved
with the one-chunk lookahead keeps the lookahead, one lane and its approval.

Sources: `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementPipelineWidth.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterPlacementPlanner.swift` (`requirement`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Resident/QwenResidentRuntime+Load.swift`
and `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Batch/QwenBatchLaneBook.swift`.

### Gemma routed-expert prior

`Gemma4PlacementFamily` states that every layer routes a token to 8 of its 128
experts (`expertRouting`, from `Gemma4StageGeometry`) and names the
`experts.switch_glu` banks as routed experts (`isRoutedExpert`). Gemma layouts
therefore carry `routedExperts`: 14,273,740,800 bytes for the registered QAT
lattice revision (12,846,366,720 for the earlier QAT build whose layout the
golden plans keep) and 24,265,359,360 bytes for the 8-bit one. The hardware prior
(`ClusterHardwarePrior.decodeBytesPerToken`) counts 3,437,619,260 weight bytes
per QAT lattice token (2,424,219,708 for the earlier build) instead of every
layer byte. The golden pipeline plans
keep their cuts and modes; the prior feeds the device-index and
tensor-parallel share estimates (`ClusterHardwarePrior.absolute`,
`ClusterDecodeSplit`).

### Qualification records for identical catalog files

The plain `gemma-4-26b` and `gemma-4-26b-8bit` catalog entries have identical
files and aggregate digest, but distinct manifest pins and runtime identities
(`Gemma4RegisteredSpecification` in
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Gemma4/Metadata/Gemma4RegisteredSpecification.swift`).
`scripts/cluster-bundle-pair-qualifications.sh` accepts both identities only
for that exact registered aggregate and preserves each record unchanged. Other
multiple-identity aggregates remain refused. A run of one alias supplies no
record or serving grant for the other: `ClusterPairServingDecisions` in
`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledPairServingGrant.swift`
continues to scope decisions by runtime identity and artifact.

### Registered manifest pins

Each registered cluster model pins the SHA-256 of its manifest's exact bytes
(`manifestSHA256` in the model's registered specification under
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/`, and
`PromptTokenizer.registeredManifests` in
`libs/darkbloom-cluster-worker/Sources/DarkbloomClusterPrompt/PromptTokenizer.swift`).
The pinned bytes are the model CDN's `manifest.json` at the catalog row's
`r2_prefix`. Every build environment reads the same CDN
(`BuildEnvironment.modelCDNURL`), so the bytes are the same on production,
staging and DevNet. The coordinator's
`/v1/models/catalog/manifest/{id}` answer names the same files, but its
`created_at` is the time of each environment's own registration, so its bytes
are different on each environment and are not a pin.

The product's download keeps only a re-encoded receipt
(`.darkbloom-manifest.json`, `ModelDownloader.writeRevisionReceipt`). When a
model is cloned into the cluster store, `ClusterProductModelStore.catalogManifest`
in `provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterModelProvisioningStore.swift`
fetches the CDN's file first, then the coordinator's answer through
`CoordinatorURLSession` (the coordinator certificate pin,
[encryption → Coordinator connection](security/encryption.md#coordinator-connection)),
and writes the first encoding this Mac's worker describes as `manifest.json`.
Each fetch is bounded as its body arrives (`ClusterBoundedFetch`): an answer
other than 200, a declared length over `ClusterCatalogArtifact.maximumManifestBytes`
(1 MiB) or a body that grows past it cancels the request at once, and a request
still running at its time limit is cancelled rather than left to finish.
The cluster approval read (`ClusterApprovalFetch`) checks the same pin through
its session delegate (`ClusterNoRedirect`). A copy over the cable sends those same bytes, and
the receiving Mac's worker checks them before the folder is renamed into place.

A folder whose manifest this Mac's worker refuses, for example a folder that
was copied over the cable before a pin change, is repaired by
`ClusterProductModelStore.repairStoreManifests`. Each Mac runs it after the
clone-in when its setup report lists the models, and the leader runs it before
it plans (`ClusterProductModelStore.updateClusterStore`). It fetches the
published manifest in the same order and replaces `manifest.json` atomically
only when the fetched bytes name the same model, version, aggregate and files
(`ClusterCatalogArtifact.sameArtifact`) and the worker describes them. It never
writes the weight files. When nothing answers, or the worker refuses the
fetched bytes, the folder is unchanged and the next attempt for it comes
`ClusterOnboardingUpdate.checkEverySeconds` (60 s) later. When the bytes name
other files or another catalog entry, the folder is unchanged, the worker
refuses it, and the provider does not ask for it again until it restarts.
A setup report spends at most `ClusterSetupOperations.reportRepairSeconds`
(10 s) on repairs, so the Mac still answers the other Mac's question within
`ClusterSetupOperations.peerSeconds` (30 s). Folders left over are repaired on
the next report or before the next plan.

### The cluster's own model store folder

`darkbloom cluster` keeps its models in the cluster's own store,
`darkbloom-cluster-models` beside the product's model cache
(`ClusterModelStoreLocation.defaultDirectory()`). The planner creates that folder
when it lists the models (`ClusterSetupModelFolders.list(parent:createManagedStore:)`
in `provider-swift/Sources/ProviderCore/Inference/Distributed/Console/ClusterSetupWizardObservations.swift`),
only for the onboarding's derived placement and only when the folder it plans
from is that default store. A new Mac therefore plans with an empty inventory and
is offered the catalog, also when the default was remembered from an earlier run.
A folder the person named (`--model-dir`) is never created. A missing one
fails the listing, as before.

A store under `/Volumes/<name>` is used only while `<name>` is a mounted volume of
its own (`ClusterModelStore.requireMountedVolume`: `statfs` names a file system
other than `/Volumes`'s). Otherwise the plan stops with "The model drive is not
mounted. Reconnect it and run `darkbloom cluster` again." Every writer of the store
passes that check before it writes: the planner's listing, the clone-in
(`ClusterProductModelStore.updateClusterStore`), a download's clone
(`ClusterModelStore.cloneFolder`), and a copy from the other Mac, which this Mac's
cluster service receives (`ClusterModelReceiver.begin`). The onboarding's receive
and download steps check it before they start. None of them creates anything
then, so an unplugged drive's store is never recreated on the boot disk.
An existing store is listed as it is: its folders, files and mode are not changed.


## GPT-OSS independent-history batch forward

`GPTOSSLayerStageSession.decodeBatch` provides a native decode primitive for up
to eight requests on the same loaded stage. The GPT-OSS plain-pipeline owner
uses it when the locally selected batch width exceeds one. The default remains
one while full-artifact arithmetic, cancellation and throughput are qualified.

The SDK's model-local `GPTOSSPerRowAttentionCache` hook accepts each row's
absolute position and delegates attention to its owner. The cluster supplies an
ephemeral view of existing request-owned pages, preserving each full or sliding
history's ordinary physical row order and mask. It never pads histories or
migrates them into a shared cache. Each request's prefill remains unchanged.
The independent-history decode path preserves singleton arithmetic for each
request. Ordinary stored affine8/group64 projections use a leading weight
broadcast so each native matrix multiply retains M=1, including the final
output head. Custom modules and other packing keep their original per-row
forward. Scalar RoPE offsets, RMS normalization and the complete original
router/MXFP4 expert block execute per row; learned sinks and full/sliding
attention remain request-local. Stored weights are shared without dequantizing
or changing the MXFP4 activation math. Ordinary prefill and CBv2 dispatch remain
unchanged. The multi-lane LOAD agreement binds this arithmetic version, so a
peer using the former wide projection graph cannot join the same owner.
Registered-dimension synthetic checks include the full 201088-by-2880 head;
full-artifact output equality and useful throughput still require pair testing.

Only the registered native BF16 dtype is admitted. Before any forward, the
primitive refuses other dtypes, duplicate histories, inconsistent
frontiers or layer geometry, invalid tokens and a foreign residual shape/dtype.
A session advances its schedule only after evaluating outputs and page roots.
Any failure retires all participating sessions through the existing synchronized
cleanup. The primitive does not sample, transfer, reserve memory or publish a
finished event. The resident driver owns these operations and charges every
live request separately, with additional batch workspace.

Code: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GPTOSS/Generation/GPTOSSBatchForward.swift`,
`GPTOSSBatchAttentionCache.swift`, and `GPTOSSLayerStageSession.swift`; SDK
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/GPTOSSPerRowAttentionCache.swift` and
`GPTOSS.swift`. See [native batch checks](../developer/test.md#gpt-oss-native-batch-prerequisite-checks).

### GPT-OSS pipeline lane owner

`GPTOSSBatchDriver` runs the existing lane book and token-credit protocol on both
ranks. Rank 0 names joining/leaving requests, all ready decode rows and at most
one original-grid prefill frame per step; rank 1 verifies local request identity,
frontier and frame before selecting each request's token. Pending token answers
do not block admission/control progress. Decode uses the native batch primitive;
full and sliding histories stay request-owned, and the shared selector retains
each request's seed and penalty history. GPT-OSS does not restore prefixes here.

`GPTOSSBatchSettings` admits widths 2...8 only in plain pipeline mode and binds
width, BF16 history policy and serial prefill framing into LOAD agreement.
Other modes use one lane. The fixed installed-owner launcher receives the local
plan's effective width, so provider admission, owner lease and native worker
agree. Recording remains single-lane and refuses a concurrent launch before
opening evidence or loading weights. Qwen-only batch diagnostics remain refused.

Each reservation retains the whole existing request budget, including any
selected prefill-lookahead host/native allowance. Although this loop transfers
one prefill frame at a time, it does not reduce that selected schedule's quote.
Admission adds all other live reservations and bounded batch control, offset,
attention-output and vocabulary-row workspace; the full LOAD floor is unchanged.
Cancellation and deadlines finish any announced transfer, retire native state,
release that lane's charge and then publish its retirement. A failed cleanup
retains its session and charge until the worker is fenced; it never publishes a
successful retirement. Other admitted lanes continue after a successful cancel.

Code: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GPTOSS/Batch/GPTOSSBatchDriver.swift`,
`GPTOSSNativeBatchExecutor.swift`, `GPTOSSBatchSettings.swift`, and
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GPTOSS/Resident/GPTOSSResidentRuntime+Batch.swift`.
The worker facade is `libs/darkbloom-cluster-worker/Sources/DarkbloomClusterWorker/Execution/GPTOSSWorkerRuntime.swift`.
See [owner checks](../developer/test.md#gpt-oss-batch-owner-checks).
Nemotron 3.5 Lightning has a separate experimental CBv2 stage-batch entry
for one-token decode, bounded to eight independent requests. Its attention
and Mamba input/output projections preserve singleton arithmetic; MLP and
routed MoE blocks execute their original forward per row. Each row has its
own KV state and recurrent transaction. After the recurrent forward, native
one-row gathers retain compact convolution and FP32 SSM buffers, so retiring
other lanes cannot leave a survivor holding the whole batch allocation.
The load agreement binds `nemotron35-batch-v1`, `row-m1` and
`owned-recurrent-rows` for this model when lanes exceed one. Ordinary,
speculative, Nano, Super and GLM entry points are unchanged. Installed plain
pipeline owners can carry an explicit width to this primitive; lane defaults
and public qualification grants are unchanged. Tiny model parity does not
establish full-artifact output equality, memory headroom or paired throughput.
Sources: `NemotronH35Model.cbv2BatchedStageResidual` and
`NemotronH35Model.cbv2BatchedStageLogits` in
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Nemotron35BatchDecode.swift`,
`QwenLayerStageSession.decodeBatch` in
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Generation/QwenLayerStageSession.swift`,
and `CBv2StageKVHost.supports` in
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/State/CBv2StageKVHost.swift`.

### Failed tensor-parallel qualification shapes

A pure tensor-parallel qualification has no layer cuts: every rank shards
every layer for prefill and decode. Its installed capability still describes
whole-layer partitions for model metadata. The installed rank guard uses the
selected generation mode to normalize that bookkeeping cut to the same empty
list the planner and qualification record use. Pipeline and pipeline-prefill
hybrid modes keep their layer cuts. A divergent record therefore excludes its
recorded chip classes at their recorded ranks during both planning and direct
saved-plan startup; reversing the ranks remains a distinct shape.

`DistributedInstalledPlan.requireLocalRankGranted` performs this normalization.
`ClusterPairServingDecisions` can explain a withheld family containing only
no-cut tensor-parallel failures without indexing an absent layer cut. A passing
run does not override a divergent record of the same shape. Comparator thresholds,
artifact scoping and the grant rules are unchanged.

### Tensor-parallel lane parity in pair qualification

A tensor-parallel lane keeps its request's own arithmetic, so the pair
qualification driver (`PairDriver`) holds every lane of a wave to the same
request run alone in the loaded session. Its tokens must match, and with
`--batch-logprobs K` its committed tokens' logprobs too. Every batch request
then asks for each token's logprob and its K alternatives
(`ClusterWorkerSampling.topLogprobs`; greedy requests ask with greedy sampling),
which rank 0 sends on the committed-token channel. The driver records them as
IEEE-754 bit patterns and compares them bit for bit (`compareLogprobs`); a
cancelled or deadline-ended lane is compared as far as it got. A lane whose
logprobs differ fails a tensor-parallel run even when every token matches.
Pipeline workers send no logprobs and refuse such a request, so the option is
tensor-parallel only. A request that captures logprobs may decode differently
(`ClusterWorkerSampling.admitsSpeculativeVerification`: Qwen tensor parallel
drops its assistant, as the product does; GLM replays its rounds' draws), so a
qualification pairs a run without the option with one with it.
Sources: `libs/darkbloom-cluster-worker/Sources/DarkbloomClusterQualification/PairDriver.swift`
and `PairConfiguration.swift`; [lane parity](../provider/cli-reference.md#pair-batch-lane-parity).


### Pending requests during a batch mode replacement

`DistributedLocalServer` can accept a trusted `batchReplacement` planner. The default remains absent. When real pending demand justifies a wider mode, the listener keeps its bounded HTTP response registry and FIFO queue while stopping new native acquisitions. Already acquired requests stay with their original generation, deadlines and cancellation hooks until retirement. Only after every pin and engine row retires and both the session and bridge prove release may the deferred factory prepare and start a new generation. Pending requests claim that generation at acquisition; their original absolute queue ceilings do not restart. The first-token/native deadline still begins on queue exit.

Placement may change only for the same model artifact, tokenizer/model contract, full request limits, cluster/member/role and ordered peer binaries/ranks. The host verifies actual new capacity before admission. A failed candidate must release before an optional factory prepares a fresh previous-mode session; unresolved release prevents both replacement and rollback. Setup adoption and supervisor handoff belong to the trusted factory, not an HTTP parameter.

A temporarily unavailable recommendation may be retried after 30 seconds even when queued demand remains unchanged. Increased demand may trigger an earlier attempt; no retry restarts a ticket deadline. This prevents a planner cooldown from permanently stranding a sustained burst at its earlier width.

After successful native start and capacity validation, the host logs `cluster.batch_replan activated` (or `restored` after a fresh rollback, which `cluster.batch_replan failed lanes=N` precedes when the factory remembers the failure) with requested/effective lane counts, generation, process incarnation and installed setup digest/mode. These content-free diagnostics do not establish native kernel width or numerical equivalence.

### GPT-OSS native batch width observations

The resident load record includes the effective configured lane capacity.
`GPTOSSNativeBatchExecutor` separately emits a size-only
`darkbloom-gptoss-batch-decode-v1` record when a completed native decode reaches
a new maximum width. It records the rank, shared batch scope, observed width
and configured capacity, at most eight times per owner loop. The record follows
successful output/page evaluation and contains no tokens, logits or prompt text.
A load width alone does not establish that a wide decode actually ran; these
observations also do not establish byte equality, peer completion or throughput.

### Native stage batch observations

The shared Qwen/Bonsai, Gemma and Nemotron plain-pipeline owner reports
`darkbloom-stage-batch-decode-v1 rank=N scope=UUID width=N capacity=N` only
after `QwenLayerStageSession.decodeBatch` returns with evaluated native output
and cache/recurrent roots. Each rank reports a new maximum width only, at most
eight events per owner loop. This is completed native work; the configured
lane count or HTTP admission capacity alone does not establish that width.

`darkbloom-stage-batch-memory-v1` reports counters at batch begin, first completed
prefill, each new maximum decode width, and final retirement or failure. Fields
are backend, capacity, reserved, in_use, materialized, bound_rows and drained.
Paged materialized bytes come from `PagedKVPool.bytesMaterialized`, separately
from capacity and request reservations. Contiguous materialization is unavailable,
not inferred. Retirement preserves the observed counters even if nonzero; a
failed loop is labeled failed even after successful cleanup. The fixed-size
`StageBatchObservation` policy reads no request content and suppressed events
do not read backend counters. This does not change GLM, GPT-OSS or MiMo logging.

At scope completion, `darkbloom-stage-batch-decode-counts-v1` follows the existing
final memory record once. It reports rank, scope, retired/failed phase, admission
capacity, and eight per-width completed-step counters (`width1` through `width8`).
Repeated and decreasing widths count; invalid widths and calls before start or
after finish do not. Fixed UInt64 counters saturate at their maximum. This is a
step distribution, not token throughput or timing, and records no request content.
Existing high-water logs and memory snapshot frequency are unchanged.

### MiMo plain-pipeline independent histories

The registered MiMo text row uses demand-grown pages for one through eight
requests in its plain-pipeline native owner. `MiMoBatchSettings` keeps the default at one;
MTP, phase handoff and compact decode also use request-owned pages while retaining
their single-request schedules. Image candidates retain contiguous histories. Both ranks bind the effective width, 64-token page policy,
BF16 row arithmetic, original-grid serial prefill and disabled prefix reuse in
their LOAD agreement. Installed-child admission and qualification propagate
that same effective width; this is not an automatic planner or serving grant.

`MiMoV26TextModel.decodeIndependentHistories` uses shared affine8 broadcast-M1
projections and each request's original scalar RoPE, attention mask, learned
sinks, value scale, complete MXFP4 expert/router graph and fused normalization
carry. The producer captures the unnormalized final-layer residual; the consumer
normalizes and projects its own vocabulary rows. Histories are bound to the
loaded model, request and local layer order. Their full/sliding physical order
matches the ordinary SDK caches, including unequal key/value widths, while
64-token pages grow with forwarded rows. Gathered attention arrays are temporary.
The scalar page path preserves the original target forward. The ordinary SDK
validator, engine capabilities and media entry points are unchanged.

`MiMoLayerStageSession` evaluates every output and page root before committing
all participating request schedules. `MiMoNativeBatchExecutor` owns native
execution and encrypted, scoped residual transfer. The model-free
`IndependentHistoryBatchDriver` reuses the GPT-OSS lane/credit schedule with
typed reservations: joins, pending token credits, deadlines and cancellation
retain their existing ordering. Native retirement must succeed before a lane's
charge is released or completion is acknowledged. GPT-OSS keeps its existing
typed adapter; no GLM path uses this driver.

Each MiMo lane keeps its entire previous request budget plus separately rounded
page/COW/gather allowances and both host token-history copies. Shared decode
workspace is additional. LOAD context admission, reservation and periodic live
checks all include their applicable host/native charges. `MiMoPagedKVAllowance`
and `MiMoBatchMemory` are metadata-only pricing helpers, not serving grants.

The resident LOAD record reports `kv_backend=paged` for these four supported
text modes. `MiMoBatchSettings` binds the window/handoff and explicit assistant
page policy in LOAD agreement; unsupported/image paths remain contiguous.

`MiMoWindowRollback` prevalidates all target caches before removing unaccepted
rows from a multi-token verification window. `MiMoPhaseSplitState` exports the
physical full/window layout and restores it into fresh page owners only after
all incoming layers pass shape, dtype, frontier and rotation checks. The donor
and recipient retain independent ownership. The trained-head assistant selects
paged storage explicitly; its default standalone storage remains contiguous.
Assistant compaction detaches page roots before measuring retained residency,
and the contiguous COMPLETE-prefix codec refuses paged state. Cluster prefix
reuse remains off for these page paths. Neither state transfer nor rollback
changes attention arithmetic or qualification tolerances.

`darkbloom-mimo-batch-decode-v1` reports a new maximum completed native width,
at most eight records per owner loop. Size-only `darkbloom-mimo-batch-memory-v1`
records report initial owned page bytes, evaluated frontiers at exponential
token intervals, and zero after synchronized session retirement. Their
`page_bytes` is owned page-array backing, excluding allocator rounding and
transient aliases. A separate `phase=drained` record observes the empty lane
ledger. None of these records contains token IDs, logits or prompt text, and
none substitutes for full-artifact byte equality, cleanup or throughput tests.

Code: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/MiMo/Resident/MiMoResidentRuntime+Batch.swift`,
`MiMoNativeBatchExecutor` and `MiMoLayerStageSession`; SDK
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/MiMo/MiMoV26IndependentHistory.swift`
and `MiMoV26IndependentHistoryCache.swift`. See
[MiMo independent-history checks](../developer/test.md#mimo-independent-history-batch-checks).

### MiMo contiguous ring metadata

Only image-candidate loads keep MiMo's ordinary caches: `KVCacheSimple` for
full attention and `RotatingKVCache(maxSize: window)` for each sliding window.
The four text modes use pages with cluster prefix reuse off
([independent histories](#mimo-plain-pipeline-independent-histories)), so only
image candidates take cluster prompt-prefix snapshots. `MiMoPhaseSplitState`
also handles ordinary caches, but no load reaches that branch: image candidates
refuse phase split (`MiMoResidentRuntime.load`). The pinned SDK writes a ring's
`metaState` as seven values: keep, window, step, offset, write index, capacity
origin and wrapped flag. A rewind reserve adds an eighth.

| Path | What it writes or accepts |
|---|---|
| Model ring check (`MiMoSlidingRing.isModelRing`) | Only the model's own ring: every value except offset, write index and wrapped flag equals a fresh ring's |
| Prefix capture and restore (`MiMoStagePrefixSnapshot`) | Restores a tail at the frontier's offset and write index, not wrapped |
| Phase split (`MiMoPhaseSplitState`) | Replays the frame grid for the write index and wrapped flag; exports or adopts a ring only when its whole metadata matches |
| Verify-window rollback (`MiMoWindowRollback`) | Cuts a multi-token window's rows and rewrites only offset and write index; that window left the wrapped flag false |
| Page histories (`MiMoPhaseSplitState.pagedMetadata`) | Keep their own five values |

The snapshot and the phase split refuse a kept prefix, another step or origin,
a rewind reserve or another layout. Code: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/MiMo/Generation/MiMoSlidingRing.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/MiMo/Generation/MiMoPhaseSplit.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/MiMo/Prefix/MiMoStagePrefixSnapshot.swift`
and `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/MiMo/MTP/MiMoWindowRollback.swift`.

### MiMo pipeline decode command buffers

MiMo stage decode encodes its Metal command buffers as GLM's and Qwen's
tensor-parallel decode do: up to 100 operations a buffer with no input-size
bound (`MiMoLayerStageSession.decodeCommandBuffers`), on the thread that encodes
the step. The rank's own limits are the worker's 16-operation guard
(`ClusterWorkerEnvironmentGuards`) and MLX's per-chip size bound, and each
routed layer's expert launch takes a whole 1 GiB expert bank as input, so under
those limits a decode step commits a buffer every few launches. Prefill frames
keep the rank's limits.

| Work | Where the limits apply |
|---|---|
| Plain and compact decode frames, phase-split and alone-route decode | `MiMoLayerStageSession.decode` |
| Lane steps of independent histories | `MiMoLayerStageSession.decodeBatch` |
| Speculative rounds of `pipeline_mtp_v1`: drafts, verify windows, settlement | `MiMoMTPGeneration.runProducer`, `MiMoMTPGeneration.runConsumer` |

Only the commit points move: every kernel, input and rounded value is the
same. `MiMoDecodeCommandBufferTests` compares residuals, logits rows and every
cache and page array byte for byte under both limits on synthetic stages.

MLX keeps up to ten command buffers in flight (`MLX_MAX_ACTIVE_TASKS`) and frees
a buffer's temporaries when it completes, so under the decode limits a whole
stage step's temporaries can be alive at once. A request's workspace charge
therefore prices every full-attention layer's float32 score rows for its decode
rows together (`MiMoRequestStateBudget.estimate`, `decodeRows`: one row, or the
verify window's `depth + 1`), and never less than one prompt frame's scores on
one layer. Gathered page views are already charged for every layer
(`MiMoPagedKVAllowance.pages`). A verify window of three or four rows takes
MLX's unfused path, which builds those scores in bfloat16. One or two rows take
its fused vector attention instead, whose
float32 partials on Max and Ultra GPUs (`sdpa_vector_2pass` in
`libs/mlx-swift/Source/Cmlx/mlx/mlx/backend/metal/scaled_dot_product_attention.cpp`)
can exceed a score row and are not priced separately. The decode speed effect
and peak memory on the registered model are not measured yet.

### MiMo routed experts in placement

`MiMoPlacementFamily` states MiMo's routing: each of the 47 routed layers sends
a token to 8 of its 256 experts (`expertRouting`). Its routed-expert tensors are
each layer's `mlp.switch_mlp` banks and their block scales (`isRoutedExpert`).
The router and its score correction are read on every step. The layout then
carries `routedExperts`, and the hardware prior
(`ClusterHardwarePrior.decodeBytesPerToken`) counts 10,767,036,288 bytes for one
decode step instead of every expert's 166,600,109,952. The prior prices tensor
parallel only, so MiMo's pipeline plans are unchanged.

### Gemma paged prefix restoration

Installed plain Gemma pipelines retain the paged KV default at every supported
lane width (`DistributedInstalledPlan.nativeEnvironment`). Sliding prefix
tails can exceed a pool's legal prefill write size.
`CBv2PagedPrefixRestore.write` restores each chronological tail in bounded
chunks after positioning its absolute frontier; malformed shapes refuse before
the write, and adoption releases newly allocated rows on error. This does not
change attention arithmetic or the cached frontier. See
[the prefix mechanism](prefix-cache.md#cluster-sliding-prefix-adoption) and
[focused checks](../developer/test.md#gemma-paged-prefix-and-prompt-checks).

## Bonsai 27B packed FP32 rows

The registered Bonsai 27B signed-Hadamard pack (FP32 multi-row input,
affine2/group128, block1024 and stored F16 scales) computes multi-row calls one
of two ways. `HadamardQuantizedLinear.callAsFunction` in
`libs/mlx-swift/Source/MLXNN/Hadamard.swift` picks the way from the layer's
`independentRows`, which the code that builds the layer sets, and from the
call's row count. A call has more than one row for a prompt chunk, and for a
decode step that carries several requests:

| Where | Builder | `independentRows` | Calls of 2 rows | Calls of 3 or more rows |
|---|---|---|---|---|
| Single Mac | the SDK's `PrismHadamardCheckpoint.install` | false (default) | Per row: a decode step of two requests | One batched packed matmul: larger decode steps and every prompt chunk, as in provider 0.10.4 and earlier. MLX runs it with its vector kernels below its vector limit and with its matrix kernels from it (TF32 NAX on M5, FP32 steel on M1 to M4) |
| Pair stages, the reference check | `QwenPrismHadamardSource.install` | true | Per row | Per row |

Per row is the singleton packed FP32 reduction for each row: a leading weight
dimension keeps each projection at M=1, so a pair's two machines compute the
bytes of separate singleton calls on any chip. The single-Mac threshold is
`HadamardQuantizedLinear.minimumBatchedRows` (3), chosen for speed from the
provider's real decode step on an M5 Ultra. Per row was faster only at two
requests (78.6 against 71.1 tokens per second), tied at three (95.9 against
96.7) and was slower at four (107.3 against 116.0). Two requests decoding
together therefore run per-row again, as every chip ran them through provider
0.10.11, and three or more batch. Batched prefill is 6.4 to 7.0 times faster
than per-row at 1K to 8K tokens.

On a single Mac, prompt rows are therefore not bit-identical to the singleton
decode arithmetic. A request's exact output can also still depend on the
requests decoding beside it. The SDK's per-row decode seam
(`Qwen35BatchDecodeProjection`) runs only where `Qwen35BatchDecodeScope` is
enabled, and only cluster sessions enable it. So on a single Mac the 27B's two
small plain FP32 gated-delta projections (`in_proj_a`, `in_proj_b`) take one
matmul over a decode step's rows, as they did in provider 0.10.11, and a decode
step of three or more requests batches its packed projections too.
The signed transform and the grouped gated-delta layout are the same in both
ways. So are singleton calls, other packs, ordinary affine modules and global
arithmetic switches.

`QuantizedLinear.constantCachedForward` in
`libs/mlx-swift/Source/MLXNN/Quantized.swift` reuses the existing exact
F16-to-F32 constant caches in both ways. The row layout adds no persistent
weight or constant copy. The registered block4096 Bonsai 9B pack keeps its
original arithmetic.

`QwenResidentArithmeticPolicy.prismHadamardRows` adds the
`bonsai-fp32-row-arithmetic-v2` binding only to the 27B receipt. The receipt
describes pair stages, and their arithmetic did not change when single Macs
went back to batching, so the receipt's bytes did not change either. The family
policy name is stable while the exact arithmetic SHA differs from the 9B's.
Ranks with different receipts refuse the load agreement before reading stage
weights.

Independent singleton comparisons and cross-chip projection diagnostics do not
replace full-artifact qualification. Preserve earlier solo/pair reports and
failed records; remeasure the candidate with the original comparator and
qualification schedules. See [the test guide](../developer/test.md).

## GPT-OSS decode command buffers

GPT-OSS's plain decode steps (every row one token) commit a Metal command buffer
every 100 operations with no input-size bound (`GPTOSSDecodeCommandBuffers`,
through `CBv2DecodeCommandBufferLimitsProviding`). MLX's defaults commit every 40
to 50 operations or 40 to 50 M distinct input elements, and a step's inputs include
the expert banks and each 64 MiB KV segment its history reads, so decode committed
after almost every MoE layer and waited on MLX's limit of ten command buffers in
flight. Results do not depend on the partitioning. Prefill chunks keep MLX's
defaults.

## Nemotron prefix chunk arithmetic

The registered Nemotron 3.5 Lightning stage preserves the original global
prefill chunk boundaries when prompt-prefix caching is enabled. Its Mamba
reductions depend on chunk shape: splitting a final chunk to capture the
penultimate prompt token changes the scan schedule.
`QwenLayerStageGenerationRequest.planned` in
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Generation/QwenLayerStageGenerationRequest.swift`
therefore refuses off-grid restored prefixes and does not split Nemotron's
final prompt token. Both the one-request and batch paths offer only existing
chunk-grid frontiers. Other model profiles keep their original framing.

The Nemotron-only `nemotron-prefix-chunk-grid-v1` numerical receipt binding
changes load agreement and cache scope hashes. Mixed implementations cannot
reuse the previous namespace or agree to load together. No model operator,
arithmetic environment switch or qualification tolerance changes. See
[prefix caching](prefix-cache.md#nemotron-chunk-grid-reuse) for the reuse tradeoff.

## Gemma prefix chunk arithmetic

Every registered Gemma 4 pipeline profile preserves its original global
prefill chunk boundaries when prefix caching is on. The shared
`QwenLayerStageGenerationRequest` grid policy accepts only existing chunk ends
and keeps the final chunk intact. Gemma's final-layer tail/query controls,
model operators and environment requirements remain unchanged.
`Gemma4ArithmeticEnvironment.Receipt` in
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Gemma4/Model/Gemma4ArithmeticEnvironment.swift`
binds `gemma4-original-chunk-grid-v1`, separating old final-token-split cache
scopes and rank agreements for all three registered catalog rows.

This corrects the prefix-on versus prefix-off frame difference; it does not
resolve or waive a separate cross-chip numerical difference. Each corrected
full-artifact solo/pair run still uses the existing comparator. See
[prefix reuse](prefix-cache.md#gemma-chunk-grid-reuse).

## Gemma prompt projection reductions

Registered Gemma stages explicitly scope multi-token BF16 affine4/8 group64
projections to the singleton token reduction. The SDK helper views each prompt
token as a separate native M=1 matrix product while broadcasting the existing
packed weights; it adds no persistent weight copy. Query/key/value, output,
shared MLP and router projections use their existing model call sites. Norms,
the vocabulary head, independent decode lanes and singleton frames retain
their existing operations.
The same explicit prompt scope keeps each BF16 token's complete expert block
at one token: its unchanged selected indices and weights, an M=1 gathered
product per selected expert, singleton GeGLU and its own top-K weighted
reduction, rather than a wide sorted expert graph. All tokens of a frame share
one call (`SwitchGLU.callAndWeightedReduceRows`). It groups their assignments
by expert for weight locality but does not give the gathers the sorted hint, so
every pair keeps the unsorted M=1 route. MLX picks `gather_qmv` and its variant
from the quantization, dtype and the N and K widths, never from the row count.
The rows return to token order before
the top-8 reduction, whose `col_reduce_small` thread layout depends only on the
hidden width. Each token's bytes therefore equal those of its own one-token
call. The tokens share one dispatch per operation instead of about six per
token per layer. Independent decode rows use the same call
([Gemma ordinary batch decode arithmetic](#gemma-ordinary-batch-decode-arithmetic)).
Ordinary SDK prompts and speculative verification keep their existing paths.
Custom modules, other dtypes/packing, and ordinary SDK callers retain the
original forward method.

The exact Gemma arithmetic receipt binds both prompt projection and expert
reduction policies before LOAD, separating prior rectangular-projection cache and plan identities. The
stable family policy identifier and required environment flags remain the same.
The shared expert dispatch changes no byte, so the receipt and the cache
identities it separates are unchanged.
Component byte equality is separate from full-model two-chip numerical
qualification. The M=1 prompt graph still needs a pair throughput measurement;
the synthetic component timings are in
[Gemma pipeline prompt experts](../reports/2026-11-01-gemma-pipeline-prompt-experts.md).
The SDK helper is
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Gemma4PrefillProjection.swift`;
stage activation and receipt binding are in
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Gemma4/Model/Gemma4LayerStageModel.swift`
and `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Gemma4/Model/Gemma4ArithmeticEnvironment.swift`.

### Complete tensor-parallel request allowances

A tensor-parallel family can attach a complete native request allowance to
its placement plan. The allowance includes the full request state and workspace,
projection transients, and eight independently allocator-bounded copies of the
largest encoded collective frame, including authentication overhead before
allocator rounding. Routed expert payloads include the selected expert
count; a residual-width frame alone is too small before expert weighting.

The planner takes the maximum of this complete allowance and its existing
request estimate, then adds loading headroom once. The same allowance is a floor
for the resident working-set check. Quotes must cover the full layout envelope;
a larger explicit request cannot reuse a shorter quote. Families without an
allowance preserve their existing estimates and serialized form. This pricing
interface alone enables no model, mode or hardware qualification.

Source: `libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterTensorParallelRequestAllowance.swift`
(`ClusterTensorParallelRequestAllowance`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterTensorParallel.swift`
(`ClusterTensorParallelFamilyPlan`), and
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterPlacementPlanner.swift`
(`tensorRequirement`).

### Qwen27 vision tower residency in TP placement

The native Qwen3.8 27B TP layout includes the tower's persistent allocations through
`ClusterTensorParallelFamilyPlan.additionalResidentBytes`. `QwenVisionResidentBudget`
binds the exact 333-array visual inventory and configuration, validates BF16 byte
conservation, and bounds each allocation independently. The separately prepared native media loader must use this same helper; this
pricing patch alone does not install or activate that loader. Placement charges the tower on
both ranks; rank zero owns the actual tower.

This resident charge is added outside the maximum of request estimates, so it
cannot disappear under a larger text request allowance. LOAD also permits two
host copies of the complete supplement and treats it as a possible largest
allocation, a conservative bound without extra tensor geometry. Nil preserves
legacy layout encoding and behavior. The field changes neither pipeline pricing
nor media execution eligibility; native feature admission and full-artifact
media qualification are separate.

Source: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Metadata/QwenVisionResidentBudget.swift`
(`QwenVisionResidentBudget`) and
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterPlacementPlanner.swift`
(`tensorRequirement`).

### Qwen media transport prerequisite

`ClusterQwenMedia` adds a typed image/video reservation envelope for a future
Qwen tensor-parallel media path. It binds the exact artifact, model and resolved
processor identities, expanded prompt IDs, three-axis position digest and decode
delta, ordered placeholder spans, prepared-patch digests, and source raster
bounds. Encoded inputs are carried only to rank zero; the metadata-only peer
reservation has the same fingerprint. This transport addition enables no HTTP
capability, native media owner or model readiness by itself. Provider ingress,
complete live memory admission, actual vision execution and paired qualification
remain separate gates. Nil media preserves existing text wire bytes.

### Request-owned Qwen27 TP media

The native keyed Qwen3.8 27B TP owner can load its exact verified vision tower
on rank zero. `QwenStageVision` reads one pinned tensor at a time and checks
source shape, dtype, allocation ownership and LOAD headroom. It constructs no
duplicate language model. `QwenTensorParallelMedia` runs one complete image or
clip through the original tower, then distributes exact features through the
existing sealed collective codec without summing or re-encoding their values.

Rank zero prepares a request's patches at admission, before it answers its
reservation (`QwenTensorParallelMedia.admit`): `QwenMediaDecoding` decodes the
encoded bytes as the provider's ingest does and runs the SDK's
`Qwen3VLMediaProcessor` on a task of its own while the native executor waits,
then requires every grid and patch digest to equal the leader's. The patches
are computed on a CPU stream of the preparation's own
(`Stream.withNewDefaultStream`), never the process's shared CPU stream: MLX
evaluates one thread's graph while another thread schedules (`eval` holds
`evalLock` only while scheduling), and a stream's stored task error is thrown to
whichever caller next synchronizes that stream, so a preparation that shared the
stream with the executor's status exchanges failed with an error that was not
its own. A preparation that cannot reproduce the leader's patches refuses that
request alone (`ClusterResidentRequestRefusal`, `unsupported`, or `deadline`
past its deadline) after its task ended, with its reason logged; the worker
answers `refused` with that reason, the owner gives back rank one's admission
and the pair keeps serving. The prepared patches stay host values until the
request joins; the tower then runs on rank zero and a tower failure still ends
the worker (the owner treats a started request's `failed` as the pair's).

`QwenMediaRequestState` recomputes three-axis positions from authenticated token
spans and grids. It verifies processor, prompt, position and patch identities,
splices features across actual prompt chunks, and retains a request-local decode
delta. Original text-only calls keep their original position path. Prefix scope
includes the media fingerprint. `QwenMediaBudget` retains the complete text
allowance and separately prices source rasters, encoded copies, prepared patches,
positions, tower work, features and sealed transfers before raster preparation.

Native readiness advertises media only for the exact registered 27B model with
a verified keyed peer. Worker dispatch refuses a carrier if readiness, rank or
identity differs. The singleton and independently admitted TP batch paths share this request-owned
media seam; provider ingress is a separate integration. Pipeline/MTP media and
other models are not activated by these changes. Tiny CPU tests establish
interfaces and ownership; full-artifact image/video parity and concurrent
hardware qualification remain required.

Sources: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Media/QwenStageVision.swift`
(`QwenStageVision`), `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Media/QwenMediaRequestState.swift`
(`QwenMediaRequestState`), and
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelMedia.swift`
(`admit`, `prepare`), and
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Media/QwenMediaDecoding.swift`
(`QwenMediaDecoding`).

Qwen media reservations retain the encoded source only in the request owner and
rank 0; rank 1 receives the same authenticated metadata without encoded bytes.
Every hop that moves a reservation to another clock (the owner wire, the peer
link and the qualification driver's `PairWorkerEndpoint`) re-times it with
`ClusterWorkerReservation.withDeadline`, a copy that changes the deadline
alone, so sampling, route and every media envelope cross unchanged. The
request owner drops its encoded alias only after definitive retirement and
resource release, preserving immutable metadata for accounting. This transport
prerequisite does not advertise media support or activate a native model path.

### Qwen tensor-parallel request-owned lanes

Every registered Qwen TP row (the 9B and 27B dense rows, the Qwen3.5 and Qwen3.6
35B A3B routed-expert rows) serves request-owned lanes on main's paged KV host
(`CBv2StageKVHost`) at every capacity, one through eight; a setup saved without
a width serves one ([saved width](#qwen-tensor-parallel-saved-width)), and one
lane is the same path one lane wide (the singleton wire adapts to
the shared driver, `QwenTensorParallelSingletonHost`). The former single-lane
owner (request-local caches on its own page pool and the
`DARKBLOOM_CLUSTER_QWEN_TP_PAGED_KV` switch, with its own prefix cache) is
retired: a lane's KV is paged and its prefixes are the batch owner's memory and
SSD tiers, keyed by each request's own partition
([tenant partitions](prefix-cache.md#cluster-prefix-tenant-partitions)). Only an authenticated sealed pair serves a TP row; an unkeyed load is
refused. `QwenTensorParallelBatchSettings` binds capacity, KV backend and
arithmetic policy into the sealed load agreement before model reads. Each lane
owns its attention, conv/SSM, prompt grid, sampler and optional media
positions/features. Each row-parallel projection performs one FP32 collective
for the decode rectangle; the TP row helper preserves singleton matmul shape. A
routed-expert layer runs each row's router, shared expert and selected experts
with that row's own arithmetic (`[1, S, H]`, routes unsorted) and sends every
row's packed expert and shared partials in one collective
(`Qwen35SparseMoeBlock.tensorParallelRows`,
`Qwen35TensorParallelSwitchLinear.withoutCollective` and `sum`), so a cohort
issues two collectives a layer at any width and every summed and rounded value
equals that row's alone; the agreement binds `moe-rows-one-collective-v1`.
Mixed text/media rows retain their own original fused RoPE or MRoPE calculation.

A decode step is submitted while it is built. `QwenTensorParallelBatchSession`
decodes under `Qwen35LayerSubmission` with a stride of eight layers
(`QwenTensorParallelLaunch.decodeLayerStride`): after every eighth decoder layer
the forward submits what it has built (`asyncEval`), so those layers' kernels and
collectives run while the host builds the next eight. One layer a submission
paid a commit and a GPU wake-up per layer: on two M5 Ultra 256 GB over JACCL
(27B, sealed sums, synthetic 64-token prompt, 128-256 output tokens) a width-one
step took 21.4 ms at stride 1 and 20.2-20.3 ms at 8 to 16 (25.1 against 19.9-20.4
ms with the host loaded by other builds), a width-four step 35.4 against
29.5-29.9 ms, and stride 32 was slower again (21.2 ms). Every stride retired the
same tokens on both ranks. The stride is not a launch option: it changes only
when work reaches the GPU. The driver builds a step only after the previous step's tokens
are read (a plain step's plan is made before them, below), so the request-owned
path does not build one step ahead as the retired single-lane loop did;
submitting by layer hides the graph build instead.
Speculative verify windows are evaluated whole instead
(`QwenTensorParallelTargetWindow.submitsByLayer` off): with the main-merged MLX
core, an `asyncEval` after every layer of a window cost a solo 27B request on two
M5 Ultras 15 % (51 against 60 tok/s) and four concurrent requests 5 %, with
identical outputs; `DARKBLOOM_QWEN_TP_WINDOW_LAYER_SUBMISSION=1` restores it for
an A/B. The
native executor encodes decode steps, assistant rounds and their selection into
command buffers of up to 100 operations
(`QwenTensorParallelBatchSession.decodeCommandBuffers`, as GLM's TP decode does)
instead of the worker's 16-operation guard. Batched rows take each row-parallel
projection's cached FP32 scales and biases (`QuantizedLinear.independentRowsForward`,
the constants its single-row forward reuses) rather than widening them inside every
quantized matmul, which MLX did on the thread's default GPU stream, so a widened
step's graph no longer spans two GPU streams there. These change only when work reaches
the GPU: every kernel and rounded value is the same, and the GPU capacity-parity,
cohort and real-artifact tests compare a whole-step evaluation with the
submitted one byte for byte. On one M5 Max rank of the Qwen3.5 35B A3B with
no peer, every collective crossing to the CPU stream and back
(`QwenTensorParallelMoEDecodeBenchTests`, 1,024-token prompt), a width-one
decode step took 24.1 ms before these changes and 7.9 ms after: row-major cuts
9.8 ms, then 100-operation buffers and layer submission 7.9 ms. The pair's
rate, with its sealed exchanges, needs the pair.

A prompt frame is submitted while it is built, too: every four decoder layers
(`QwenTensorParallelBatchSession.prefillLayerStride`; a packed-KV frame is
evaluated whole), so the GPU and the first layers' collectives start before the
host has built the rest of the frame (on the pair, building a 27B frame took
about 7 ms at 4K tokens and 24-41 ms at 32K). On a GPU without neural accelerators (the
M3 Ultra rank, and any M1-M4 Mac on any path), MLX's steel affine quantized
matmul computes prompt-sized products (256 rows or more, 64-aligned outputs) in
64-row x 32-column output tiles for 16-bit inputs and 32 x 64 for FP32 partials
instead of 32 x 32 (`MLX_QMM_STEEL_TILE`); each element still accumulates the
same K slabs in the same order, and the tile tests and the prefill bench compare
every tile's bytes. On the M3 Ultra alone a 4,096-token prompt of the 27B took
12.37 s at 32 x 32 and 12.06 s at the new tiles (the 9B: 3.55 and 3.46 s), with
the same tokens. On the pair at the 1:1 split, the 27B's time to first token
with both changes was 1.4% lower at 1K tokens, 1.6% at 4K (8.22 -> 8.08 s), 3.1%
at 16K (36.7 -> 35.5 s) and 2.2% at 32K (81.8 -> 80.0 s), interleaved with the
previous scheduling, with the same tokens (the 9B at 1:1: 1.1% at 4K, 1.9% at 16K,
2.3% at 32K). A row-parallel partial summed in output-feature blocks (so a
block's collective could overlap the next block's matmul) was measured slower
on the pair (+12% time to first token at 3:2: each extra CPU-stream crossing and
collective costs more than the overlap saves) and is not used.
`DARKBLOOM_QWEN_TP_PREFILL_STRIDE=0` and `MLX_QMM_STEEL_TILE=32` restore the
previous scheduling for diagnosis (`pair-check --worker-environment` forwards
them; an installed worker always uses the defaults), and
`DARKBLOOM_QWEN_TP_PREFILL_FRAME_TIMING=1` makes each rank log one
`qwen-tp-prefill-v1` line per prompt (build, staging, evaluation and commit
microseconds). `darkbloom-cluster-tp-check qwen-prefill` measures one rank's
prompt frames, layers and projections with no peer.

The driver coordinates join, one prompt step (one frame, or several merged:
[Qwen tensor-parallel prompt wavefront](#qwen-tensor-parallel-prompt-wavefront))
and a decode cohort on both ranks. A held token credit blocks only its request. When some decode rows are
ready and others await nearby owner acknowledgments, the driver reuses
`QwenBatchDecodeCoalescing`'s absolute 2,000,000-nanosecond window. It keeps
exchanging no-work steps and servicing control; new joins, prefills and retirement
bypass the window. A silent owner cannot extend it, and a sole decode row or
complete cohort advances immediately. Cancellation or expiry before
opening discards a lane bilaterally; once a media phase is announced, both ranks
finish and drain it before applying that request's stop at the next boundary.
Native and host resource release must succeed on both ranks before retirement
acknowledgement. Failed release retains the reservation for cleanup or the
worker's process fence. Every row's singleton and batch owners publish raw
selection logprobs through the committed-token channel.

Selection checks finiteness inside its own sealed sum, as the assistant's greedy
choice does (`QwenTensorParallelNativeBatchExecutor.select`): each rank adds its
rows' non-finite logit counts beside their maximum and first global index (a
sampled cohort counts the gathered rows), and both ranks read them from the
same evaluation that yields the tokens. A non-finite logit on either rank fails
both ranks before any token is chosen, a sampler advances or anything is
published, so neither rank waits in a collective its peer never enters. The
load agreement binds this selection sum
(`qwen-tensor-parallel-selection-nonfinite-in-sum-v1`): a rank whose selection
sums other words refuses to load beside it rather than meet it in a sum of
another length. The decode step pays no separate finiteness read
(`QwenTensorParallelBatchSession.validateLogits` checks shape and dtype), and
every selected token is unchanged.

A plain decode step carries the next step's control in its selection sum
(`QwenTensorParallelBatchDriver.serve`). When every row of the rectangle selects
plainly (`QwenTensorParallelBatchLane.plainSelection`: no assistant) and no
prompt step follows it in the step, rank 0 makes the next plan and rank 1 its
report once the forward committed (the executor's `decode` `control` closure),
and both ride the selection's own sealed sum: after a greedy cohort's six words
a row, or after a sampled cohort's choices (its gathered rows keep their own
sum). Such a step pays one sealed sum and one host read instead of an exchange
and a selection. A step after a prompt, idle or assisted step exchanges its
plan as before, and so does every step of an executor whose selection sum
carries no control words (`carriesSelectionControl` false, the protocol's
default; the Qwen native executor's is true). The plan is made before the step's tokens are known, so:

- A row that decodes on the token being selected names
  `QwenTensorParallelBatchWire.carriedToken`. Both ranks take the token from the
  same sum, and both drop that decode when the token ended its request (a stop
  token or the output count).
- Host events (owner answers, credits, cancellations, joins) apply one step
  later: rank 0 polls them while it makes the next plan, after the forward and
  before the tokens are read. A row may decode on its newest token once the
  owner answered "go on" to the token before it, and rank 0 publishes a token
  only after that answer: at its selection, or at the poll that brings the
  answer (a row holds at most one unpublished token).
- A stop answer that arrives after the row selected one more token keeps the
  tokens the owner saw. Rank 0 never publishes that token, both ranks drop it
  (the leaving slot carries the kept count), and the native finish counts one
  discarded forward (`QwenTensorParallelNativeBatchExecutor.retire`). The
  one-lane wire answers each token as it is published, after the next forward
  was planned, so there a client stop to any token a plain decode step selected
  runs one discarded forward, and the request's finish follows that forward.
  Usage and logprobs cover the kept tokens only; prefix captures and SSD
  records hold prompt states, which no decode forward changes.

The load agreement binds the wire version
(`qwen-tp-independent-history-batch-v2-folded-control`), so a rank of an
earlier build refuses to load. Tokens, logits and native state are unchanged:
the control limbs are exact in FP32, each element of the sum is added alone,
and the collective payload quote covers the longer frame
(`QwenTensorParallelBatchBudget`). `darkbloom-cluster-tp-check qwen-decode`
(`QwenTensorParallelDecodeBench`) times the driver's decode on two ranks, over
the loopback ring or socket or, with `--backend jaccl`, over a pair's JACCL
link, with the control exchanged or folded, and checks that both retire the
same tokens; `--layer-strides 1,8,16` compares decode layer strides in one run.

**Build-ahead (driver protocol; not yet on in the product).** With
`QwenTensorParallelBatchSettings.buildsAhead` (load agreement field
`qwen-tp-batch-build-ahead-v1`), the driver builds a plain decode step before
it reads the step before it (`QwenTensorParallelBatchDriver.serveAhead`), so
the GPU and the collectives run while the host reads, publishes and answers.
The window-1 profile measured about 1.9 ms of GPU idle at each token boundary.
- Every folded step's selection sum also carries two decision words, one per
  rank, for the step two later. Continuations need no plan: both ranks build
  that step on the unread step's selection rows (`QwenTensorParallelBatchExecutor.submitDecode`
  and `readDecode`) only when neither rank asked for a barrier and the unread
  step decoded the same lanes the decision covered.
- A rank asks for a barrier whenever anything needs a plan: an owner's stop or
  the answer to a request's last token, a request waiting to join, an idle lane,
  a cancellation or deadline, an ended lane, a lane that would pass its output
  count, or more than four tokens held unpublished. At a barrier both ranks read
  every submitted step, and the next plan is made and exchanged with nothing in
  flight, exactly as without build-ahead.
- Owner answers that a decision reads and that need a plan are kept for that
  plan, and their lane publishes nothing more meanwhile. Tokens selected before
  their credit are held, one queue a row (`heldLogprobs`), and published in order,
  one per "go on" answer. A client stop drops all held tokens. An EOS read after
  the next step was built discards that one forward on both ranks (the
  generation schedule accepts one declared discarded forward after an EOS). No
  step is built past a request's output count.

Every input to a decision and to the build is agreed state (read sums, read
tokens, plans), so both ranks submit the same collectives in the same order.
Ranks on different protocols refuse each other at load (the field). The driver
is checked on two ranks with a fake executor (`QwenTensorParallelBatchDriverTests`:
steady decode, EOS, owner stops, late credits, joins, prompts, cancellation, and
ranks that disagree failing closed). The native executor does not submit decode
steps yet (`buildsAhead` false), so the product runs read-then-build until it does.

The batch path can restore mutually held original-grid prefix snapshots into
fresh request-owned state. TP speculative rounds remain a separate integration. Installed owners propagate a priced
saved width or explicit diagnostic width for every Qwen TP row; placement and automatic
replacement use the separate full native TP quote described above. A row that may also run
the pipeline prices tensor parallel with its singleton quote and keeps the
pipeline modes as candidates (`ClusterPlacementTensorBatchQuote.applySingletonCandidate`);
the 27B, whose features keep it in tensor parallel, and an assistant quote bind the
placement to tensor parallel as before. Synthetic CPU and both-chip native
fixtures are not full-artifact, RDMA, tower, throughput or endpoint evidence.

Each rank logs its decode routes once per loaded model when its native
executor first starts serving (`darkbloom-qwen-tp-decode-census-v1`,
`QwenTensorParallelBatchSession.censusLine`): every projection's route (the
batch-invariant kernel `aqv`, a row-parallel FP32 partial on it `partial`, or
MLX's own kernels with the reason, `mlx-...`) and each projection shape's
layout per vector count (plain rows of one to eight and their four-column
windows), the residual-norm form, the paged attention geometry and partition
size, the selection, and any arithmetic switch the launcher set. A registered
27B rank reports `mlx=0`. Only host values are read; nothing is evaluated.
Layouts are listed per checkpoint projection: the SDK multiplies a Gated
DeltaNet layer's four input projections as one call of their summed rows, and
fuses gate, up and SwiGLU at `swiglu_fused_vectors` only while its decode
fusions are on. A routed-expert row's switch projections are not listed.

`QwenTensorParallelRowsCheck` checks the row contract at the registered 27B
per-rank widths (three Gated DeltaNet layers and one attention layer; the
whole 248,320-row vocabulary) with random weights that follow the registered
artifact's value statistics: MLX's affine 4-bit quantization of near-normal
weights (group 64, signed BF16 scales of 0.001 to 0.005, biases -8 times the
scale, codes about 8), its norm, convolution, `A_log` and `dt_bias` ranges,
and gate rows whose SwiGLU inputs reach its range (about ±30). A row's logits
and history equal its run alone, on a one- or an eight-lane host, beside rows
of 100 to 4,600 tokens that join and leave, across two KV segments, while an
assistant observes the cohort, and at every position of a four-column verify
window alone and in a cohort. The check has two halves
(`QwenTensorParallelRowsCheck.Part`): the rows of 100 to 4,090 tokens, and the
rows that span KV segments. Each compares only against the solo runs it makes
itself, so each also runs alone. Both ranks run it in one process
(`QwenTensorParallelRealGeometryRowsTests`, `QWEN_TP_REAL_GEOMETRY_GPU=1`, one
test a half) or, both halves, as two processes over the loopback ring (`darkbloom-cluster-tp-check
qwen-rows`, native or sealed sums, with the worker's arithmetic environment).
It refuses to report when a logit is not finite, when its reference logits are
not all distinct, when the long rows fit one KV segment, or when its comparison
misses a planted difference. `qwen-rows run` also loads a registered
checkpoint directory on a Mac with the memory for it, reading the files
directly as `tp-check run` does, not through the product's verified load
(`QwenTensorParallelVerifiedLoad`: no artifact hashes, inventory or load memory
gate). `qwen-rows layers` names the first decoder layer where a row's step
beside another leaves its solo bits
(`QwenTensorParallelRowsCheck.firstDifferingLayers`, through
`Qwen35LayerSubmission.observer`). On an M5 Ultra every comparison is bitwise
equal, with the fixture and with the registered checkpoint. It covers neither
JACCL's streamed sealed sums, the driver under live traffic nor the HTTP
stream.

Sources: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelBatchSession.swift`
(`QwenTensorParallelBatchSession`, `censusLine`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelRowsCheck.swift`
(`QwenTensorParallelRowsCheck`),
`libs/darkbloom-cluster-worker/Sources/TensorParallelCheck/QwenRowsCheck.swift`
(`QwenRowsCheck`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelBatchDriver.swift`
(`serve`, `makePlan`, `resolve`, `publishHeld`, `join`, `leave`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelBatchWire.swift`
(`QwenTensorParallelBatchWire`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelNativeBatchExecutor.swift`
(`decode`, `select`, `retire`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelDecodeBench.swift`
(`QwenTensorParallelDecodeBench`),
`libs/darkbloom-cluster-worker/Sources/TensorParallelCheck/QwenDecodeCheck.swift`
(`QwenDecodeCheck`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Batch/QwenBatchDecodeCoalescing.swift`
(`shouldDefer`), and
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelResidentRuntime+Batch.swift`
(`serveBatch`, `prepareBatch`).

### Qwen tensor-parallel saved width

Guided placement saves each Qwen TP pair's width (`batchLanes`), so the pair
serves concurrent requests from its first load. Before, such a setup saved no
width and served one request at a time: a local pair widened only through a
drained replacement, which the first burst waited for, and a pair saved for
coordinator pairing never widened.

1. The guided setup (`ClusterSetupWizardLiveOperations`, which the onboarding
   and the six-step wizard share) reads the owner's complete quote at widths 2,
   4, 6 and 8 (`ClusterPlacementTensorAssistantSelection.readAutomatic` with
   `lanes`), each for the singleton quote's own request envelope and assistant.
2. The placement is chosen as before, from the singleton quote: mode, leader,
   split and reference request (`ClusterPlacementFlow.decide`).
3. `ClusterPlacementTensorWidth.widest` prices that placement, leader and split
   unchanged, at 8, 6, 4 and 2 in turn, with each width's quote in place of the
   singleton's (`ClusterPlacementTensorBatchQuote.applyWidth`), and saves the
   first that both Macs admit now. The predicate is the one an automatic
   replacement is held to (`ClusterPlacementCandidate.admitted`): possible,
   inside the GPU working set, and every rank within what its Mac admits now.
   The plan then reports that width's memory and keeps the reasons its mode was
   chosen for one request, including a row's comparison with the pipeline
   where the pipeline stays a candidate. When no width fits, the setup saves
   none and serves one request at a time, as before.
4. LOAD quotes, measured floors and live admission are unchanged. Both ranks
   reserve the saved width's complete quote at LOAD and admit each request
   alone.

A typed assistant policy (the developer wizard) and `darkbloom cluster plan`
read no width quotes and save no width.

A pair saved for coordinator pairing keeps its width for the life of the
setup. The width is a field of each Mac's saved setup only. The approval, the
roster registration, the committed native start and the release's runtime
facts name no width, so no approval digest changes. The approval is saved
beside the width unchanged (`ClusterApprovalAttachment`), and both workers bind
the width in their sealed load agreement. Automatic replacement never plans for
an approved setup (`DistributedAutomaticBatchPlanner.snapshot`). A re-plan,
after an update or a refused load, sizes the width again on the memory then.

On a local pair, queued demand still proposes a width wider than the saved one
through a drained replacement: the fallback for Macs that admitted a narrower
width when planned. A pair saved at eight is never drained.

The widths the registered Qwen3.8 27B saves on idle pairs (its retained
headers and LOAD's own quotes, the vision tower's resident bytes aside as in
the served layout; `ClusterPlacementTensorWidthRegisteredTests`):

| Each Mac | Without the assistant (served through Darkbloom) | With the depth-3 assistant (local) |
|---|---|---|
| 32 GiB | 2 | 1 |
| 36 GiB | 2 | 1 |
| 48 GiB | 4 | 2 |
| 64 GiB | 8 | 4 |
| 96 GiB and larger | 8 | 8 |

At eight lanes, each rank of an equal split reserves 40,911,618,048 bytes at
LOAD without the assistant and 60,734,767,104 bytes with it, each lane's
prompt-prefix capture ([prefix ownership](hardware-support.md#qwen27-tp-batch-prefix-ownership))
and the shared 367,001,600-byte prompt wavefront term
([prompt wavefront](#qwen-tensor-parallel-prompt-wavefront)) included; with its
weights and loading headroom it needs 54,441,306,624 and 77,998,565,888 bytes.
Every
registered Qwen TP row is sized the same way from its own quotes. Gemma 4 and
GLM are sized by their lane charges ([tensor-parallel lane widths](#tensor-parallel-lane-widths)).
Other families keep their defaults.

Sources: `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementTensorWidth.swift`
(`ClusterPlacementTensorWidth`),
`provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementFlow.swift` (`decide`) and
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterPlacementTensorBatchQuote.swift` (`applyWidth`).

### Tensor-parallel lane widths

A tensor-parallel owner that serves request-owned lanes saves a width at
placement, the widest both Macs admit now, so the pair serves several requests
at once from its first load
(`ClusterRuntimeAdapter.savesTensorParallelWidth`: the Qwen TP rows, Gemma 4
and GLM). Two pricing sources size it:

| Family | How a width is priced | Source |
|---|---|---|
| Qwen TP rows | The owner's complete native quote at 2, 4, 6 and 8 lanes ([saved width](#qwen-tensor-parallel-saved-width)) | `tensor-batch-scope` |
| Gemma 4 (QAT 4-bit) | The family's allowance (one request and the rank's reserve), plus its lane charge for every lane after the first | The layout's `ClusterTensorParallelFamilyPlan.laneBytes` |
| GLM | One request as the plan prices it from the layout's state (the family states no allowance), plus its lane charge for every lane after the first | The layout's `ClusterTensorParallelFamilyPlan.laneBytes` |

- **The lane charge.** For Gemma 4, a lane after the first costs one request's
  whole charge at the memory plan's request
  (`Gemma4TensorParallelRequestBudget.laneBytes`): its own KV heads, attention
  transient, FP32 partials, vocabulary rows and prompt-prefix capture. That is
  what `reserveLane` admits each lane with. For GLM
  (`GLM5NextTensorParallelRequestCharge.laneBytes`), it is an upper bound on
  what `reserveLane` asks for one more lane beside those held: the lane's
  state, its DSA history pages three times (the page pool grows by copying its
  slabs into larger ones, so old and new coexist while a lane's pages are
  added) and a sliced prompt frame's held arrays. Pages are priced at FP32
  rows, as LOAD prices them before the pool exists. The native plan tool writes
  the charge into the layout (beside Gemma's allowance), so a metadata-only
  layout carries none.
- **The planner.** With `ClusterPlacementPolicy.tensorParallelLanes`, each
  rank's request need grows by the lane charge for every lane after the first,
  on top of what one request is priced at (the family's allowance, or the
  layout's state where it states none). LOAD holds that whole reservation
  while it reads the shard, so it is in the rank's load peak too, beside two
  whole tensors and the read scratch, as a Qwen TP batch quote's is. One lane
  keeps the load peak it had, so a one-request plan is unchanged; Gemma's
  shard gate holds the allowance too, so it stays that 0.75 GB short, as
  before widths. The placement is the one chosen for one request, its leader
  and split unchanged. `ClusterPlacementTensorWidth` tries 8, 6, 4 and 2 and
  saves the first that both Macs admit now
  (`ClusterPlacementCandidate.admitted`). When none fits, the setup saves no
  width and serves one request at a time.
- **The cap.** A saved width is never wider than the family has qualified on
  real Macs (`ClusterPlacementTensorWidth.qualifiedLanes`). The Qwen TP rows
  keep the eight they saved before. GLM takes eight, which it served on every
  pair before; the M5 Ultra pair gave each of its lanes its solo tokens at 2,
  4, 6 and 8 (2026-11-10). Gemma 4 takes 2
  (`ClusterPlacementTensorWidth.gemmaQualifiedLanes`), for the QAT 4-bit row
  that pair qualified. There every lane gave its request's solo tokens and
  logprobs at 2, 4 and 8, but a request was served fastest at 2: 95.5 tok/s in
  all and 77 a request, against 96.2 and 48.5 at 4, and 60.8 and 14.5 at 8,
  where the last of eight 8K-token prompts sent at once waited 63.7 s for its
  first token (7.7 s alone). The 8-bit rows run the same lanes on 8-bit
  kernels, which neither the pair nor the synthetic lane checks ran at these
  widths, so they save no width.
- **LOAD.** Both ranks reserve what the planner priced. Gemma 4:
  `Gemma4TensorParallelRequestBudget.reservedBytes(lanes:)`, the allowance and
  one more request's charge for each lane after the first. Its shard gate asks
  for it before every tensor, beside the rest of the shard, two whole tensors,
  the read scratch and the loading headroom; a load peak without it is about
  0.75 GB a rank short, so on 24-48 GB Macs about one memory-bound pair in
  seven would be planned at a width that LOAD then refuses. GLM:
  `GLM5NextTensorParallelRequestCharge.reservedBytes(contextTokens:lanes:)`,
  one request's charge at the memory plan's context and one lane charge for
  each lane after the first; the load line reports it as `reserved=`. For GLM
  the saved width is a ceiling: where the gate admits fewer lanes when the
  rank loads, LOAD reserves the widest width it admits, never fewer than one
  lane (`QwenDenseStageLoadPolicy.lanesAdmitted`; the load line's
  `reserved_lanes=`), and each lane beyond it is admitted as it comes. The pair
  still serves and reports the saved width, and both ranks bind that width
  into their load agreement, so nothing else changes. On 2026-11-10 an 8-lane
  GLM pair did not load on an M5 Ultra with 38.68 GiB of other programs'
  memory in use (200.19 GiB admissible against 211.10 GiB), although one lane
  needs 147.8 GiB; it now loads there at six. Making the width that loaded the
  pair's advertised width needs the ranks to agree on it before the load
  agreement and READY to carry it, so it is not done. Each lane is still
  admitted against live memory, and a lane the host cannot hold is refused
  alone.
- **One number.** The setup screen (`ClusterSetupPlanning.loads`), both owners'
  lanes, the slot's `max_concurrency` and the leader's local API all read
  `DistributedInstalledPlan.batchLanes`, which returns the saved width.
  `ClusterConfiguration.validate` accepts a Gemma or GLM tensor-parallel width
  of 2, 4, 6 or 8 with serial prefill, as it does a Qwen TP row's.
- **Existing pairs.** A GLM setup saved before this change has no width, so
  it serves one request at a time until it is planned again. After a Darkbloom
  update the control leader plans the pair again by itself
  (`ClusterOnboardingUpdate`), which saves the width.

Sources: `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementTensorWidth.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterTensorParallel.swift` (`laneBytes`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterPlacement/ClusterPlacementPlanner.swift` (`tensorRequirement`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Gemma4/Resources/Gemma4TensorParallelRequestBudget.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Gemma4/TensorParallel/Gemma4TensorParallelResidentRuntime.swift`
(`load`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/TensorParallel/GLM5NextTensorParallelRequestCharge.swift`
(`laneBytes`, `reservedBytes`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/TensorParallel/GLM5NextTensorParallelResidentRuntime.swift`
(`load`) and
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Metadata/GLM5NextServingMetadata.swift`
(`GLM5NextPlacementFamily.tensorParallelLaneBytes`).

### Qwen tensor-parallel prompt wavefront

A Qwen TP prompt frame of 512 rows used to compute, then wait for its own
sealed FP32 sums: two per layer, each read by the next residual norm, so the
GPU and the link took turns. On the pair at 11K tokens a 27B frame computes for
about 165 ms and its 128 sums take about 186 ms, so prefill ran at 0.75x one Mac
[INFERENCE: split from `qwen27-tp-speed-plan` measurements, not traced]. A text
lane, assisted or not, now prefills up to eight consecutive frames as one graph, built layer
by layer as GLM's micro-batches are (`GLM5NextTextStage.microBatchedLayer`): a
frame's mixer through its row-parallel output projection, that sum submitted at
once, the next frame's mixer while it crosses; then each frame's MLP the same
way.

```mermaid
flowchart LR
  subgraph Layer["layer L of a step of frames f0..f7"]
    M0["f0 mixer partial"] --> S0(["f0 sealed sum"])
    M0 --> M1["f1 mixer partial<br/>(reads f0's KV and<br/>conv/SSM state at L)"]
    M1 --> S1(["f1 sealed sum"])
    M1 --> Mn["... f7 mixer"]
    S0 --> F0["f0 residual + MLP partial"] --> T0(["f0 sealed sum"])
    S1 --> F1["f1 residual + MLP partial"]
  end
```

- **Planning.** The leader plans one prompt step a driver step: up to
  `QwenTensorParallelPromptWavefront.maximumFrames` (8) frames, or
  `framesBesideDecoding` (2) while another lane decodes, ending at the prompt's
  end, at the lane's capture frontier or, for an assisted lane, at its assistant's
  capture frontier (`QwenTensorParallelBatchSession.promptFrames`).
  The plan carries the step's offset, tokens and final flag; each rank runs it
  only as a prefix of its own frames (`promptStep(tokens:)`), so both ranks run
  the same frames.
- **Graph.** One `CBv2OwnedRequestState.run` covers the step.
  `Qwen35PromptWavefront.prefill` builds each layer for every frame in two
  phases (`Qwen35DecoderLayer.promptMixer`, `promptFeedForward`). A frame reads
  the attention rows the frame before it wrote at that layer (the cache's
  advanced offsets, the prefill mirror or the page gather) and its recurrent
  state (`Qwen35GatedDeltaNet.cbv2Recurrent`); the last frame's state is staged
  into the run's evaluation. The prompt's last frame takes `cbv2Forward`'s fused
  residual norms and whole-frame head, as alone. After each phase the raw sums
  the row-parallel projections issued (`QwenTensorParallelRowLinear.issuedSums`)
  are submitted (`asyncEval`), and building waits while more than
  `QwenTensorParallelPromptWavefront.sumsInFlight` (4) are unfinished. Without
  that bound MLX encodes, and allocates, the independent frames' phases up to
  `MLX_MAX_ACTIVE_TASKS` tasks ahead of the link.
- **Commit.** The run validates the step's frontier and commits once; the
  session then commits each frame on its schedule and takes a prefix capture
  when the step reaches the frontier, as after a lone frame.

Invariants:
1. Every frame of a plain lane runs the operations it runs alone, at its own
   512-row shapes; only submission order changes. A merged assisted frame runs
   the plain lane's operations, while a lone assisted frame takes the target's
   hidden forward with its fused residual norms; their equality rests on
   `ResidualRMSNorm`'s byte parity with the unfused ops on its verified GPU
   families (`Qwen35DecodeFusionParityTests.residualRMSNormEqualsTheUnfusedOps`;
   on Mac A, family 17, the hybrid assisted test passed with the kernel on). Logits, attention rows, conv and SSM states
   and prefix captures are the per-frame bytes
   (`QwenTensorParallelPromptWavefrontTests.mergedFramesKeepEveryBit`: both
   ranks, paged with the mirror and with page gathers, contiguous, a prompt
   ending mid-frame, a capture frontier inside the prompt, a lane decoding
   beside it).
2. Each rank issues the sums frames alone issue, two a layer a frame, in the
   same order on both ranks. They stay sealed FP32 all-sums: no BF16 partial,
   no TF32 change.
3. Only text lanes of dense models on native KV rows merge
   (`QwenTensorParallelPromptWavefront.merges`). Media lanes, packed KV and
   routed-expert models run one frame a step. An assisted (MTP) lane merges too:
   its step also ends at its assistant's capture frontier, runs the same
   wavefront (`Qwen35PromptWavefront.prefillWithHidden` also returns each
   frame's last-layer rows), and its assistant then takes each frame's rows in
   order as after a lone frame (`QwenTensorParallelMTPDecoder.prefill(frames:)`;
   `QwenTensorParallelAssistedPromptWavefrontTests`: the unassisted wavefront's
   logits and rows, and the one-frame assistant state, bit for bit).
4. A step's further frames in flight are charged:
   `QwenTensorParallelPromptWavefront.inFlightBytes` (per further frame, five
   frames' FP32 collective payload: two partials, two sums and the BF16
   residual rows) joins the shared prompt workspace of
   `QwenTensorParallelBatchBudget`, so LOAD, the placement quote and every
   request's charge (`QwenTensorParallelRequestCharge`) include it. Its value
   and measurements are in the
   [TP batch admission boundary](hardware-support.md#qwen27-tp-batch-admission-boundary).
5. The load agreement binds `qwen-tensor-parallel-prompt-wavefront-v1` and the
   frame limits; `DARKBLOOM_QWEN_TP_PROMPT_WAVEFRONT=0` (diagnosis only, both
   ranks) restores one frame a step.

Failure modes: a planned step a rank cannot run as a prefix of its frames fails
the driver step on that rank, as a changed frame did; a merged step that fails
fails the lane as a frame does. A lane decoding beside a long prompt waits for a
two-frame step instead of one frame.

`darkbloom-cluster-tp-check qwen-prefill --wavefronts 1,8` times one rank's
steps with no peer; `darkbloom-cluster-tp-check qwen-wavefront` runs a prompt on
two ranks over the loopback ring at each frame limit, logs each run's peak
memory (`peak_mb`) and checks that every run leaves both ranks the same bytes.
Loopback timings show the overlap, never a pair's rate: on one M5 Ultra, 4-layer
shards at the 27B's per-rank widths (`qwen-rows synthesize`) prefilled 11,264
tokens over the sealed ring in 848-961 ms in steps of two or eight frames,
against 1,517-1,522 ms one frame a step, every run with the same bytes on both
ranks.

Sources: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelPromptWavefront.swift`
(`QwenTensorParallelPromptWavefront`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelBatchSession.swift`
(`promptFrames`, `prefill(step:check:)`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelLinear.swift`
(`issuedSums`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Resources/QwenTensorParallelBatchBudget.swift`
(`derive`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelPrefillBench.swift`
(`pair`), and `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35PromptWavefront.swift`
(`Qwen35PromptWavefront`).

### Qwen27 tensor-parallel native context

The registered Qwen3.8 27B row advertises the limits the single-Mac product
serves: up to 262,143 prompt tokens and 65,536 output tokens within a 262,144-token
context. These are the catalog's `max_context_length` and `max_output_length`
(`QwenDenseRegisteredSpecification.nativeOutputTokens`,
`QwenResidentContextLimits.Ceiling.native`). 65,536 is also the `max_tokens`
that the coordinator gives a request that omits it. A single Mac takes any
`max_tokens` whose sum with the prompt fits its context. Until 0.10.10 the pair
refused every `max_tokens` above 32,768, so production's 18,774-token prompts
that asked for 65,536 were refused. The output limit is 65,536, not the
wire's 131,072. At the pair's measured 35 tokens a second, 65,536 output tokens
take about 31 minutes, inside the 3,600-second request limit; 131,072 would
not fit. The worker profile, request validation on both ranks and every profile
fingerprint use these limits. LOAD, the placement planner and every width quote
still size the pair for the standard request, 32,768 prompt plus 32,768 output tokens
(`QwenResidentAdapterDefinition.memoryProfile`, `ClusterWorkerProfile.memoryScope`).
No lane reserves KV for the native context in advance, and widths one through
eight are planned and admitted as before. Every other Qwen row's profile is its
memory plan, byte for byte.

A tensor-parallel request longer than the memory plan is charged at its own
context when a rank reserves it (`QwenTensorParallelRequestCharge`). The charge
covers the lane at the request's prompt plus output: its pages, replacement
pages, recurrent state, prefix capture and assistant history. It also covers the
shared workspaces at the longest context any held request has: one prompt
frame's full-history gather bank, that frame's attention scores, and the decode
and verify transients. The shared charge is never below LOAD's. Each rank's live
gate (`reserveLane`, with the same OS and allocator checks) admits the whole
charge or refuses that request alone. The endpoint then answers 503 with the
context the pair serves now, and the pair keeps serving. A request within the
memory plan, at most its context and its prompt, must still fit LOAD's per-lane
quote. A longer prompt within that context is charged at its own prompt, as a
longer context is, because each request's prefix capture grows with its prompt
(`QwenTensorParallelRequestCharge.withinMemoryPlan`).

READY's request capacity is the larger of LOAD's quote and one request at
262,144 tokens. READY, and every keep-warm answer while no lane is held, carry
the longest context the reservation gate admits now (`servingContextTokens`,
computed with the gate's own arithmetic). The pair refuses a longer request
before either rank is asked. With the registered inventory on an M5 Ultra
(256 GB), eight lanes with the depth-3 assistant reserve 60.4 GB a rank at LOAD
(6.2 GB a lane). A 262,144-token request beside seven standard ones is charged
89.0 GB a rank (a 23.1 GB lane, including its own prompt's prefix capture, and
22.4 GB of shared workspaces), beside at most 16.3 GB of weights
(`QwenTensorParallelNativeContextTests`).

The pipeline and hand-off modes stay at the memory plan. Their LOAD gates size
it, and they refuse a longer reservation (`requireWithinServedProfile`; only
Gemma 4's stages serve their whole profile,
[Gemma 4 native context](#gemma-4-native-context-on-a-pair)). Provider
quotes, placement comparisons and installed-plan checks compare memory scopes,
so a profile's longer native limits never re-price or re-plan a pair.

Pages grow with the request. A paged lane reserves its prompt and one
1,024-token granule when it opens. Before each prompt frame, decode step or
assistant window, it keeps what that forward writes plus 64 tokens reserved,
growing by a granule up to its own length (`QwenTensorParallelBatchSession.reservePages`,
`CBv2OwnedRequestState.growReservation`, and `PagedKVBackend.extendReservation`
in the SDK). The pool reserves and backs the added pages before a row's
reservation moves, so rows, their bounds and every value equal what a
whole-length reservation holds. A write past the reservation is refused before
its forward. Growth applies to every Qwen TP row by construction; before it, a
lane reserved and backed its whole prompt plus output at open. A growth the pool
cannot back fails the batch, as the periodic live check does; GLM instead ends
that request at `length`. Arithmetic is unchanged: requests below 32,768 tokens
produce identical bytes (`CBv2PagedGrowthSyntheticTests`,
`QwenTensorParallelBatchSessionTests.pagesGrowMidDecodeWithoutChangingAByte`).

Fingerprints: the 27B profile fingerprint changes. With it change the capability
record's `profileFingerprint`, the resident load agreement (which also binds the
memory plan's fingerprint, only where it differs from the profile), the TP prefix
cache's resident scope (prefixed by that agreement), the installed start's
`profileSHA256`, the native member attachment hashes and request fingerprints.
Bundled pair qualification records do not bind it. Existing 27B setups re-plan
after the update, as for any worker change, and 27B qualification records are
recorded again. Other rows' fingerprints and agreements are unchanged.

Sources: `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelRequestCharge.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelResidentRuntime.swift`
(`servingContext`, `refreshServingContext`),
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Resources/QwenResidentContextLimits+Registered.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/LayerStageResident.swift`
(`requireWithinServedProfile`) and
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/State/CBv2OwnedRequestState.swift`
(`growReservation`).

### Qwen27 tensor-parallel prompt-prefix depth

A plain Qwen tensor-parallel lane keeps prompt-prefix boundaries to its request's
context on its own 512-token chunk grid, not to a fixed 4,096 tokens: the
deepest whole chunk before the final token, a boundary 64 tokens before the
prompt end for the next turn, and one Mac's 4,096-token stripe boundaries for
a shared system prompt (`QwenTensorParallelBatchPrefixBudget`, policy
`qwen-tp-batch-prefix-depth-v2`, which the load agreement binds). A repeated
33K-token prompt restores 32,768 tokens on both ranks, as one Mac reuses. A
request restored from memory or a native SSD record computes exactly what a
cold one computes on the same grid; the SSD tier's default `balanced` records
keep their older rows approximate.
The mechanism, the parity cases and the SSD records are in
[the Qwen27 TP prefixes](prefix-cache.md#qwen27-tp-prefix-ssd-tier) and the
section before it; the memory each request and LOAD charge is in
[Qwen27 TP batch prefix ownership](hardware-support.md#qwen27-tp-batch-prefix-ownership).
The assistant's lanes keep one boundary of at most 4,096 tokens
([assistant prefix ownership](prefix-cache.md#qwen27-tp-assistant-prefix-ownership)).

### Qwen27 cluster media ingress ownership

The scheduler routes image/video requests through `DistributedQwenMediaIngress`
only when the installed owner advertises the exact Qwen media contract and the
registered 27B artifact, configuration and execution profile agree. The provider
uses the actual Qwen processor and tokenizer to expand placeholders, hashes the
prepared patches and three-axis positions, and forwards the original encoded
inputs through the typed native carrier. It constructs no language model or
vision tower in the provider process. Native workers independently revalidate
those identities and enforce their complete request quotation.

A process-wide host ledger admits encoded wire copies before decoding and admits
source rasters, retained patches and position work before preprocessing. The
preparation charge remains held until its owned producer task has actually
returned, including cancellation. The wire charge separately waits for both the
submission scope to end and definitive native retirement. Engine and Process
owners drop their encoded aliases before publishing retirement; HTTP completion
alone releases neither fence. Cleanup failure retains the outstanding charge.

The bridge rejects foreign media identities and combinations with another media
carrier. It disables prefix reuse for this ingress path, on both ranks as well:
the reservation carries the request's cache off (`ClusterWorkerPrefixCache.disabled`). Nondefault image/video
processing controls and forced media tool choices fail explicitly, matching the
standalone Qwen HTTP media path. Media `response_format` uses the same shared
JSON/schema prompt preparation as standalone serving. Nonstream responses use
its JSON normalization and supported-schema post-validation; streaming keeps
the same prompt-guided semantics without a terminal schema guarantee. This is
not token-level constrained decoding. Logprobs still
require the selected runtime's independent support. Plain text, GLM and MiMo
retain their own routes. Full-artifact clustered image/video correctness and
concurrent execution remain hardware qualification gates.

Sources: `provider-swift/Sources/ProviderCore/Inference/Distributed/Requests/DistributedQwenMediaIngress.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/Requests/DistributedQwenMediaIngress+Preparation.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/Requests/DistributedQwenMediaLifetime.swift`, and
`provider-swift/Sources/ProviderCore/Inference/Distributed/Engine/DistributedEngineFactory.swift`.

## Gemma decode command buffers

Gemma 4's plain decode steps (every row one token) commit a Metal command buffer
every 100 operations with no input-size bound (`Gemma4DecodeCommandBuffers`,
through `CBv2DecodeCommandBufferLimitsProviding`), as Nemotron Super, Flint and
GLM do. MLX's defaults commit every 40 to 50 operations or 40 to 50 M distinct
input elements. A step's inputs include the weights and each 64 MiB KV segment
its history reads, so decode committed many times per step, reached MLX's limit
of ten command buffers in flight, and waited inside evaluation instead of
encoding ahead of the GPU. Results do not depend on the partitioning. MTP rounds
whose rows each carry at most 8 tokens (the assistant's decode and verification
rows, or a prompt chunk that short) take the same limits (`speculativeCommandBufferLimits`, as GLM's do, since
[mlx-swift-lm #444](https://github.com/Layr-Labs/mlx-swift-lm/pull/444);
`DARKBLOOM_GEMMA4_MTP_COMMAND_BUFFERS=0` restores MLX's defaults for them).
Longer prefill chunks keep MLX's defaults. `DARKBLOOM_GEMMA4_CB_OPS` sets the
operations per command buffer for the plain decode steps and those short MTP
rounds (100 by default; `0` or less keeps MLX's defaults); Inkling 2 Mini, which
commits every 400, measured that about 10 % faster than 100 on an M5 Max.

## Qwen 3.5 family decode command buffers

The Qwen 3.5 family's plain (non-speculative) decode steps on the single-Mac CBv2
engine (every row one token; every model served as `Qwen35Model` or its MoE
subclass: Qwen 3.5 9B and 35B-A3B, Qwen 3.6 35B-A3B, Qwen 3.8 27B) commit a Metal
command buffer about every 100 kernel dispatches with no input-size bound
(`Qwen35DecodeCommandBuffers`, through `CBv2DecodeCommandBufferLimitsProviding`,
since [mlx-swift-lm #449](https://github.com/Layr-Labs/mlx-swift-lm/pull/449)),
as GPT-OSS, Nemotron and Gemma 4 do. Before, every routed expert bank (about
140 MB per 4-bit projection at the 35B-A3B geometry) exceeded MLX's 50 MB input
bound, so decode committed after almost every MoE operation and waited on MLX's
ten command buffers in flight. Results do not depend on the partitioning. Prefill
chunks and MTP rounds keep MLX's defaults; so does the Prism Hadamard text pack.
Cluster Qwen sessions already set the same limits themselves, and this switch
doesn't reach them. `DARKBLOOM_QWEN35_DECODE_COMMAND_BUFFERS=0` (or `off`,
`false`, `no`) restores MLX's defaults for these steps; the SDK reads it once per
process.

## Qwen27 feature-preserving mode selection

The exact registered Qwen3.8 27B dense adapter/profile requires images, video and committed-token logprobs on its installed cluster route. `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterModelFeaturePolicy.swift` restricts that row to the advertised tensor-parallel mode before the ordinary placement cost ranking. Initial onboarding and automatic batch replacement share this intersection in `ClusterPlacementFlow.swift`; an incumbent pipeline cannot override it. Other registrations, GLM, measured rates, qualification shape exclusions and native memory gates keep their existing behavior. This policy is a restriction on existing metadata, not a new model catalog or capability grant. It does not prove tensor parallel is faster.

New saves and installed startup enforce the same mode rule. Old pipeline records remain strictly readable so ordinary onboarding can replan them; startup explains that replan is required. If the current measured link, supported shape or memory cannot admit tensor parallel, no reduced-feature setup is produced. After LOAD, the actual owner identity/profile, Qwen media READY contract and logprob execution profile must match before `DistributedEngineFactory.makeBridge` constructs the serving bridge. No artifact digest, shape or READY check is bypassed. This mode policy does not add grammar constraints or change JSON/schema post-validation; standalone model behavior remains the reference for those capabilities.

## Cluster runtime facts of an installed app

A coordinator-formed cluster session is admitted when its committed native start
matches the approval each member installed. A signed release computes the
digests of such approvals from its own final app and registers them
(`cluster_runtime`), and the guided setup matches a served approval against the
installed app and the chosen model with the same computation, so that no person
types them ([fields](../reference/configuration.md#cluster-runtime-facts),
[release lane](../operations/provider-release.md#cluster-runtime-facts)).

1. The file digests (worker, metallib, paged-attention source, placement tool)
   come from `DistributedInstalledFiles.digest`. `DistributedInstalledFiles.verify`,
   which a member's `NativePairMemberInstallation.verifyInstalledFiles` calls,
   hashes with the same function and compares the result. Before the committed
   launch the member hashes the metallib and resource library again
   (`DistributedInstalledFiles.Identity.requireSameBytes`): the native worker
   maps them itself, so no launch verifier binds them to the verified bytes.
2. The capability digest is the SHA-256 of the exact `--describe-runtime` output
   of the build's own worker, pinned to the worker hash just computed. A member's
   setup saves the same digest (`DistributedCapabilityProbe.verify` compares it).
3. The resource policy comes from
   `DistributedInstalledNativeStart.resourcePolicySHA256`, the one formula. The
   native start of an owner-formed session calls it for its
   `resourcePolicySHA256`. A coordinator-formed start carries the approval's
   value, which the member and its owner compare with the installed approval
   (`NativePairMemberPolicy.require`). A resident assistant the build declares
   public for the model's artifact (`ClusterPublicModels.tensorAssistant`) adds
   its launch arguments and evidence digest to the formula, so the approval and
   every start under it name the declared assistant
   ([Qwen27 resident assistant](#qwen27-tensor-parallel-resident-assistant));
   without one the digest is the five-field formula as before.
4. Every model carries a pair-serving grant when the build qualifies it. A
   pair member reports its hardware capabilities and `cache_policy_v1`
   (`DistributedServingEligibility.memberRegistrationCapabilities`: `apple_m5`
   on an M5, never `mlx_nax` or `glm5_next_v1`), and a coordinator holds each member of a
   pair without a grant to the model's single-Mac requirements
   ([`providerMeetsServingRequirementsLocked`](https://github.com/Layr-Labs/darkbloom-platform/blob/2847f27dda8e4caf9e2441d554067f42a88c9e1f/coordinator/registry/cluster_pair_serving_grant.go)),
   so no pair of GLM-5.3-Flash or Qwen3.8-27B forms without one. For a
   described model whose runtime model, catalog ID and artifact the build's
   checked-in public declaration names (`ClusterPublicModels`: the owner's
   decisions, with its evidence document's SHA-256), the grant names the
   declared families with that digest. Any other model's grant is the public
   grant a member of the same build reports for the described artifact
   (`ClusterPairServingGrants.grant`, records of that artifact only), with the
   SHA-256 of the records it rests on (`ClusterPairServingGrant.evidenceSHA256`).
   A grant also bounds the sessions formed for the owner: a coordinator forms
   none under an approval in a mode family that its grants do not name
   ([`pairServingGrant`](https://github.com/Layr-Labs/darkbloom-platform/blob/df61dd6f93714b4458d0eef3125c377087c08b52/coordinator/registry/cluster_pair_serving_grant.go)).
   Each undeclared model's records grant covers the modes its runtime serves
   today; a mode added to an undeclared model later forms coordinator sessions
   only once a record of that mode is bundled.
5. The parity qualifications come from the declaration only: one per declared
   family and schedule. Each rank's numerics class is the one a member of that
   build registers for the evidence placement
   (`ClusterMemberDeviceProfile.numericsClass`, the block's Metal library); a
   pipeline is cut at half the model's layers (`ClusterPublicModels.placement`);
   the request envelope admits media only where the placement serves it
   (`ClusterModelFeaturePolicy.mediaContract`). A coordinator applies them to
   the whole declared family, on any Apple silicon pair: the placement names
   the evidence, not a limit
   ([fields](../reference/configuration.md#cluster-runtime-facts)). This build
   places Qwen3.8-27B in tensor parallel only
   (`ClusterModelFeaturePolicy.admissibleModes`), so its declared pipeline
   takes effect with a build that places it as one. The
   release lane runs the released build's own CLI, so the declaration and the
   records are that build's.

A model approval needs none of these facts: the member takes the same values
from its own saved setup and files
([model approvals](../reference/configuration.md#model-approvals)).

Code map: `provider-swift/Sources/ProviderCore/Config/ClusterRuntimeApprovalFacts.swift`
(`ClusterRuntimeApprovalFacts`), `ClusterRuntimeApprovalFacts+Release.swift` (the release's model list and
candidate choice),
`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/ClusterPublicModels.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledPairServingGrant.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledFiles.swift`,
`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledNativeStart.swift`.

## Launched cluster children run the verified executable

An installed executable is hashed against its pin and then started by path, so
a binary that replaced it after the last check would be started instead. The
children that are written secrets are therefore bound to the verified bytes:
the native worker (data-plane credential, prefix-SSD key, then prompts), the
coordinator member's local owner (its open frame carries the credential) and
the GLM calibration and quotation workers.

1. While `DistributedInstalledFiles.digest` hashes an executable it also reads,
   from the same streamed bytes, the code-directory hash (cdhash) of each arm64
   image (`DistributedInstalledCodeDirectory`): `LC_CODE_SIGNATURE`, the
   CodeDirectory the kernel ranks highest (SHA-384, SHA-256, truncated SHA-256,
   SHA-1), hashed and truncated to 20 bytes. It is kept in
   `DistributedInstalledFiles.Identity.codeDirectoryHashes`.
2. `Identity.launchVerifier()` refuses a file without one before any spawn
   (release builds; debug builds let unit-test script fixtures through). The
   launch carries the check as `ClusterWorkerLaunch.verifyLaunched`.
3. The launchers (`ClusterWorkerProcess`, `ClusterRemoteWorkerEndpoint`,
   `ClusterCalibrationProcess`, `GLM5NextCalibrationQuoteProcess`) start their
   child through `ClusterChildProcess`. With a check it spawns the child
   suspended (`POSIX_SPAWN_START_SUSPENDED`, inheriting only its three pipes,
   every signal at its default): the kernel has mapped the image, the child
   has run none of it. The check runs then; a check after an ordinary start
   would come too late. `DistributedInstalledLaunchImage.require` needs Code
   Signing Services to find the code valid, and both the kernel's cdhash of
   the image (`CS_OPS_CDHASH`) and the reported one to be expected; the
   reported one alone is read from the file on disk. For the worker, a
   signed provider also needs the parent launch constraint a release signs
   into it (`DistributedInstalledHelper.launchConstraints`): on the file
   before the spawn, and in the signature the kernel validated for the
   suspended child (`LaunchConstraints.running`, `CS_OPS_BLOB`). The kernel
   has already enforced that constraint when it executed the child, so a
   worker any other program starts never runs
   ([cluster helpers](../operations/provider-release.md#cluster-helpers)).
4. Suspension does not stop another process of the same user from resuming
   the child during the check, and a child that ran could have changed what
   the check saw. So after the check accepts the child, and before resuming
   it, `ClusterChildProcess` requires proof that it never ran: it is still
   this process's stopped child, its user time is zero (`proc_pid_rusage`,
   which counts across exec; a suspended child was measured at exactly zero)
   and it has no process of its own. On any doubt it is refused.
5. An accepted child is resumed (`SIGCONT`) and only then does the launcher
   start the loop that writes its input. A refused child is killed and
   reaped, having been written nothing, and the launch fails with a message
   that names no path or hash. A launch without a check is a Foundation
   `Process` as before; the exit of either kind is reported once, after the
   child is reaped (`ClusterProcessExit`).

This binds the main executable image only. Libraries the image loads are
covered by library validation in release-signed builds (hardened runtime),
not by this check, and not in ad-hoc builds.

These launches carry no check: the local owner of a setup without a
coordinator approval (`DistributedInstalledSession`), the link follower's
owner (`DistributedInstalledLink`) and the SSH route (`/usr/bin/ssh`). Their
owner is the provider's own `darkbloom` binary, which nothing pins. Code map:
`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledLaunchImage.swift`,
`DistributedInstalledOwner.nativeLaunch`, `NativePairMemberInstallation.launch`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterProcess/ClusterChildProcess.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterProcess/ClusterProcessExit.swift`.

## The pair's leader takes local requests beside Darkbloom

The member that hosts a pair's slot (`ProviderLoop.hostsClusterPairSlot`, the
serving host role a rank-0 installation gives through
`installClusterPairServing`) can serve that slot on its local API while the
pair serves through Darkbloom (Both, me first)
([the local API](../provider/direct-mode.md#a-pairs-leader-beside-darkbloom)).
Local requests reach the slot's one bridge, the one Darkbloom requests reach, so
both share the pair's lanes (`ClusterPairSlotOwner.concurrentRequests`), its
capacity report and its admission. Nothing is loaded, no session forms and no
device lock is taken
(`provider-swift/Sources/ProviderCore/ProviderLoop+ClusterPairLocal.swift`).

```mermaid
flowchart LR
  L["Local request"] --> G{"The pair takes requests?<br/>(admission open, not draining)"}
  G -- "no" --> N["503 pair_api_unavailable<br/>at once"]
  G -- "yes" --> S{"Slot live?"}
  S -- "no" --> N
  S -- "yes" --> F{"Admission open,<br/>a lane free,<br/>nobody waiting?"}
  F -- "yes" --> B["The slot's bridge"]
  F -- "no" --> Q["FIFO queue<br/>(parked)"]
  Q -- "woken" --> F
  Q -- "full / ceiling / retired" --> E["429 / 503"]
  D["Darkbloom request"] --> B
```

1. Only the slot's host runs a local API, and only with a key; any other member
   refuses one at startup (`ProviderLoop.prepareClusterMemberControl`,
   `admitsClusterPairLocalAPI`).
2. A local request takes a lane only while fewer requests hold the pair's lanes
   than it has: local ones granted here (`ClusterPairLocalLanes.lanesHeld`) and
   Darkbloom ones accepted (`requestToModel`), with the engine's own count
   below the lanes too, read without waiting for its queue
   (`grantClusterPairLaneIfFree`, `EngineV2Bridge.capacitySnapshot`). The drain
   check and the reservation (`localReservations`) have no suspension between
   them, so a drain counts every granted local request.
3. Waiters are parked continuations (`ClusterPairLocalLanes.park`), never
   polled. A released local lane (`releaseClusterPairLane`), each Darkbloom
   request's end and the periodic capacity refresh (`refreshClusterPairCapacity`
   calls `wakeClusterPairLocalWaiters`), admission opening, a drain beginning
   (`beginServingDrain`) and retirement wake them; cancellation and the
   queue's ceiling refuse them. A reset connection cancels its request at
   once; a connection closed normally is seen only at the request's first
   write, after its turn (`LocalHTTPConnectionCancellationRegistry`), as on
   `cluster local`.
4. Local admission opens only once the warmup canary passed
   (`clusterPairAdmissionOpenSlotID`, set in `publishClusterPairSlot`) and
   closes when retirement starts (`retireClusterPairSlot`). The API's gate
   follows it (`LocalResponseTracker.setPairServes`, read by
   `LocalPairGateResponder` behind the key check and inside the router): while
   it is closed (no slot yet, the canary, retiring), a POST gets the pair's
   typed `503` at once (`ClusterPairAPIRefusal`: `pair_api_unavailable`,
   `Retry-After: 10`, `ClusterLocalRelay.pairNotServing`'s words), from a flag
   read without waiting for the loop actor, so nothing holds a request while the
   part starts or the pair forms. A drain refuses at the door the same way
   (`LocalDisconnectResponder.refusal`: the `503` with either key, the `401`
   without), waiting requests too (`clusterPairNotServing`); a refusal raised
   past the gate (`DistributedRequestQueue.unavailableMessage`, also
   `cluster local`'s) is mapped to the same `503` (`CORSResponder`).
5. A Darkbloom request never waits for this queue; its path through the pair
   is unchanged.
6. The owner-pause hook `noteClusterPairLocalUse` brackets each local request
   once: from when it starts waiting for a lane, or takes one, until it leaves
   without one or its lane is released. With me first on (`[local]`), it drives
   the leader's [owner pause](owner-pause.md#pairs): the leader's heartbeat
   drains for the owner, which takes the whole pair out of routing until two
   idle minutes after the owner's last request, while every other member stays
   as it is.
7. Nothing keys on two ranks: the host is a serving role, not a rank, and the
   pair engine takes any identity of two or more distinct peers
   (`DistributedResidentIdentity.validate`). That check is only the shape of
   the roster the provider expects: a repeated peer is still refused, and an
   impostor still is too, because the engine serves only an owner whose
   readiness equals that identity, peer for peer (`DistributedCBv2Engine`).
   Every roster formed today is still two distinct peers.
8. `darkbloom cluster` starts the API when it serves the pair Both
   (`ClusterServingScope.publicServingWithLocalAPI`, kept in the setup record as
   `localAPI` with `localBind` and carried to the other Mac by the serve
   command). The cluster service gives `--local-endpoint --port --bind` to the
   coordinator-paired part of the plan's rank 0 only
   (`ClusterLocalServing.memberArguments`), on that Mac's own port
   (`ClusterService.leaderAPIPort` → `ClusterLocalServing.apiPort(own:…)`):
   `LocalAPIPort.thisMac` from the service's provider config
   (`ClusterService.ownAPIPort`), the saved `[local] port` as it is, else the
   port its local API already uses, else a new choice that is never
   `LocalAPIPort.neverChosen` (8000, 47420–47423), saved. The same port serves Only me's
   leader. Only when it can't be read or chosen does the earlier rule, on this
   Mac alone, decide (`localAPIPort`, `sharedPort`). The part's start gives the
   endpoint to the member that hosts the slot
   (`ClusterMemberPreparation.hostsPairSlot`) with this Mac's own key
   (`LocalEndpoint.loadOrCreateToken`, what its tools read) and the pair's
   (`LocalInferenceHTTPConfig.pairToken`; `LocalEndpoint.loadOrCreateClusterToken`,
   synced by the serve command), and the local router. The part key marks the
   scope (`:local-api@`), so switching between Darkbloom network and Both, me
   first restarts only that part. An older record or serve command has no
   `localAPI` and reads as the Darkbloom network.
9. Every other Mac answers locally too, as with Only me (`cluster local`): with
   the API on every address (`ClusterServingScope.answersOnEveryMac`), the
   cluster service of each Mac whose part isn't rank 0 runs `ClusterLocalRelay`
   on its own port (`ClusterLocalRelay.rankZeroHost`, from the roster by rank,
   not by counting Macs) to rank 0's cable address, at the port rank 0's service
   reports (`ClusterServiceStatus.pairAPIPort`: from its part's discovery
   record, once bound on every address, `ClusterLocalRelay.pairAPIPort`). An
   older build's `cluster local`, which doesn't report it, is relayed at its
   ready local session's port; Both, me first never is
   (`ClusterLocalRelay.rankZeroPort`): while Darkbloom doesn't have the pair,
   rank 0's session listens on loopback with its own key alone, so the member
   relays nothing and its status says why
   (`ClusterLocalRelay.rankZeroAnswersOnItsMacOnly`,
   `ClusterServiceStatus.relayWaitsForOffer`). The relay's port is this Mac's
   own (`ClusterLocalRelay.port(own:…)`, `LocalAPIPort.thisMac` read only when a
   relay starts), so the Macs' ports may differ and each keeps its own whichever
   Mac runs rank 0; one another program holds is said once, tried again every 10
   s, and reported (`ClusterServiceStatus.relayPortHeld`). It writes this Mac's
   discovery record with this Mac's own key (`ClusterService.relayDiscovery`).
   The relay reads each request's head (`ClusterLocalRelay.relayedHead`):
   `Authorization: Bearer` with this Mac's own key goes on with the pair's;
   every other byte goes on as it came, a body by its Content-Length, so a
   kept-alive connection's every request is read. A body framed otherwise
   (chunked, an upgrade) makes that request the connection's last
   (`Connection: close`), and a head it can't read passes unchanged. Answers are
   never read: that direction is the same byte copy (`ClusterLocalRelay.pump`),
   so the relay adds nothing per token. Rank 0's API sees each relayed request
   come from the relaying Mac's cable address: another machine, so the router
   never takes the paid hop for it (`LocalHTTPClient.isAnotherMachine`), and it
   is the owner's use like any local request (item 6). A relay never closes a
   connection it can't pass on: while rank 0's Mac is away
   (`ClusterService.relayAway`: `otherMacSilentSeconds`, 12 s, without an answer
   over the cable; a status request to it that fails while it answers there
   doesn't count, and before any answer in the cluster service's life
   `askFailuresWithoutLease`, two, failed in a row do) it answers each request
   at once with a 503 in the local API's error shape, `code`
   `pair_mac_unreachable`, in words that name the other Mac and say what to do
   (`ClusterLocalRelay.Refusals`, `servingAlone`: `stop`, then `start --solo`,
   which by itself is refused while this Mac's part holds its serving lock, up
   to `ClusterPairWatch.giveUpSeconds` after the other Mac last answered), which
   the member's `status` and `darkbloom local` repeat
   (`ClusterServiceStatus.relayRankZeroAway`), to a caller with this Mac's key or
   the pair's, as the local API checks them (`ClusterLocalRelay.Caller`): another
   key in the local key format (`LocalEndpoint.isToken`, such as rank 0's own)
   gets the same words without the name, any other the API's own 401, and a
   CORS preflight or a liveness check the 503 without names or commands
   (keyed relays keep `Access-Control-Allow-Origin: *` on 503 refusals, while
   keyless relays omit wildcard CORS, `ClusterLocalRelay.refusal`);
   otherwise it waits at most 3 s for rank 0 to take a connection
   (`ClusterLocalRelay.connect(_:within:)`) and answers a failed one the same
   way, `pair_api_unavailable` when rank 0's Mac refuses the port. While rank
   0's status says its pair's API is down for now (its part starts again:
   `ClusterLocalRelay.rankZeroAPIDown`), the relay keeps its port and its last
   target instead of stopping (`ClusterService.recordRankZeroAsk`), and the
   member's `status`, `darkbloom local` and `doctor` say it answers 503 for now
   (`ClusterServiceStatus.relayRankZeroAPIDown`,
   `ClusterPairSummary.memberAPIRestarting`). The request is read first, so the
   answer isn't lost to a reset. It clears once that Mac
   answers over the cable again, and asks of it go back to every 10 s then
   (`ClusterService.updateRelayAway`). The solo server a pair falls back to
   takes this Mac's own port too (`thisMacPort`, else 8000), after the relay
   gives it back; the status names the running part's port
   (`ClusterServiceStatus.Child.port`, `ClusterService.soloPort(of:)`).

## Cluster pair capability honesty

A pair advertises what its placed mode serves, not what the artifact's
configuration declares, and answers each request shape as one Mac does.

1. Media registration follows the placed mode. Registration happens before
   any rank is ready, so a member predicts the media contract its ranks bind at
   LOAD (`ClusterModelFeaturePolicy.mediaContract`: GLM-5.3-Flash
   `ClusterGLMMedia.contract` and Qwen3.8 27B `ClusterQwenMedia.contract` in
   tensor parallel, nil for every other placement) and registers `is_vision`
   and `native_media_tools` only with one (`ClusterMemberPreparation.registeredModel`).
   The coordinator routes media by `is_vision`; a pipeline (GLM's included)
   registers text only. The prediction is checked against READY: a slot whose
   member registered media is not published unless both ranks report a media
   contract (`ClusterMemberPreparation.requireRegisteredMedia` in
   `ProviderLoop.publishClusterPairSlot`).
2. Speculative decode status follows the placed mode. GLM tensor parallel
   loads its NextN head and decodes with it at
   `ClusterGLMTensorParallel.speculativeDepth` (2, shared with
   `GLM5NextTensorParallelResidentRuntime.mtpDepth`) on every load, under a
   mode that names no head. The saved setup's speculation
   (`DistributedInstalledSpeculation.init(mode:runtimeModelID:tensorAssistant:everyMemberAdvertisesHead:)`)
   and so the live status report it as on; the pair's `/metrics` sets
   `mtp_enabled` from the session before any request
   (`ProviderMTPStatusSnapshot.init(pair:placementDecodesWithHead:)`). Its
   pipeline runs no head.
3. Request shapes are refused alike. A content part type no engine serves is
   refused before acquisition by the shared request preparation
   (`OpenAIRequestValidationError.unsupportedContentPart`) and before
   acceptance on the coordinator path, never served from the remaining text.
   GLM's output controls follow one rule on every slot: hidden reasoning is
   withheld on the text and media paths (`GLM5NextPromptPolicy.withholdsReasoning`;
   the pair's media paths seed the native reasoning channel from the rendered
   prompt as the single-Mac media path does), a JSON answer or forced call is
   withheld and validated on the text path, and a JSON answer also on the
   single-Mac media path. With images or video, a forced call on any slot and a
   JSON answer on a pair are refused with 400 before any media decode, ahead of
   the pair's media routing (`GLM5NextPromptPolicy.withholdsOutput` in
   `prepareCompletion`); the pair's media routes withhold neither. A
   `response_format` answer the service validates that stopped at
   `max_tokens` before it was complete is
   `MLXOpenAIServiceError.responseFormatCutOffByMaxTokens` (422), not an
   internal failure; GLM's withheld JSON keeps its own typed 422 at any other
   finish (`GLM5NextResponseFormat.validatedContent`). `GLMSlotParityTests` serves
   each of these GLM requests on a single-Mac slot and on a pair slot and
   compares what the local API returns. Media the model's processor refuses is
   the request's own fault on every provider:
   `EngineV2VisionPrefill.clientFault(for:)` turns the
   deterministic preparation shapes and the processor's `VLMError` media cases
   (geometry it cannot resize, such as Qwen's side below
   `patch_size × merge_size` or aspect ratio above 200:1; a video without a
   decodable track; a media count it does not take) into the
   `multimodalRejected` 400 in the single-Mac preparation and in both pairs'
   media ingress (`prepareClusterGLMMedia`, `prepareClusterQwenMedia`). Only
   construction faults (processor configuration, MLX, tower budget, span
   agreement) remain the retriable 503 refusal. Wire and HTTP details:
   [protocol messages](../reference/protocol-messages.md#unserved-content-part-types),
   [the local API](../provider/direct-mode.md#refused-request-shapes).

### Cross-stream fence ordering

The native core's fast `Fence::wait` orders its spinning GPU wait after both
previous command passes and earlier kernels in the current concurrent pass.
CPU-stream work can depend on those earlier GPU producers before it signals
the wait. The ordering dependency is in the host encoder and leaves arithmetic,
collective order and command-buffer limits unchanged. Source:
[the pinned core fence implementation](https://github.com/Layr-Labs/mlx/blob/4e2455b0093cb63454fdc9d74914ed03e3777acc/mlx/backend/metal/fence.cpp).
The [component test](../developer/test.md#metal-cross-stream-fence-chains)
does not establish an installed distributed-model pass.

### Qwen27 tensor-parallel resident assistant

The Qwen3.5 9B's artifact ships the same dense one-layer inline head, so its tensor owner runs the same resident assistant (`QwenTensorParallelMTPPolicy.models`, `ClusterQwenTensorAssistantPolicy.runtimeModelIDs`): `QwenTensorParallelMTPInventory.Head` derives every expected head tensor from the row's configuration and `QwenTensorParallelMTPBudget` prices the row's own widths (the 27B's inventory fingerprint and quotes are unchanged). The 9B's READY carries the assistant without the 27B's media contract. The routed-expert rows' heads are expert layers this assistant does not load; those rows serve their request-owned lanes without speculation, and planning never asks them for an assistant.

For the exact registered Qwen3.8 27B artifact, normal cluster planning discovers the embedded assistant from the catalog manifest, capability identity and bounded inline header inspection. With `backend.mtp_mode` set to `auto` or `on`, `ClusterPlacementTensorAssistantSelection.readAutomatic` asks the native metadata helper for a complete depth-three cohort quote for a local cluster (a cluster served through Darkbloom: below). The returned inventory fingerprint becomes the saved bilateral policy; the provider does not infer it from a model name. Explicit `off`, the existing MTP kill switch, or an absent head retains the completely quoted ordinary TP owner. A malformed declared assistant refuses planning. This policy does not create a hand-off or phase-split deployment.

On a coordinator-formed pair the assistant serves only as the build declares it. Its verify windows are a computation the coordinator does not see: it qualifies `tensor_parallel_v1` placements by classes, cuts and mode, a pair's registration carries no speculation field, and the bundled tensor-parallel records of the 27B predate the assistant. The owner therefore declares a public assistant per artifact beside the public model declaration (`ClusterPublicModel.tensorAssistant`, a `ClusterPublicTensorAssistant`: depth, the inline head's inventory fingerprint, verification, the SHA-256 of its evidence report under `docs/reports/` and when it was qualified). This build declares Qwen3.8-27B's: depth three, admitted cohorts, the registered artifact's head inventory, the policy a local cluster plans by itself ([evidence](../reports/2026-11-05-qwen27-public-assistant.md): on one pair, the same requests decoded with the assistant's rounds and with plain steps gave identical greedy, sampled and tool answers). A release's facts give the model's serial-schedule tensor-parallel parity qualification the report's digest and instant (`ClusterRuntimeApprovalFacts.parityQualifications`), so the qualification a coordinator derives names the speculative decoding it covers; the one-chunk-lookahead qualification keeps the model's evidence, since the assistant needs serial prefill and those pairs decode plain.

1. A setup saved for coordinator pairing carries no assistant, or exactly the declared one (`ClusterConfiguration.validate`, refusal `ClusterConfiguration.tensorAssistantServesLocally`). The leader checks a coordinator's approval against this rule before any part stops (`ClusterApprovalAttachment.attachment` runs the setup's full validation), and the other Mac checks it again before it saves.
2. Under `auto` the guided setup plans a cluster served through Darkbloom with the declared assistant, or without one when none is declared (`ClusterPlacementTensorAssistantSelection.discoveryMode`, from the serving scope in `OnboardingLive.localPlanModels`). The quote is asked at the declared depth and verification, and the native helper must return exactly the declared policy, inventory included (`requireDiscoveredQuote`). When that quote is refused (a helper error or timeout, or another inventory), a cluster served through Darkbloom is planned with the ordinary target, as it was before the declaration, and the plan says why in one line (`ClusterSetupPlanning.assistantRefusedLine`, the plan's `speculationNote`); the line appears under the model on the screen, is kept with the adopted plan (`ClusterOnboardingLeadership.speculationNote`) and `darkbloom cluster status` prints it under how the cluster serves. A local cluster's refusal still stands. Explicit `on` plans the declared assistant the same way. Without a declaration, `on` plans a local cluster's assistant (depth three, admitted cohorts), the plan's public-traffic line says the pair is not offered (`ClusterPairOwnerServing.tensorAssistantNotOffered`), and the approval is refused as above.
3. The declared assistant's launch arguments (`--mtp-depth`, `--tp-mtp-inventory-sha256`, the verification) and its evidence digest are part of the model's resource policy (`DistributedInstalledNativeStart.resourcePolicySHA256`, see [cluster runtime facts](#cluster-runtime-facts-of-an-installed-app)). A release's facts, the coordinator's approval and every committed start under it therefore name the declared assistant; without a declaration the digest is unchanged. The digest follows the build's declaration for the artifact, not the setup: a pair planned without the assistant (`mtp_mode = "off"`) carries the same value. The assistant a pair loads is bound by both workers at LOAD, as on a local cluster.
4. Admitted-cohort verification (`admitted_target_cohort_v1`, the declared policy) verifies every eligible row of a step in one rectangle, as on a local cluster; a declared singleton verification (`singleton_ready_set_v1`) would speculate only for a step whose ready set is one request (`QwenTensorParallelNativeBatchExecutor.decodeRound`). Media rows, samplers that do not admit speculative verification and requested logprobs keep their target paths, as on a local cluster.
5. A pair slot whose ranks report the assistant in READY (`ClusterQwenTensorAssistantReady`) reports MTP as configured in its slot posture (`darkbloom status`, the `engine_v2_slot_posture` telemetry event), with the counts rank zero's runtime returned request by request (`ProviderLoop.publishClusterPairSlot`, `EngineV2Bridge.mtpStatusSnapshot`, `DistributedCBv2Engine.mtpTotalsSnapshot`). Any other pair keeps the disabled posture.

The evidence a declaration needs (the fixed greedy answers byte-identical with and without the assistant, concurrent answers equal to solo, sampled and logprob requests against plain tensor parallel) is recorded on a non-production pair; tiny paired-shard fixtures and the checks above do not establish it.

The assistant stays resident across admitted widths. Each request owns its history, assistant pages, target frontier and bounded accepted-token queue. Each row's round starts with its own B=1 assistant step over its own history (the step that also feeds its trusted history); the round's later steps run every row of a cohort through one assistant forward (`Qwen35InlineMTPAssistant.draftHiddens`, see [Batch-invariant tensor-parallel decode projections](#batch-invariant-tensor-parallel-decode-projections)). In a cohort, one head call per draft step chooses every row's proposal (`QwenTensorParallelMTPDecoder.stepBatch`; the SDK's `Qwen35InlineMTPAssistant.draftHidden`, `draftHiddens` and `recordDraft`): the rows' hidden states go through the vocabulary-sharded head together, and the cohort's draft step is one evaluation holding two collectives (rank zero's hidden rows, then the score exchange) in the same order on both ranks, instead of one evaluation and two collectives per row. Each row's choice equals its own call's: both collectives are element-wise, the head shard computes every row with the batch-invariant kernel (`QwenTensorParallelMTPProjection.exactRows`; with exact drafts off, each row as its own single-vector MLX product, `rowsAlone`, because one plain multi-row call would let MLX pick `qmv_wide` on Apple GPU family 15 and later and change rows), and the first maximum is taken per row. `QwenTensorParallelMTPHeadRowsTests` checks the head rows byte for byte for two to eight rows, and `QwenTensorParallelBatchMTPTransitionTests.batchedCohortDraftsMatchRowByRowDraftsWithOneHeadCallPerStep` checks tokens, MTP statistics and native state against row-by-row drafting (collective reductions per run: 577 to 401 at two rows, 1,633 to 401 at eight). A one-row round runs the same per-step functions with one row, so a request proposes the same tokens alone and in a cohort. Both ranks read every proposal from the same exchanged (maximum, index) pairs, so no proposal broadcast is needed. Eligible requests then share one captured target rectangle: `QwenTensorParallelMTPDecoder.stepBatch` verifies their seed and proposals, settles every row to its independently accepted prefix, and confirms the entire ordered cohort before publishing any result. Accepted suffixes consume the existing per-token credits without another native step. Request RNG and stopping remain independent.

Rows stay in one cohort (`QwenTensorParallelNativeBatchExecutor.cohortFrontiers`): when any row with an empty accepted queue starts a speculative round, every other row that still holds at most `depth` queued selections joins it from its own settled carry (`QwenTensorParallelMTPDecoder.settledFrontier`: the input and output allowance it would use once its queue drained, never past a stop token), and its queue then holds up to two settled rounds (`QwenTensorParallelAcceptedSelections.capacity`, 2 x depth + 1). Without it, rows that started a step apart verified alternately, one row per round, for as long as both ran: on the installed pair 1,677 of 1,863 capacity-2 rounds verified one row. A joined row runs the same round with the same per-row arithmetic it would run later, so every row's tokens and state stay byte-equal to its solo run (`QwenTensorParallelBatchMTPTransitionTests`: staggered rows, all-accept and rejecting heads, a row stopped while ahead). The cohort is still capped by the quoted maximum speculative width.

Both ranks hold the verified assistant. Rank zero's assistant hidden rows (one per drafting row) cross the sealed collective before either rank projects its real vocabulary shard. The head drafts greedily, so each rank reduces its shard's scores to (maximum, first global index) per row and one exchange of four values per row gives both ranks each complete row's first maximum (`QwenTensorParallelMTPProjection`); no full vocabulary row crosses the link, and the selected proposals are agreed before the next draft. Greedy verification rounds choose their target tokens the same way, from a (maximum, index, non-finite count) exchange per column (`QwenTensorParallelMTPDecoder.greedyChoices`): both ranks derive identical choices, so there is no logits gather and no second broadcast. Sampled rounds still gather complete rows for rank zero's sampler. Media, requested logprobs and history-dependent filters keep their existing target execution paths and remain admitted capabilities. They do not become eligible speculative rows merely because the assistant is resident. The ordinary rectangular target path and eligible speculative cohort can coexist in one owner.

Saved policy, admitted capacity and actual maximum speculative width must agree across metadata quotation, LOAD agreement and both workers' READY before the installed bridge is published. Cancellation and resource pressure become bilateral votes between completed native phases. A failed cohort publishes nothing and remains owned until checked retirement. Warm-prefix reuse carries compatible target and assistant state together; see [prefix ownership](prefix-cache.md#qwen27-tp-assistant-prefix-ownership).

These mechanisms and tiny paired-shard fixtures do not establish full-artifact numerical parity, RDMA behavior, sampled-output equivalence or throughput. Installed automatic selection, media coexistence, cancellation and full-artifact acceptance require their own recorded checks.

Code: `provider-swift/Sources/ProviderCore/Inference/Distributed/Placement/ClusterPlacementTensorAssistantSelection.swift` (`readAutomatic`), `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelMTPDecoder.swift` (`stepBatch`), `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/TensorParallel/QwenTensorParallelNativeBatchExecutor.swift` (`QwenTensorParallelNativeBatchExecutor`), and `libs/darkbloom-cluster/Sources/DarkbloomClusterProtocol/ClusterQwenTensorAssistantReady.swift` (`ClusterQwenTensorAssistantReady`).

### Acting as the leader before the claim is confirmed

Before the leading Mac acts as the leader (it reads both Macs to list the
models, adopts a setup, starts or stops the pair), `OnboardingLive.routed` waits
until its cluster service confirmed its claim: the other Mac accepted it, or the
claim's window (the lease's time-to-live, awake) passed with no answer
(`OnboardingLive.awaitConfirmedLeadership`, `ClusterControlNode.leadershipConfirmed`).
The wait is `leaseTTLSeconds + 10` (40 s), then a refusal. While the guided setup
reads both Macs, the wait is said once, when it begins
(`OnboardingLive.leadershipWaitLine`): "Waiting for this Mac's cluster service to
confirm it leads the pair: it hasn't heard from the other Mac yet (at most 40 s)".
A Mac whose claim is superseded steps down meanwhile, and the command is forwarded.

The service publishes how long confirmation takes with no member answering
(`ClusterServiceStatus.Control.confirmsInSeconds`, `ClusterControlNode.secondsUntilConfirmed`)
and whether the other Mac answers (`otherAnswering`), read only from a status
written within a third of the lease (`ClusterService.publishedLive(writtenWithin:)`:
every tick rewrites it, so an older one is from a stalled service or a full disk).
The window is at most the lease's 30 s, so it matters when it starts again during
the wait (the service woke from a stall, or a member answered and went silent):
the wait then moves its end to 2 s past it, at most to twice the fixed wait (80 s).
A refusal while the service says the other Mac doesn't answer is marked
(`ClusterOnboardingFailure.unconfirmedLeaderAlone`), and `cluster stop --service`
then stops this Mac's service alone, as `--local-only` does (`Cluster.Stop.finishStop`).
`DARKBLOOM_CLUSTER_LEADERSHIP_WINDOW_WAIT=0` and
`DARKBLOOM_CLUSTER_STOP_ALONE_UNCONFIRMED=0` restore the fixed wait and the refusal
(`ClusterUnconfirmedLeadership`).

### Planned cluster stop ordering

`OnboardingLive.localStop` saves stopped intent, then waits up to 300 seconds for
the leader's exact recorded part to retire before asking the follower to stop.
`ClusterService.stopLocalPart` reuses PID/start-time custody and cooperative
SIGTERM recovery; a live service must also publish stopped intent and no running
child. A replacement process, an unreadable publication, or an expired wait is
not a release proof. No force kill is added. Background member reconciliation
also waits while the leader still owns a running part.

This ordering lets the leader send native shutdown commands over the live pair
before the follower ends its owner stream. Local retirement failure and missing
peer acknowledgement remain failures with stopped intent retained. The CLI
keeps its login service on a local retirement failure so bounded
recovery/reconciliation can continue. After a completed local retirement, a peer
that does not answer (`ClusterOnboardingFailure.otherMacUnanswered`, set only by
`localStop`) no longer keeps `cluster stop --service` from removing this Mac's
service: the command says the other Mac was not asked to stop. Model-change and
update callers still refuse to continue on either failure. The control leader's
automatic steps that stop the pair only to start it again (the re-plan after an
update, `ClusterService.replanAfterUpdate`, and a change of cluster approval,
`ClusterService.stopForApprovalChange`) then put the saved start back and drop
the stop token (`ClusterService.restoreStart`), under the command lock: both
steps act only while the start is saved, so stopped intent retained there would
leave the pair stopped on both Macs until a person started it. A failed restart
after an approval change puts it back too (`restartAfterApprovalChange`). Both
steps also act only on a claim the other Mac confirmed
(`ClusterService.leadershipConfirmed`), as forwarded commands do, checked again
once they hold the command lock. The restore never undoes an owner's stop: every
stop of the pair holds that lock, `ClusterService.releaseForSingleMac` too, and a
step that waited for it stops and starts the pair only while the start is still
saved (the re-plan reads it again; the approval change decides again). An
approval change that would stop a serving pair waits while the other Mac
doesn't answer its status, since every change is sent to it.
A forwarded stop allows 330 seconds for the local retirement and peer command.

Sources: `provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterOnboardingLive.swift`
(`OnboardingLive.localStop`),
`provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterService.swift`
(`ClusterService.stopLocalPart`, `syncMembers`, `checkForUpdate`, `checkApproval`, `releaseForSingleMac`),
`provider-swift/Sources/ProviderCore/Inference/Distributed/Onboarding/ClusterService+RestartingStop.swift`
(`ClusterService.replanAfterUpdate`, `stopForApprovalChange`, `restartAfterApprovalChange`, `restoreStart`), and
`provider-swift/Sources/darkbloom/ClusterServiceCommand.swift` (`Cluster.Stop.finishStop`).

A live service acknowledges planned local stop only through a fresh private supervision-cycle publication (`service-supervision.json`) with its current PID and idle state. Ordinary status writes cannot acknowledge an in-flight child start; the stop waits boundedly for the actual supervisor to finish that start and retire it before peer stop.

A local-only optional `ClusterSetupRecord.stopDrain` token is written atomically with serving=false. During that token’s lifetime, controlTick and final sendLease derive both remote running and serving from the same record, preserving the prior peer intent while the local supervisor drains. A matching stop-token supervision cycle may clear it only after no local child/leftover and no outbound lease remains in flight. New leases then reread stopped intent. Handover and background serve/stop synchronization wait; background mutation also holds command custody and rereads current intent. Normal wire fields and lease deadlines are unchanged.

The supervision cycle that clears the token also publishes `service-status.json` with `child.running = false`, and it writes that file first. A `darkbloom cluster stop` that starts at that moment (for example, a retry after a local timeout) can meet the service's record write. The stop's record write waits up to 2 seconds for the record lock, so it does not fail with "could not save the stop request". The service makes its write while it holds the service lock, so it tries the record lock once and tries again on its next cycle.

### Qwen27 capacity changes preserve request arithmetic

The authenticated Qwen3.8 27B tensor-parallel owner uses CBv2 request-owned attention and recurrent history at capacity one and at wider capacities. A singleton adapter keeps the existing one-token worker credit while executing the same native batch driver; its completion is constructed only after both ranks confirm retirement. Native metadata quotations charge the full singleton CBv2 state, workspace, collectives and prefix allowance, including the selected assistant policy. Within that charge a paged lane's pages are reserved as the request grows ([native context](#qwen27-tensor-parallel-native-context)). Other model families and unkeyed singleton probes retain their existing execution paths. See `QwenTensorParallelBatchSettings`, `QwenTensorParallelResidentRuntime+Singleton.swift`, `QwenTensorParallelBatchBudget` and `ClusterPlacementTensorBatchBudget` under `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/`.

Automatic capacity-only replacements retain the current ordered tensor shares for this exact model. The planner still checks the complete simultaneous LOAD and request reservation against current memory; if the existing partition cannot widen, it keeps serving at its current capacity. `DistributedAutomaticBatchPlanner`, `ClusterPlacementFlow` and `ClusterAutomaticSetupHandoff` enforce this restriction; the ordinary initial planner still selects the partition. Installed exact-output comparison across the actual replacement remains a separate acceptance gate.

Because the retained split binds every later capacity, initial automatic placement also reads the owner's two-lane quote (`ClusterPlacementTensorAssistantSelection.readAutomatic` with `lanes: 2`) and passes it as `tensorParallelWideningQuote`. `ClusterPlacementPlanner` then keeps only the splits whose two-lane replacement could load beside the running owner on every rank now (owner weights plus the replacement's need within the rank's admissible memory); when no split qualifies, every split stays, and the live replacement gate remains authoritative. The singleton quote prices the native profile's complete request envelope and covers the served or planned reference request (`ClusterPlacementRequestScope.applyCovering`) instead of replacing it. When an automatically discovered embedded assistant cannot be placed with its complete reservation, onboarding plans the ordinary request-owned target instead and says so (`ClusterSetupPlanning.assistantOrTarget`); an explicitly requested assistant keeps its refusal.

The resident assistant's trusted history is bounded the same way. `Qwen35InlineMTPAssistant.historyFlushRows` (512 for the tensor-parallel owner, `QwenTensorParallelMTPPolicy.historyFlushRows`) makes the first draft move leading trusted rows into the head's paged K/V in evaluated 512-row blocks, and an ordinary decode stretch moves its whole backlog once it reaches the bound (`flushTrustedHistory`). Prefill moves the same leading blocks earlier: once past any prompt-prefix checkpoint (whose capture still holds the unflushed history up to its frontier), `QwenTensorParallelMTPDecoder.prefill` moves the leading complete 512-row blocks into head K/V as the prompt is observed (`Qwen35InlineMTPAssistant.flushCompleteHistoryBlocks`). These are exactly the blocks, in the same order and shapes, that the first draft would flush first, so every proposal is unchanged (`QwenTensorParallelMTPSessionTests.promptHistoryFlushesKeepDraftsAndBoundTheBacklog`; a 67-token prompt in 8-row blocks peaks at 6 queued rows instead of 66). `QwenTensorParallelMTPBudget` therefore prices one block plus the proposal row instead of a whole-context FP32 rectangle, the prompt's trusted rows only up to the larger of the checkpoint frontier and one block plus one prompt frame, and at most one bound of one-token roots. A captured verify window writes its columns into the row's own pages and rolls back by moving the frontier (`PagedSequenceKV.rollback` releases whole pages); its attention reads the pages in place (the multi-query paged kernel, or one fused paged decode per column), so it gathers no history. The window supplement is therefore partial-page replacements and segment slack only: `QwenTensorParallelMTPSessionTests.capturedWindowsAllocateNoSecondHistory` measures a four-column window over an 8K paged history at about 2.3 MB across both ranks. At the 64K Qwen27 profile, the whole-model bound for one speculating request fell from about 66 GiB to 22 GiB, and for two from 96 GiB to 36 GiB; the rank ledger below then charges each rank only its own share.

The leader reads its rank-0 session through `ClusterStatusCodec`. The saved setup's `ClusterStatusBinding` carries the speculation the session itself derives (`DistributedInstalledSpeculation(configuration:capability:)`), and the codec compares the session's report with it. A pair serving the resident assistant therefore reads as ready. Deriving it from the generation mode alone, which names no head for tensor parallel, rejected every MTP-serving status as stale, so automatic setup never finished. At capacity one, a request the owner cannot reserve is refused alone as `capacity` or `deadline`, as the lane path names it, never as `unsupported`. The resident owner's live memory gate (`QwenDenseStageLoadWatch`, checked every 250 ms while serving) withdraws file cache from admissible memory once more than 512 MiB was compressed or 64 MiB swapped out since its baseline sample. A drained batch scope restarts that window (`restartWindow`), so the next admission's first sample is the baseline. Measured from the first sample of an owner that serves for hours, ordinary background compression on a busy Mac eventually refused every later request even with tens of GiB of file cache available. The limits themselves are unchanged.

Each tensor-parallel rank reserves only the request state it holds (`QwenTensorParallelRankLedger`). That is its own KV heads with the query heads that read them, its own linear-attention key and value heads, and its own rows or input columns of the fused projections and FP32 projection constants, exactly as `QwenTensorParallelPlan` cuts them for its split. The replicated assistant, hidden-width buffers and logits gathered to the whole vocabulary stay whole on both ranks. LOAD, the singleton assistant reservation and every lane reservation derive the rank's figure. `tensor-batch-scope` quotes both ranks of the equal split and of every supported unequal split (`ClusterPlacementTensorRankQuote`); the whole-model allowance remains the bound either rank stays under. Under a quoted split the planner charges each rank its own figure and its share of every lane's state, not the whole-model every-rank charge. Widening is previewed while the running owner still serves; only that owner's resident weights are credited back, and only to a replacement with the same split ([automatic batching](#automatic-local-cluster-batching)). Onboarding still keeps a split for a later widening only when, on each rank, the running owner's weights and its own request reservation, plus the widened load's need, fit what that Mac admits now. At the 64K Qwen27 profile (32K prompt and 32K output tokens per request) with the resident assistant, one request reserves 6.5 GiB on a rank holding one of four KV heads and 15.7 GiB on one holding three. Two requests reserve 9.7 and 22.6 GiB, and 16.1 GiB each at an equal split; four and eight requests reserve 25.7 and 45.5 GiB each at an equal split. Before the shared gather bank, per-row cohort state and prompt-time history flush these were 7.8 and 17.1 GiB, 13.7 and 29.1 GiB, 21.4 GiB, and 40.5 and 86.0 GiB. Installed at a 1:2 split, a 32K-token request grew 2.4 GiB on the one-head rank and 5.6 GiB on the three-head rank. On a busy 128 GB Mac admitting about 50 GiB, only splits that give it the smaller share can widen with the assistant, and onboarding now places one of those.

Concurrent speculative requests verify their draft windows in one target forward, and each request must emit exactly the tokens it emits alone. MLX picks a quantized matmul kernel from the product's total row count. Up to the device's vector limit (`get_qmv_batch_limit`: 12 rows at Qwen27's widths on the M3 Ultra, 13 on the M5 Max) a product runs `qmv_wide`; at or beyond it, split-K QMM, with a different reduction order. One request's three-column window is 3 rows; four requests' windows in one product are 12, so on the M3 they took the other kernel. In an installed run before this change, 5 of 30 concurrent requests, all in waves with four-request cohorts, chose a different near-tie token. `QwenTensorParallelTargetWindow.beginBatch` therefore runs the batched verify forward under `Qwen35BatchDecodeScope.verifyRows`. Every projection computes each request's `[1, S, H]` rows as that request's own window would, the row-parallel projections concatenate those partials into one collective per projection (two per dense layer), and the LM head follows the same rule. Below the vector limit, `qmv_wide` (and `qmv` before Apple GPU family 15) computes each vector the same way at any vector count: its tile size only decides which vectors share a weight read. So requests share a quantized call while their windows' total rows stay below the limit (`Qwen35QuantizedVectorLimit`, which mirrors `get_qmv_batch_limit` for the device MLX reads, including `MLX_METAL_GPU_ARCH`). At Qwen27's widths with depth 3 that is two four-column windows per call on the M3 Ultra and three on the M5 Max. `qmv_wide` still reads the weights once per tile of up to five vectors, so sharing saves launches and some weight reads rather than whole passes; the installed round profile (`darkbloom-tp-mtp-profile-v1`, c35) still shows about 44 ms of verify time per additional row. Only exact base `QuantizedLinear` modules in affine mode on the GPU share calls; the CPU, other quantizers, overridden forwards and MLX's 64/128-wide quad kernel keep one call per row. `QwenTensorParallelBatchMTPWindowTests.sharedWindowCallsKeepEveryRowsQuantizedArithmetic` checks the shared calls byte for byte against each row's own call at Qwen27's projection shapes. Attention and the recurrent layers were already per-request, so only the projection row count changed between alone and together. `QwenTensorParallelBatchMTPWindowTests.everyRectangleRowEqualsItsOwnSingleRequestWindowBitwise` compares every row of eight-request rectangles with its own window, byte for byte, on both ranks. The agreement carries `verify-rows=single-window-v1`.

Where it measured faster and byte-equal, a cohort's verify rows go through one kernel instead of MLX's own calls (`Qwen35WideQuantizedKernel`, a port of `qmv_wide_impl`): each vector keeps `qmv_wide`'s lanes, sub-chunk sums and shuffle ladder, but up to eight vectors (two four-column windows) share a weight read instead of five, and a thread may carry two output rows so each input value is converted once for both. The layout follows the GPU family (`Qwen35WideQuantizedKernel.layout`). On the M5 Max (family 17), one row a thread for bfloat16 and float32 inputs, up to 20% faster than MLX's calls. On the M3 Ultra (family 15), two rows a thread for the row-parallel float32 partials, 1.5-2.1x faster, while its bfloat16 projections keep MLX's calls, which measured as fast or faster; one row a thread was up to 1.6x slower there. Other families keep MLX's calls. The figures come from `QwenTensorParallelVerifyBenchTests` (opt-in) on each Mac with Qwen27's shard shapes, and `QwenTensorParallelBatchMTPWindowTests.wideKernelRowsEqualEachRowsOwnWindowCall` checks both layouts byte for byte against each row's own call on whichever GPU runs it.


## Qwen forced-call thinking

Forced required/named calls on qwen3_5 and qwen3_5_moe retain the resolved thinking setting. Nested reasoning.enabled takes precedence over enable_thinking and effort. The family tool parser and its accepted XML override classify reasoning before validating the call; a complete trailing call at a natural stop uses the existing promotion rule.

The [rollout switch](../reference/configuration.md#qwen-forced-call-thinking) defaults off.
CPU parser fixtures do not establish full-model output quality or GPU performance.


## GPT-OSS commentary content

GPT-OSS streams using the Harmony reasoning parser normalize recipientless assistant commentary to the answer channel before tool extraction and reasoning parsing. This keeps the preamble as content for both streamed and collected responses. Recipients before or after the channel marker remain tool calls; header context is bounded and message bodies are not promoted.

It is on by default; its [kill switch](../reference/configuration.md#gpt-oss-commentary-content), `DARKBLOOM_GPTOSS_COMMENTARY_CONTENT=0`, restores 0.10.12, where the preamble is dropped.
CPU parser fixtures do not establish full-model output quality or GPU performance.


## Qwen stray thinking-close markers

Qwen native channel splitting absorbs complete stray </think> markers outside thoughts. A closed-thought prompt also selects native splitting for Qwen streams that had none (no tools, or a Qwen type outside the reasoning-before-tools split); Qwen3-VL keeps its route, since its bare Instruct tail is a synthetic content seed rather than a closed thought. Legacy media installs the family tool handler with that route so literal argument markers stay protected. Partial markers at end of stream remain literal. Unknown/open prompt states retain the existing media route; existing native routes remain selected as before.

It is on by default for the Qwen types; its [kill switch](../reference/configuration.md#qwen-stray-thinking-close-markers), `DARKBLOOM_QWEN_ABSORB_STRAY_THINK_CLOSE=0`, restores 0.10.12, where the close stays literal.
CPU parser fixtures do not establish full-model output quality or GPU performance.
