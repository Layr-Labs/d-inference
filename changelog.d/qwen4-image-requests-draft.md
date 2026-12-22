### Faster Qwen4 answers with images on an M5 Ultra

- A Qwen4-35B request with images now drafts its answer like a text request
  does, alone and beside others, and text beside it keeps drafting. In tests on
  an M5 Ultra, one request with an image was typically 36% faster than with
  0.11.0, three at once 20%, and a text beside an image 22%. Answers are the
  same: the model still checks every draft.
- `DARKBLOOM_QWEN4_MTP_IMAGE_REQUESTS=0` restores the earlier behaviour,
  `DARKBLOOM_QWEN4_MTP_IMAGE_ALONE=1` drafts only for a request that runs alone,
  and `DARKBLOOM_QWEN4_MULTIROW_POSITIONS=0` restores the earlier shared step,
  with which groups with images don't draft.
