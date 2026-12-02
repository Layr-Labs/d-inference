### An off switch for the sub-floor refusal

- `DARKBLOOM_SUB_FLOOR_REFUSAL=0` (or `false`, `no`, `off`) turns off the rule that an EngineV2 slot whose KV grant is below the 1 GiB minimum advertises no width and refuses new requests: such a slot then keeps its width and serves, as in 0.10.19. Unset or any other value keeps the rule on. The key is forwarded to the launchd job.
