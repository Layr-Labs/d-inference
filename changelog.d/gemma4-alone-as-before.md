### Gemma 4: a request alone can keep the launches it had (opt-in)

- `DARKBLOOM_GEMMA4_FEWER_LAUNCHES_FROM_ROWS=2` (unset by default) takes the shorter decode layers of `DARKBLOOM_GEMMA4_JOINED_READS`, `DARKBLOOM_GEMMA4_EXPERT_FRONT` and `DARKBLOOM_GEMMA4_EXPERT_DOWN` only where two or more requests write together. A request alone then drafts by the times it had before them.
