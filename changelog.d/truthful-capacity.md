### Capacity

- A Mac's reported token budget for Qwen4-35B-A3B now matches what it can admit. It counts the memory the sparse-attention index and the MTP drafter's state reserve beside the KV cache, as admission charges them. Before, a 64 GB Mac reported about 520K tokens of room but refused anything over about 131K, so the coordinator kept routing it long requests it had to refuse. An idle Mac's reported budget never exceeds what one request is admitted, and every other model, Flash-Next included, reports exactly what it did. `DARKBLOOM_TRUTHFUL_AUX_BUDGET=0` restores the old figure.
- On Qwen4-35B-A3B, a request larger than a Mac can hold even with nothing else running is now refused as `request_exceeds_node`, so the coordinator can tell it apart from a Mac that is merely busy. It still fails over to another Mac. `DARKBLOOM_EXCEEDS_NODE_REASON=0` restores `request_exceeds_node_budget`. Other models keep the reason they had before.
- The LaunchAgent forwards both switches.
