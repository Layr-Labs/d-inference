### Provider release determinism audit and canonical archive helper

Add the read-only `scripts/provider-release-determinism-audit.py` audit with a
canonical receipt and its unit tests, plus
`scripts/provider-release-canonical-archive.py` for byte-reproducible tar.gz
release archives with its unit tests. Both scripts are opt-in and leave signing
keys, keychains, certificates and existing release workflows unchanged.
