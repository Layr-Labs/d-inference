<!--
> Last updated: 2026-12-17

The GitHub release notes of provider v0.10.28.
-->

Structured Chat streams on the network now finish normally when the final
format check fails after output has already been sent. Clients receive the
generated text, finish reason, usage when requested, and `[DONE]`. The text
may not match the requested JSON format. The provider logs only the category
of the failed check. Non-streaming requests still reject invalid answers.

JSON schema validation now accepts `null` for `nullable: true` fields, as the
provider grammar does, unless an `enum` or `const` excludes it.
