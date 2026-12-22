### One Qwen4-35B-A3B prompt chunk a step beside other models on M5 Ultra

- Where an M5 Ultra serves Qwen4-35B-A3B together with other models, a step reads one 2,048-token chunk of one Qwen4 prompt instead of up to three chunks, so requests that arrive together get their first words one after another instead of all at the end, and requests already writing wait less. `DARKBLOOM_QWEN4_SHARED_STEP_TOKENS=6208` brings the larger steps back, for Qwen4 only.
