<!--
> Last updated: 2026-12-02

The GitHub release notes of provider v0.10.20 (scripts/provider_release_notes.py publishes this file).
This comment holds the docs freshness stamp; GitHub does not show it.
-->

A connection fix for long requests, Inkling 2 Mini answering and tool-call changes, Gemma 4 tool-call checks and decoding while a long prompt arrives, short prompts admitted beside a long prefill, sealed response terminal fields, memory-regrow fixes, clearer status and support reports, and update, attestation and local-API hardening. Update with `darkbloom update`.

## Required order

This release requires a coordinator that reads sealed terminal fields (darkbloom-platform #2299; on production its hotfix #2361 carries the same behaviour). Deploy it to the production coordinator 0.10.20 providers connect to (api.darkbloom.dev) before the v0.10.20 tag is pushed; the tag run registers 0.10.20 as latest and the fleet updates from it. Never roll a coordinator back below that once 0.10.20 providers connect.

## Upgrade notes

- **Connection.** A long-running request no longer drops the provider's connection to Darkbloom. The provider keeps
  reading its connection while it handles a message, and waits 20 seconds without any sign of life (6 before) before
  it declares the connection dead.
- **Inkling 2 Mini, on by default:**
  - A thinking-off request answers at once: the reply streams as content from its first token instead of after a
    withheld thought. This includes requests with `tool_choice` `auto` tools, whose reply can still be a tool call.
  - A thinking-off request that forces a call (`tool_choice` `required` or a named function), with no images and no
    `logprobs`, writes the call from its first message instead of after a withheld thought; the call is framed and
    checked as before. Measured on an M5 Ultra (50 requests a side): first token 613 ms instead of 1,107 ms.
  - A request that declines its reasoning (`reasoning.exclude: true` or `include_reasoning: false`) is served as
    thinking off and answers at once; its profile reports `reasoning_declined`. Measured on an M5 Ultra (50 requests a
    side): first content 88 ms instead of 383 ms.
  - With `logprobs` on, a request returns entries only for the answer's tokens, in every reasoning mode, streamed or
    not, so `logprobs.content` joins to `content`; a request whose reasoning was returned used to get entries for its
    thought and message markers too.
  - A tool request holds its empty first answer delta until the first call or answer byte, and an `auto` call is
    checked like a `strict` one until the response starts. A call the provider refuses before then leaves nothing
    sent, so Darkbloom can retry the request on another Mac.
  - A tool call that uses `arguments` (the OpenAI key) instead of `args` is read as the tool call. A call frame that
    still does not parse is reported as the model's error (422, `tool_noncompliance`), not the Mac's.
  - A request that sets `logit_bias` now drafts ahead (speculative decoding), and a batch picks its drafting depth
    from all its rows together. Under the default exact acceptance, output is unchanged.
  - Drafting (MTP) rounds commit their GPU command buffers by operation count, as plain decode steps already did.
    Tokens are unaffected.
- **Gemma 4.** An `auto` tool call whose arguments break the tool's declared schema (a missing required argument, an
  undeclared one, or a value of the wrong type) is now refused before anything of the response is sent, so Darkbloom
  retries the request on another Mac. To make that possible, Gemma 4's `auto` calls arrive whole when generation ends
  instead of streaming while they are written. A request that is already generating no longer waits a whole prompt
  chunk for each chunk of a newly arriving prompt: two generate-only steps run after each chunk. The arriving request's first token comes slightly
  later; a request served alone is unaffected. Coupled drafting for Gemma 4 is new and off unless set
  (`DARKBLOOM_GEMMA4_MTP_COUPLED=1`).
- **Short prompts beside a long prefill, on by default.** A text prompt that finishes in one step is admitted while a
  long prompt is mid-prefill, so a short request's first token no longer waits for every chunk of the long prompt.
  Media requests and engines on a fixed prefill chunk grid are unchanged. When a short prompt shares a step with a
  long one, both prefill in one forward, so greedy output can differ at near-ties from a run where they prefilled
  apart, the same kind of variation arrival timing already causes; sampled output keeps its distribution. On Gemma 4
  (M5 Ultra), a short prompt sent 2 s into a ~35K-token prefill got its first token at 0.80 s instead of 4.26 s; the
  long prompt's came 1.6 % later.
- **Sealed terminal fields.** The provider sends a response's finish reason, matched stop sequence, response hash and
  signature only inside the sealed usage, never as clear copies on `inference_complete`, and registers with
  `terminal_fields_sealed: 1`. A usage that cannot be sealed ends the request with `encryption_failure`, and the
  request is not counted as served. A request with a stop string longer than 4096 UTF-8 bytes is refused before
  acceptance with `invalid_request` (400). The clear profile reports a stop-sequence finish as `stop`. See Required
  order above.
- **Blind requests (inert).** Support for requests sealed by the client and relayed unopened, with signed usage, is
  built in, but no build pins a coordinator key for them yet, so no provider registers `blind_protocol` and none is
  served.
- **Memory.** After a model unloads, the models that stay no longer drop below the memory they need to serve a
  request when the budget allows. A model left below the 1 GiB minimum now advertises no capacity and turns new
  requests away with a retryable answer. With `[backend] regrow_idle_unload` on (default off), a regrow that unloads
  an idle model shrinks the models that stay before that model's memory is released and grows none of them until it
  is gone, and unloads no more idle models than it needs.
- **Sampling and prefix cache, on by default.** A sampled request whose `top_k` is at most 1,024 sorts only its
  `top_k` candidates at each sampled position instead of the whole vocabulary; tokens are the full sort's, except
  where a token sits exactly on the `top_p` or `min_p` edge or ties the k-th logit. And a request that declares tools
  or already holds an assistant or tool turn now writes the prefix checkpoints its conversation's next turn can
  restore, where before a prompt no other request shared wrote none; a first plain chat message still writes none,
  and the writes come out of the novel share of the daily write budget.
- **New settings, off or unchanged by default:**
  - Inkling 2 Mini: `DARKBLOOM_INKLING_THOUGHT_BUDGET` and `DARKBLOOM_INKLING_MAX_TOKENS_CAP` (thought budget and
    `max_tokens` cap); `DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR` (`auto` calls sampled under their declarations);
    `DARKBLOOM_INKLING_AUTO_CALL_RETRY` (a refused `auto` call served once more on the same Mac);
    `DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS` (drafting rounds of several requests without padding). All off.
  - Drafting: `DARKBLOOM_GEMMA4_MTP_COUPLED` (Gemma 4 coupled drafting, off); `DARKBLOOM_GEMMA4_CB_OPS` (Gemma 4
    operations per decode command buffer, 100, unchanged).
  - Prefix cache: `DARKBLOOM_PREFIX_CHECKPOINT_STRIDE` (which prefill chunk boundaries take a prefix checkpoint;
    `all`, unchanged).
  - `[backend] regrow_idle_unload` (off).
- **Status, reports and diagnostics.** `darkbloom status` says why an advertised model is not warm and when it last
  unloaded. `darkbloom status` and `darkbloom doctor` say in words why work isn't routed to a provider running off the
  internal disk. An Autopilot start that refuses names the models it could not validate. `darkbloom models catalog`
  names the build a model name serves now. `darkbloom report` adds a residency line (advertised, selected and warm
  models, latest unloads) and, after a crash that was not a memory kill, a redacted crash summary; the next start logs
  that one is available. The watchdog restarts a provider one to two minutes after a confirmed unexpected exit, instead
  of after the 5-minute grace; a crash loop keeps the 5-minute window. The CLI and docs now say that Always Ready turns
  off the idle timeout only: memory and model-slot limits still apply.
- **Cluster.** Setup prepares its managed model folder before planning, so a fresh Mac can reach the model download
  list, and explains how to retry when the selected external drive is not mounted. When no Thunderbolt RDMA port is
  active, setup says which port the cable goes in on a Mac Studio or Mac mini.
- **Release builds and the local API without a key.** A release binary ignores the debug-only
  `DARKBLOOM_DEBUG_LOCAL_ERRORS` and `DARKBLOOM_DESKTOP_ATTACH_ONLY`, and refuses to start while a test-only SSD
  prefix-cache variable (`DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL`, `DARKBLOOM_PREFIX_CACHE_TEST_ROOT`,
  `DARKBLOOM_PREFIX_CACHE_TEST_PERSISTENT_KEY`) is set; `doctor`, `verify`, `status`, `logs`, `--version` and help
  still run. With `--no-auth`, the local API needs a loopback `--bind` (`127.0.0.1`, `::1` or `localhost`), sends no
  wildcard CORS headers, and answers `403` to a non-loopback `Host` or `Origin` and to `Sec-Fetch-Site: cross-site`.
  So under `--no-auth` a container reaching the Mac as `host.docker.internal` (such as Open WebUI), or a page on
  another local origin, now gets `403`: give it the local API key instead. A media error no longer echoes the
  request's URI.
- **Upgrade notes for `--no-auth`.** An existing `--local-endpoint` service with `--no-auth` on a non-loopback bind
  keeps serving Darkbloom after the update and refuses only its local HTTP API until `--no-auth` is removed or the
  bind is loopback. An Only me service with `--no-auth` on a non-loopback bind keeps running but serves on
  `127.0.0.1` only and says so in its log; to serve other machines, set it up again with a key
  (`darkbloom start --local --bind <address>`). A new `--no-auth` setup on a non-loopback address is refused, and
  `darkbloom update` and `darkbloom restart` refuse such a change before draining.
- **Updates and attestation.** The updater refuses a release archive larger than 4 GiB: a declared larger size is not
  downloaded, and a download stops and is deleted as soon as it passes 4 GiB. Attestation challenges are answered only
  in the coordinator's exact formats.
- **Pairs:** both Macs of a pair must run the same version; a pair on 0.10.19 updates itself. `darkbloom update
  --rollback` puts back 0.10.19. If you roll one Mac of a pair back to an earlier version and then forward again,
  `darkbloom cluster` may report that the saved pair approval differs. If it does, approve the pair again.

## For operators: turning a change off

Set the variable before `darkbloom start`, then restart; the installed service keeps it.

| Variable | What it restores |
|---|---|
| `DARKBLOOM_INKLING_THINKING_OFF_ANSWER_PREFILL=0` | Inkling 2 Mini thinking-off requests, with and without tools, think first and answer after the withheld thought, as in 0.10.19 |
| `DARKBLOOM_INKLING_THINKING_OFF_TOOLS_ANSWER_PREFILL=0` | Only thinking-off requests with `auto` tools think first; requests without tools still answer at once |
| `DARKBLOOM_INKLING_THINKING_OFF_FORCED_CALL_PREFILL=0` | Inkling 2 Mini thinking-off forced calls come after a withheld thought, as in 0.10.19 |
| `DARKBLOOM_INKLING_DECLINED_REASONING_ANSWER_PREFILL=0` | An Inkling 2 Mini request that declines its reasoning is served as it asked |
| `DARKBLOOM_INKLING_TOOL_HEARTBEAT_HOLD=0` | Inkling 2 Mini tool requests send their empty first answer delta at once, as in 0.10.19 |
| `DARKBLOOM_INKLING_AUTO_CALL_CHECK=0` | Inkling 2 Mini `auto` tool calls are returned as generated, as in 0.10.19 |
| `DARKBLOOM_MTP_LOGIT_BIAS_ROWS=0` | Inkling 2 Mini requests that set `logit_bias` don't draft ahead |
| `DARKBLOOM_CBV2_MTP_BATCH_DEPTH=0` | A batch drafts only as deep as its shallowest row, as in 0.10.19 (Inkling 2 Mini; Nemotron Super with depth `auto`) |
| `DARKBLOOM_INKLING2_MTP_CB_OPS=0` | Inkling 2 Mini drafting rounds use MLX's default command buffers, as in 0.10.19 |
| `DARKBLOOM_GEMMA_AUTO_CALL_CHECK=0` | Gemma 4 `auto` tool calls stream as they are written and are returned unchecked, as in 0.10.19 |
| `DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS=0` | Gemma 4 runs no generate-only steps between the chunks of an arriving prompt |
| `DARKBLOOM_CBV2_FINISHING_PROMPT_LANE=0` | A short prompt waits for every chunk of a long prompt's prefill, as in 0.10.19 |
| `DARKBLOOM_CBV2_TOPK_FIRST=0` | A sampled request sorts the whole vocabulary at each sampled position, as in 0.10.19 |
| `DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES=0` | A prompt no other request shared writes no complete prefix checkpoint, as in 0.10.19 |
| `DARKBLOOM_SUB_FLOOR_REFUSAL=0` | A model below the 1 GiB minimum keeps its capacity and serves, as in 0.10.19 |

The full technical changelog is in [CHANGELOG.md](https://github.com/Layr-Labs/d-inference/blob/v0.10.20/CHANGELOG.md).
