### Inkling 2 Mini's `auto` tool grammar is off by default

- The Inkling 2 Mini `auto` tool grammar (`DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR`) is off by default in this release.
  With it on, a request that needs a tool the client did not declare can become a well-formed call to a different,
  declared tool, which a client may run as if it had been asked for. Off, such a call names the undeclared tool and is
  refused or returned as generated.
- `DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR=1` (exactly `1`, `on`, `true` or `yes`) turns it on for a provider; any other
  value, or none, leaves it off. The options that act inside the grammar (free arguments, widening and integer ranges) are
  off with it.
