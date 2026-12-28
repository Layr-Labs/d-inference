# Provider trust with App Attest

> Last updated: 2026-12-28

Qualified App Attest is the only provider authorization path. This explanation separates App Attest authorization from the shared dispatch checks, from the legacy evidence fields that remain, and from claims App Attest does not prove. The [authorization reference](../../reference/provider-authorization.md) owns configuration, deadlines and migration procedures.

## Context

Current backend behavior is owned by the latest default branch of
`Layr-Labs/darkbloom-platform`; no backend implementation is retained here.
Immutable links below are reviewed evidence, not current source or deployment
state. Defaults and version floors quoted from those pins describe those
revisions only. The [reviewed authorization contract](https://github.com/Layr-Labs/darkbloom-platform/blob/20b821646acfbf0968d1c30239cb583eeb0fa2bc/docs/reference/provider-authorization.md)
separates basic serving from stricter recurring receipt monitoring for rewards. Missing recurring receipt/risk evidence alone does not block
otherwise valid basic serving or extend any proof or policy deadline.

A legacy `trust_level` is not the serving decision. An App Attest connection can retain `self_signed` while being authorized. The coordinator evaluates App Attest serving in [coordinator/registry/app_attest_authorization.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/app_attest_authorization.go) (`providerAppAttestServingAuthorizedLocked`) and [coordinator/registry/attestation_policy.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/attestation_policy.go) (`providerSupportsPrivateTextAuthorizationAtLocked`).

App Attest protocol names still contain `shadow` because observation and enforcement share the exchange. Observation alone grants no serving permission. [coordinator/appattest/service/config.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/appattest/service/config.go) (`ConfigFromEnvironment`) defaults shadow and serving off, with rollout at zero, at that revision. [deploy/environments/prod.env](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/deploy/environments/prod.env) is a sanitized reference, explicitly not the live configuration. [deploy/gcp/prod/refresh-env.sh](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/deploy/gcp/prod/refresh-env.sh) preserves runtime settings. These files establish supported behavior and defaults, not current fleet activation. The sanitized fleet version floor is `0.9.5`; [coordinator/api/releases/owner.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/releases/owner.go) (`belowMinProviderVersion`) rejects a missing version whenever a floor is configured. This routing check is separate from App Attest protocol negotiation.

The coordinator serves only App Attest protocol 3 for Apple proof exchanges. Protocol 1/2 registrations receive no Apple-operation frames, and pre-v3 stored enrollments cannot resume. The former claimed-version gate is gone; the protocol capability selects the exchange, while verified code, qualification and shared routing policy still determine serving. Code: [coordinator/appattest/service/session.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/appattest/service/session.go) (`startAppAttestShadow`), [coordinator/internal/appattest/transcript/binding.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/appattest/transcript/binding.go) (`Prepare`) and [coordinator/appattest/authorization.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/appattest/authorization.go) (`EvaluateAuthorization`).

The default-off [supervised worker](identity-binding.md#supervised-app-attest-worker-candidate)
changes where the provider performs Apple calls, not the authorization boundary.
[Endpoint resumption](identity-binding.md#same-process-endpoint-resumption) uses
a separate protocol-1 custody exchange; it creates no local trust and cannot
extend Apple proof lifetime.

## Mechanism

A Mac below macOS 27 cannot use App Attest and has no fallback.

Base rewards require current qualified App Attest authorization; existing
economics guards still apply. Inference/work earnings remain unchanged, and this
does not claw back historical rewards. See [billing](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/billing.md) for the settlement policy.

```mermaid
flowchart TD
  A["Verified App Attest v3 proof"] --> AP["Official build, accepted proof, current identity and bounded lease"]
  AP --> E{"Current App Attest authorization?"}
  E -->|yes| C["Shared liveness, runtime, encryption and model checks"]
  C --> H["Final handoff: recheck connection, binding and live policy"]
  H --> I["Commit frame to writer"]
  E -->|no| P["Public serving pending or denied"]
  D["Explicit security denial / credential revocation"] --> X["Fence matching live connections"]
  S["Shadow proof or optional diagnostics"] --> O["Observation only"]
  classDef evidence fill:#dbeafe,stroke:#1d4ed8,color:#172554
  classDef gate fill:#dcfce7,stroke:#15803d,color:#14532d
  classDef denied fill:#fee2e2,stroke:#b91c1c,color:#7f1d1d
  classDef observation fill:#fef3c7,stroke:#b45309,color:#78350f
  class A evidence
  class AP,E,C,H,I gate
  class D,X,P denied
  class S,O observation
```

The diagram describes public serving. Authenticated owner routing may relax the public trust floor and admit a private-only machine; it retains the common runtime/privacy/freshness and hard-denial gates. [coordinator/registry/owner_authorization.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/owner_authorization.go) (`ProviderOwnerServingAuthorized`) and [coordinator/registry/inference_authorization.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/inference_authorization.go) (`InferenceHandoff.Authorize`) enforce that separate policy.

| Evidence | Establishes | Does not establish | Code |
|---|---|---|---|
| Legacy SE-signed registration/status | Signature validity and binding of reported fields to the registered key | A self-signature alone does not independently certify key provenance or each reported fact | [coordinator/attestation/attestation.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/attestation/attestation.go) (`Verify`, `VerifyStatusSignature`) |
| APNs code identity and legacy release evidence | Legacy application/endpoint evidence subject to configured enforcement policy | Continuous measurement of every instruction or model computation | [coordinator/registry/attestation_policy.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/attestation_policy.go) (`codeAttestationEnforcedAtLocked`, `providerHoldsCurrentApplicationEvidenceLocked`) |
| App Attest enrollment/assertion | Verified credential, Mac access-policy and code evidence plus a signed current transcript | Authorization without official-build, accepted-proof and live connection checks; recurring receipt readiness for rewards | [coordinator/appattest/verify.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/appattest/verify.go) (`Verifier.Attestation`, `Verifier.Assertion`); [coordinator/appattest/authorization.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/appattest/authorization.go) (`EvaluateAuthorization`) |
| App Attest v3 hardware/status fields | App-origin claims bound to account, session, endpoint and verification key | Independent Apple certification of RAM, physical uniqueness or model execution | `provider-swift/Sources/ProviderAppAttest/ShadowProtocol.swift` (`clientHash`) |
| Public verification verdict | Coordinator observation of the applicable method at its source snapshot or final dispatch | A transferable grant or Apple-signed result receipt | [coordinator/registry/verification.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/verification.go) (`ProviderVerificationAndAuthorization`); [coordinator/registry/inference_authorization.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/inference_authorization.go) (`InferenceHandoff.Authorize`) |

## Invariants

1. **App Attest grants do not rewrite legacy evidence.** A current lease never sets `TrustHardware`, `MDAVerified` or `CodeAttested`. Common runtime/transport/privacy checks remain — [coordinator/registry/attestation_policy.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/attestation_policy.go) (`providerSupportsPrivateTextAuthorizationAtLocked`).
2. **Selection is not final authorization.** Every inference handoff rechecks current connection, account/machine/endpoint binding and applicable policy after frame preparation and owner acknowledgment. Later invalidation fences subsequent handoffs but cannot recall committed frames — [coordinator/registry/inference_authorization.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/inference_authorization.go) (`WriteInferenceTextDeferred`, `InferenceHandoff.Authorize`).
3. **Missing evidence and hard denial differ.** Expiry or a transient lookup/Apple failure cannot extend App Attest permission, and there is no other evidence to fall back to. Explicit credential revocation and security denial fence matching live connections — [coordinator/appattest/service/authorizer.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/appattest/service/authorizer.go) (`refresh`); [coordinator/registry/app_attest_authorization.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/app_attest_authorization.go) (`RevokeAppAttestCredential`); [coordinator/registry/app_attest_denial.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/app_attest_denial.go) (`denyAppAttestProviderLocked`).
4. **Official registration is not runtime authorization.** Trusted CI registers the complete official identity through the existing scoped release API. Serving still requires real, durably accepted Apple proof, matching official code/runtime hashes, and current revocation evidence. Recurring receipt readiness separately gates rewards. Apple's truncated measurement must uniquely bind the durable full hash. Earlier implementation evidence remains in [coordinator/appattest/service/build_qualifications.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/appattest/service/build_qualifications.go) (`applyBuildQualification`) and [coordinator/registry/app_attest_authorization.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/app_attest_authorization.go) (`providerHasAppAttestAuthorizationLocked`); current policy is platform-owned.

CI and repository writers are trusted for official build identity, not proof
that runtime Apple APIs work. Per-release hardware qualification and manual
approval are not required; optional hardware smoke is separate. Deploy the
matching platform persistence change before using the provider workflow. See
[official-build registration](https://github.com/Layr-Labs/darkbloom-platform/blob/master/docs/reference/provider-authorization.md#durable-build-qualification).
For existing deployments only, `applyBuildQualification` can use configured exact build/code mappings for a full Apple measurement when no durable row exists and the qualification snapshot is fresh. Durable rows and revocation tombstones override this compatibility path; truncated measurements and new release publication require durable qualification.

5. **Legacy evidence cannot use the retired downgrade exceptions.** Every registration blob must meet `RegistrationAttestationMaxAge`, regardless of its claimed provider version. A challenge for an attested SE key requires a valid `status_signature`; missing SIP or Secure Boot status fails the challenge. These checks constrain signed claims and freshness, not independent physical measurement — [coordinator/api/provider/trust/attestation.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/provider/trust/attestation.go), [coordinator/api/provider/trust/attestation.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/provider/trust/attestation.go), [coordinator/internal/provider/challenge/challenge_verify.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/provider/challenge/challenge_verify.go) (`VerifyProviderAttestation`, `verifyChallengeResponse`).
6. **Onboarding is not permission.** Setup installs no profile and waits for App Attest. An old Darkbloom enrollment profile does nothing; the provider only reads `profiles status -type enrollment` unprivileged, names the profile and opens System Settings, the operator removes it, no coordinator decision is involved, and an employer's profile is never offered (`parseMDMEnrollmentStatus`; `UnenrollKeepServingTests`, `MDMEnrollmentTests`; the unprivileged read is a regression check in `scripts/test-provider-profiles-unprivileged.py`) — `provider-swift/Sources/darkbloom/EnrollCommand.swift` (`Enroll.guidance`); `provider-swift/Sources/darkbloom/UnenrollCommand+KeepServing.swift` (`guideRetiredProfileRemoval`).

Autopilot reward qualification checks the App Attest lease at the original
server receive time, while retaining current binding, revocation and privacy
checks. Processing a queued frame after a new grant cannot backdate its
qualification. This historical financial check does not replace the current-time
serving handoff gates above; see the [billing mechanism](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/billing.md#autopilot-rewards)
and [coordinator/registry/autopilot_reward_snapshot.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/autopilot_reward_snapshot.go) (`AutopilotRewardDeclarationAt`).

### Serving processes start from Darkbloom's service

A release build serves the network only from Darkbloom's background service:
the provider's launchd job, or a part that the service runs (the always-on
member under its supervisor, a pair's member under the cluster service). The
check reads facts from macOS, not from any service the starting program could
answer, except the job's label, which is the `XPC_SERVICE_NAME` environment
variable the launcher sets. Any other start says so, asks launchd to start the service and exits
(`provider-swift/Sources/ProviderCore/Service/ServiceLaunchCheck.swift`,
`Start.requireServiceLaunch`). The check relies on macOS 15.4 and later, where
macOS reports each process's original parent. A build switch
(`ServiceLaunchCheck.requiresOriginalParentInThisBuild`, on in current builds)
makes the check require that fact: before macOS 15.4, a network-serving start is
refused and says to update macOS. Debug builds do not enforce it.

### Service lookups answered by launchd

Everything a serving provider asks of macOS by service name (logging,
preferences, keychain and Secure Enclave keys, trust evaluation, Metal
compilation, Disk Arbitration, the fan helper) goes through the bootstrap port
the starting program gave it. libxpc checks each lookup reply against the
kernel's audit trailer: launchd (pid 1, root) must have sent it, for this
process's own pid and pid version. So a bootstrap port another program serves
fails every lookup rather than answering it. libxpc skips that check in
libsystem_kernel's build-chroot mode, which the starting environment
(`XBS_IS_CHROOTED=1`) or a root-created `/AppleInternal/XBS/.isChrooted`
selects at process start. The startup re-exec removes the environment switch.
A release build refuses when the check still detects this mode, after the
launch check and without asking launchd to start it again
(`provider-swift/Sources/ProviderCore/Service/BootstrapLookupCheck.swift`,
`Start.requireServiceLaunch`). The libxpc check is undocumented (read from its
code on macOS 27.0), and it proves that launchd answered, not which job a name
resolves to: T-071 in the [threat model](../../threat-model.yaml) lists the
services the serving path looks up and the residual.

### What the launch check cannot see: the bootstrap port

Every Mach and XPC service a process looks up (the keychain, trust evaluation,
helpers) is answered through its bootstrap port, and the program that starts a
process chooses it. XNU copies it from the parent at fork and spawn
(`ipc_task_init`, `osfmk/kern/ipc_tt.c`), lets a spawner set it for the child
(`exec_handle_port_actions`, `bsd/kern/kern_exec.c`) and keeps it across exec:
`ipc_task_reset`, which the setuid exec path runs, resets the task's control
and exception ports but not the bootstrap port. The launch check above keeps
terminals and other programs from starting a serving provider, but a launchd
job is the Mac owner's to write: its program can set a bootstrap port and then
execute `darkbloom` in the same process, which launchd started, under the
provider's label. Nothing a Developer ID process can read tells those apart.
Apple's launch constraints do not either: the kernel evaluates a parent
constraint against the original parent (`mac_proc_check_launch_constraints`,
`security/mac_process.c`, which passes `proc_original_ppid`), and that is
launchd in both cases. The `launch-type` fact does not separate them for a
LaunchAgent either. XNU sets it only from the spawn attributes
(`psa_launch_type`, default `CS_LAUNCH_TYPE_NONE`), and launchd starts a
third-party LaunchAgent with type 0, the same as a shell. This was tested on
macOS 27.0 (26A428) with ad hoc executables run as LaunchAgents in the user's
GUI domain:

| Executable's constraint | Started by | Result |
|---|---|---|
| self `launch-type` 0 | launchd (agent) | runs |
| self `launch-type` 1, 2 or 3 | launchd (agent) | refused (`OS_REASON_CODESIGNING`) |
| parent `is-init-proc` | launchd (agent) | runs |
| parent `is-init-proc` | an agent's program that executes it in place | runs |
| self `launch-type` 1 | a program that sets type 1 itself (`posix_spawnattr_set_launch_type_np` with `POSIX_SPAWN_SETEXEC`), from a shell or an agent | refused |

AMFI refuses a launch type that a third-party spawner claims for itself. A
separate serving executable constrained to type 1 and to launchd as its parent
therefore cannot run as Darkbloom's LaunchAgent at all. Whether launchd gives
a LaunchDaemon type 1 was not tested: that needs root, and a daemon would run
the provider as root rather than as the Mac's user. Checking a lookup from inside the process proves nothing
either, since whoever answers the port can answer one lookup truthfully and
the next falsely. The provider therefore does not treat its bootstrap
namespace as trusted: each service the serving path relies on has to be
checked by itself, and coordinator attestation decides whether it serves. A
constraint on the main executable is also ruled out because the same
executable runs `doctor`, `status` and `start` from terminals; moving serving
into a separate constrained executable would not close the case above.

This is an open residual, not an accepted one (`T-064`). It covers both the
main process's bootstrap port and a launchd job that is only a wrapper around
`darkbloom`, which the launch check cannot tell apart from launchd starting
it directly. Accepting either is a maintainer risk decision that has not been
made. Until then, the mitigation is the per-service checks and coordinator
attestation described above.

### Cluster workers start only under the provider

The worker is the one helper that receives prompts, so a release signs it with
a parent launch constraint: its parent must be signed by team `SLDQ2GJ6TL` as
`io.darkbloom.provider`, with a Developer ID signature (validation category 6)
(`scripts/sign-cluster-helpers.sh`). The kernel has AMFI evaluate it when it
executes the worker; an unsatisfied constraint kills the worker before its
first instruction. A worker therefore always inherits a Darkbloom provider
process's bootstrap port and exception handlers, which that process's own
checks cover, and never those of another program that starts it directly. A
signed provider launches only a worker whose file and kernel-validated image
carry the constraint (`DistributedInstalledLaunchImage.require`), and the
release lane decodes it and sees the final worker refused when its shell starts
it, on a runner that enforces launch constraints
([cluster helpers](../../operations/provider-release.md#cluster-helpers)).
Each executable's `--report-startup-hardening` record lists the constraints of
the image the kernel validated for it (`launch_constraints`, read with
`CS_OPS_BLOB`). The placement tool, which runs over SSH and holds no prompt,
the enclave helper, which the installer runs, and the fan helper, which runs
under `sudo`, carry none. Limits: the kernel hands AMFI the original parent's
process ID, so a parent that exits while its child waits to execute the worker leaves
that ID free for reuse; the constraint does not cover the provider's own
launch (above); and the release's own test run cannot start the signed worker
through a signed provider without a model, so that path is exercised by
cluster serving itself.

### Where serving processes run from

The registration reports where the provider's executable, and every other image
it loaded from outside the system's shared cache, sits
(`privacy_capabilities.serving_volume`): `internal` (an internal, fixed, local
APFS or HFS+ volume), `network`, `disk_image`, `removable`, `external` or
`unknown` (`provider-swift/Sources/ProviderCore/Service/ServingVolumeCheck.swift`).
The facts come from the file the kernel mapped for each image, not the path it was
loaded by, then the mounted file system (`getfsstat`) and Disk Arbitration. A
release build serves the network only from the internal disk. A refused start
exits 1 without asking launchd to start it again (`Start.requireServiceLaunch`).
The coordinator decides what the reported class means
for routing: `internal` grants nothing, and another class can only narrow where the
provider is eligible.

When the coordinator refuses a connection on that class
(`serving_volume_off_internal_disk`), `darkbloom status` and `doctor` say which
image runs off the internal disk, the provider's executable or a library it loaded,
and the class of its volume, never a path or a volume name
(`ServingVolumeCheck.redactedRefusal`). The words are the serving provider's own:
it records its reading in its state file (`DaemonState.servingVolumeRefusal`),
because the command may run from another copy. The advice for the executable is to
install Darkbloom in `/Applications` on the internal disk and restart. For a
library, moving Darkbloom may not help: the advice is to remove what loads it from
that volume (a `DYLD_*` setting in the launch environment, or a library installed
there, such as a Homebrew prefix) or to move it to the internal disk. Model files
are not loaded images, so they can stay on an external disk
(`provider-swift/Sources/ProviderCore/Diagnostics/ServingReadiness.swift`). An older
provider records no reading, and the advice names the rule alone.

### Boot settings a release build must read

The provider serves the network only with SIP at Apple's default configuration,
a Secure Boot policy that is not Reduced or Permissive, and authenticated root
(the signed system volume check) not off
(`provider-swift/Sources/ProviderCore/Security/BootSecurity.swift`,
`BootSecuritySnapshot.servingRefusals`). A release build also refuses when the
Secure Boot policy, authenticated root or process sandbox status can't be read
(`BootSecuritySnapshot.refusesUnread`, set from
`ServiceLaunchCheck.enforcedInThisBuild`); a debug build only warns. The service
then holds without connecting, as for a setting that is off, and publishes
`secure_boot_unread`, `authenticated_root_unread` or `process_sandbox_unread` in its state
(`DaemonState.bootSecurityHold`); `status` and `doctor` name it, and the remedy is
to run `darkbloom doctor` until it reads the setting, then `darkbloom restart`.
The hold does not read again.

| Setting | Reading | When it can't be read |
|---|---|---|
| Secure Boot policy | `system_profiler -json SPiBridgeDataType`, a child process (`SecureBootPolicy.read`); the service reads again for up to a minute at startup (`SecureBootPolicy.readRetrying`). The tool prints the value in the Mac's primary language, so it names a policy only when it exactly matches Apple's English label or a translation in Apple's own table on the Mac or the provider's copy of it, and every match names the same policy (`SecureBootLabels`); any other value is unread | Release: hold `secure_boot_unread`. Debug: warn, register `secure_boot: unknown` |
| Authenticated root | The kernel's SIP value, in process (`csr_get_active_config`, `CSR_ALLOW_UNAUTHENTICATED_ROOT`); `csrutil authenticated-root status` and `diskutil info /` cross-check it and can only turn it off (`BootSecuritySnapshot.authenticatedRoot(kernel:command:)`, `authenticatedRootPolicy`) | Only when neither the kernel's value nor the commands answer. Release: hold `authenticated_root_unread`. Debug: warn, leave `authenticated_root` out |
| Process sandbox | `sandbox_check` through `provider_sandbox_check_self` (`ProcessSandbox.current`) | Release: hold `process_sandbox_unread`. Debug: warn |

No public macOS interface reports the Secure Boot policy inside a process, so it
keeps its child-process reading. Since `0.10.24` a held release build also looks
for a newer release while it holds (not where automatic updates are off, or on a
cluster member) and restarts so that its next start installs it
(`provider-swift/Sources/ProviderCore/ProviderLoop+BootSecurityHoldUpdate.swift`),
and the attestation challenge's security reads
(`provider-swift/Sources/ProviderCore/Security/SecurityHardening.swift`) each
get at most 5 seconds (`BootSecuritySnapshot.liveRunner`): a setting that gets
no reading in time is reported as not passing, never as safe. A Mac whose reads fail for an ordinary reason
stops serving. The coordinator counts registrations that report `secure_boot:
unknown` (`providers.secure_boot_unknown`, `provider_secure_boot_unknown_total`
in [coordinator/api/provider/self_reported_values.go](https://github.com/Layr-Labs/darkbloom-platform/blob/edaee9dbf8390bbf6f0984b43abf99833010b61c/coordinator/api/provider/self_reported_values.go#L28-L50)
(`observeSecureBootUnknown`)), which estimates how many. Its own switch,
`EIGENINFERENCE_SECURE_BOOT_UNKNOWN_ENFORCED` in
[coordinator/app/boot_security_eligibility.go](https://github.com/Layr-Labs/darkbloom-platform/blob/edaee9dbf8390bbf6f0984b43abf99833010b61c/coordinator/app/boot_security_eligibility.go#L36-L63)
(`configureSecureBootUnknown`), makes such a registration ineligible and is
off (observe-only) by default at that revision.

### Startup environment and Metal capture

The CLI checks the inherited environment immediately after
`ProcessStartupHardening.applyAtLaunch` and its terminal startup self-report
(`ProcessStartupHardening.reportIfRequested`). If it finds a forbidden capture,
injection or debug setting, `PreDyldTrampoline.reexecIfNeeded` clears Mach
exception ports, sets both core dump limits to zero and re-executes the same
binary with a scrubbed environment. The loop guard permits one re-exec, and an
exposing handler observed before it remains a serving refusal. The sanitized
environment applies to dyld on the second exec.

Then, before AppKit starts or any image exists, `darkbloom` and the cluster
worker hold Core Image's and ImageIO's diagnostics off (`CoreImageDiagnostics`).
Each setting that writes, prints, captures or changes what they decode or
render (`CI_PRINT_TREE`, `IIO_SAVEINPUTDATA`, `CI_NO_RENDER` and others) is set
to `0` and must read back; Core Image takes the environment's value over a
stored preference. Every other `CI_*` and `IIO_*` variable is removed. A
setting that cannot be held off, because `0` is no off value for it (a log
file, or `CI_FILTERS_DIR`, a directory Core Image loads filters from), must
not be stored in the `com.apple.coreimage` or `com.apple.ImageIO` preferences
(the user's, the host's, a global or a configuration profile's). If any of
this fails, `darkbloom` runs only its read-only diagnostics and the worker
exits; both check again before each request image and refuse it if a setting
has been stored since. Next, a serving start's environment is reduced to what
serving uses (`ServingProcessEnvironment.scrubAtLaunch`), before the SDK
defaults or MLX read it: MLX keeps some settings, such as its GPU
architecture, from their first read. The forwarded-value check comes first: a
key the LaunchAgent forwards stays only at a value the installed service would
carry, so `MLX_ENABLE_TF32` stays only at exactly `0` or `1`. A start that
leaves a setting out for this reason says so once on standard error: the
setting's name and the values the service takes, never the value it was given
(`ServingProcessEnvironment.ignoredLine`). Where a Qwen4 profile setting is
turned off by another value than `0`, `0` stands for that value, as in the
installed service's own file (`LaunchAgentForwardingRegistry.zeroStandsFor`).
Only the MLX settings the provider documents
(`ServingProcessEnvironment.honouredMLXKeys`) that the LaunchAgent does not
forward stay at any value. A setting that writes request content
(logits, token IDs or error text: `ServingProcessEnvironment.requestDataKeys`)
is removed there by a release build, whether or not that build reads it; a
debug build keeps it for diagnosis. For example, the scrub uses
`DeveloperSwitch.debugLocalErrors.environmentKey` even though the local API's
error logging in `CORSResponder` compiles only under `#if DEBUG`.
A release build also removes an
operator's Qwen4 n-gram residency (`DARKBLOOM_QWEN4_PLE_RESIDENCY`,
`DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD`; `ServingProcessEnvironment.allowsQwen4SSDOffload`):
network serving then pins the table in memory
(`Qwen4NgramResidency.enforceMemoryResidencyForNetworkServing`), the scrub
keeps only those pinned values, and its LaunchAgent forwards neither key. A
cluster worker the provider starts gets
only the environment its owner builds, which never holds one. When the serving
process collects its posture, it checks again and computes `env_scrubbed`: true
only when the launch scrub ran, every pinned setting held, none that cannot be
pinned is stored and nothing disallowed or writing request content remains.

Release network serving requires a verified app bundle and a native Metal
device. `MetalCaptureGuard` checks the Objective-C class for wrapper names and
an allowlisted driver prefix, checks whether Metal supports GPU trace capture,
and checks loaded images for capture or debugging libraries. A refusal stops
foreground startup or keeps the service in its `metal_capture` hold.

The loaded-image rule is the same in every build environment
(`MetalCaptureGuard.refusesLoadedImage`). It refuses an image that captures,
transports or replays the process's Metal work, matched by file name in any
casing: any name that starts with `GPUTools` (`GPUToolsCapture`,
`GPUToolsCaptureODIE`, `GPUToolsCaptureCoreAI`, `GPUToolsTransport`,
`GPUToolsCore`) and `libViewDebuggerSupport.dylib`. It does not refuse
`MetalTools`: that library is in Foundation's own dependency tree (MPSCore links
it), so it is loaded in every process with capture off (macOS 27.2.1), and
refusing it would refuse every Mac. Capture turned on is still refused by the
pre-dyld environment strip, the device-wrapper and GPU trace checks above and
the absence of get-task-allow.

## Failure modes and limits

| Failure or adversarial action | Consequence / residual risk | Threat-model entries |
|---|---|---|
| Start the provider under a launchd job whose program sets the bootstrap port, then executes `darkbloom` | The launch check and launch constraints both see launchd; every service lookup is answered by the owner's port, so each service the serving path uses must be checked by itself | `T-064` |
| Start the cluster worker from another program | The kernel kills it before its first instruction (parent launch constraint); a signed provider refuses a worker without the constraint | `T-064` |
| Reuse shadow output, enrollment success or a stale badge as authorization | Must remain observation; public and owner policy must remain distinct | `T-052`, `T-058` |
| Expire/revoke/replace a provider between selection and write | Final handoff rejects stale authorization; committed frames remain in flight | `T-053` |
| Revoke a qualified build or collide a truncated measurement | Fresh durable policy must reject stale/ambiguous approval | `T-054` |
| Reinstall, rotate credentials or inflate hardware claims | Known associations deduplicate rewards; they do not prove unique physical hardware or certified capacity | `T-055` |
| Compromise the running provider or substitute computation | Process memory/GPU remain the inference endpoint; neither path supplies a computation proof | `T-056` |
| Lose Apple/receipt availability | App Attest may become pending; there is no fallback and no automatic relaxation of authorization | `T-023`, `T-057` |
| Answer the provider's service lookups from something other than launchd | libxpc refuses replies not sent by launchd for this process; a release build refuses to serve where that check is off. Which job launchd resolves a name to is not checked | `T-071` |
| Leave Secure Boot or authenticated root unreadable on a Mac with a lowered setting | A release build holds as for a setting that is off; a debug build only warns. Secure Boot keeps a child-process reading, and the hold does not read again | `T-076` |

Platform security, signed-artifact qualification and physical SIP/boot transitions need adversarial evidence on supported hardware. Synthetic tests establish code behavior, not resistance to every host compromise. The [encryption explanation](encryption.md) owns the plaintext and key-lifetime model; attestation does not alter it.

In a release build, an app bundle that fails `verifyBundleSignature` (`SecurityHardening.swift`) keeps Darkbloom serving off like a boot-security refusal (`SecurityPosture.servingRefusals`, hold kind `bundle_signature`, shown by `status` and `doctor`), and the registration's `privacy_capabilities` reports the result as `bundle_signature`; a debug build only logs the failure. `verifyBundleSignature` runs `codesign --verify --strict -R=<DarkbloomSigningIdentity.requirement>`, so a modified bundle or one re-signed ad-hoc or with another certificate fails, not only an unsigned one; `codesign --display --verbose` hardened-runtime detection reads the `flags=...(...)` field of the CodeDirectory line, not a substring of the executable path. `verifyBundleSignature` waits for `codesign` with no time limit, so a stuck child holds up that check. The exit comes from `ProcessExitObserver`, which does not run the calling thread's run loop. `checkMDMEnrollment` reads `profiles status` through `SecurityCommandRunner.live`, also without a time limit.

A build made with SDK 27.2 must not compare Dates with `>=` or `<=`. SDK 27.2
back-deploys those two operators as weak imports, and pre-release macOS 27.2
builds (26B5091g) lack them. The App Attest key-generation budget, enrollment
resume, stall restart and key history checks then jump to address 0 and the
provider crashes in a loop. App Attest stays pending on that Mac; the crash
relaxes no authorization. These checks use `timeIntervalSince(_:)`, with the
same thresholds. The release build refuses a binary that imports either symbol
(`scripts/check-provider-weak-imports.py`, see the
[build guide](../../developer/build.md#sdk-27-release-builds-and-caches)).

## Code map

| Concern | Entry points |
|---|---|
| Shared authorization and owner exception | [coordinator/registry/attestation_policy.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/attestation_policy.go), `routing_eligibility.go`, `owner_authorization.go` |
| Proof and bounded authorization | [coordinator/appattest/verify.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/appattest/verify.go), `authorization.go`, `service/authorization_identity.go`, `service/authorizer.go` |
| Binding and final socket handoff | [coordinator/registry/inference_authorization.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/inference_authorization.go); [coordinator/internal/inference/providerwire/provider_frame_handoff.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/inference/providerwire/provider_frame_handoff.go) (`WriteDeferred`) |
| Provider endpoint custody and transcript | `provider-swift/Sources/ProviderCore/ProviderLoop+AppAttestShadow.swift`; `provider-swift/Sources/ProviderAppAttest/ShadowProtocol.swift` |
| Shadow request validation | `provider-swift/Sources/ProviderAppAttest/AppAttestShadowClient.swift` requires canonical standard base64 for the 44-character session and 32-byte endpoint key and a lowercase-hex 64-character account scope, matching `WorkerRequestValidation` |
| Boot settings serving gate | `provider-swift/Sources/ProviderCore/Security/BootSecurity.swift` (`BootSecuritySnapshot.servingRefusals`); `provider-swift/Sources/ProviderCore/ProviderLoop+BootSecurityHold.swift` (`holdWithoutDarkbloomServing`) |
| Canonical risk register | [Threat model](../../threat-model.yaml), especially `TB-002`, `TB-009`, `TB-011`, `T-052`–`T-058` and `T-076` |

## Related

- [Provider attestation](attestation.md) — legacy evidence fields, App Attest policy and routing details.
- [Old Darkbloom profile cleanup](enrollment.md) — the provider's unprivileged profile notice and removal guidance.
- [Identity binding](identity-binding.md) — key custody and transcript bindings.
- [Serving authorization reference](../../reference/provider-authorization.md) — exact controls, deadlines and qualification.
- [Hybrid trust review](../../reports/2026-09-27-hybrid-provider-trust-review.md) — scoped evidence and limits of this update.
