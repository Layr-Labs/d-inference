### Forced Gemma 4 calls are held to the schema as sent before the response starts

A Gemma 4 call forced by `tool_choice` `required` or a named function, whose
schema the tool grammar could not hold as sent (served uncompiled or under the
widened grammar), now leaves whole instead of streaming while its checks assert
formats (`DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS`, on by default), and is checked
against the schema as sent even when its function is not `strict`. A `format`,
`pattern` or bound the grammar dropped is then refused with the usual reason
while nothing has left, and the coordinator tries another Mac, instead of
leaving as generated. Such a call's first byte waits for the whole call. A
valid call, a call after the response started, and the switch off are
unchanged.
