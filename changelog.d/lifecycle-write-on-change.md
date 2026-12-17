### Only me: opt-in quieter state files at idle

- `DARKBLOOM_LIFECYCLE_WRITE_ON_CHANGE=1` has a Mac that serves only you write its lifecycle status and daemon state files when they change, and otherwise every 2 s, instead of 4 times a second. At idle that removes most of the provider's remaining background CPU and disk syncs. `stop` and `restart` respond as quickly as before, and `status` stays fresh. Off by default; the LaunchAgent forwards it.
