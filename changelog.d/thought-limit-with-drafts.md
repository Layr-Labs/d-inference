### A long thought ends at its limit whoever writes beside it

- A Qwen request with thinking and a JSON answer keeps part of `max_tokens` for the answer, so a very long thought is ended there. With drafted words the thought could run one to three words past that point, depending on how many requests were running, and the answer after it then came out differently. It now ends at the same word every time, as without drafts.
- `DARKBLOOM_CONSTRAINT_SPAN_BUDGET=0` brings the old behavior back, also in the installed service.
