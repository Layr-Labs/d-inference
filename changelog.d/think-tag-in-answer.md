### A `<think>` written in an answer stays in the answer

- On models whose reasoning the provider splits natively (Qwen4-35B-A3B and
  the other native `<think>` families), a `<think>` the model writes after
  answer text, for example in an answer about the tag, now stays in `content`
  byte for byte. So does every later `<think>` or `</think>`. Before, the tag
  and the rest of the answer went to `reasoning_content`, and their logprob
  entries were lost.
- A thought still opens from the prompt, or with a `<think>` before any other
  output (whitespace and a stray `</think>` aside). After a thought that
  opened, a later `<think>` still reopens one.
- Token-id `reasoning_tokens`, the returned-thought logprob filter and the
  Qwen 3.5/3.6 loop exit follow the same rule. The logprob filter also no
  longer releases a thought's entries when the thought follows leading
  whitespace.
- Client stop strings now match after such a tag, so the answer ends at the
  stop (`finish_reason` `stop`) instead of running on to its token limit. A
  stop inside a real thought still does not match. This applies wherever the
  provider splits the thought natively, or where the prompt closed the thought
  and the SDK's think parser splits it. It also applies to Nemotron Super with
  thinking off.
