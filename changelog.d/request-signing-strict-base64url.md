### Strict canonical base64url in request-signature JWS verification

- `CoordinatorRequestJWS` now requires both base64url segments (payload and signature) to use the canonical RFC 4648 section 3.5 spelling: non-zero unused trailing bits are refused as `malformed_jws` before signature verification, matching the Go reference verifier and test vectors. The lenient Foundation decoder previously accepted all 16 spellings of the same 64-byte signature (15 noncanonical).
- The shared vectors add `noncanonical_signature_base64url`; a test covers all 15 alternate trailing-bit signature spellings plus direct canonical decoding, and the canonical minimal frame still verifies.
