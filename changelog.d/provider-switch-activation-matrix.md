### Provider switch forwarding activation matrix

Add a read-only provider switch forwarding activation matrix
(`ProviderSwitchActivationMatrix` and `darkbloom switch-matrix`). It probes
every LaunchAgent allowlist key, Qwen4/Gemma 4 switch catalog entry and special
forwarding path through the production `LaunchAgent.passthroughEnvironment`,
single-Mac `LaunchAgent.makeServicePlist` and reviewed-profile gate, reporting
foreground versus installed-service values, forwarding rules, injected-value
suppression and profile effects. `--key`, `--json`, `--markdown` and
`--environment` select views; no installed plist, launchd job or running
service is read or changed. Forwarding behavior is unchanged.
