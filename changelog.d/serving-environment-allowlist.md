### Serving environment kept to what serving uses

- `darkbloom` and the cluster worker set Core Image's image-writing
  diagnostic, `CI_PRINT_TREE`, to `0` right after start-up hardening, before
  any image is rendered. That value takes precedence over one stored in the
  user's `com.apple.coreimage` preferences. If it does not read back,
  `darkbloom` runs only `doctor`, `verify`, `status`, `logs` and help, and the
  cluster worker exits. `darkbloom doctor` adds a `Core Image diagnostics` line.
- After removing the loader, allocator and Metal variables it already
  removed, a release build's serving process now keeps only an allowlist of
  environment variables: launchd and session variables, `DARKBLOOM_*`
  settings (keys the LaunchAgent forwards only at a value it forwards), the
  documented `MLX_*` settings and the values it set itself. Objective-C, Core
  Image and other Metal and MLX variables are removed before it loads a model
  or connects.
- `env_scrubbed` is computed: true only when `CI_PRINT_TREE` was held at `0`
  since launch and nothing outside the allowlist remains. A registration
  without a collected posture now reports it false.
