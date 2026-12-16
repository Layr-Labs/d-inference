### Qwen4 paged KV bounded-quantum segment tails (opt-in, default off)

- The installed service forwards `DARKBLOOM_QWEN4_PAGED_SEGMENT_TAIL` at the
  operator's exact value (`LaunchAgent.inferencePassthroughEnvKeys`), so
  foreground and installed-service runs parse the same option; only exact `1`
  enables it in the SDK. Any other value, unset, or
  `DARKBLOOM_QWEN4_PAGED_SEGMENT_MIB=64` keeps the parent power-of-two segment
  layout byte for byte (no new code runs, tokens unchanged).
- With `1` on an eligible unquantized M5 `qwen4_moe`/`qwen4_moe_text` pool
  (nominal length >= 32,768, grant >= 512 MiB, 512 MiB segment target), the
  provider's retention-carrying pool keeps the SDK-resolved tail policy, so a
  fresh demand past one full 8,192-usable-page segment uses full segments plus
  one tail padded to a multiple of 128 usable pages instead of one segment per
  set bit. Segment count becomes the minimum `ceil(needed / maximumUsablePages)`
  (15-27 -> 5-18 segments across ten QSA layers at 65K-223K tokens; two gather
  binding passes -> one on the affected boundaries). Padded tails are charged at
  their padded range and add at most 127 usable pages (4 MiB at 32 KiB pages)
  per group.
- Provider checkpoint storage identity adds `storage.segmentTailPolicy` only
  when the non-parent policy is selected, so the parent fingerprint is
  unchanged and checkpoints written under one layout never restore under the
  other. The SDK's paged storage plan is built from the same pool policy and
  `PagedKVGroup.planImport` rejects a mismatched staging layout as defense in
  depth. Opt-in geometry overrides drop reviewed serving profiles. This branch
  pins the SDK head containing the opt-in. M5 throughput and peak-memory
  qualification unrun.
