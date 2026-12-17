# Provider And Native Architecture

> Last updated: 2026-12-16

Provider execution, local security and external contracts. Backend and console implementation live in [platform architecture](https://github.com/Layr-Labs/darkbloom-platform/tree/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture).

- [MLX stack: the three pinned submodules and the metallib](components/mlx-swift.md)
- [Add-on hold: leaving routing while a local add-on uses the Mac](addon-hold.md)
- [Owner pause ("me first"): no Darkbloom work while the owner uses the Mac](owner-pause.md)
- [Provider process](components/provider.md)
- [Provider model load/unload/hot-swap architecture](model-hot-swap.md)
- [Landing public HTML, Markdown, pricing and API discovery](components/landing.md)
- [Hardware support and the provider memory model](hardware-support.md)
- [Provider inference engine](inference.md)
- [Provider Autopilot](model-autopilot.md)
- [Provider Model Registry Boundary](model-registry.md)
- [Model artifact revisions](model-revisions.md)
- [Native block-generation adapter](native-block-inference.md)
- [OpenCode and Hermes config writers](tool-integrations.md)
- [Provider Architecture](overview.md)
- [KV cache layouts and prefix caching](prefix-cache.md)
- [Native live KV, independent checkpoint precision and optional live-packed execution](kv-cache-quantization.md)
- [Provider Attestation](security/attestation.md)
- [Provider Encryption And Privacy](security/encryption.md)
- [Old Darkbloom profile cleanup](security/enrollment.md)
- [Identity binding](security/identity-binding.md)
- [Local control channels: the add-on socket and lifecycle mailbox](security/local-control.md)
- [Provider trust with App Attest](security/provider-trust.md)
- [Provider telemetry](telemetry.md)
