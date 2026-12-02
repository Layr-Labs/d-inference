### Autopilot start names the models it could not validate

- A start that refuses because an enrolled Autopilot model did not verify now names each such model and why: not downloaded on this Mac, not offered by the network catalog now, not runnable on this Mac, an older build, failed verification, could not be checked now (retry), or held by another download or update.
- The recorded Autopilot inventory is still left unchanged on any refusal, and `darkbloom autopilot models` stays the explicit refresh.
- An unreadable catalog refuses as temporary and names the failure's class only (such as HTTP 503); on a first `--autopilot` start it says nothing was enrolled or changed. Error text, file names, paths and URLs are never printed; an enrolled entry that is not a printable model ID is counted, not shown.
