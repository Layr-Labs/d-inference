### Inkling 2's first word no longer waits for a compile at every new prompt length

- On an M5 Ultra a kernel was compiled for each prompt length it met for the first time, about 130 ms before the first word. One kernel now serves every length above 8 tokens. Answers are unchanged.
- `DARKBLOOM_INKLING2_PREP_ANY_LENGTH=0` turns it off, and so does `DARKBLOOM_FASTER_0113=0`. An operator's value also reaches an installed service.
