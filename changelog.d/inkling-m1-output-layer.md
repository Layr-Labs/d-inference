### Inkling 2 uses its full output layer again on an M1

- Since 0.11.0 Inkling 2 finds its tokens with a small output head whose GPU programs need 64-bit atomics. An M1's GPU has none, and Apple's compiler refuses to build them for it. An M1 now runs the full output layer, as before 0.11.0. Answers are unchanged, and so are other chips and models.
- `DARKBLOOM_INKLING2_CERTIFIED_HEAD=0` does the same on any Mac. An operator's value also reaches an installed service.
