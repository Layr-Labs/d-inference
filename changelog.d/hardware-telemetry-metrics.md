### Opt-in hardware load, power and fan gauges on the local /metrics endpoint

`DARKBLOOM_HARDWARE_TELEMETRY=1` adds read-only whole-machine load, GPU/ANE power, memory, thermal, fan RPM and GPU temperature gauges to the provider-local `/metrics` endpoint, with bounded labels and withheld unavailable readings. It is off by default; with the switch off no sampler or SMC reader is constructed and the existing metrics body is byte-identical. The switch is forwarded by the LaunchAgent.
