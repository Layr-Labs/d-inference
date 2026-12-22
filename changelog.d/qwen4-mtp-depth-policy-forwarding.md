### Forward the Qwen4 MTP depth policy switch

`LaunchAgent.inferencePassthroughEnvKeys` now carries
`DARKBLOOM_QWEN4_MTP_DEPTH_POLICY` at any non-empty value, so an installed
service receives the default-off SDK policy switch. `docs/reference/configuration.md`
and `docs/reference/qwen4-35b-a3b-support.md` record the behavior; tests pin
forwarding and near-name rejection (`KillSwitchForwardingTests`,
`SDKOptInSpeedSwitchesTests`).
