# Provider Attestation

> Last updated: 2026-12-16

Provider attestation binds keys and reported runtime identity to an approved
process. It does not prove model correctness, physical uniqueness, certified
RAM or guaranteed removal of plaintext from memory. External grant policy is
maintained in [platform attestation](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/security/attestation.md).

Current backend behavior is owned by the latest default branch of
`Layr-Labs/darkbloom-platform`. Immutable links here preserve reviewed evidence,
not current source or deployment state. No backend implementation is retained
in this repository. The [authorization reference](../../reference/provider-authorization.md)
describes the consumed contract; provider support does not activate platform policy.
App Attest is the only verification path.

## Provider connection control

`provider-swift/Sources/ProviderCore/ProviderLoop+Serve.swift` consumes
`app_attest_shadow`, `trust_status`, `attestation_challenge` and
connection invalidation independently of the ordered inference/model consumer.
These actor-isolated handlers do not await model work. A suspended model load,
or a cancel waiting for a two-Mac pair's engine, therefore does not postpone
starting App Attest, answering a challenge (the coordinator allows 30 s) or
writing received authorization to daemon state. Connect, disconnect and stream termination clear the old local
grant and invalidate the previous App Attest task generation before subsequent
challenges are handled. Delayed model cleanup does not clear a replacement
connection's grant.

The existing App Attest client and Apple-operation admission still serialize
proof work. Cancellation cannot cancel Apple's underlying native call. Apple
attests a key once, so the client also keeps the answer to an attestation: a
cancelled exchange keeps waiting for it, bounded by the callback deadline, and
records it as an uncancelled exchange would. Planned stops wait for it too; see
the [enrollment rules](../../reference/app-attest-shadow.md#bounds-and-credential-lifecycle). Replies
use the originating-socket `AppAttestShadowReply` capability, which rechecks the
current transport immediately before submission. A late callback therefore
cannot send an old proof through a replacement connection even before the
reader consumes disconnect. See the [reply contract](../../reference/protocol-messages.md#app-attest-endpoint-resumption-candidate).
Local Apple success is not a completed outbound write or coordinator acceptance.
This dispatch change adds no retry, grace period or trusted lifetime; the
coordinator still verifies fresh evidence and enforces expiry and revocation.
Synchronous actor occupation, system suspension, Apple service availability and
transport failure remain separate availability limits.

The separate [endpoint-resumption candidate](../../reference/protocol-messages.md#app-attest-endpoint-resumption-candidate)
answers directly in `CoordinatorClient` using the fixed process key and a fresh
socket nonce. It does no Apple work and creates no local authorization. The
existing responsive `app_attest_shadow` and `trust_status` handling above is
unchanged. Only a matching platform implementation can use the custody response
with retained evidence; it must preserve original proof deadlines and current
authorization/revocation checks. Provider support alone is not deployment or
native qualification evidence.

## Presentation and dispatch history

The provider reports the App Attest verdict; legacy fields remain as separate
evidence and never stand in for it. A
cached display, successful registration or historical dispatch verdict is not
current permission. Follow [provider diagnostics](../../provider/attestation.md)
and the [authorization contract](../../reference/provider-authorization.md).

## Context

The operator controls the Mac; the provider must preserve its hardened runtime,
key ownership and request boundaries. The Secure Enclave signs evidence, but
MLX inference runs outside the enclave. Read the [privacy model](encryption.md)
before interpreting a trust badge as an information-flow guarantee.

Generic client-reported Apple API failures (`apple_error`) use bounded exchange recovery under the platform policy below. They are unknown observations, not verified security denials. Retrying neither creates a serving grant nor extends its deadline; fresh proof still passes applicable qualification, revocation and binding checks. Verified cryptographic or policy violations remain terminal.

Closed client diagnostics separate local availability failures and synthetic callback/proof failures from native DeviceCheck errors. The platform bounds them before archival and emits them only as evidence about a failed exchange. They do not enter `clientDataHash`, the verifier, or `EvaluateAuthorization`, so reporting a reason cannot grant serving.

The [reviewed platform authorization contract](https://github.com/Layr-Labs/darkbloom-platform/blob/20b821646acfbf0968d1c30239cb583eeb0fa2bc/docs/reference/provider-authorization.md) separates `EvaluateAuthorization` for basic serving from `EvaluateReceiptMonitoring`. Missing recurring receipt/risk evidence alone neither blocks otherwise qualified basic serving nor adds assertions; it withholds reward readiness under the stricter receipt and decision-freshness checks. First authorization still requires a fresh cryptographically verified, durably accepted assertion, qualified build, non-revoked credential, bound identity and successful current administrative reads. Only an established exact identity may retain last-known policy within the [original proof and administrative ceilings](https://github.com/Layr-Labs/darkbloom-platform/blob/master/docs/reference/provider-authorization.md#controls). Failed reads, status delivery, receipt monitoring and renewal/retry attempts cannot extend those ceilings. The pin records reviewed semantics, not current platform source or proof of deployment; provider protocol fields are unchanged.

Providers are adversarial ([`../../threat-model.yaml`](../../threat-model.yaml),
`ADV-001`). The legacy blob authenticates provider-supplied data with its embedded
P-256 public key; a valid self-signature alone does not prove Secure Enclave
provenance or the truth of its posture fields. APNs binds its entitled application identity to a challenge
answered by the endpoint and signing keys. App Attest adds Apple-verified key
and application evidence under the separate qualification policy. Its signed
app-origin hardware and runtime reports remain distinct from independent Apple
measurements. See [identity binding](identity-binding.md#app-attest-v3-endpoint-binding)
and [provider trust](provider-trust.md) for those limits. Sources:
[coordinator/attestation/attestation.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/attestation/attestation.go) (`VerifyJSON`),
[coordinator/appattest/verify.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/appattest/verify.go) (`Verifier.Attestation`, `Verifier.Assertion`),
and `provider-swift/Sources/ProviderCore/Security/AttestationBuilder.swift`
(`buildAttestation`).

## Provider flow hardening notes (2026-12-16)

Local provider hardening covers the paths that sit before or beside the
coordinator's offline verification; it does not qualify a live Apple
enrollment or change the coordinator contract.

- **Signed serial field:** the registration attestation's self-reported serial
  is parsed from `ioreg` first and `system_profiler` only as fallback. All
  three parsers now share one validator: trim whitespace/newlines, require
  1...64 UTF-8 bytes of ASCII alphanumerics, and return nil instead of passing a
  malformed or localised value into the signed blob. Threat: a malformed
  command output could otherwise enter machine identity or enlarge the signed
  payload. Coordinator policy still treats the serial as a signed self-report,
  not hardware proof.
- **Retry transcript:** `ShadowEnrollmentAttempt.canResume` now checks both the
  stored session and the preparing request's session with the canonical
  44-character standard-base64 rule for 32 bytes. Old non-canonical encodings
  that Foundation decodes to 32 bytes can no longer keep a dormant enrollment
  transcript alive; such a record is retired and replaced under the existing
  key-generation budget. Cross-session retry of the same original transcript
  remains intentional and does not require the sessions to be textually equal.
- **Worker IPC shape:** `WorkerRequestValidation` rejects response-only
  diagnostic fields in requests (errors, availability reasons, histories,
  previous exit/start reasons, security probes), requires canonical standard
  base64 for sealed challenge ciphertexts in the bounded 40...512-byte window,
  and the client accepts a worker custody answer only as the exact
  generation-prefixed canonical nonce. Threat: alternate base64 encodings or
  response fields cannot be interpreted differently by parent and child, and a
  faulty custody operation cannot satisfy the client with a prefix-only answer.
  This is local IPC strictness, not a new trust anchor; the worker remains
  code-measured and default-off.
- **Local socket path:** the worker host now verifies before connecting that the
  bootstrap socket path is a socket owned by this user inside a directory owned
  by this user with no group/other permission bits. A symlink or a socket under
  a shared directory is refused as `unauthenticated_peer`. The parent still
  authenticates the child's audit token and full code measurement; the path
  check narrows local IPC exposure without replacing peer identity checks.
- **Residual limits:** no live App Attest, Secure Enclave key-generation or
  DeviceCheck call is made by these tests. The process boundary remains
  same-user local IPC; same-user code that can already debug the signed parent
  is outside this control. Keychain data-protection storage choices and the
  signed bundle's Developer ID requirement remain governed by the existing
  release-signing checks and their own docs.

## Provider flow hardening notes (2026-12-16)

Local provider hardening covers the paths that sit before or beside the
coordinator's offline verification; it does not qualify a live Apple
enrollment or change the coordinator contract.

- **Signed serial field:** the registration attestation's self-reported serial
  is parsed from `ioreg` first and `system_profiler` only as fallback. All
  three parsers now share one validator: trim whitespace/newlines, require
  1...64 UTF-8 bytes of ASCII alphanumerics, and return nil instead of passing a
  malformed or localised value into the signed blob. Threat: a malformed
  command output could otherwise enter machine identity or enlarge the signed
  payload. Coordinator policy still treats the serial as a signed self-report,
  not hardware proof.
- **Retry transcript:** `ShadowEnrollmentAttempt.canResume` now checks both the
  stored session and the preparing request's session with the canonical
  44-character standard-base64 rule for 32 bytes. Old non-canonical encodings
  that Foundation decodes to 32 bytes can no longer keep a dormant enrollment
  transcript alive; such a record is retired and replaced under the existing
  key-generation budget. Cross-session retry of the same original transcript
  remains intentional and does not require the sessions to be textually equal.
- **Worker IPC shape:** `WorkerRequestValidation` rejects response-only
  diagnostic fields in requests (errors, availability reasons, histories,
  previous exit/start reasons, security probes), requires canonical standard
  base64 for sealed challenge ciphertexts in the bounded 40...512-byte window,
  and the client accepts a worker custody answer only as the exact
  generation-prefixed canonical nonce. Threat: alternate base64 encodings or
  response fields cannot be interpreted differently by parent and child, and a
  faulty custody operation cannot satisfy the client with a prefix-only answer.
  This is local IPC strictness, not a new trust anchor; the worker remains
  code-measured and default-off.
- **Local socket path:** the worker host now verifies before connecting that the
  bootstrap socket path is a socket owned by this user inside a directory owned
  by this user with no group/other permission bits. A symlink or a socket under
  a shared directory is refused as `unauthenticatedPeer`. The parent still
  authenticates the child's audit token and full code measurement; the path
  check narrows local IPC exposure without replacing peer identity checks.
- **Code-signing entitlements:** the worker's same-team, same-binary code check
  also refuses `com.apple.security.cs.debugger` and
  `com.apple.security.cs.disable-executable-page-protection` alongside the
  existing debugger-attach, library-validation, dyld-environment, unsigned
  executable memory and JIT denials. Threat: a future signing profile that
  grants a diagnostic entitlement would make the measured worker debuggable or
  executable-memory writable without changing its identifier or team.
- **Residual limits:** no live App Attest, Secure Enclave key-generation or
  DeviceCheck call is made by these tests. The process boundary remains
  same-user local IPC; same-user code that can already debug the signed parent
  is outside this control. Keychain data-protection storage choices and the
  signed bundle's Developer ID requirement remain governed by the existing
  release-signing checks and their own docs.

## Mechanism

### Trust levels

Legacy `none`, `self_signed` and `hardware` labels describe distinct evidence;
none of them is a serving grant. Qualified App Attest serving does not set
legacy APNs flags, and an App Attest connection can stay `self_signed`
([provider trust](provider-trust.md#context)). Failed or unavailable proof is not a successful authorization.

### Layer 1 — Secure Enclave registration blob

`AttestationBuilder` and `AttestationSigner` under
`provider-swift/Sources/ProviderCore/Security/` assemble and sign registration
evidence. `PersistentEnclaveKey.swift` owns the persistent hardware-bound key;
the X25519 transport key remains process-owned. Preserve key/endpoint binding
and the signed field order when changing the [protocol](../../reference/protocol-messages.md).

### Layer 2 — periodic challenge

Fresh challenge responses bind the received nonce to current evidence. Never
reuse a signed response across a new challenge or bypass verification because
the transport reconnected. Preserve cancellation, deadlines and key ownership.
The exact verifier and freshness policy live in the external platform.

The Secure Enclave key that signs a challenge also signs the registration
evidence, so the provider signs only a challenge of the coordinator's shape: a
nonce that is the canonical standard base64 of 32 bytes, and a timestamp that
is a UTC RFC 3339 time to the second within five minutes of the provider's
clock (`SealedChallengeShape.isAttestationChallenge`, checked in
`AttestationBuilder.signChallenge`). Any other challenge is refused before the
key is used and gets no reply.

The status a challenge reply signs carries the RDMA, SIP and authenticated-root
readings. Their commands (`rdma_ctl status`, `csrutil authenticated-root
status` then `diskutil info /`, and `csrutil status` only when the kernel's SIP
value can't be read) each get at most 5 seconds
(`BootSecuritySnapshot.liveRunner`), 20 seconds in all, so a hung tool can't
hold the reply past the coordinator's 30 s. A setting that gets no reading in
time (for authenticated root, from neither csrutil nor diskutil) is reported as
not passing (false), never as safe.

The challenge and status signatures carry purpose labels when the coordinator
asks for them (`AttestationSigningProtocol`). The provider registers
`attestation_signing_protocol: 1`; a coordinator that verifies labels then
sends `signing_protocol: 1` in every challenge to that connection, and the
provider signs `darkbloom-attestation-challenge-v1`, a NUL byte, then
`nonce + timestamp`, and `darkbloom-attestation-status-v1`, a NUL byte, then
the canonical status. The registration evidence is a JSON object and never
starts with a label, so none of the three signatures can be presented as
another. A challenge without the field (an older coordinator) gets the
unlabelled bytes it verifies; one that names an unknown protocol is refused
unsigned. The coordinator decides per connection from the registration and
can later refuse unlabelled providers with a code default; until both the
coordinator and the provider floor require labels, the key still signs
unlabelled challenge and status bytes for challenges without the field. The
APNs code-identity reply still signs the bare nonce, whose shape (base64, no
NUL) differs from every labelled form.

### Runtime manifest

`provider-swift/Sources/ProviderCore/Security/BinaryHasher.swift` measures the
runtime using an anonymous source-matched metallib snapshot. Preserve the
documented snapshot validation and environment rules in the
[configuration reference](../../reference/configuration.md#runtime-metallib-snapshots).
File hashes alone do not prove the executed model's output.

### Flag — SIP and Secure Boot

App Attest's Mac access policy covers SIP and Secure Boot. An old Darkbloom
enrollment profile left on a Mac does nothing; see [profile cleanup](enrollment.md).

### Flag — APNs code identity

The legacy APNs challenge binds an approved app to its provider keys. Preserve
the app's provisioning profile and signed artifact checks; a reported binary
hash alone is not the legacy code-identity mechanism. App Attest is a separate
path with its own availability and exact-build requirements.

### Routing gate

Only the external platform grants permission to receive private network work.
Registration, heartbeats, local health and shadow App Attest results do not
individually prove routability. Provider diagnostics must retain distinct denied,
pending, expired, revoked and unsupported states, rather than treating unknown
as success. No local docs or tests authorize a backend policy rollout.

### Trust status messages to providers

Consume typed trust status without publishing raw credentials, certificates or
Apple receipts. Keep code measurements, authorization and local health distinct.
For recovery, use the [operator procedure](../../provider/attestation.md), not
arbitrary Keychain deletion or employer-profile removal.

## Invariants

- Keep current endpoint/key binding, nonce freshness and exact signature bytes.
- Never infer a serving grant from shadow collection, a version string or a
  local status flag. Real Apple and exact signed-build qualification are separate.
- Preserve one-time key generation budgets and bounded uncertain-operation
  recovery in `provider-swift/Sources/ProviderAppAttest/`.
- Keep legacy evidence fields and App Attest proof/presentation independent.

## Failure modes

Missing entitlement, unsupported OS, unavailable Apple service, failed proof,
expired qualification or an altered runtime can prevent authorization. Preserve
the actual failure category and retry policy. A local fixture or successful
compile does not override a denied external grant.

## Code map

| Responsibility | Source |
|---|---|
| Signed legacy evidence and hardware key | `provider-swift/Sources/ProviderCore/Security/` |
| Apple operation gates, credentials, transcripts and callbacks | `provider-swift/Sources/ProviderAppAttest/` |
| Wire contract | `provider-swift/Sources/ProviderCore/Protocol/` |
| Platform verifier and grant policy | [External source](https://github.com/Layr-Labs/darkbloom-platform/tree/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/appattest) |

## Related

- [Identity binding](identity-binding.md)
- [Provider trust](provider-trust.md)
- [App Attest protocol](../../reference/app-attest-shadow.md)
- [Release qualification](../../operations/provider-release.md)
