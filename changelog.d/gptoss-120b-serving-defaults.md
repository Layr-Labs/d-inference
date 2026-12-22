### GPT-OSS 120B serving defaults

- Added the exact `gpt-oss-120b` catalog identity alongside `gpt-oss-20b` in automatic paged KV backend selection (`EngineV2KVBackendPolicy`), default SSD prefix caching (`PrefixCachePolicy.isEnabled`), default native complete checkpoints (`PrefixCachePolicy.defaultsToNativeCheckpoints`), and forced tool-call capability advertisement (`GPTOSSForcedToolCalls.advertises`).
- Kept `UnifiedMemoryCap.measuredActivationFloorsBytes` unchanged so `gpt-oss-120b` uses the conservative 5.5 GiB default activation floor until a hardware sweep measures its peak.
