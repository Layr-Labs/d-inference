### Inkling 2's first word no longer waits for a compile at every new prompt length

- A kernel was compiled for each prompt length a Mac met for the first time, on an M5 Ultra about 130 ms before the first word in a test with an early build of this release. One kernel now serves every length above 8 tokens, on every chip but an M3 Ultra. Answers are unchanged.
- `DARKBLOOM_INKLING2_PREP_ANY_LENGTH=0` turns it off, and so does `DARKBLOOM_FASTER_0113=0`. An operator's value also reaches an installed service.
