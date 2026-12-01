<!--
> Last updated: 2026-11-30

The GitHub release notes of provider v0.10.20 (scripts/provider_release_notes.py publishes this file).
This comment holds the docs freshness stamp; GitHub does not show it.
-->

A connection fix for long requests, Inkling 2 tool-call fixes and faster Inkling 2 Mini decoding for some requests. Update with `darkbloom update`.

## Upgrade notes

- A long-running request no longer drops the provider's connection to Darkbloom, and Inkling 2 tool calls that use
  `arguments` (the OpenAI key) instead of `args` are read as tool calls. Inkling 2 Mini can answer thinking-off
  requests without tools, images or logprobs at once when the coordinator asks; no coordinator asks yet, so these requests behave as in 0.10.19.
- Inkling 2 Mini can now draft ahead (speculative decoding) on requests that set `logit_bias`, and a batch of
  Inkling 2 Mini requests picks its drafting depth from all its rows together, instead of drafting only as deep as
  its shallowest row.
- After a model unloads, the models that stay no longer drop below the memory they need to serve a request when the
  budget allows. A new `[backend] regrow_idle_unload` setting, off by default, lets the provider unload an idle model
  instead when memory runs short. A model left with too little memory to serve a request now advertises no capacity
  and turns new requests away with a retryable answer.
- Inkling 2 has two new limits, both off by default. Set `DARKBLOOM_INKLING_THOUGHT_BUDGET` to a positive number of
  tokens to cap how long an Inkling 2 request may think before it answers; the answer itself is then capped at 8,192
  tokens. Set `DARKBLOOM_INKLING_MAX_TOKENS_CAP` to a positive number of tokens to lower an Inkling 2 request's
  `max_tokens` to that number when it asks for more or names none, so more long requests fit in memory at once; a reply
  that would run past it ends with `finish_reason` `length`.
- Security hardening.
- **Pairs:** both Macs of a pair must run the same version; a pair on 0.10.19 updates itself. `darkbloom update
  --rollback` puts back 0.10.19. If you roll one Mac of a pair back to an earlier version and then forward again,
  `darkbloom cluster` may report that the saved pair approval differs. If it does, approve the pair again.

## For operators: turning a change off

Set the variable before `darkbloom start`, then restart; the installed service keeps it.

| Variable | What it restores |
|---|---|
| `DARKBLOOM_MTP_LOGIT_BIAS_ROWS=0` | Inkling 2 Mini requests that set `logit_bias` don't draft ahead |
| `DARKBLOOM_CBV2_MTP_BATCH_DEPTH=0` | A batch of Inkling 2 Mini requests drafts only as deep as its shallowest row, as in 0.10.19 |
| `DARKBLOOM_INKLING_THINKING_OFF_ANSWER_PREFILL=0` | Inkling 2 Mini thinking-off requests never answer at once on this Mac, whatever the coordinator asks |

## Known limits

- With both new keys unset, Inkling 2 replies were not shown to be byte-for-byte identical to a build without them: in a 36-prompt comparison one reply differed, late in a long reasoning trace (after about 4,000 tokens of reasoning), with the same finish reason. That is within the run-to-run variation measured for a single build, where one of 37 replies differed in the same way.

The full technical changelog is in [CHANGELOG.md](https://github.com/Layr-Labs/d-inference/blob/v0.10.20/CHANGELOG.md).
