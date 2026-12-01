### Sealed stop sequence bound

- A request with a stop string longer than 4096 UTF-8 bytes is refused before
  acceptance with `invalid_request` (400), so the stop sequence that ended a
  response always fits the sealed usage.
