# MiMo prompt fixture reproduction

> Last updated: 2026-12-20

Public MiMo golden-vector checks require pinned metadata and an independent
20-case corpus. In CI and release qualification (`CI` or `GITHUB_ACTIONS`
set) missing inputs are failures. A local run that sets neither
`MIMO_PROMPT_ARTIFACT_DIRECTORY` nor `MIMO_PROMPT_REFERENCE_VECTORS` skips the
dependent XCTest suites with the preparation command; setting only one fails
(`MiMoPromptFixtureInputs`). No
model weights, API credential or running inference service is needed. Private
cross-implementation qualification remains a separate platform-owned operation.

CI prepares the exact public-source inputs before running the unchanged tests:

```bash
python3 scripts/prepare-mimo-prompt-fixtures.py --output /absolute/fresh/fixture-directory
```

The script prints `MIMO_PROMPT_ARTIFACT_DIRECTORY` and
`MIMO_PROMPT_REFERENCE_VECTORS`; set both to those returned paths for local
provider fixture checks. It downloads only four public metadata files from
`XiaomiMiMo/MiMo-V2.6-Flash-RL` at immutable revision
`5711b268169967567844e1e560e8a3966da959b1`, with no Hub login, credential read,
weights or executable model code. The unchanged synthetic corpus is checked in
at `fixtures/prompt-contract/mimo-v26-additional20.json`; its attribution is in
`fixtures/prompt-contract/README-mimo-v26.md`. An existing output directory,
changed input, oversized file or checksum mismatch is a failure, not a skip.
The script follows a same-origin redirect and, from `https://huggingface.co`
only, an HTTPS redirect to a Hugging Face CDN host (`hf.co` or a name that ends
in `.hf.co`), where the Hub serves `tokenizer.json`. Any other redirect fails at
once and its target is never requested; the
[test guide](test.md#public-fixtures-and-private-qualification) states the rule.

Alternatively, set `MIMO_PROMPT_ARTIFACT_DIRECTORY` to a metadata-only directory and
`MIMO_PROMPT_REFERENCE_VECTORS` to the unchanged20-case JSON file. Both must
be ordinary bounded files, not symlinks. Validate these exact SHA-256 values:

| Input | SHA-256 |
|---|---|
| config.json | `61bea4a0f7a0dd8969f8cae528761e26b697dd12ff63e98804c3f0945492e621` |
| tokenizer.json | `ff15eb925890d6b71b5160de4b846fbd13178438ab463b38ecc953e8cd1dcb3e` |
| tokenizer_config.json | `413a7845f52943ccf4de0e5c838414507d16c44dbf573da9e20bc8902b384d06` |
| chat_template.jinja | `853650bee57bf95020373e4c928bd5a4b41b9915adf964a77711d2b49a291887` |
| Additional20 corpus | `66e6a49a23509fbc99e5389fa4687f2b6175f96d05d7a8be0f323bf4986049bb` |
| Original31 identity recorded inside corpus | `c11b2d3a9400bbe935c33f86b1ec6dc0ed91ea6e8b85030d355a4b66d35c2e8e` |

Run the retained public provider checks with those exact inputs. Use a canonical temporary directory
or the test-root canonicalization correction; macOS temporary-directory aliases
must not accidentally test the production symlink refusal instead of the
intended parser/planner assertion. Keep the production refusal unchanged.

The independent private implementation is maintained in
[platform MiMo tests](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/promptsidecar/src/mimo_v26/tests.rs)
(`corpus`, `Fixture::new`), not built in this repository.
The metadata cap is128MiB/file; the corpus cap is1MiB and exactly20 cases.
Do not regenerate/reorder goldens, substitute moving tokenizer metadata or
reinterpret the original31 cross-runtime mismatches as passes.

Historical private execution evidence, not a current public test result:
118 unit passes/7 missing-fixture failures;
then122 passes/3 temporary-root identity failures with fixtures;
then125 unit plus27 integration/binary passes (152 total,0 failed/ignored)
after test-only canonicalization.
The original failing binary also passed those three cases when only its
temporary-directory path was canonicalized. Retain all attempts separately.
This is not full API/media/end-to-end qualification, and these original public
metadata pins do not establish parity for a newer serving-artifact tokenizer.

Public fixture redistribution/retrieval must retain applicable licenses and
the exact hashes above; this page neither embeds private diagnostics nor
authorizes a network/model download.

## Tool-schema ingress regressions

`fixtures/prompt-contract/mimo-v26-schema-parity-v1.json` contains two newly
authored minimal requests for typeless-enum and Boolean-property schemas
(SHA-256 `cc28dcb11b8ac98bf202733b10be998d9b96ca5d52dec88c356157b500fc0d93`).
These are new reproductions, not the historical external two-case corpus and
not a replacement or rebaseline of Additional20.

`MiMoV26SchemaParityTests` uses the pinned metadata above and scripted generation
through the actual provider service. Its five methods compare exact provider/local
prompt IDs, serving, recount and benchmark preparation; they also cover hosted-tool
fallback, malformed retained declarations, tool-choice and reserved-marker isolation.
No model weights or GPU forward are required. The
[native inference contract](../architecture/inference.md#native-mimo-v26-candidate)
owns the restoration behavior.

With both metadata variables set, rebuild current test products using the
[build procedure](build.md), then run from `provider-swift/`. If using a separate
scratch directory, append the same `--scratch-path /absolute/owned/scratch`
argument to every command:

```bash
../scripts/run-nested-suite.sh 'MiMoV26SchemaParityTests' --no-parallel --disable-automatic-resolution --skip-update
../scripts/run-nested-suite.sh 'MiMoV26PromptContractTests|MiMoV26TemplateFixTests|LocalChatRequestTests|InboundDecodeTests|ToolChoicePromptPolicyTests' --no-parallel --disable-automatic-resolution --skip-update
../scripts/run-nested-suite.sh 'MiMoV26ConsumerParityTests' --skip testRecordedTypelessAndBooleanSchemaIngressParity --no-parallel --disable-automatic-resolution --skip-update
```

Use isolated daemon-state and loaded-model paths as in the
[test guide](test.md#provider-and-sdk). The strict wrapper fails zero-test and
skipped required lanes. Record actual counts and exact source/binary identities;
prior-composition passes cannot qualify rebuilt public sources.

Historical `testRecordedTypelessAndBooleanSchemaIngressParity` remains a separate
optional selection. Only with the actual historical corpus available, set
`MIMO_CONSUMER_DIVERGENCE_TESTS=1` and `MIMO_CONSUMER_DIVERGENCE_VECTORS` to that
corpus, then select the method with `swift test --skip-build --filter` in its own
process. Without those inputs it explicitly skips; record that outcome separately
and do not substitute the newly authored reproductions. These tests do not establish
full-model, installed endpoint or live cross-implementation qualification.
