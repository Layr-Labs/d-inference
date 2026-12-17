### Lower disk writes for provider usage history

- The provider now saves completed requests incrementally in SQLite and imports the previous JSON history on first write. Older versions cannot read the new journal.
