### App Attest provider flow hardening

- Provider App Attest registration serial parsing now applies one bounded, ASCII-alphanumeric validator to `ioreg`, text and JSON `system_profiler` outputs; malformed or localised serial text is omitted from the signed attestation blob.
- Retry enrollment transcripts require canonical base64 session text, the App Attest worker rejects response-only diagnostic fields and non-canonical sealed challenge ciphertexts, the client requires the exact canonical custody answer nonce, and the host refuses peer socket paths that are symlinks or outside a private owned directory.
- The supervised worker's code-signing entitlement check also refuses `com.apple.security.cs.debugger` and `com.apple.security.cs.disable-executable-page-protection`.
- No live Apple attestation or Secure Enclave key call is added; the supervised worker remains default-off.
