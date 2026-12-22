### Qwen4-35B-A3B speed settings beside other models on M5 Ultra

- An M5 Ultra that serves Qwen4-35B-A3B together with other models, or takes part in Autopilot, now gives it the measured speed settings. Until now only a Mac serving it as its only model did. Every setting that can reach it alone is applied to it alone; `MLX_ENABLE_TF32` and the wired memory limit, which reach every model, stay at their defaults there.
- Other models run as before: their schedulers, engines and saved prefix caches do not see the settings, and Autopilot can place them. Such a provider refuses no model for the settings. A start whose models include another Qwen4 checkpoint takes none of them, as before.
- `DARKBLOOM_QWEN4_SHIPPING_PROFILE=0` turns this off, for an installed service too.
