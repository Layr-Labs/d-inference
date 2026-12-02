### Sealed terminal fields

- The provider sends a response's finish reason, matched stop sequence,
  response hash and signature only inside the sealed usage, and never their
  clear copies on `inference_complete`.
- A usage that cannot be sealed ends the request with `encryption_failure`,
  and the request is not counted as served or in the local usage history.
- The clear profile reports a stop-sequence finish as `stop`; every other
  engine finish reason keeps its value.
- The registration carries `terminal_fields_sealed: 1`.
- A coordinator reads these fields by opening the sealed usage, so it must do
  that before providers on this release connect.
