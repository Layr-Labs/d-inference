### Calibration

- When a request preempts a model's first calibration bootstrap, it now retries at the next half-second idle gap instead of 30 seconds later. Until that bootstrap finishes, a slot without a reviewed deadline profile has no prefill rate, so deadline admission admits every coordinator request unprojected and cannot refuse it early as `deadline_unreachable`. A slot that was loaded lazily, or hit by a burst right after loading, now gets its rate at the burst's first idle gap. `DARKBLOOM_CALIBRATION_FAST_RETRY=0` restores the 30-second backoff; the LaunchAgent forwards it.
