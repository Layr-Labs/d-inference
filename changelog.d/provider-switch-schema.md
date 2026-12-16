### Provider switch/config single schema and matrix

Add `ProviderSwitchSchema`, one read-only versioned schema for reviewed provider
runtime switches: the `Qwen4KillSwitches` and `Gemma4KillSwitches` environment
switches and the `BetaFeatures` `provider.toml` toggles. It adds no switch,
changes no default and is not consulted by serving paths. `darkbloom
config-schema` prints the generated Markdown matrix or JSON document and
validates schema invariants; the matrix lives in
`docs/reference/provider-switch-schema.md`. Parity tests fail if a source
registry gains a switch the schema does not classify or if a restoring value,
default posture or capacity flag drifts.
