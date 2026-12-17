### Qwen4-35B-A3B on the network: M5 Max and M5 Ultra only, with a concurrency ceiling

- From this version, the provider offers Qwen4-35B-A3B to the Darkbloom network only on M5 Max and M5 Ultra Macs with 96 GB or more, and limits how many network requests it serves at once. Local use is not limited: requests from this Mac, and from your own devices reaching your key-protected local API, are never counted.
- `DARKBLOOM_QWEN4_CHIP_TIERS=ultra` narrows the tiers to M5 Ultra; `DARKBLOOM_QWEN4_TIER_CONCURRENCY` can only lower the limit (`off` turns off only the provider's own refusal). Neither can widen anything. The LaunchAgent forwards both.
