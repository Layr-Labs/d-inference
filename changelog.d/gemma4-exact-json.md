### Gemma 4 writes a JSON answer faster when it writes alone, on M5 Ultra

- A Gemma 4 26B request with a JSON format (`response_format`) that writes alone now drafts ahead, as plain text does. Every draft is checked with exactly the arithmetic of a step without drafts, so the answer is the same one. Tool calls and JSON answers that write together are unchanged.
- `DARKBLOOM_GEMMA_MTP_JSON_DRAFTS=0` or `DARKBLOOM_GEMMA4_MTP_EXACT_JSON=0` turns it off, and so does `DARKBLOOM_FASTER_0113=0`. Other chips keep it off.
