### Inkling 2 Mini preserves tool argument keys

Inkling refuses a native tool call when two keys in the same argument object would collapse into one Swift dictionary entry. Previously it could return a successful call with a field missing.
