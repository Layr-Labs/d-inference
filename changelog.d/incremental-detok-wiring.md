### Incremental byte-level streaming detokenizer engine wiring (default off)

- Wire `IncrementalDetokenizationCore` provider-side into `CBv2DetokenizerFactory` behind the default-off `DARKBLOOM_INCREMENTAL_DETOKENIZER` switch: eligible ByteLevel BPE tokenizers stream through `IncrementalByteLevelDetokenizer` with parent-identical trailing-U+FFFD holdback and `StopHoldback`; switch off, ineligible tokenizers and native-completion-tracking slots keep the exact parent `CBv2TextDetokenizerFactory`, and the LaunchAgent forwards the switch.
