### Provider serving isolation

- APNs in-process (0.10.28 parity); AppKit split deferred to 0.11.1. The serving CLI registers for APNs in its own process, as 0.10.28 does, so a provider keeps its legacy APNs code identity. The optional APNs relay helper is not shipped: returning to an AppKit-free CLI needs relay provisioning and hardware qualification.
- Reject forbidden macOS framework dependencies in provider binaries before signing: AppKit, HIToolbox, Carbon, GPUToolsCapture and MetalTools in every executable, except AppKit in the main CLI.
- Add explicit signing and verification flags for isolated guard-object and checked-allocation measurements.
