// Copyright © 2026 Eigen Labs.
import DarkbloomMediaDecoderService
import DarkbloomProcessHardening

// Before anything else, as in every Darkbloom executable (ProcessStartupHardening).
ProcessStartupHardening.applyAtLaunch()
ProcessStartupHardening.reportIfRequested()
// The helper holds request media, so it refuses to run with a handler left.
ProcessStartupHardening.exitUnlessClean(as: "darkbloom-media-decoder")
HelperProcessHardening.applyOrExit(as: "darkbloom-media-decoder")

// Sandboxes itself, then decodes what the provider sends on descriptor 3.
MediaDecoderProcess.run()
