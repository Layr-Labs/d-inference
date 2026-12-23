### Gemma 4 drafts in company (opt-in)

`DARKBLOOM_GEMMA_MTP_GROUP_DRAFTS=1` (off by default, M5 Ultra only): Gemma 4 26B
also drafts while several requests write, two tokens a round for two of them and
one for three or four. The switch turns on everything such rounds need. A request
that writes alone keeps its drafting rule, and one that joins starts together
with the others; answers are those of a group without drafts.
