### Token ids are bounded by the model's embedding tables

- Loading a model now checks every id its tokenizer can emit and its logits
  width against the token tables the model indexes directly. The ids come from
  the loaded tokenizer itself, read from the same parsed files with the same
  key lookups it was built with: the vocabulary, added tokens under either key
  spelling, and `tokenizer_config.json`'s `added_tokens_decoder`. A negative id,
  an id at or past the smallest table, or a logits width that is zero or wider
  than that table fails the load. The check runs at every engine construction,
  so cached revisions are checked as well as fresh downloads; manifest hashes
  alone do not show that tokenizer and weights agree.
- Token ids named in `config.json` and `generation_config.json` (every key
  ending `token_id`, `token_ids` or `token_index`) must be null, a
  non-negative `Int32` integer or an array of them, and are held to the same
  bound, matching the catalog's registration check.
- A unigram tokenizer decodes an id past its vocabulary as nothing rather than
  reading past its pieces; logits can be wider than its vocabulary.
- Nemotron Super and cluster pairs check their tokenizers too. The Mac that
  serves a pair checks its loaded pinned tokenizer against the pair's
  vocabulary, and each rank's worker fails a load whose token embedding has
  fewer rows than that vocabulary or whose output head is wider.
- A speculative-decoding assistant with its own token tables must cover the
  target's ids and draft none past them, or the model serves without it. The
  Inkling 2 DSpark drafter's `markov_w1` table must have a row for every id the
  target samples, and its vocabulary must fit inside the target's output; this
  holds for a drafter from the catalog or the local cache as well as one beside
  the checkpoint. An assistant whose tables cannot be inspected is refused. The
  Gemma 4 assistant loads from the bytes checked against its digests, read
  once, and refuses a `token_ordering` that is not a permutation of its
  vocabulary (mlx-swift-lm).
- Every tokenized submission is refused before it reaches the engine when a
  prompt id is negative, does not fit `Int32`, or is at or past that table. The
  engine applies the same bound at admission (mlx-swift-lm).
- Gemma 4 maps ids outside its per-layer table to row 0 for that table only, and
  the repetition penalty never counts an id outside the vocabulary.
