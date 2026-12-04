### Declined reasoning and reasoning-token usage

- `reasoning.exclude: true` and `include_reasoning: false` now withhold the reasoning on every model, not only Flint, GLM-5.3 and Inkling 2. The model still reasons as asked; the reasoning is counted in `completion_tokens` and `reasoning_tokens` but not returned.
- Every chat-completions usage block, streamed or not, on the coordinator relay and the local API, carries `usage.completion_tokens_details.reasoning_tokens`, `0` when nothing was reasoned. On the local API, reasoning withheld because the request declined it is now counted too.
