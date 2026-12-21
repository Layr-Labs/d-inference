#!/usr/bin/env python3
"""Stage immutable signed products, then register and publish the same bytes.

Signing and publication are separate jobs. Rerunning publication never signs or
rebuilds. The coordinator validates the exact build and enforces revocation.

The registration carries the publication job's GitHub Actions OIDC token for
this release (header X-GitHub-OIDC-Token), minted with the lane's audience and
the release binding (`release_audience`): the coordinator qualifies the build
only with that token.

A pen-test release (environment pentest) goes only to the pen-test's Cloud
Storage bucket (`stage-pentest`): the bundle and the exact registration body.
It never goes to R2, to a coordinator or to GitHub Releases. The pen-test's
register Job (darkbloom-platform deploy/k8s/pentest) registers it with the
pen-test's release key, which stays in the pen-test's Secret Manager.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

from provider_release_github import publish_github_release
from provider_release_artifact import BUNDLE, checked_payload as artifact_payload, download, sha256
from provider_release_identity import DOCUMENT as IDENTITY, environment as release_environment, identity


class ReadinessPending(RuntimeError):
    pass


# The cluster runtime facts (darkbloom_cluster_runtime_v2) of the final signed
# app, written by its own `cluster runtime-facts` (ClusterRuntimeApprovalFacts).
# Any environment's payload may carry the block; the release lane adds it only
# when that environment's *_CLUSTER_RUNTIME_ENABLED variable is 'true'. This
# only checks the block; it computes no digest.
CLUSTER_RUNTIME_SCHEMA = 'darkbloom_cluster_runtime_v2'
CLUSTER_RUNTIME_DIGESTS = ('native_runtime_sha256', 'metallib_sha256', 'resource_library_sha256',
                           'placement_policy_sha256')
CLUSTER_RUNTIME_MODEL_DIGESTS = ('artifact_sha256', 'capability_sha256', 'profile_sha256', 'resource_policy_sha256')
CLUSTER_MODE_FAMILIES = ('hand_off', 'pipeline', 'pipeline_speculative', 'tensor_parallel')
# ClusterGenerationMode: tensor parallel has no layer cut, every other mode one
# per member boundary (layerCutCount).
CLUSTER_GENERATION_MODES = ('pipeline_v1', 'pipeline_compact_decode_v1', 'phase_split_v1', 'phase_split_mtp_v1',
                            'tensor_parallel_v1', 'pipeline_prefill_tensor_decode_v1', 'pipeline_mtp_v1')
CLUSTER_RUNTIME_MAXIMUM_MODELS = 64
CLUSTER_RUNTIME_MAXIMUM_BYTES = 64 * 1024
# A derived approval admits two members, so a qualification names two numerics classes.
CLUSTER_DERIVED_MEMBERS = 2
# Four mode families times two schedules.
CLUSTER_MAXIMUM_QUALIFICATIONS = 8
CLUSTER_QUALIFICATION_FIELDS = {'schedule', 'numerics_classes', 'cuts', 'mode', 'tensor_parallel_shares', 'promotable',
                                'diverged', 'evidence_sha256', 'qualified_at', 'request_envelope'}
CLUSTER_ENVELOPE_FIELDS = {'sampling', 'tools', 'vision', 'video', 'max_prompt_tokens', 'max_output_tokens'}
CLUSTER_MAXIMUM_TOKENS = 1 << 20
# The instants a coordinator accepts: seconds, an optional fraction, then Z or an offset.
CLUSTER_INSTANT = re.compile(r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})')
# A coordinator derives approvals `release/<version>/<model>/s<1|2>`, for a
# model with a grant each approval's `<approval ID>/grant`, and for each parity
# qualification `<its schedule's approval ID>/q<n>`, and refuses at registration
# a block with any derived ID over this bound.
CLUSTER_DERIVED_ID_MAXIMUM_BYTES = 128
# The coordinator reads a release registration (POST /v1/releases) under this
# limit (MaxReleaseRegisterBodyBytes, applied as http.MaxBytesReader applies
# it); a larger body would be refused only at publish, after staging.
COORDINATOR_REGISTRATION_MAXIMUM_BYTES = 64 * 1024

# The release OIDC token. The coordinator qualifies a build (records it as
# approved by release-ci) only when the registration carries, in this header, a
# GitHub Actions OIDC token of this workflow whose audience is
# `<lane audience>:<release binding>`: the lane's RELEASE_OIDC_AUDIENCE and the
# hex SHA-256 over the fields below, each a 4-byte big-endian length and its
# UTF-8 bytes, the domain first. The coordinator derives the same digest from
# the registration it receives, so a token names one exact build of one lane.
RELEASE_OIDC_HEADER = 'X-GitHub-OIDC-Token'
RELEASE_BINDING_DOMAIN = 'darkbloom-release-oidc-v1'
RELEASE_BINDING_FIELDS = ('version', 'platform', 'backend', 'binary_hash', 'bundle_hash', 'metallib_hash',
                          'code_directory_hash', 'source_commit', 'ci_run_id', 'url')
# The lane audience the coordinator accepts, and the token it reads (16 KiB).
LANE_AUDIENCE = re.compile(r'[\x21-\x7e]{1,200}')
OIDC_TOKEN = re.compile(r'[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+')
OIDC_TOKEN_MAXIMUM_BYTES = 16 * 1024
OIDC_REPLY_MAXIMUM_BYTES = 32 * 1024

# The pen-test serves its release bundles and its models from one CDN (David,
# 2026-12-12), so a pen-test release's origin is the pen-test build's model CDN
# (provider-identity.json). The bucket behind it: darkbloom-platform
# deploy/terraform/pentest makes it and its upload identity, and the route cdn
# of deploy/k8s/pentest/gateway-extra.yaml serves it as that origin.
PENTEST_ORIGIN = IDENTITY['environments']['pentest']['modelCDNURL'].rstrip('/')
PENTEST_BUCKET = 'darkbloom-pentest-cdn'
# The environments whose payload carries the complete native identity
# (require_app_attest_qualification): production, and the pen-test, which tests
# production's rules.
QUALIFIED_ENVIRONMENTS = {'prod', 'pentest'}


def is_digest(value):
    return isinstance(value, str) and re.fullmatch('[0-9a-f]{64}', value) is not None and value != '0' * 64


def is_integer(value, low, high):
    return type(value) is int and low <= value <= high


def check_pair_serving_grant(grant):
    """A model's pair_serving_grant: null, or exactly its evidence digest and 1 to 4 known families in byte order."""
    if grant is None:
        return
    if not isinstance(grant, dict) or set(grant) != {'evidence_sha256', 'mode_families'}:
        raise ValueError('Invalid cluster_runtime: a pair_serving_grant is not null or exactly '
                         'evidence_sha256 and mode_families')
    families = grant['mode_families']
    if not isinstance(families, list) or not families \
            or any(not isinstance(family, str) or family not in CLUSTER_MODE_FAMILIES for family in families) \
            or any(first >= second for first, second in zip(families, families[1:])):
        raise ValueError('Invalid cluster_runtime: mode_families must list 1 to 4 known mode families, '
                         'sorted by byte and unique')


def check_parity_qualifications(qualifications):
    """A model's parity qualifications, as a coordinator validates them for its derived approvals."""
    if not isinstance(qualifications, list) or len(qualifications) > CLUSTER_MAXIMUM_QUALIFICATIONS:
        raise ValueError(f'Invalid cluster_runtime: parity_qualifications must be a list of at most '
                         f'{CLUSTER_MAXIMUM_QUALIFICATIONS}')
    placements = []
    for q in qualifications:
        if not isinstance(q, dict) or set(q) != CLUSTER_QUALIFICATION_FIELDS:
            raise ValueError('Invalid cluster_runtime: unknown or missing parity qualification fields')
        envelope, classes, cuts = q['request_envelope'], q['numerics_classes'], q['cuts']
        if not is_integer(q['schedule'], 1, 2) or q['mode'] not in CLUSTER_GENERATION_MODES \
                or q['tensor_parallel_shares'] is not None \
                or not isinstance(classes, list) or len(classes) != CLUSTER_DERIVED_MEMBERS \
                or not all(isinstance(c, str) and re.fullmatch(r'[\x21-\x7e]{1,64}', c) for c in classes) \
                or not isinstance(cuts, list) or not all(is_integer(cut, 1, 1 << 31) for cut in cuts) \
                or len(cuts) != (0 if q['mode'] == 'tensor_parallel_v1' else len(classes) - 1) \
                or any(first >= second for first, second in zip(cuts, cuts[1:])) \
                or type(q['promotable']) is not bool or type(q['diverged']) is not bool \
                or (q['promotable'] and q['diverged']) \
                or not isinstance(q['qualified_at'], str) or not CLUSTER_INSTANT.fullmatch(q['qualified_at']):
            raise ValueError('Invalid cluster_runtime: a parity qualification names another schedule, mode, shares, '
                             'member count, cuts, flags or instant than a derived approval admits')
        if not isinstance(envelope, dict) or set(envelope) != CLUSTER_ENVELOPE_FIELDS \
                or not all(type(envelope[key]) is bool for key in ('sampling', 'tools', 'vision', 'video')) \
                or not is_integer(envelope['max_prompt_tokens'], 1, CLUSTER_MAXIMUM_TOKENS) \
                or not is_integer(envelope['max_output_tokens'], 1, CLUSTER_MAXIMUM_TOKENS) \
                or (envelope['video'] and not envelope['vision']):
            raise ValueError(f'Invalid cluster_runtime: a request_envelope needs its six fields, 1 to '
                             f'{CLUSTER_MAXIMUM_TOKENS} tokens and vision for video')
        placement = (q['schedule'], q['mode'], tuple(classes), tuple(cuts))
        if placement in placements:
            raise ValueError('Invalid cluster_runtime: two parity qualifications of a model describe one placement')
        placements.append(placement)


def check_cluster_runtime(block):
    if not isinstance(block, dict) or set(block) != {'schema', 'models', *CLUSTER_RUNTIME_DIGESTS} \
            or block['schema'] != CLUSTER_RUNTIME_SCHEMA:
        raise ValueError('Invalid cluster_runtime: unknown or missing fields or another schema')
    models = block['models']
    if not isinstance(models, list) or not 1 <= len(models) <= CLUSTER_RUNTIME_MAXIMUM_MODELS:
        raise ValueError(f'Invalid cluster_runtime: 1 to {CLUSTER_RUNTIME_MAXIMUM_MODELS} models are required')
    digests, names = [block[key] for key in CLUSTER_RUNTIME_DIGESTS], []
    for model in models:
        if not isinstance(model, dict) \
                or set(model) != {'model', 'pair_serving_grant', 'parity_qualifications', *CLUSTER_RUNTIME_MODEL_DIGESTS}:
            raise ValueError('Invalid cluster_runtime: unknown or missing model fields')
        if not isinstance(model['model'], str) or re.fullmatch(r'[\x20-\x7e]{1,128}', model['model']) is None:
            raise ValueError('Invalid cluster_runtime: a model ID is not 1 to 128 printable ASCII bytes')
        names.append(model['model'].encode())
        digests += [model[key] for key in CLUSTER_RUNTIME_MODEL_DIGESTS]
        check_pair_serving_grant(model['pair_serving_grant'])
        if model['pair_serving_grant'] is not None:
            digests.append(model['pair_serving_grant']['evidence_sha256'])
        check_parity_qualifications(model['parity_qualifications'])
        digests += [q['evidence_sha256'] for q in model['parity_qualifications']]
    if not all(is_digest(value) for value in digests):
        raise ValueError('Invalid cluster_runtime: a digest is not 64 lowercase hex characters or is zero')
    if any(first >= second for first, second in zip(names, names[1:])):
        raise ValueError('Invalid cluster_runtime: models must be sorted by model ID and unique')


def derived_ids(model, version):
    """The IDs a coordinator derives for a model of the block: its approvals, their grants, then one per qualification."""
    approval = f"release/{version}/{model['model']}/s"
    ids = [approval + '1', approval + '2']
    if model['pair_serving_grant'] is not None:
        ids += [approval + '1/grant', approval + '2/grant']
    counts = {}
    for q in model['parity_qualifications']:
        counts[q['schedule']] = counts.get(q['schedule'], 0) + 1
        ids.append(f"{approval}{q['schedule']}/q{counts[q['schedule']]}")
    return ids


def check_cluster_derived_ids(block, version):
    """Every ID a coordinator derives from the block fits its bound."""
    if any(len(identifier.encode()) > CLUSTER_DERIVED_ID_MAXIMUM_BYTES
           for model in block['models'] for identifier in derived_ids(model, version)):
        raise ValueError(f'Invalid cluster_runtime: a derived cluster approval, grant or parity qualification ID exceeds '
                         f'{CLUSTER_DERIVED_ID_MAXIMUM_BYTES} bytes')


def load_cluster_runtime(path):
    data = Path(path).read_bytes()
    if len(data) > CLUSTER_RUNTIME_MAXIMUM_BYTES:
        raise ValueError('Invalid cluster_runtime: the block exceeds its bound')

    def unique(pairs):
        if len({key for key, _ in pairs}) != len(pairs):
            raise ValueError('Invalid cluster_runtime: a field is repeated')
        return dict(pairs)
    try:
        block = json.loads(data, object_pairs_hook=unique)
    except json.JSONDecodeError as error:
        raise ValueError('Invalid cluster_runtime: not JSON') from error
    check_cluster_runtime(block)
    if data != json.dumps(block, sort_keys=True, separators=(',', ':')).encode():
        raise ValueError('Invalid cluster_runtime: not canonical (keys sorted by byte, no whitespace, no trailing newline)')
    return block


def object_key(payload):
    return f"releases/v{payload['version']}/artifacts/{payload['bundle_hash']}/{BUNDLE}"


def release_source(env):
    source = env.get('RELEASE_SOURCE_SHA') or env['GITHUB_SHA']
    if not re.fullmatch(r'[0-9a-f]{40}', source):
        raise ValueError('Invalid release source commit')
    return source


def validate(payload, env):
    if env["ENV_PREFIX"] not in {"dev", "prod", "pentest"}:
        raise ValueError("Unknown publication environment")
    if (env["ENV_PREFIX"] == "pentest") != (env['R2_PUBLIC_URL'].rstrip('/') == PENTEST_ORIGIN):
        raise ValueError("A pen-test release uses the pen-test origin only, and no other release uses it")
    expected = {'version': env['VERSION'], 'source_commit': release_source(env),
                'ci_run_id': env.get('RELEASE_SIGNING_RUN_ID') or env['GITHUB_RUN_ID'], 'platform': 'macos-arm64', 'backend': 'mlx-swift',
                'require_app_attest_qualification': env['ENV_PREFIX'] in QUALIFIED_ENVIRONMENTS}
    for key, value in expected.items():
        if payload.get(key) != value:
            raise ValueError(f'Publication identity mismatch: {key}')
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?', payload['version']):
        raise ValueError('Invalid release version')
    for key in ['binary_hash', 'bundle_hash', 'metallib_hash', 'code_directory_hash']:
        if not re.fullmatch('[0-9a-f]{64}', payload.get(key, '')):
            raise ValueError(f'Invalid signed digest: {key}')
    if payload['url'] != env['R2_PUBLIC_URL'].rstrip('/') + '/' + object_key(payload):
        raise ValueError('Publication origin or immutable object path changed')
    if 'cluster_runtime' in payload:
        check_cluster_runtime(payload['cluster_runtime'])
        check_cluster_derived_ids(payload['cluster_runtime'], payload['version'])
    size = len(registration_body(payload))
    if size > COORDINATOR_REGISTRATION_MAXIMUM_BYTES:
        raise ValueError(f'The release registration body is {size} bytes, over the coordinator\'s limit of '
                         f'{COORDINATOR_REGISTRATION_MAXIMUM_BYTES} bytes (POST /v1/releases); shorten the release '
                         f'notes or the cluster_runtime block')


def registration_body(payload):
    """The bytes the registration sends: a cluster_runtime block goes in its canonical form (no whitespace; its keys
    keep the canonical file's byte order). Without one the body is unchanged."""
    return (json.dumps(payload, separators=(',', ':')) if 'cluster_runtime' in payload else json.dumps(payload)).encode()


def release_changelog(env):
    if env.get('RELEASE_TAG') or env.get('GITHUB_REF_TYPE') == 'tag':
        # Read annotation text as data: never interpolate it into Python or a
        # shell program. Preserve multiline notes in the retained JSON payload.
        # Git identifies the signature suffix separately. Keep the original
        # contents as bytes so paragraph spacing and CRLFs are not reformatted.
        result = subprocess.run(['git', 'tag', '--list', '--format=%(contents)%00%(contents:signature)%00',
                                 '--', env.get('RELEASE_TAG') or env['GITHUB_REF_NAME']], capture_output=True, check=True)
        if result.stdout:
            contents, signature, _ = result.stdout.split(b'\0', 2)
            notes = contents.removesuffix(signature).decode('utf-8').strip()
            if notes:
                return notes
    return f"Release v{env['VERSION']}"


def prepare(root, bundle, env, cluster_runtime=None):
    # Read before anything is written: a refused block leaves no publication folder.
    block = None if cluster_runtime is None else load_cluster_runtime(cluster_runtime)
    root.mkdir(parents=True, exist_ok=False)
    payload = {
        'version': env['VERSION'], 'platform': 'macos-arm64', 'backend': 'mlx-swift',
        'binary_hash': env['BINARY_HASH'], 'bundle_hash': env['BUNDLE_HASH'],
        'metallib_hash': env['METALLIB_HASH'], 'code_directory_hash': env['CODE_DIRECTORY_HASH'],
        'source_commit': release_source(env), 'ci_run_id': env['GITHUB_RUN_ID'],
        # Shipped wire name: require complete native identity, not a hardware test.
        'require_app_attest_qualification': env['ENV_PREFIX'] in QUALIFIED_ENVIRONMENTS,
        'changelog': release_changelog(env),
    }
    payload['url'] = env['R2_PUBLIC_URL'].rstrip('/') + '/' + object_key(payload)
    if block is not None:
        payload['cluster_runtime'] = block
    validate(payload, env)
    if sha256(bundle) != payload['bundle_hash']:
        raise ValueError('Signed bundle changed after final verification')
    shutil.copyfile(bundle, root / BUNDLE)
    provenance = {'source_commit': release_source(env), 'signing_workflow_commit': env['GITHUB_SHA'],
                  'signing_run_id': env['GITHUB_RUN_ID'],
                  'signing_run_attempt': env.get('GITHUB_RUN_ATTEMPT', '1'),
                  'build_run_id': env.get('RELEASE_BUILD_RUN_ID') or env['GITHUB_RUN_ID'],
                  'build_run_attempt': env.get('RELEASE_BUILD_RUN_ATTEMPT') or env.get('GITHUB_RUN_ATTEMPT', '1'),
                  'unsigned_artifact_id': env.get('RELEASE_UNSIGNED_ARTIFACT_ID', ''),
                  'unsigned_artifact_digest': env.get('RELEASE_UNSIGNED_ARTIFACT_DIGEST', '')}
    (root / 'release-provenance.json').write_text(json.dumps(provenance, indent=2) + '\n')
    (root / 'release-payload.json').write_text(json.dumps(payload, indent=2) + '\n')
    notes = f"""## Provider v{payload['version']} (Swift CLI)

**Source:** https://github.com/{env['GITHUB_REPOSITORY']}/commit/{payload['source_commit']}
**Build and SDK qualification:** https://github.com/{env['GITHUB_REPOSITORY']}/actions/runs/{provenance['build_run_id']}
**Signing:** https://github.com/{env['GITHUB_REPOSITORY']}/actions/runs/{payload['ci_run_id']}
**Binary SHA-256:** `{payload['binary_hash']}`
**CodeDirectory SHA-256:** `{payload['code_directory_hash']}`
**Bundle SHA-256:** `{payload['bundle_hash']}`
**Metallib SHA-256:** `{payload['metallib_hash']}`
**Signed and notarized:** yes
**macOS deployment target:** 14.0 (build, tests and signed runtime smoke: macOS 27)

### Install

```bash
curl -fsSL {env['COORDINATOR_URL'].rstrip('/')}/install.sh | bash
```
"""
    (root / 'release-notes.md').write_text(notes)
    return payload


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise ValueError('Refusing a redirected coordinator request')


def release_binding(payload):
    """The release binding of a registration payload: the hex SHA-256 over the domain and
    RELEASE_BINDING_FIELDS, each a 4-byte big-endian length and its UTF-8 bytes; an absent field is empty."""
    digest = hashlib.sha256()
    for value in (RELEASE_BINDING_DOMAIN,) + tuple(payload.get(name, '') for name in RELEASE_BINDING_FIELDS):
        if not isinstance(value, str):
            raise ValueError('A release binding field is not text')
        data = value.encode()
        digest.update(struct.pack('>I', len(data)) + data)
    return digest.hexdigest()


def release_audience(lane, payload):
    return f'{lane}:{release_binding(payload)}'


def release_oidc_token(env, payload):
    """The job's GitHub Actions OIDC token for this release, or None when the lane sets no audience or this run
    did not build the release it registers (a resumed signing: its commit is not source_commit). The coordinator
    then publishes the release only if an administrator approved its build. The token is masked in the job log
    and never printed."""
    lane = env.get('RELEASE_OIDC_AUDIENCE', '')
    if not lane:
        print('::notice title=No release OIDC token::RELEASE_OIDC_AUDIENCE is not set for this lane: the '
              'registration carries no token, so the coordinator publishes the release only if an administrator '
              'approved its build.', flush=True)
        return None
    if not LANE_AUDIENCE.fullmatch(lane):
        raise ValueError('RELEASE_OIDC_AUDIENCE is not 1 to 200 printable ASCII characters without spaces')
    if env.get('GITHUB_SHA') != payload['source_commit'] or env.get('GITHUB_RUN_ID') != payload['ci_run_id']:
        print('::warning title=No release OIDC token::This run did not build the release it registers (its commit '
              'or run is not the source_commit or ci_run_id of the release): the registration carries no token, so '
              'the coordinator publishes the release only if an administrator approved its build.', flush=True)
        return None
    url = env.get('ACTIONS_ID_TOKEN_REQUEST_URL', '')
    request_token = env.get('ACTIONS_ID_TOKEN_REQUEST_TOKEN', '')
    if not url or not request_token:
        raise ValueError('RELEASE_OIDC_AUDIENCE is set, but this job cannot request an OIDC token '
                         '(it needs permissions: id-token: write)')
    if not url.startswith('https://'):
        raise ValueError('The OIDC token request URL is not https')
    request = urllib.request.Request(url + '&audience=' + urllib.parse.quote(release_audience(lane, payload), safe=''),
                                     headers={'Accept': 'application/json', 'Authorization': 'Bearer ' + request_token})
    # At most one retry, after a transient failure.
    for attempt in (1, 2):
        try:
            with urllib.request.build_opener(NoRedirect()).open(request, timeout=10) as response:
                reply = response.read(OIDC_REPLY_MAXIMUM_BYTES + 1)
            break
        except urllib.error.HTTPError as exc:
            if attempt == 2 or (exc.code not in (408, 429) and exc.code < 500):
                raise RuntimeError(f'The OIDC token request failed (HTTP {exc.code})') from None
        except OSError as exc:
            if attempt == 2:
                raise RuntimeError(f'The OIDC token request failed ({type(exc).__name__})') from None
        time.sleep(1)
    try:
        token = json.loads(reply)['value'] if len(reply) <= OIDC_REPLY_MAXIMUM_BYTES else None
    except (ValueError, KeyError, TypeError):
        token = None
    if not isinstance(token, str) or len(token) > OIDC_TOKEN_MAXIMUM_BYTES or not OIDC_TOKEN.fullmatch(token):
        raise ValueError('The OIDC token reply is malformed')
    print(f'::add-mask::{token}', flush=True)
    return token


def refusal_type(exc):
    """The error type of a coordinator refusal ({"error": {"type": ...}}), or '' when it has none."""
    try:
        kind = json.loads(exc.read(4096))['error']['type']
    except Exception:
        return ''
    return kind if isinstance(kind, str) and re.fullmatch(r'[a-z0-9_]{1,64}', kind) else ''


def coordinator(env, path, payload=None, oidc_token=None):
    headers = {'Accept': 'application/json'}
    data = None
    if payload is not None:
        headers.update({'Content-Type': 'application/json', 'Authorization': 'Bearer ' + env['RELEASE_KEY']})
        if oidc_token:
            headers[RELEASE_OIDC_HEADER] = oidc_token
        data = registration_body(payload)
    request = urllib.request.Request(env['COORDINATOR_URL'].rstrip('/') + path, data=data, headers=headers)
    try:
        with urllib.request.build_opener(NoRedirect()).open(request, timeout=150) as response:
            return json.load(response)
    except urllib.error.HTTPError as exc:
        if exc.code == 503 and payload is None:
            raise ReadinessPending('Coordinator download policy is still converging') from exc
        kind = refusal_type(exc) if payload is not None else ''
        if exc.code == 409 and kind == 'app_attest_qualification_required':
            raise RuntimeError('Publication blocked: the coordinator has no approval of this build (no valid release '
                               'OIDC token for this release, and no administrator approval), the build identity is '
                               'incomplete, conflicting or revoked, or its CodeDirectory hash differs; no latest '
                               'aliases advanced. Do not rerun signing; it creates different signed bytes.') from exc
        if exc.code == 409:
            raise RuntimeError('Publication blocked: conflicting release identity or revoked artifact; '
                               'no latest aliases advanced. Resolve the conflict or revocation before '
                               'retrying the same retained artifact. Do not rerun signing; '
                               'it creates different signed bytes.') from exc
        detail = f', {kind}' if kind else ''
        raise RuntimeError(f'Coordinator refused publication/readiness (HTTP {exc.code}{detail}); '
                           'no latest aliases advanced') from exc


def refuse_pentest(env, step):
    if env['ENV_PREFIX'] == 'pentest':
        raise ValueError(f'A pen-test release has no {step}: stage-pentest uploads it to the pen-test bucket, '
                         'and the pen-test register Job registers it')


def upload(root, key, env):
    refuse_pentest(env, 'R2 upload')
    subprocess.run(['aws', 's3', 'cp', str(root / BUNDLE), f"s3://{env['R2_BUCKET']}/{key}",
                    '--endpoint-url', env['R2_ENDPOINT'], '--only-show-errors'], check=True)


def checked_payload(root, env):
    payload = artifact_payload(root, env['RELEASE_PAYLOAD_SHA256'], env['RELEASE_PROVENANCE_SHA256'],
                               release_source(env), env.get('RELEASE_SIGNING_RUN_ID') or env['GITHUB_RUN_ID'])
    validate(payload, env)
    return payload


def stage(root, env):
    refuse_pentest(env, 'R2 stage')
    payload = checked_payload(root, env)
    upload(root, object_key(payload), env)


def pentest_objects(payload):
    """The pen-test bucket objects of a release: (object name, local file name)."""
    return [(object_key(payload), BUNDLE),
            (f"releases/v{payload['version']}/registration.json", 'registration.json')]


def stage_pentest(root, env):
    """Upload a pen-test release to the pen-test bucket only, create-only: the
    bundle, then the exact registration body that the pen-test register Job
    sends. gcloud runs with the lane's federated identity, which may only create
    objects under releases/ in that bucket."""
    if env['ENV_PREFIX'] != 'pentest':
        raise ValueError('stage-pentest takes a pen-test release only')
    payload = checked_payload(root, env)
    body = registration_body(payload)
    (root / 'registration.json').write_bytes(body)
    # A parallel composite upload deletes its parts at the end, which the
    # create-only upload account may not do: upload each object in one piece.
    gcloud_env = dict(os.environ, CLOUDSDK_STORAGE_PARALLEL_COMPOSITE_UPLOAD_ENABLED='False')
    for name, local in pentest_objects(payload):
        subprocess.run(['gcloud', 'storage', 'cp', '--no-clobber', '--quiet', str(root / local),
                        f'gs://{PENTEST_BUCKET}/{name}'], check=True, env=gcloud_env, stdout=sys.stderr)
    # --no-clobber keeps an object that exists. A retry of this job finds its
    # own bytes there; a second signing of the same version (a rerun of the
    # whole run) would find the first one's, so the registration must be ours.
    staged = subprocess.run(['gcloud', 'storage', 'cat', f'gs://{PENTEST_BUCKET}/{pentest_objects(payload)[1][0]}'],
                            check=True, capture_output=True).stdout
    if staged != body:
        raise ValueError(f"The pen-test bucket already holds another registration of v{payload['version']}; "
                         'dispatch a new run for a new version')
    # The register Job refuses any registration.json whose SHA-256 is not this one.
    return hashlib.sha256(body).hexdigest()


def await_latest(env, payload):
    # A different coordinator may still have the previous five-second policy
    # snapshot. An older response must not silently skip promotion of this build.
    def core(version):
        match = re.match(r'^(\d+)\.(\d+)\.(\d+)', version)
        if match is None:
            raise ValueError('Malformed latest release version')
        return tuple(int(v) for v in match.groups())
    for attempt in range(7):
        try:
            latest = coordinator(env, '/v1/releases/latest?platform=macos-arm64')
            if latest.get('version') == payload['version']:
                if latest.get('bundle_hash') != payload['bundle_hash']:
                    raise ValueError('Published version contains different signed bytes')
                return True
            if core(latest.get('version', '')) > core(payload['version']):
                return False
        except ReadinessPending:
            # A 503 is expected while another coordinator loads the committed
            # policy. Retry within the same bounded convergence window.
            pass
        if attempt < 6:
            time.sleep(2)
    raise RuntimeError('Latest release readiness has not converged; rerun the publication job')


def publish(root, env):
    refuse_pentest(env, 'registration from the lane')
    payload = checked_payload(root, env)
    if env['ENV_PREFIX'] == 'prod':
        from provider_release_resume.api import GitHub, verify_source, verify_tag
        tag = env.get('RELEASE_TAG') or env.get('GITHUB_REF_NAME')
        if tag != 'v' + payload['version']:
            raise ValueError('Publication tag and version differ')
        api = GitHub(env['GITHUB_REPOSITORY'])
        verify_tag(api, tag, payload['source_commit'])
        verify_source(api, payload['source_commit'])
    coordinator(env, '/v1/releases', payload, oidc_token=release_oidc_token(env, payload))
    # Confirm serving policy is active before public aliases/GitHub publication.
    # An older concurrently staged release must never roll latest aliases back.
    is_latest = await_latest(env, payload)
    if is_latest:
        for name in [BUNDLE, 'eigeninference-bundle-macos-arm64.tar.gz']:
            upload(root, 'releases/latest/' + name, env)
    if env['ENV_PREFIX'] == 'prod':
        publish_github_release(root, BUNDLE, payload['bundle_hash'], env, is_latest)


def pentest_urls(version):
    """The pen-test release's metadata, as KEY=VALUE lines for $GITHUB_ENV: the
    pen-test CDN and the coordinator that the pen-test build pins."""
    if release_environment(version) != 'pentest':
        raise ValueError('Not a pen-test release version: ' + version)
    return {'r2_public_url': PENTEST_ORIGIN, 'coordinator_url': identity(version)['coordinatorHTTPURL']}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=['prepare', 'download', 'stage', 'stage-pentest', 'pentest-urls', 'publish'])
    parser.add_argument('--directory', type=Path)
    parser.add_argument('--bundle', type=Path)
    parser.add_argument('--artifact-id')
    parser.add_argument('--artifact-digest')
    parser.add_argument('--run-id')
    parser.add_argument('--cluster-runtime', type=Path,
                        help='prepare: the cluster runtime facts of the final signed app, sent as cluster_runtime')
    args = parser.parse_args()
    if args.operation == 'pentest-urls':
        for key, value in pentest_urls(os.environ['VERSION']).items():
            print(f'{key}={value}')
        return
    if args.directory is None:
        parser.error(f'{args.operation} requires --directory')
    if args.cluster_runtime is not None and args.operation != 'prepare':
        parser.error('--cluster-runtime is a prepare option')
    if args.operation == 'download':
        download(os.environ['GITHUB_REPOSITORY'], args.artifact_id, args.artifact_digest,
                 args.run_id, args.directory)
    elif args.operation == 'prepare':
        if args.bundle is None:
            parser.error('prepare requires --bundle')
        prepare(args.directory, args.bundle, os.environ, args.cluster_runtime)
    elif args.operation == 'stage-pentest':
        print(stage_pentest(args.directory, os.environ))
    else:
        globals()[args.operation](args.directory, os.environ)


if __name__ == '__main__':
    main()
