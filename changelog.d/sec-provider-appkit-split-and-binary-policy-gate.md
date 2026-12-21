### Provider serving isolation

- Move legacy APNs registration into an optional helper. The serving CLI handles its own lifecycle and receives APNs callbacks through a private socket.
- Reject forbidden macOS framework dependencies in staged provider binaries before signing.
- Add explicit signing and verification flags for isolated guard-object and checked-allocation measurements.
