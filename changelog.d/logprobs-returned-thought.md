### Logprobs leave out a returned thought's tokens

- A request with `logprobs` that returns its reasoning no longer gets its `<think>` span's tokens in `logprobs.content`. The entries are now the answer's tokens only and join to `content`, as they already were when the reasoning was withheld. Before, the thought's entries arrived on the first content chunk. GLM-5.3-Flash and Nemotron 3.5 Super, whose entries ride the reasoning chunks, and Inkling 2 are unchanged.
- `DARKBLOOM_LOGPROBS_RETURNED_THOUGHT_FILTER=0` returns those entries as before; the LaunchAgent forwards it.
