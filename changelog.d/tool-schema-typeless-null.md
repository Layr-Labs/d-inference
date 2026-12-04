### Forced tool calls can take a typeless parameter whose values include null (opt-in)

- With `DARKBLOOM_TOOL_SCHEMA_TYPELESS_NULL=1`, a tool parameter that declares no `type` but lists `null` among
  its `enum` or `const` values compiles for `tool_choice` `required` or a named function as the type those
  values share: `{"enum":["a",null]}` as a nullable string, `{"enum":[null]}` and `{"const":null}` as null.
- Without it, such a request is refused wherever the provider's own schema repair has not typed the parameter
  first: the local API, MiMo's original tool declarations, and request bodies too large for the repair.
- Off by default. Parameters with a declared type, without null, or with values of several types compile as
  before, and `auto` requests are unchanged.
