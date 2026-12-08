### Non-finite logprobs are written as -9999.0

- A logprob that is not a finite number (-inf, +inf or NaN, in an entry or a `top_logprobs` alternative) is now written as -9999.0, OpenAI's value for a token outside the distribution, so a logprobs response always stays valid JSON. Raw logprobs come from the unconstrained distribution, so a constraint never produces such a value; this guards against a model's non-finite logits. Each clamped value is counted in the provider's log.
- `DARKBLOOM_LOGPROB_FINITE_CLAMP=0` passes such values unchanged; the LaunchAgent forwards it.
