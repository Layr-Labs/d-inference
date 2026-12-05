### The provider signs only coordinator-shaped challenges and checks its App Attest worker before it runs

- The identity key signs an attestation challenge only when its nonce is the
  base64 of 32 bytes and its timestamp is a UTC RFC 3339 second within five
  minutes of the provider's clock; any other challenge gets no signature and
  no reply. The wire format is unchanged.
- The App Attest worker starts suspended; before it runs or receives its
  bootstrap, the provider requires the same code identity it checks on the
  worker's socket and that the worker has never run, and otherwise kills it
  and fails the launch.
