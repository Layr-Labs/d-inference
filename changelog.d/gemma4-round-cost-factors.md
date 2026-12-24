### Gemma 4: draft places on an earlier release's scale (opt-in)

`DARKBLOOM_GEMMA4_MTP_ROUND_COST_FACTORS=1.05,1.04` (unset by default) multiplies the measured time of a
draft round, one factor per draft count, for a request that decodes alone. A release whose
rounds gain more than its plain steps then drafts where the earlier one did. `1.05/1.06,1.04`
tells requests at temperature 0 (first) from those that draw their tokens. The clock still
decides, and requests that decode together are unchanged.
