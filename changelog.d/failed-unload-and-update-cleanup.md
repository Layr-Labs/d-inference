### Failed model unloads end their waits; failed update downloads leave no file

- A model unload that cannot prove its engine stopped (a GLM retirement
  failure) now ends every wait for it with that failure, and later waits end
  at once. Requests for the model fail instead of waiting until the provider
  stops, a model switch retiring it is refused with the load gate released,
  and the startup self-test retirement finishes. The model stays resident and
  counted against memory until the provider restarts, as before.
- An update download whose archive can't be read to check its hash is now
  deleted, like every other failed download.
