### Attestation challenges answered only in the coordinator's exact formats

The provider now ignores an attestation challenge (code identity or App Attest assertion) that is not in one of the
coordinator's exact nonce formats; such a challenge gets no reply.
