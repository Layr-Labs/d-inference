### JSON answers with client stop sequences

- A JSON `response_format` answer of Qwen 3.5–3.8, Qwen4-35B-A3B, PrismML Bonsai 2 or Nemotron 3.5 Lightning is no longer grammar-constrained when the request carries a client `stop` sequence, on the text and media paths. A stop can end a constrained answer before its JSON value is complete, and the answer check that runs when generation ends then refused it with a 422 after its content had already streamed. Such a request now keeps prompt-only steering, as a Gemma 4 answer with a stop already did. An empty stop string matches nothing and keeps the grammar.
- GLM-5.3-Flash keeps its grammar with a stop: its answer is withheld until it validates, so a stop that cuts it is refused before any of it leaves.
- On exact Flint, whose own constraint matches client stops in the answer, a streamed JSON answer that a stop ended now finishes with `stop` as generated, without the answer check, instead of a 422 after its content.
