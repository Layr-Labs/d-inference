### Qwen4-35B-A3B logprobs leave out a returned thought's tokens

- A Qwen4-35B-A3B request with `logprobs` that returns its reasoning no longer gets its `<think>` span's tokens in `logprobs.content`. The entries are now the answer's tokens only and join to `content`, as they already were when the reasoning was withheld. Before, the thought's entries arrived on the first content chunk. Other models are unchanged.
- `DARKBLOOM_LOGPROBS_RETURNED_THOUGHT_FILTER=0` returns those entries as before; the LaunchAgent forwards it.
