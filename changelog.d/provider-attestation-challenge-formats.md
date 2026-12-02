### Attestation challenges answered only in the coordinator's exact formats

The provider now refuses an attestation challenge (code identity or App Attest assertion) that is not in one of the
coordinator's exact nonce formats. A code-identity challenge in another format gets no reply. An App Attest assertion
challenge in another format gets a `decryption_failed` reply, and no assertion is created.
