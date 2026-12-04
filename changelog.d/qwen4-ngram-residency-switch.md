### Qwen4 n-gram residency: the SDK's named switch

- `DARKBLOOM_QWEN4_PLE_RESIDENCY` (`memory` or `ssd`), which the SDK resolves before `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD`, is an operator's override of `qwen4_ngram_residency_by_model` and is forwarded by the LaunchAgent. A loaded native Qwen4 model logs the n-gram residency it reports beside the one its memory was quoted for.
