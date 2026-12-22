### Faster Qwen4 answers for requests with images

A Qwen4-35B request with images now drafts its answer like a text request does.
Before, it never drafted, and text requests answered beside it on the same Mac
stopped drafting too. Answers are unchanged: the model still checks every draft.
`DARKBLOOM_QWEN4_MTP_IMAGE_REQUESTS=0` restores the earlier behaviour.
