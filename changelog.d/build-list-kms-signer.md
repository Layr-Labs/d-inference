### The provider build list can be signed with a Cloud KMS Ed25519 key

`scripts/provider-release-build-list.py sign --signer kms --kms-key-version <name>` signs the provider build list with a Cloud KMS `EC_SIGN_ED25519` key version through `gcloud`, and checks each signature against the key's public key. `key --kms-key-version <name>` prints the entry to pin. No key is pinned yet, so `publish` still refuses every list; the workflows still sign dry runs with the test key.
