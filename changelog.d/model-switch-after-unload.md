### Switching models is no longer refused for memory that was just freed

- macOS can report freed memory up to a second late. A request for another model
  could therefore be refused with "This Mac is at capacity" right after the
  loaded model had been unloaded for it, and the next one a moment later again.
  The provider now looks again for up to 2 seconds, checks each new figure
  against macOS's current one, and only then refuses or unloads another model.
- The local server no longer refuses a switch because the loaded model is running
  its idle warm-up. It ends the warm-up, as any request does; requests of users
  are never ended for a switch.
