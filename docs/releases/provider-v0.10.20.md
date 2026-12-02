<!--
> Last updated: 2026-12-02

The GitHub release notes of provider v0.10.20 (scripts/provider_release_notes.py publishes this file).
This comment holds the docs freshness stamp; GitHub does not show it.
-->

A connection fix for long requests, Inkling 2 Mini answering and tool-call changes, Gemma 4 tool-call checks and decoding while a long prompt arrives, a memory-regrow fix, clearer status and support reports, and update, attestation and local-API hardening. Update with `darkbloom update`.

## Upgrade notes

- **Connection.** A long-running request no longer drops the provider's connection to Darkbloom. The provider keeps
  reading its connection while it handles a message, and waits 20 seconds without any sign of life (6 before) before
  it declares the connection dead.
- **Inkling 2 Mini, on by default:**
  - A thinking-off request answers at once: the reply streams as content from its first token instead of after a
    withheld thought. This includes requests with `tool_choice` `auto` tools, whose reply can still be a tool call.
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
- **Memory.** After a model unloads, the models that stay no longer drop below the memory they need to serve a
  request when the budget allows. A model left below the 1 GiB minimum now advertises no capacity and turns new
  requests away with a retryable answer.
- **New settings, off or unchanged by default:** `DARKBLOOM_INKLING_THOUGHT_BUDGET` and
  `DARKBLOOM_INKLING_MAX_TOKENS_CAP` (Inkling 2 thought budget and `max_tokens` cap, both off),
  `DARKBLOOM_PREFIX_CHECKPOINT_STRIDE` (which prefill chunk boundaries take a prefix checkpoint; `all`, unchanged),
  and `[backend] regrow_idle_unload` (off; see Known issues).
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
| `DARKBLOOM_INKLING_TOOL_HEARTBEAT_HOLD=0` | Inkling 2 Mini tool requests send their empty first answer delta at once, as in 0.10.19 |
| `DARKBLOOM_INKLING_AUTO_CALL_CHECK=0` | Inkling 2 Mini `auto` tool calls are returned as generated, as in 0.10.19 |
| `DARKBLOOM_MTP_LOGIT_BIAS_ROWS=0` | Inkling 2 Mini requests that set `logit_bias` don't draft ahead |
| `DARKBLOOM_CBV2_MTP_BATCH_DEPTH=0` | A batch drafts only as deep as its shallowest row, as in 0.10.19 (Inkling 2 Mini; Nemotron Super with depth `auto`) |
| `DARKBLOOM_INKLING2_MTP_CB_OPS=0` | Inkling 2 Mini drafting rounds use MLX's default command buffers, as in 0.10.19 |
| `DARKBLOOM_GEMMA_AUTO_CALL_CHECK=0` | Gemma 4 `auto` tool calls stream as they are written and are returned unchecked, as in 0.10.19 |
| `DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS=0` | Gemma 4 runs no generate-only steps between the chunks of an arriving prompt |
| `DARKBLOOM_SUB_FLOOR_REFUSAL=0` | A model below the 1 GiB minimum keeps its capacity and serves, as in 0.10.19 |

## Known issues

- Don't enable `[backend] regrow_idle_unload` in 0.10.20 (default off). Survivors can briefly exceed the memory budget
  while an idle model unloads; fixed next release.

The full technical changelog is in [CHANGELOG.md](https://github.com/Layr-Labs/d-inference/blob/v0.10.20/CHANGELOG.md).
