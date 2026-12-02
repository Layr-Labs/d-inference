### Prefix cache: a switch so a conversation's second turn can restore its first, off by default

- On a Mac, a request whose prompt no other request shared in the coordinator's recent history writes no complete checkpoint (it settles `skipped_novel`). That covers a conversation's first request and any turn after a pause longer than that history. The conversation's next turn then has nothing to restore and prefills its whole prompt. Only the turn after that can hit.
- `DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES=1` (or `true`, `yes`, `on`) writes those checkpoints when the request declares tools or already holds an assistant or tool turn, since its next turn extends the same prompt. A first plain chat message still writes none.
- The writes still come out of the novel share of the daily write budget, and every other cache rule applies.
- Off by default until a Mac bench measures it; unset, or any other value, keeps today's behaviour.
