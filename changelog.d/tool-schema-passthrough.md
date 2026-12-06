### Tool schema passthrough

- `DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH=1` (off by default) passes a request body whose tool schemas the provider's ingress repair leaves the same JSON on as the caller's own bytes, instead of re-encoding the whole body after the repair's parse. A body the repair changes is re-encoded as before, and the decoded request is the same either way (`ToolSchemaNormalization.sameJSON`, which keeps booleans and numbers apart).
