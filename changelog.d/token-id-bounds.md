### Token ids are bounded by the model's embedding tables

- Loading a model now checks every id its tokenizer can emit
  (`tokenizer.json` vocabulary and added tokens, `added_tokens.json`,
  `tokenizer_config.json`'s `added_tokens_decoder`) and its logits width
  against the token tables the model indexes directly. A negative id, an id at
  or past the smallest table, or a logits width that is zero or wider than that
  table fails the load. The check runs at every engine construction, so cached
  revisions are checked as well as fresh downloads; manifest hashes alone do
  not show that tokenizer and weights agree.
- Nemotron Super and cluster pairs check their tokenizers too. The Mac that
  serves a pair checks its pinned tokenizer against the pair's vocabulary when
  it loads it, and each rank's worker fails a load whose token embedding has
  fewer rows than that vocabulary or whose output head is wider.
- Every tokenized submission is refused before it reaches the engine when a
  prompt id is negative, does not fit `Int32`, or is at or past that table. The
  engine applies the same bound at admission (mlx-swift-lm).
- Gemma 4 maps ids outside its per-layer table to row 0 for that table only, and
  the repetition penalty never counts an id outside the vocabulary.
