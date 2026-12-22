### Flash-Next can be switched on again

- Release builds still refuse Flash-Next (`qwen3.8-flash-next`) by default. `DARKBLOOM_FLASH_NEXT=1` offers it on Ultra Macs with at least 192 GB, on the network, in local serving and in benchmarks. `0` refuses it.
- The model no longer crashes while loading. Prompt processing skips the fast path built for Qwen4-35B-A3B's layer sizes when a model's sizes differ.
- Its n-gram (PLE) table stays in memory, so the Mac needs room for about 119 GB. Release builds never move that table to SSD, and still ignore `DARKBLOOM_QWEN4_PLE_RESIDENCY` and `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD`. Compared with 0.10.28, Macs with 128 GB or less can't offer Flash-Next on the release network.
- Other Macs skip it at startup and refuse loads with `model_load_refused_unsupported`. Models selected beside it keep serving.
- Switched on beside Qwen4-35B-A3B on an M5 Ultra, Flash-Next leaves that model its speed settings. The two share the settings that only the Qwen4 code reads.
