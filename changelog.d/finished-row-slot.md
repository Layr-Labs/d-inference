### A request sent right after an answer no longer meets a full Mac

GLM 5.3 Flash and other engines that retire a request after its answer ends kept its slot for a moment longer. A request that arrived in that moment could be refused as `whole-Mac service allowance exhausted` (HTTP 503). It now waits up to two seconds for the slot, as it already did for a cancelled request. `DARKBLOOM_CANCELLED_ROW_ADMISSION_WAIT=0` refuses at once.
