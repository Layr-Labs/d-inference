### The SSD prompt cache writes at most a quarter of the disk's size per day where new entries can wait in memory

- The default daily limit was 4,000 GB for every disk. On Macs that serve the
  network it is now a quarter of the cache disk's capacity, at most
  240 GB, so that no 24 hours see more than 300 GB. With Only me, and while a Mac with 96 GB of
  memory or more has no room for waiting entries, it stays 4,000 GB. A limit set with
  `darkbloom cache set --daily-write-gb` or
  `DARKBLOOM_PREFIX_CACHE_SSD_MAX_WRITE_GB_PER_DAY` stays as it is.
- There, a scarce budget goes first to prompts the Mac has seen before and to
  conversations, then to beginnings other prompts share, last to unique ends. It
  is shared by all models of the Mac and lasts the whole day instead of its
  first hours. `DARKBLOOM_PREFIX_CACHE_SSD_WRITE_ORDER=0` turns the order off.
- `darkbloom cache status` names the limit that applies to the disk.
