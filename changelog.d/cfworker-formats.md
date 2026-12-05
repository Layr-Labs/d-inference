### Tool argument formats are checked as OpenRouter's validator checks them (opt-in)

- With `DARKBLOOM_TOOL_ARGUMENT_FORMATS` on (still off by default), string `format`s are now checked exactly as OpenRouter's tool-call validator checks them: its `format.ts`, ported line for line.
- The previous table was looser in some places and stricter in others. It accepted, for example, a 30th of February, an hour of 25, a time without a zone, an offset without a colon, a `urn:uuid:` prefix and doubled dots in an email. It refused, for example, a quoted email local part, an `[IP]` email host and a leading-zero IPv4.
- `duration`, `hostname`, `ipv6`, `uri-reference`, `uri-template`, `url` and the JSON pointer formats are now checked too.
