# Run a provider against staging or DevNet

> Last updated: 2026-12-04

How to connect a provider Mac to a coordinator other than production: the
staging coordinator, DevNet, or one you run yourself. It covers what to check
first, the two ways to install, linking an account, how to verify the
connection, and how to switch back. It is written for testers and security
reviewers. Production setup is in the [quickstart](./quickstart.md) and
[installation](./installation.md).

## Coordinators

Each build environment has its own coordinator and its own install identity
(`provider-swift/Sources/ProviderBuildEnvironment/Identity.generated.swift`).
The three identities can be installed side by side on one Mac.

| | Production | DevNet | Staging |
|---|---|---|---|
| Coordinator (HTTP) | `https://api.darkbloom.dev` | `https://api.dev.darkbloom.dev` | `https://api.staging.darkbloom.dev` |
| Provider WebSocket | `wss://api.darkbloom.dev/ws/provider` | `wss://api.dev.darkbloom.dev/ws/provider` | `wss://api.staging.darkbloom.dev/ws/provider` |
| CLI | `darkbloom` | `darkbloom-dev` | `darkbloom-staging` |
| Install directory | `~/.darkbloom` | `~/.darkbloom-dev` | `~/.darkbloom-staging` |
| Config directory | `~/.config/darkbloom` | `~/.config/darkbloom-dev` | `~/.config/darkbloom-staging` |
| Release version form | `X.Y.Z` | `X.Y.Z-dev.branch.N` | `X.Y.Z-staging.N` |

All three download models from `https://models.darkbloom.ai`. The console that
`darkbloom login` sends you to is set by the coordinator, not by the provider
build (`EIGENINFERENCE_CONSOLE_URL`). Staging's is
`https://console.staging.darkbloom.dev`
([deploy/gcp/staging/env-overrides](https://github.com/Layr-Labs/darkbloom-platform/blob/49a7798fd5cfa398804148ae4ab2bc90a4e5c209/deploy/gcp/staging/env-overrides)).

## Before you start: check the coordinator

```bash
COORD=https://api.staging.darkbloom.dev      # or https://api.dev.darkbloom.dev
curl -fsS "$COORD/health"                    # status, providers_online, coordinator version and build_commit
curl -fsS "$COORD/v1/releases/latest?platform=macos-arm64"
```

- **The release check must return a release.** Release registration is
  per coordinator. A coordinator with no active macOS release answers
  `no active release for platform macos-arm64`. Its `install.sh` then stops at
  step 1/5, and no provider connecting to it can get an App Attest serving
  grant: the grant needs the provider's version, binary hash and metallib hash
  to match an active release *on that coordinator*
  ([`app_attest_release.go`](https://github.com/Layr-Labs/darkbloom-platform/blob/49a7798fd5cfa398804148ae4ab2bc90a4e5c209/coordinator/api/releases/app_attest_release.go)).
  If it fails, ask the coordinator's operator to register the release you
  intend to run.
- **`build_commit` in `/health`** tells you which coordinator build you are
  testing. Compare it with production's `/health` if you need the same build.
- **Trust settings are the coordinator's, not the provider's.** A coordinator
  whose `EIGENINFERENCE_DEPLOYMENT_ENVIRONMENT` is `development` accepts
  `EIGENINFERENCE_MIN_TRUST=self_signed` and does not require an App Attest
  grant on every connection. Unset or `production` is a production deployment,
  which requires the grant on every connection and refuses a floor below
  `hardware`
  ([`deployment.go`](https://github.com/Layr-Labs/darkbloom-platform/blob/49a7798fd5cfa398804148ae4ab2bc90a4e5c209/coordinator/config/deployment.go),
  [`app_attest_authorization.go`](https://github.com/Layr-Labs/darkbloom-platform/blob/49a7798fd5cfa398804148ae4ab2bc90a4e5c209/coordinator/registry/app_attest_authorization.go)).
  To test attestation as production enforces it, the coordinator must run as
  a production deployment. See [attestation](./attestation.md) for what each
  check proves.

## Option A: the environment's own build

When the coordinator has an active release for its own environment, install
from that coordinator. The installer picks the identity from the release's
version (`select_provider_identity` in `scripts/install.sh`) and installs it
beside any production install:

```bash
curl -fsSL https://api.dev.darkbloom.dev/install.sh | bash   # DevNet: installs darkbloom-dev
exec $SHELL -l
darkbloom-dev start
darkbloom-dev login
```

A staging release (`X.Y.Z-staging.N`) installs `darkbloom-staging` the same way
from `https://api.staging.darkbloom.dev/install.sh`. Staging releases are
published only when the `STAGING_ENABLED` repository variable is on
([provider release](../operations/provider-release.md#staging-build-identity)).

## Option B: a production build pointed at another coordinator

Use this to test the exact signed production release against a non-production
coordinator. That coordinator must have the same release registered (see
[Before you start](#before-you-start-check-the-coordinator)).

1. Install the production release:

   ```bash
   curl -fsSL https://api.darkbloom.dev/install.sh | bash
   exec $SHELL -l
   darkbloom --version
   ```

2. If this Mac is already linked to an account on another coordinator, unlink
   it. `darkbloom logout` stops the provider, revokes the saved token with the
   coordinator that issued it, and removes the local credentials
   (`provider-swift/Sources/darkbloom/LogoutCommand.swift`). `darkbloom login`
   refuses while a token is saved
   (`provider-swift/Sources/ProviderCore/Auth/DeviceCodeLogin.swift`).

   ```bash
   darkbloom logout
   ```

3. Point the config at the other coordinator. Edit
   `~/.config/darkbloom/provider.toml` (create it if missing):

   ```toml
   [coordinator]
   url = "wss://api.staging.darkbloom.dev/ws/provider"
   ```

   A production build serves only over `wss://` or `https://` and refuses
   `ws://` and `http://`. DevNet and staging builds also accept plain `ws://`
   for local test coordinators
   (`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorTransportPolicy.swift`).

   Edit the file after installing. The installer binds the config to the
   coordinator that served it: the production `install.sh` removes any
   `[coordinator] url`, and another coordinator's `install.sh` writes its own
   (`bind_provider_coordinator` in `scripts/install.sh`). Re-running the
   production installer therefore moves this Mac back to production; add the
   line again afterwards. `darkbloom update` does not change the file.

4. Start the provider with `start`, not `restart`:

   ```bash
   darkbloom start
   ```

   `start` writes the coordinator URL into the provider's LaunchAgent.
   `darkbloom restart`, `darkbloom update` and the watchdog reuse the URL
   already written there, so after changing `url` only `start` switches the
   running provider
   (`provider-swift/Sources/ProviderCore/Service/LaunchAgent+ServingJob.swift`).
   `darkbloom start --coordinator-url <wss-url>` changes only the service and
   start's own link prompt; plain `darkbloom login` still uses the configured
   coordinator, so prefer the config key.

5. Link the Mac to an account on that coordinator:

   ```bash
   darkbloom login
   ```

   It asks the configured coordinator for a device code, prints the link and
   the code, and opens the browser. Sign in to that coordinator's console and
   enter the code. The token is saved to `~/.darkbloom/auth_token`
   (`provider-swift/Sources/ProviderCore/Auth/DeviceAuth.swift`). Use the
   CLI for this: the desktop app opens sign-in links only on
   `console.darkbloom.dev` (`desktop-app/src/main/security.ts`).

### What a production build does differently against another coordinator

- Its heartbeats report `coordinator_connection_check` as `host_differs`,
  because the build expects `api.darkbloom.dev`. The difference is logged
  once and the connection is never refused
  (`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorServerPin.swift`).
- Reinstall hints print the production `install.sh` URL
  (`provider-swift/Sources/ProviderCore/Diagnostics/ServingReadiness.swift`).
- If `provider.toml` cannot be read, the few commands that fall back to a
  default coordinator use production. Keep the file readable.

## Verify the connection

```bash
darkbloom status                                       # shows the configured coordinator URL
darkbloom doctor --coordinator https://api.staging.darkbloom.dev
curl -fsS https://api.staging.darkbloom.dev/health     # providers_online goes up by one
```

`darkbloom status` prints the URL in `provider.toml`, not the one the running
provider uses. If you changed the file without running `darkbloom start`, the
two differ. `doctor` lists serving authorization and the last reported
authorization ([doctor checks](./troubleshooting.md#doctor-checks)).

## Two test Macs

Set up each Mac on its own with the steps above. Each Mac is a separate
provider with its own Secure Enclave and App Attest keys. Both can be linked to
the same account or to different ones. Pairing two Macs into one provider over
Thunderbolt is a different setup ([two-Mac cluster](./two-mac-cluster.md)).

## Switch back to production

```bash
darkbloom logout
# delete the url line under [coordinator] in ~/.config/darkbloom/provider.toml
darkbloom start
darkbloom login
```

With no `url` line, the provider uses the production coordinator built into
the release. Re-running `curl -fsSL https://api.darkbloom.dev/install.sh | bash`
also removes the line; run `darkbloom start` and `darkbloom login` after it. To remove a side-by-side DevNet or staging install, run that
identity's own `darkbloom-dev uninstall` or `darkbloom-staging uninstall`
([uninstall](./installation.md#uninstall)).

## Related

- [Installation](./installation.md): what the installer verifies, updates and uninstall.
- [Attestation](./attestation.md): App Attest, trust levels and what the coordinator checks.
- [Troubleshooting](./troubleshooting.md): installer exits and `doctor` checks.
- [Provider release](../operations/provider-release.md): build identities and how staging releases are published.
