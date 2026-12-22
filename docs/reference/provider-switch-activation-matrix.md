# Provider switch forwarding activation matrix

> Last updated: 2026-12-20

`darkbloom switch-matrix` prints the provider's switch forwarding activation
matrix. The matrix is computed from the same pure functions `darkbloom start`
uses to build the LaunchAgent plist, so it shows what each switch does on both
activation paths without reading or changing an installed service:

- a **foreground** process reads the raw operator environment directly;
- an **installed service** receives only the `EnvironmentVariables` that
  `LaunchAgent.passthroughEnvironment` and the single-Mac
  `LaunchAgent.makeServicePlist` write into its plist.

The source is `provider-swift/Sources/ProviderCore/Config/ProviderSwitchActivationMatrix.swift`.
The command lives in `provider-swift/Sources/darkbloom/SwitchMatrixCommand.swift`.

## What the matrix covers

Every key in `LaunchAgent.passthroughEnvKeys` and
`LaunchAgent.inferencePassthroughEnvKeys`, every key in
`Qwen4KillSwitches.all` and `Gemma4KillSwitches.all`, and each special
forwarding path:

| Special key | Forwarded behavior |
|---|---|
| `DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE` | Only the reviewed widths (`0`, `2048`, `4096`, `8192`). For Qwen4-35B-A3B model types (`qwen4_moe`, `qwen4_moe_text`) those reviewed widths are runtime overrides and drop a reviewed serving profile; for other model types they keep it. |
| `DARKBLOOM_QWEN4_CHIP_TIERS`, `DARKBLOOM_QWEN4_TIER_CONCURRENCY` | Only values accepted by `Qwen4NetworkPolicy.passthrough` (tiers narrows only to `ultra`; concurrency accepts `off` or a lower bound the policy accepts). |
| `DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION` | Only exact `1`. |
| `MLX_GATHER_QMM_EXPERT_SLICES` | Only exact `1` (the Gemma drain refinement). |
| `DARKBLOOM_MEMORY_AVAILABILITY` | Canonicalized by `SystemMemory.AvailabilityPolicy.resolve` (an explicit empty or unrecognized value resolves to `free-only` and never restores reclaim credit silently; an absent key keeps the default reclaimable policy). |
| `DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL` | Only exact `gemma-4-26b-qat-4bit=1024` in a single-Mac provider job without the global mixed-prefill key; `passthroughEnvironment` alone never forwards it. |
| `DARKBLOOM_CBV2_MIXED_PREFILL_CAP` | Never forwarded to the service; foreground-only. |
| `DARKBLOOM_GEMMA4_NAX_ROW_MAP` | Verbatim including empty, so an explicit empty value keeps the SDK route disabled. |
| `DARKBLOOM_QWEN4_PLE_RESIDENCY`, `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD` | Operator values are forwarded; a `provider.toml` projection is not persisted. |

Each key is probed with the standard values in
`ProviderSwitchActivationMatrix.probeValues`, and a shipping-profile key
(`SDKFeatureDefaults.shippingSettings`) also with its profile value and
rollback. A key that forwards exact values only
(`LaunchAgentForwardingRegistry.sweepRules`, `shippingProfileRules`) is also
probed with each of them. Every probe goes through the production
`LaunchAgent.passthroughEnvironment` with an explicit empty injected set, the
canonical single-Mac `LaunchAgent.makeServicePlist` environment (the test
suite asserts every probe's installed-service environment equals the production
`makeServicePlist` environment for that key and value when the test process
carries no release-injected defaults), and the production
`ServingPerformanceProfiles.runtimeOverridesAreAbsent` with an explicit empty
injected set for `modelType: nil` and each Qwen4-35B-A3B model type in
`EngineV2Factory.qwen4DecodeStepsDefaultModelTypes`. A probe records:

- the raw operator input (what a foreground process sees);
- the value `passthroughEnvironment` returns;
- the value the installed single-Mac plist writes;
- `keepsReviewedProfile`: whether the entry leaves a reviewed serving profile
  valid for a non-Qwen4/unspecified model type;
- `keepsReviewedProfileForQwen4ModelTypes`: whether it leaves one valid for
  every Qwen4-35B-A3B model type.

Each row reports `profileDroppedValues` (values that drop a reviewed profile on
either model-type scope), `profileDroppedValuesForQwen4ModelTypes` (Qwen4
model types only) and `profileModelTypeDependentValues` (values whose profile
result differs between the two scopes).

## Forwarding rules

The matrix classifies each key by what its probes do:

| Rule | Meaning |
|---|---|
| `verbatimNonEmpty` | Every non-empty probe value is persisted verbatim; empty is dropped. |
| `verbatimIncludingEmpty` | Every probe value, including empty, is persisted verbatim. |
| `restoringOnly` | Only the reviewed catalog restoring values are persisted (`Qwen4KillSwitches` keys outside the plain allowlist). A value that turns a path on or experiments is not written into a service plist. |
| `selectedValues` | Only a reviewed subset of probe values is persisted (exact widths, policy thresholds, qualification words). |
| `canonicalized` | The persisted value is the parser's canonical spelling, not the raw operator input. |
| `servicePlistOnly` | Only the single-Mac service plist forwards the key; `passthroughEnvironment` returns nothing. |
| `neverForwarded` | No probe value reaches the installed service; foreground-only keys such as `DARKBLOOM_CBV2_MIXED_PREFILL_CAP` and catalog keys absent from the allowlists. |

A key's `foregroundDivergentValues` lists probe inputs a foreground process sees
raw while the installed service omits or canonicalizes the value. For a
default-off switch (for example `DARKBLOOM_QWEN4_HC_RPT8=1`), that value enables
the path only in foreground/local serving until the key is added to the
LaunchAgent path. A key's `profileDroppedValues` lists values that disable
reviewed serving profiles; kernel/fusion kill switches at restoring values keep
the profile, geometry and capacity overrides drop it. Empty catalog restoring
values render as `(empty)` in the Markdown and text tables, so
`DARKBLOOM_GEMMA4_NAX_ROW_MAP` and `DARKBLOOM_GEMMA4_NATIVE_ENCODER` show their
explicit empty restoring value once.

`suppressedWhenInjected` records whether `passthroughEnvironment` drops a value
marked as injected by `SDKFeatureDefaults` (a release's own default is never
persisted as an operator value); the single-Mac mixed-prefill entry checks
injection separately in `makeServicePlist`. Forwarding alone does not prove the
pinned SDK or provider reads a key; the [configuration reference](configuration.md)
names each key's reader, default and rollback value.

The matrix probes operator input only. A shipping profile is never written
into a service plist: for its keys an operator's rollback is forwarded, and the
profile's value only where the key's own rule already forwarded it (see the
[Qwen4-35B-A3B shipping profile](configuration.md#qwen4-35b-a3b-shipping-profile)).

## Using the command

`darkbloom switch-matrix` is read-only. It never reads the installed plist,
calls `launchctl` or changes a running service. Restarting an installed job
reuses its saved plist; to change its environment, stop and start with the
intended environment so `darkbloom start` regenerates the plist.

| Flag | Effect |
|---|---|
| `--key <KEY>` | Show one environment key; an unknown key is rejected with exit 64 in both matrix and `--environment` views. |
| `--json` | Emit the summary and full rows as JSON (or the environment entries with `--environment`). |
| `--markdown` | Emit the matrix as a Markdown table; rejected with `--environment` (exit 64). |
| `--environment` | Show only operator-set known keys in this process's environment, excluding release defaults injected by `SDKFeatureDefaults` and Qwen4 residency projected from `provider.toml`, with the value the service plist would persist, the reviewed-profile results for both model-type scopes and status (`forwarded`, `canonicalized`, `foreground-only`, `empty-dropped`). |

`--json` and `--markdown` together are rejected with exit 64; all flag and
unknown-key validation errors exit 64. The matrix is also exercised by
`ProviderSwitchActivationMatrixTests` in
`provider-swift/Tests/ProviderCoreTests/Config/` and
`SwitchMatrixCommandTests` in `provider-swift/Tests/DarkbloomCLITests/`, which
re-probe every key through the production functions and check this page and the
CLI reference remain linked.

See also [LaunchAgent environment passthrough](../provider/cli-reference.md#launchagent-environment-passthrough)
and the [configuration reference](configuration.md).
