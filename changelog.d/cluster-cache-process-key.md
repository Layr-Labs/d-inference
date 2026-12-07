### Two-Mac clusters keep their cache key in memory only

- Each Mac's cluster owner process now encrypts its rank's SSD prompt-prefix
  records under a key it creates in memory for one pair session and never
  writes, instead of a key derived from the persistent Secure Enclave-rooted
  key. This applies in every pair serving mode, `cluster local` included.
- The pair's SSD prompt cache now starts cold each time the pair starts: the
  first long prompts after a start are prefilled from scratch, and the rank
  deletes records an earlier session wrote when it loads the plan. Caching
  within one pair session is unchanged. Single-Mac Only me is unchanged.
