### Short Qwen4 answers behind a long prompt are finished early

- On M5 Ultra, while a long Qwen4-35B-A3B prompt is being read, an answer that has just begun gets up to eight turns to write after each piece of it instead of one or two, until it has 64 tokens. Until now a short answer got its first word early but was only finished about when the long prompt was. The long prompt gets its first word at most about 4% later.
- `DARKBLOOM_CBV2_ARRIVAL_ORDER_FIRST_TURNS=0` turns it off, also in the installed service.
