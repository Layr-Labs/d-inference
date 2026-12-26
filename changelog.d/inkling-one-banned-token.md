### Inkling 2 without thinking checks its drafts with the small output head

- A request with thinking off bans the thought opener by a logit bias, and any bias sent draft checks to the full output head. They now keep the small one, on every chip but an M5 Ultra. Answers are unchanged, and so are other models.
- `DARKBLOOM_INKLING2_CERTIFIED_BAN=0` turns it off, and so does `DARKBLOOM_FASTER_0113=0`. An operator's value also reaches an installed service.
