### SDK 27 qualification shards run three provider selections at once

SDK 27 release qualification's five `qualify-sdk-shard` jobs now set
`PROVIDER_TEST_PROCESSES=3` and run the same 15 selection plan as CI's provider
shards instead of one serial selection per shard. The action computes the Prompt
Parity shard from `PARITY_SHARD` and the process count
(`scripts/provider-test-shards.py parity-job`), so Prompt Parity runs in shard 1.
Every test, executed-count audit, full-suite audit and release gate is unchanged.
