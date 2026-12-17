### Provider switch forwarding activation matrix

Add a read-only provider switch forwarding activation matrix
(`ProviderSwitchActivationMatrix` and `darkbloom switch-matrix`). It probes
every LaunchAgent allowlist key, Qwen4/Gemma 4 switch catalog entry and special
forwarding path through the production `LaunchAgent.passthroughEnvironment`
with an explicit empty injected set, the canonical single-Mac service plist
environment (the tests assert every probe's environment equals the production
`LaunchAgent.makeServicePlist` environment for that key and value in a process
with no release-injected defaults) and the
production `ServingPerformanceProfiles.runtimeOverridesAreAbsent` with an
explicit empty injected set for non-Qwen4 and Qwen4-35B-A3B model types. It
reports foreground versus installed-service values, forwarding rules,
injected-value suppression in `passthroughEnvironment`, and reviewed-profile
effects including model-type-dependent values such as reviewed
`DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE` widths. `--key`, `--json`,
`--markdown` and `--environment` select views; `--environment` excludes
release defaults injected by `SDKFeatureDefaults` and Qwen4 residency projected
from `provider.toml`; validation errors exit 64. No installed plist, launchd
job or running service is read or changed. Forwarding behavior is unchanged.
