### Prefix cache: a conversation's second turn can restore its first (on by default)

- On a Mac, a request whose prompt no other request shared in the coordinator's recent history writes no complete checkpoint (it settles `skipped_novel`). That covers a conversation's first request and any turn after a pause longer than that history. The conversation's next turn then has nothing to restore and prefills its whole prompt. Only the turn after that can hit.
- With `DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES` on (the default), a Mac writes those checkpoints when the request declares tools or already holds an assistant or tool turn, since its next turn extends the same prompt. A first plain chat message still writes none.
- The writes still come out of the novel share of the daily write budget, and every other cache rule applies.
- On an M5 Ultra (Inkling 2 Mini, ~8-9K-token prompts) a cache-on server answered a second turn's first token in
  715 ms against 1,711 ms for a cold prompt, for about 0.2 s more at the end of the first turn.
  `DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES=0` (or `false`, `no`, `off`) keeps the earlier behaviour.
