### Early layer submission for decode, opt-in (Gemma 4 on M5 Ultra, or every model)

- The SDK can submit a decode step's graph a few layers at a time while it is still being built, so the GPU starts the first layers earlier. Tokens are unaffected.
- `DARKBLOOM_GEMMA_LAYER_SUBMIT=1` (or `on`, `true`, `yes`) turns it on for the Gemma 4 26B QAT engine on an M5 Ultra only, the chip it was measured on; other models served beside it and other chips are unchanged. Off by default; `0` keeps it off. Each engine logs one startup line naming its layer submission stride.
- `DARKBLOOM_CBV2_LAYER_SUBMIT=N` turns it on process-wide, for every model, every N attention layers (and `DARKBLOOM_CBV2_LAYER_SUBMIT_PREFILL=1` also for steps with prompt work); when it is set, the Gemma switch sets nothing. Off by default. The launchd job forwards all three.
