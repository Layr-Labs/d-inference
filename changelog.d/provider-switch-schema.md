### Provider switch/config single schema and matrix

Add `ProviderSwitchSchema`, one read-only versioned schema projected from the
three reviewed provider switch registries: `Qwen4KillSwitches.all`,
`Gemma4KillSwitches.all` and `BetaFeatures.all` (`provider.toml` toggles).
LaunchAgent passthrough-only switches, `Gemma4KillSwitches.ignoredServingProfileKeys`
and beta environment alternatives are documented as out of scope. The schema
adds no switch, changes no default and is not consulted by serving paths.
`darkbloom config-schema` prints the generated Markdown matrix or JSON document
and validates schema invariants; the matrix lives in
`docs/reference/provider-switch-schema.md`. Parity tests fail if one of the
three registries gains a switch the schema does not classify or if a restoring
value, default posture or capacity flag drifts.
