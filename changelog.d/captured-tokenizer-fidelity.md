### Gemma writes `#` again on connected providers

- 0.11.0 read `tokenizer.json` of a connected provider with a parser that drops
  U+FEFF. Gemma 4 spells vocabulary entries with it, so the entry of `#` was
  replaced: a `#` Gemma wrote was missing from the answer, one in a prompt
  became another token, and the rules of a JSON answer could not be built.
  Every request with a JSON `response_format` tried again, 180 to 350 ms, and
  was then served without them.
- The captured files now keep every entry. A tokenizer without U+FEFF is read
  as before.
