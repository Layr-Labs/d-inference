### Attestation challenge and status signatures carry purpose labels

- The provider registers `attestation_signing_protocol: 1`. When a challenge
  carries `signing_protocol: 1`, it signs the challenge and its status, each
  behind its own label (`darkbloom-attestation-challenge-v1` or
  `darkbloom-attestation-status-v1`, then a NUL byte), so the identity key's
  challenge, status and registration signatures cannot stand for one another.
- A challenge without the field, from an older coordinator, is signed as
  before; one naming an unknown signing protocol gets no signature and no
  reply.
