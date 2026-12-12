### Qwen4-35B-A3B holds one decode-only step between prompt chunks

While other requests decode, Qwen4-35B-A3B now runs one decode-only step after
each prompt chunk instead of two. On a bench Mac, beside three decoding
requests, one held step brought about 7K- and 15K-token prompts their first
token 4.2 % and 5.3 % sooner; modeled from measured rates, a reply streamed in
500 pieces ran 1.7 % slower beside the about 7K-token prompt and at least as
fast beside the about 15K-token one. With one held step, beside a very long
prompt: untested (tested prompts were about 7K-15K tokens).
`DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS=2` restores two; the LaunchAgent
forwards it.
