# Provider Attestation

> Last updated: 2026-12-21

Provider attestation binds keys and reported runtime identity to an approved
process. It does not prove model correctness, physical uniqueness, certified
RAM or guaranteed removal of plaintext from memory. External grant policy is
maintained in [platform attestation](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/security/attestation.md).

Current backend behavior is owned by the latest default branch of
`Layr-Labs/darkbloom-platform`. Immutable links here preserve reviewed evidence,
not current source or deployment state. No backend implementation is retained
in this repository. The [authorization reference](../../reference/provider-authorization.md)
describes the consumed contract; provider support does not activate platform policy.
App Attest is the only verification path. Its local shadow record uses
the current epoch's data-protection Keychain access group. On a current-group
miss, `KeychainShadowKeyStorage` can migrate a record from the former shared
group or legacy login keychain. The private key stays with Apple's service.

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

### Loaded weight digests

A challenge answer's `active_model_hash` and `model_hashes` report the digest
verified for each installed model slot (`ModelSlot.modelArtifactSHA256`), never
the registration inventory. Unload drops a slot and its digest together, so a
model that is no longer resident is absent from both fields; a slot whose load
could not be verified reports an empty value.

Every serving load reads all the model's integrity files in full once, before
any weight is loaded (`VerifiedWeightFiles`). The read gives each file's
SHA-256, combined exactly as `WeightHasher.computeHash` combines them, and the
SHA-256 of each 1 MiB chunk. Equal names, sizes and modification times never
stand in for that read. When the model has an accepted digest — the one
registered for its resolved revision, or the cached catalog entry's
`weight_hash` or `aggregate_sha256`, refreshed once on a mismatch — the read
must be one of them before any weight is loaded.

The aggregate combines the file digests in path order without their names, so
the read must also carry the catalog's names. When the catalog keeps a manifest
for the model, the load fetches it from the coordinator (pinned connection,
cached per model while its aggregate is unchanged). The read's files must be
exactly the manifest's, each under the same path below the snapshot with the
same size and SHA-256. Any difference fails the load. When the manifest cannot
be fetched within 10 s, or names another revision, a model with an accepted
digest is not loaded: the coordinator routes to it by the digest it registered
and skips an empty challenge value, so a load whose names are unchecked must
not serve. A model with no accepted digest loads verified and reports no
digest. A model the catalog keeps no manifest for, such as one registered by
digest alone or an off-catalog local model, keeps its digest.

The files then stay registered for the model until it unloads
(`VerifiedWeightRegistry`). MLX's safetensors loads and the loaders' own reads
go through it (`WeightFileSources` in the MLX fork). That covers weight, index,
configuration, quantization, generation configuration, tokenizer and chat
template reads. Each chunk is read into process memory and must match its
digest before any of its bytes are used. Each read is scoped to its snapshot. A
path belongs to the registered snapshot whose directory contains it, and it is
read only as the file that snapshot's read verified under the same path below
its directory. Where a symbolic link points never selects a reader. A Hugging
Face link into the blob store reads as the snapshot's own file. A link or name
the read skipped, such as a hidden file, is refused, never served from another
snapshot's verified bytes. Two registrations of one directory, or of
directories nested in one another, must agree on a file's bytes. The tokenizer and configuration bytes the load captures are read
the same way. A file changed after the read fails the read that would load it,
whether during the load or later, when a model loads a part on first use (a
lazily built vision tower, an MTP head) or an engine rebuild reads its
configuration again. Any file added to the snapshot after the read is refused,
whatever its name. A refused read
during a load is an ordinary model load failure: the newcomer is released and
the request fails with HTTP 503, which the coordinator reroutes. A completed
load publishes the digest to the registration inventory and installs it with
the slot. The chunk digests take 32 bytes per MiB of weights. Each file is read
through the descriptor it was measured with; that descriptor and verified
copies of the few chunks that consecutive reads share are kept only until the
load completes, and a later read reopens the file and checks it again.

A load also chooses which weight files to read from the verified read, not
from the directory as it is when the loader looks (`WeightFileSnapshots` in the
SDK fork). The loader takes the shards named by the read's own
`model.safetensors.index.json`, or the conventional names among the read's
files when it verified no index, and reads each one, header included, only
through its verified reader. A component that loads on first use reads the
same readers. A verified index or shard that cannot be read fails the load; the
loader never falls back to listing the directory. Loaders that list a folder of
`safetensors` files (Flint, the Gemma 4 assistant and standalone Qwen MTP
heads) take the list from the read the same way when the folder is in a
registered snapshot. So replacing the snapshot folder or a folder above it
after the read, for example with a link to other weights, leaves the verified
weights in use, and the next load reads the replacement and refuses it unless
its digest is accepted. A directory outside every registered snapshot, as in
the standalone server, is listed and read as before.

A model with no accepted digest, such as an off-catalog local model, is still
read in full and reports what it measured; if its files cannot be read, it loads
unverified and reports no digest. GLM-5.3-Flash managed loads verify each
manifest file against the catalog plan instead, read only bytes that match
chunk digests from that verification, and install the manifest aggregate.
Nemotron Super's ModelOpt shards and the MiMo audio sidecar check their reads
against chunk digests from their own pinned-hash passes too. A native MiMo load
plans from its configuration, index and conversion manifest before the verified
read, so the read must give those files the same SHA-256 the plan used.

The Qwen4 per-layer embedding table, when served from disk, is memory-mapped
and copied row by row on every forward pass. It is mapped only when its path
still names the file the verified read measured (the same device and inode);
otherwise the load fails before it reports a digest. The verified read also records
the SHA-256 of each 4 KiB block of that table's tensors, aligned to the file:
32 bytes per 4 KiB, about 8 MB per GB of table. Each gather copies every block
its rows touch from the mapping into process memory, checks it, and only then
copies the rows out of that copy. A block that no longer matches stops the
provider process through the gather's existing failure path, so the changed
row is never served; the next load reads the file again. If the table's
header changed before the read, its rows have no recorded blocks and are read
through the chunk-checked file instead.

A cluster pair slot reports its pair's artifact identity. Each member binds its
own loads and relies on no check by its peer. The worker records the SHA-256 of
each 1 MiB chunk in the pass that verifies every manifest file
(`VerifiedCheckpoint`). Every later read through those pinned descriptors reads
whole chunks and checks them before copying any byte out: tensor payloads, a
rank's runs of a divided tensor, safetensors headers and indexes. The Qwen
speculative head, which the SDK loads by path, reads only files measured
against their manifest entries just before it loads
(`MeasuredWeightFileSources`); any other file in the model folder is refused
for that load. GLM-5.3 tensor-parallel loads check reads after their prepared
pass, such as rank 0's vision tower, against chunk digests from that pass.
The pair leader's tokenizer and template bytes must match the files of the
pair's pinned manifest.
Code:
`provider-swift/Sources/ProviderCore/ProviderLoop+LoadedWeightVerification.swift`,
`provider-swift/Sources/ProviderCore/Models/VerifiedWeightFiles.swift`,
`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Checkpoints/`.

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
