# Set provider cache writes and storage

> Last updated: 2026-12-20

Set a persistent write limit and optionally store encrypted inference caches on
a separate disk. These commands affect cache payloads; use
[`models location`](cli-reference.md#darkbloom-models-location) for downloaded weights.

## Prerequisites

- Use a storage device you own and trust. Darkbloom does not certify any disk
  model or vendor as free of malicious firmware. The
  [storage trust model](../architecture/security/encryption.md#provider-cache-storage)
  describes what the checks establish and the residual risks.
- The selected disk must be mounted, local, writable APFS with ownership enabled.
  External volumes must use APFS (Encrypted). In Disk Utility, inspect the format;
  Apple documents [supported formats](https://support.apple.com/en-ie/guide/disk-utility/dsku19ed921c/mac).
  Back up existing data before changing a disk's format. Darkbloom does not format
  disks or change their encryption, permissions or mount settings.
- Keep `provider.toml` (including any custom `--config` file) on trusted local storage, separate from the removable cache payloads.
- Use an existing directory owned by your user without group/other write
  permission or write-granting ACL entries (including inherited grants). Read-only
  and deny ACL entries are allowed. On an external volume, ensure **Ignore ownership on this volume**
  is off in Finder's Get Info panel.
- The default is 4,000 decimal GB per rolling day for every disk, and every new cache entry that is kept is
  written at once (`SSDPrefixCachePolicy.writeThroughBytesPerDay`).
- With `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_NEW=1` (off by default), new cache entries wait in memory on a
  Mac with 96 GB of memory or more that serves the network, and only used ones are written
  ([details](../reference/ssd-kv-cache.md#checkpoints-that-wait-in-memory)). The
  default there is then a quarter of the cache disk's capacity per rolling day, at
  most 240 decimal GB (`SSDPrefixCachePolicy.defaultMaxWriteBytesPerDay`). A
  quarter of that can go at once, so no 24 hours see more than 300 GB, all
  models together. Consumer drives are commonly rated for
  600 TB written per TB of capacity; at this limit that takes over 6.5 years.
- With that switch, smaller Macs that serve the network still write every entry at once, but with this
  lower default limit.
- With Only me, or while loaded models leave a Mac with 96 GB or more less than 16 GiB to wait in,
  every entry is written at once and the default stays 4,000 GB, with the switch too.
- A saved allowance takes
  precedence over `DARKBLOOM_PREFIX_CACHE_SSD_MAX_WRITE_GB_PER_DAY`, and either
  one over both defaults. This inference-cache limit does not cover Darkbloom
  Sandbox writes. When the limit is reached, prompts are still answered, but
  fewer of them start from a saved prefix; a higher allowance saves more.

## Steps

1. Choose the daily write allowance in decimal GB. For example, `100` permits
   at most 100 GB of reserved cache-file writes in the rolling-day accounting
   window. `0` means unlimited. Failed writes consume their reservation;
   metadata writes and the drive's internal write amplification are additional.
   The [accounting reference](../reference/ssd-kv-cache.md#size-and-eviction-rules)
   defines the window, contention-free ledger serialization and coalesced
   flushing, and disk-space safeguards. The ledger is root-wide across
   all model slots; set `DARKBLOOM_PREFIX_CACHE_SSD_SHARED_WRITE_BUDGET=1` to
   also share one in-process admission bucket per root (default off), and
   `DARKBLOOM_PREFIX_CACHE_SSD_EXACT_BUDGET_ADMISSION=1` to reserve serialized
   on-disk bytes at complete-checkpoint admission instead of the parent
   plaintext-byte estimate (default off). The ReadyV2 full-anchor publication
   (`DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS`) and unmeasured SSD hit stage
   floor (`DARKBLOOM_PREFIX_CACHE_SSD_HIT_STAGE_FLOOR`) are also default off;
   the byte-identical complete-checkpoint codec fast paths
   (`DARKBLOOM_PREFIX_CACHE_SSD_FAST_CHECKPOINT_CODEC`) are default on
   (`0`/`false`/`no`/`off` disables);
   the provider media key derivation is an unwired proposal and must not be
   enabled with the SDK media flag until the shared contract lands. The
   LaunchAgent forwards all provider switches above and the SDK-read
   `DARKBLOOM_PREFIX_MEDIA_BLOCK_KEYS`, `DARKBLOOM_PREFIX_REQUIRE_TENANT_SALT`,
   `DARKBLOOM_PREFIX_SHARED_MEDIA_PREFIX`,
   `DARKBLOOM_PREFIX_RECURRENT_PROMPT_END` at their exact values. Denials are
   counted at `GET /metrics` as
   `darkbloom_ssd_write_budget_admissions_total{reason="..."}` with fixed
   reasons (`admitted`, `token_bucket_exhausted`, `priority_limited`,
   `ledger_cap_exhausted`, `ledger_contended`, `ledger_unavailable`).

   ```sh
   darkbloom cache set --daily-write-gb 100
   ```

   For a 2 GB allowance, use `darkbloom cache set --daily-write-gb 2` instead.
   Restart with `darkbloom restart` as in step 3 to apply the change.

2. To select a separate disk, create a private directory on the mounted volume,
   then save it. You can combine both settings in one command:

   ```sh
   mkdir -m 700 "/Volumes/Cache SSD/provider-cache"
   darkbloom cache set --daily-write-gb 100 --directory "/Volumes/Cache SSD/provider-cache"
   ```

   The CLI records the volume UUID. Cache files use its `darkbloom/kv3` child (a dev build uses its own namespace instead of `darkbloom`);
   existing files are not copied or removed. A missing or different volume
   disables SSD caching while inference can continue without it.
   Normal expiration prevents reuse but cannot delete files on detached or
   previously selected disks. Cleanup needs the selected volume mounted and accessible;
   see the [retention limits](../architecture/security/encryption.md#provider-cache-storage).

   To stop a cache hit from extending an entry's 30 minutes of reuse, set
   `DARKBLOOM_SSD_KV_TTL_MODE=fixed` in the provider's environment: no entry is
   then reused more than 30 minutes (or the configured TTL) after it was written.
   Its file is removed later, by maintenance that can reach it on the selected
   volume, so removal has no fixed time
   ([TTL](../reference/ssd-kv-cache.md#size-and-eviction-rules)).

3. Restart the provider to load the saved settings:

   ```sh
   darkbloom restart
   ```

   If you selected a custom `--config` file, pass that same file to all commands.
   A foreground/local provider needs to be stopped and started with its original
   serving command. The settings are read at process start.

## Verify

```sh
darkbloom cache status
darkbloom cache status --json
```

Check the directory, saved daily allowance and storage result. Status is read-only
and does not establish that an already-running provider reloaded its settings.
If no allowance is saved, status reports it as unset: the running provider may
have a startup environment different from the current shell. Set an explicit
`--daily-write-gb` value when you want the same limit across launches.
Use [runtime cache observations](../reference/ssd-kv-cache.md#verification) to
check caching activity. A valid disk does not imply every model supports caching.

The cache key belongs to the [key epoch](../operations/provider-release.md#key-epoch):
it lives in a keychain group that builds of earlier epochs cannot open. After an
update that raises the epoch the cache starts empty once, and records under the
earlier key are replaced as they are written again.

A single Mac serving the Darkbloom network (Darkbloom, or Both) encrypts its
caches under a key its provider process creates in memory and never writes, so
they are not reused after the provider restarts. Only me keeps the persistent
Secure Enclave-rooted key and reuses its caches across restarts.

On a Mac that is part of a [two-Mac cluster](two-mac-cluster.md), status also
prints one line for the pair's prompt-cache tier. It uses the same daily
allowance and cache volume settings with a folder of its own, and its records
are encrypted with AES-GCM under a key that each Mac's cluster owner process
creates in memory for one pair session and never writes. The pair may serve
other people's prompts, so it never uses the persistent Secure Enclave-rooted
key, in any serving mode (`cluster local` included): its caches start cold each
time the pair starts. The key reaches the rank processes on an input pipe,
never in their environment or arguments. Records are scoped to the model, plan,
rank and Mac, so another model, plan, rank or Mac cannot load them; a key file
an earlier version wrote is deleted.

## Troubleshooting

| Result | Action |
|---|---|
| Missing directory / volume | Mount and unlock the original volume, then restart the provider; recreate the private directory only on that volume |
| Volume UUID differs | Reconnect the original disk. To deliberately select a replacement, run `cache set --directory` again |
| Ownership, ACL, filesystem or encryption check fails | Inspect the volume and directory properties; active I/O also rechecks permissions and encryption. Do not disable macOS security controls to bypass the check |
| Return to the internal cache | Run `darkbloom cache set --reset-directory`, then restart. This keeps the daily write choice and does not delete the external files |
| Daily cap exhausted | Wait for old reservations to age out or explicitly change the allowance. Restarting or selecting another disk preserves the ledger on the Mac |
| `status` shows `prefix_cache=FAILED (cache_init_failed: key_unavailable)`, or `/metrics` shows `prefix_cache_status{…,detail="key_unavailable"}` | The provider could not load its persistent cache key and serves that model uncached: an ad hoc signed build has no keychain access group, and a Mac not unlocked since boot cannot use the key. Run a signed build, or log in once, then restart. A key sealed to a replaced Secure Enclave identity is replaced automatically. The logged cause is in [runtime cache observations](../reference/ssd-kv-cache.md#verification) |
| `status` shows `prefix_cache=FAILED (disk_unavailable: unsafe_path)` | The selected cache directory is missing, moved or unsafe. Follow the missing-volume or ownership rows above, then restart |

## Related

- [CLI reference](cli-reference.md#darkbloom-cache)
- [Configuration fields and defaults](../reference/configuration.md#ssd-prefix-cache)
- [Encryption and device trust](../architecture/security/encryption.md#provider-cache-storage)
