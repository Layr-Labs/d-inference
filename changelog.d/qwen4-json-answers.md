### Qwen4-35B-A3B JSON answers follow the requested format

- Qwen4-35B-A3B's `response_format` answers (`json_object` and `json_schema`) are now sampled under the grammar on a single Mac, as Qwen 3.5–3.8's are: after its thought, the model can write only one JSON value of the requested schema. A streamed answer is always JSON, never a code fence, and it is the same text the non-streamed response returns. Before, these answers were steered by the prompt alone, and a third of the streamed answers in our tests could not be parsed as JSON. A schema outside the supported subset is served best-effort, as on Qwen 3.5; `format` and `pattern` are not enforced.
- `DARKBLOOM_QWEN4_JSON_ANSWERS=0` restores prompt-only answers; `1` also constrains Flash-Next. The LaunchAgent forwards it.
