### Ephemeral Secure Enclave key agreement

- Solo providers with a Secure Enclave and an attestation signer advertise a
  signed, rotating P-256 key on registration and heartbeat. Providers keep
  the key handles in memory, and older coordinators ignore the optional field.
