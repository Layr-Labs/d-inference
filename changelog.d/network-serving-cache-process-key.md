### Network serving keeps its cache key in memory only

- A Mac serving the Darkbloom network (Darkbloom, or Both) now encrypts its
  SSD prompt caches under a key that the provider process creates in memory
  and never writes, instead of the persistent Secure Enclave-rooted key. Its
  caches start cold after each provider restart. Only me keeps the persistent
  key and its restart warmth.
