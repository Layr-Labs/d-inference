<!--
> Last updated: 2026-12-09

The GitHub release notes of provider v0.10.25 (scripts/provider_release_notes.py publishes this file).
This comment holds the docs freshness stamp; GitHub does not show it.
-->

This release reads a Mac's serial number the same way in every language, says in the Autopilot start prompt that
Autopilot downloads models, makes Qwen4-35B-A3B answer at once when a request asks for logprobs without a thinking
control, and stops a busy Mac from refusing requests at a collapsed prefill rate right after a model loads. A model you download yourself now joins Autopilot without a restart.

## Before you update

- **Nothing to do.** Keys, caches and pairs carry over from 0.10.24 unchanged. `darkbloom update --rollback` puts back
  0.10.24 on a Mac that updated from it.
- **A Mac still held on 0.10.23 needs one restart.** 0.10.23 looks for a newer release only when it starts, so a Mac it
  holds takes 0.10.25 at its next start (`darkbloom restart`, or a restart of the Mac).

## What changed

- **The serial number is read in every language.** When `ioreg` gives no serial number, the provider now reads it from
  `system_profiler`'s JSON report, whose `serial_number` key is the same in every language, instead of the text report,
  which labels it in the Mac's language. A missing or malformed value is still not reported. A Mac may appear twice in
  its operator's fleet view until the old record ages out.
- **Qwen4-35B-A3B tool calls are also checked for formats and patterns.** Where a call is already checked (a `strict`
  function, a forced call outside the compiled subset, a call cut at the limit), a string's `format` (dates, email
  addresses and similar) and a non-literal `pattern` are now asserted, as OpenRouter checks them. A call that breaks
  them is refused and tried on another Mac, and ends in an error if it still breaks them.
  `DARKBLOOM_QWEN4_TOOL_ARGUMENT_CHECKS=0` turns this off; it is a reviewed switch, forwarded by the LaunchAgent.
- **The Autopilot start prompt says Autopilot downloads models.** While enrolled, Autopilot also downloads catalog
  models for you (on by default, keeping at least 50 GiB of disk free, and within any storage or model limits you set);
  the prompt now says so and how to turn it off.
- **Qwen4-35B-A3B: a request that asks for logprobs and sets no thinking control gets no reasoning.** It now uses the
  no-thinking prompt, so the answer starts at once and a small `max_tokens` returns answer tokens with their logprobs.
  Any thinking control keeps its meaning (`enable_thinking` or its `chat_template_kwargs` spelling, `reasoning_effort`,
  `reasoning.enabled`, `reasoning.effort`, `reasoning.max_tokens`). Other models are unchanged.
  `DARKBLOOM_QWEN4_LOGPROBS_THINKING_OFF=0` keeps thinking on by default, as before.
- **Qwen4-35B-A3B answers within a small output limit.** It thinks by default, and a small `max_tokens` could be
  spent on its thought before any answer: the reply ended `length` with empty content. A request whose limit is at
  most 1,024 tokens and that carries no thinking control now renders the no-thinking prompt, as a `logprobs` request
  already does. Any explicit thinking control keeps its meaning. `DARKBLOOM_QWEN4_SMALL_LIMIT_THINKING_OFF=0` keeps the
  model's default thinking; it is a reviewed switch, forwarded by the LaunchAgent, that keeps reviewed serving profiles.
- **Qwen4-35B-A3B: image requests decode without a per-step position check (on by default).** A request whose
  prompt holds an image or a video, an earlier turn's included, today passes its decode positions as three equal
  M-RoPE planes, and every full-attention layer reads them back to confirm they are equal, on every step.
  Now the same positions pass in the text form; in our tests such rows decode 2.9-4.2 times faster at 1-3 running
  requests, with identical tokens. Output is unchanged, logits bit for bit (SDK `Qwen4DecodeTextPositionsTests`).
  It is on unless an operator sets `DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS=0`, which restores the broadcast form and is
  forwarded by the LaunchAgent; turning it off fleet-wide needs a new release.
- **Qwen4-35B-A3B can cap each image's visual tokens (off by default).** Today a still image may take up to 16,384
  visual tokens (a 3840x2160 screenshot about 8,100). `DARKBLOOM_QWEN4_IMAGE_TOKENS` (256–16,384) sizes each still image
  of a request without a video to at most that many, for a faster prompt with less detail on large images. Unset or
  `0` keeps today's sizes. Setting it, like other `DARKBLOOM_QWEN4_` tuning variables, drops that Mac's reviewed
  serving profile. It is forwarded by the LaunchAgent.
- **Qwen4-35B-A3B: a short prompt can finish beside a long prompt's prefill (off by default).** Qwen4 prefills in a
  fixed grid of 2,048-token cells, so today a short text prompt that arrives while a long prompt is prefilling waits
  for the long prompt's whole prefill before its first token. `DARKBLOOM_CBV2_FINISHING_PROMPT_LANE_ON_GRID=1` lets a
  waiting prompt whose remainder fits one cell take the next step's cell; the long prompt's next cell waits one step,
  and each long prompt is passed at most twice. It is designed to leave tokens unchanged: every prompt keeps the grid
  cuts it has without it (SDK test `CBv2FixedGridFinishingClaimTests.testTheClaimLeavesEveryPromptsCutsAsWithoutIt`).
  Setting it, like other `DARKBLOOM_CBV2_` tuning variables, drops that Mac's reviewed serving profile. It is forwarded
  by the LaunchAgent.
- **Qwen4-35B-A3B checks its tool calls before anything is sent.** A `tool_choice` `auto` call whose arguments break
  the request's declared schema is now refused while nothing of the response has left, and served once more on the
  same Mac with the call framed by Qwen4's forced-call constraint; if that cannot help, Darkbloom sends the request to
  another Mac as before. Both are on; `DARKBLOOM_QWEN4_AUTO_CALL_CHECK=0` and `DARKBLOOM_QWEN4_AUTO_CALL_RETRY=0` are
  reviewed switches that restore 0.10.24. An opt-in reasoning hold, `DARKBLOOM_TOOL_REASONING_HOLD_QWEN4=1` (off by
  default), extends the check to requests that show their thinking, at the cost of a later first visible byte. It is
  forwarded by the LaunchAgent.
- **A busy Mac no longer refuses requests at a collapsed prefill rate after a model loads.** Until a model has prefilled
  a prompt alone, deadline admission priced a busy Mac's requests at the rate measured under that load, with no lower
  bound, and one slow sample could refuse almost every request for up to two minutes. That rate now only lifts: to the
  fresh rate of prompts of the same size, to one eighth of this Mac's own last isolated rate for the model (kept in
  `prefill_reference.json` in the provider's folder, owner-only), or else to one eighth of a shipped per-chip
  reference. The shipped per-chip table is empty in this release. Some requests that were refused at once are now admitted and may start later. Nothing is
  remembered before 0.10.25 has measured the model alone, including at this update. `DARKBLOOM_TTFT_RATE_FLOOR=0`
  restores 0.10.24's admission exactly.
- **Autopilot's placements come back after a restart.** A model the network placed on an enrolled Mac now loads again
  when the Mac restarts or updates, after your own models and only into the room they leave, and keeps serving. A
  model you loaded yourself is not treated as a placement. At the update to 0.10.25 itself, which has no record yet,
  a loaded model in the Autopilot set is kept once only if your previous version reported it as Autopilot's own; if
  the network does not confirm it within 24 hours, it is unloaded. A model whose owner the Mac cannot tell is left to
  you. Pausing Autopilot, `preload_models` or a changed model file keeps a model from coming back this way.
- **A model you download joins Autopilot without a restart.** With Autopilot consent, a model you download yourself
  while the provider runs (`darkbloom models download`) joins your Autopilot set within about a minute, as it would at
  the next start: only a complete download whose bytes are the catalog's current build. Nothing downloads on your
  behalf because of this. `[backend.autopilot_downloads] join_operator_downloads = false` keeps the earlier behaviour.
- **Autopilot can keep a model off a Mac for a while.** When the network unloads a model from an enrolled Mac and asks
  to keep it off, the Mac no longer loads it back on its own for up to a day, also across restarts: not to recover
  memory, not at the next start, not for the network's own load or download requests. Your own requests still load it.
  A pin, `preload_models` or pausing Autopilot ends it; `darkbloom autopilot status` lists such models and
  `darkbloom autopilot clear-exclusion` brings one back. It has no effect until the network sends the request.
- **Deadline decisions name the rule that priced them.** Each deadline decision now carries `prefill_rate_source`,
  including the floor values above, for diagnosis; recording it changes nothing.

## Pairs

Both Macs of a two-Mac pair must run the same version; a pair on 0.10.24 updates itself.
