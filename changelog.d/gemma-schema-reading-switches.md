### Two opt-in Gemma tool-argument readings reach the provider job

The LaunchAgent forwards two SDK switches for Gemma 4 tool calls, both off by
default: `DARKBLOOM_GEMMA_COMPAT_SCHEMA_READING=1` reads a call the strict
parser refuses as the strict parser does, by its schema: a typed field gets its
value and a string-only field keeps its exact text (`1.10`, `5551234`), as it
already does off; and `DARKBLOOM_GEMMA_QUOTED_LITERALS=1`
reads a quoted `true`, `false` or `null` as that literal only where the field's
declared `type` (one type, or a list without `string`) includes `boolean` or
`null`. Types change only from the text the model
wrote. Both are inert on the SDK version this release pins; they take effect
once the SDK change that reads them merges and the provider's pin moves.
