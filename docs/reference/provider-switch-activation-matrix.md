# Provider switch forwarding activation matrix

> Last updated: 2026-12-16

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
| `DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE` | Only the reviewed widths (`0`, `2048`, `4096`, `8192`). |
| `DARKBLOOM_QWEN4_CHIP_TIERS`, `DARKBLOOM_QWEN4_TIER_CONCURRENCY` | Only values accepted by `Qwen4NetworkPolicy.passthrough` (tiers narrows only to `ultra`; concurrency accepts `off` or a lower bound the policy accepts). |
| `DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION` | Only exact `1`. |
| `MLX_GATHER_QMM_EXPERT_SLICES` | Only exact `1` (the Gemma drain refinement). |
| `DARKBLOOM_MEMORY_AVAILABILITY` | Canonicalized by `SystemMemory.AvailabilityPolicy.resolve` (an unset or unrecognized value never restores reclaim credit silently). |
| `DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL` | Only exact `gemma-4-26b-qat-4bit=1024` in a single-Mac provider job without the global mixed-prefill key; `passthroughEnvironment` alone never forwards it. |
| `DARKBLOOM_CBV2_MIXED_PREFILL_CAP` | Never forwarded to the service; foreground-only. |
| `DARKBLOOM_GEMMA4_NAX_ROW_MAP` | Verbatim including empty, so an explicit empty value keeps the SDK route disabled. |
| `DARKBLOOM_QWEN4_PLE_RESIDENCY`, `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD` | Operator values are forwarded; a `provider.toml` projection is not persisted. |

Each key is probed with the standard values in
`ProviderSwitchActivationMatrix.probeValues` through
`LaunchAgent.passthroughEnvironment`, the canonical single-Mac
`LaunchAgent.makeServicePlist`, and
`ServingPerformanceProfiles.runtimeOverridesAreAbsent`. A probe records:

- the raw operator input (what a foreground process sees);
- the value `passthroughEnvironment` returns;
- the value the installed single-Mac plist writes;
- whether the probe entry leaves a reviewed serving profile valid.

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
the profile, geometry and capacity overrides drop it.

`suppressedWhenInjected` records whether `passthroughEnvironment` drops a value
marked as injected by `SDKFeatureDefaults` (a release's own default is never
persisted as an operator value). Forwarding alone does not prove the pinned SDK
or provider reads a key; the [configuration reference](configuration.md) names
each key's reader, default and rollback value.

## Using the command

`darkbloom switch-matrix` is read-only. It never reads the installed plist,
calls `launchctl` or changes a running service. Restarting an installed job
reuses its saved plist; to change its environment, stop and start with the
intended environment so `darkbloom start` regenerates the plist.

| Flag | Effect |
|---|---|
| `--key <KEY>` | Show one environment key (exit 1 with an unknown key). |
| `--json` | Emit the summary and full rows as JSON. |
| `--markdown` | Emit the matrix as a Markdown table. |
| `--environment` | Show only known keys set in this process's environment, with the value the service plist would persist, the reviewed-profile result and status (`forwarded`, `canonicalized`, `foreground-only`, `empty-dropped`). |

The matrix is also exercised by `ProviderSwitchActivationMatrixTests` in
`provider-swift/Tests/ProviderCoreTests/Config/`, which re-probes every key
through the production functions and checks this page and the CLI reference
remain linked.

See also [LaunchAgent environment passthrough](../provider/cli-reference.md#launchagent-environment-passthrough)
and the [configuration reference](configuration.md).
