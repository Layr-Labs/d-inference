### The cluster worker starts only under Darkbloom

- Release builds sign the cluster worker with a parent launch constraint: macOS
  starts it only from Darkbloom's own signed provider, and refuses it when any
  other program, a terminal included, starts it.
- A release provider starts a cluster worker only if its signature carries that
  constraint; `darkbloom cluster doctor` names a worker without it, with a
  reinstall fix.
- Each executable's startup record (`--report-startup-hardening`) lists the
  launch constraints macOS enforced for it.
