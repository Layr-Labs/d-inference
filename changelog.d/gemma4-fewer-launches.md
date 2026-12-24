### Gemma 4 can run its decode layers in fewer launches (opt-in)

- `DARKBLOOM_GEMMA4_JOINED_READS=1`, `DARKBLOOM_GEMMA4_EXPERT_FRONT=1` and `DARKBLOOM_GEMMA4_EXPERT_DOWN=1`, all three off by default, on an M5 Ultra. `DARKBLOOM_GEMMA4_FEWER_LAUNCHES_FROM_ROWS=2` lets them act only where two or more answers are written together. Off because Gemma decides by measured time where it drafts ahead, and with shorter steps an answer more often takes another wording.
