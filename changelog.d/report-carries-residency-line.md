### Support reports carry a residency line

- `darkbloom report` appends one line from the provider's state file: the models it advertised, selected and held warm, its latest unloads and their causes, the model and time of its last model-load failure (not the message), whether the coordinator link was up and when the coordinator last sent work, and the requests served.
- The provider's own load, unload and request log lines are private and kept only in memory by macOS, so a report could not tell a load failure from a request failure or from no work being sent. Only catalog-style model IDs are included; any other ID is counted, never included. The command names the line as it collects, and reports stay operator-initiated.
