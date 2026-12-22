### Attestation challenges sign the tokenizer and template each loaded model uses

A provider now registers `model_artifact_protocol: 1`. A coordinator that supports it asks, in each attestation challenge, for `model_artifact_hashes`: for every loaded model, the SHA-256 of the configuration, tokenizer and chat template files that its tokenizer was built from. The status signature covers them, and the coordinator compares them with its catalog's files for the model revision whose weight hash the provider reports. Older coordinators never ask, and the provider then signs its status as before.

The App Attest coordinator peer is now recorded only for a TLS handshake that matched the build's pin (the build's coordinator host over a pinned authority), also in a build that does not refuse other handshakes.

`DARKBLOOM_MODEL_ARTIFACT_PROTOCOL=0` turns the digests off: the provider neither offers nor answers them.
