### Lower disk writes for provider usage history

- The provider now saves completed requests incrementally in SQLite and imports the previous JSON history on first write. Older versions cannot read the new journal.
- A damaged, unreadable or deleted local history no longer stops usage recording: the provider discards an unreadable earlier JSON history, sets an unusable journal aside and starts a new one, restores owner-only permissions, and retries a batch it could not save.
