### Paged MTP engine rollback switches reach installed services

- Forward `DARKBLOOM_NEMOTRON35_MTP_BATCHED_ATTENTION` and `DARKBLOOM_PAGED_MTP_MULTI_QUERY` at the operator's exact non-empty value into installed provider and cluster service jobs through `EngineRollbackForwarding`, matching foreground runs. Both are default-on switches already read by the pinned `mlx-swift-lm` `d5799bdc`; exact `0` restores per-column decode dispatches. Unset or empty keeps the default path; rollback is unsetting the variable or reverting this change.
- Pin in tests that the removed Gemma 4 certified-head switches (`_CERTIFIED_HEAD*`) are neither forwarded nor classified after T3-LM's removal, and that every `Gemma4KillSwitches` entry reaches installed plists.
