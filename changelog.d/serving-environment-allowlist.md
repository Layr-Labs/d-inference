### Serving environment kept to what serving uses

- `darkbloom` and the cluster worker hold Core Image's and ImageIO's
  diagnostics off right after start-up hardening, before any image is decoded
  or rendered. `CI_PRINT_TREE` (which writes rendered images to disk),
  `IIO_SAVEINPUTDATA` (which saves every decoded image) and the other settings
  that print, capture or change what is rendered are set to `0`, which takes
  precedence over a stored preference; every other `CI_*` and `IIO_*`
  variable is removed. If that does not read back, or a Core Image or ImageIO
  setting that cannot be held off (a log file, a filter directory) is stored
  in the `com.apple.coreimage` or `com.apple.ImageIO` preferences, `darkbloom`
  runs only `doctor`, `verify`, `status`, `logs` and help, and the cluster
  worker exits. Both check again before each request image and refuse it if
  one has been stored since. `darkbloom doctor` adds a `Core Image
  diagnostics` line that names any stored setting.
- After removing the loader, allocator and Metal variables it already
  removed, a serving start now keeps only an allowlist of environment
  variables: launchd and session variables, `DARKBLOOM_*` settings (keys the
  LaunchAgent forwards only at a value it forwards), the documented `MLX_*`
  settings and the values it set itself. Objective-C, Core Image, ImageIO and
  other Metal and MLX variables are removed as the process starts, before the
  SDK or MLX reads one (MLX keeps some, such as its GPU architecture, from
  their first read).
- A release serving start also removes every setting that writes request
  content (logits, token IDs or error text), whether or not the build reads
  it: the SDK's tensor dumps and drafted-token log, the local API's error
  text, and a cluster worker's logit directory and step evidence. A debug
  build keeps them for diagnosis. The private MiMo image candidate's worker
  refuses to start while either the logit directory or the step evidence is
  set.
- A release serving start also removes an operator's Qwen4 n-gram residency
  (`DARKBLOOM_QWEN4_PLE_RESIDENCY`, `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD`): release
  network serving keeps the table in memory, and its LaunchAgent forwards
  neither variable. A debug build keeps and forwards them.
- `env_scrubbed` is computed: true only when the environment was scrubbed at
  launch, every Core Image and ImageIO setting was held at `0` since, none
  that cannot be held off is stored as a preference and nothing outside the
  allowlist, and no setting that writes request content, remains. A
  registration without a collected posture now reports it false.
