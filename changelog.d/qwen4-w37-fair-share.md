### Optional Qwen4 prompt scheduling

M5 Max and M5 Ultra foreground providers can opt in to fair-share prompt scheduling for
Qwen4-35B-A3B with persistent native MTP. The feature defaults off. It requires
an explicit round target and one-layer mixed prefill. Deadline admission is
unsupported in this mode.
