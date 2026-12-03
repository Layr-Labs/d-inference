### Preserve Gemma historical checkpoint reuse across worker profiles

Gemma 4 26B-A4B width-one text workers reuse native SSD checkpoints from compatible fixed prefill steps. Workers with different prefill geometry can retain checkpoints for the same prompt. A variable solo stripe recomputes the prefix to preserve cold output under queue contention.
