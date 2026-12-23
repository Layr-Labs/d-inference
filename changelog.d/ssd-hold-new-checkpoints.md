### New prompt checkpoints can wait in memory and reach the SSD only when they are used (off by default)

- Most saved prompt checkpoints were never read again but were all written to the
  SSD. With `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_NEW=1`, on Macs with 96 GB of memory
  or more that serve the network, they wait in memory, still encrypted, and are written only if they were read, or belong
  to a conversation, and have to leave: when memory runs short, or before a
  model is unloaded. Smaller Macs and Only me write as before, so with Only me
  saved prompts still survive a restart.
- They use at most two thirds of the memory left for prompts, and no more than
  24 GiB (48 GiB on Macs with 256 GB or more). They give it back before anything
  else does, as soon as a request, a model load or another program needs it.
  Restores from them need no disk read.
- With `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_SMALL=1` they also wait where only 10 to
  16 GiB fit, as beside a third model on a 96 GB Mac (off by default).
- `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_MAX_MB` changes the memory limit. Files keep
  their format.
