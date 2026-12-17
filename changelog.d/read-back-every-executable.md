### The release reads back every executable, not a fixed five

- The runtime read-back on the final signed bytes (`scripts/check-platform-restrictions.sh --signed`) now starts every executable the static signature check covers, found by the same rule (`provider-signing-validation.py bundle-executables`), instead of five named ones, so an executable added later is read back too.
- `bundle-entitlements --record` writes the executables it checked. The release, signing-validation and local qualification lanes pass that record to the read-back, which fails before it starts any executable when the final app holds one the static check did not check, lacks one it did, or holds none. The script no longer takes the CLI, enclave and fan helper names.
