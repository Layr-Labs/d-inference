### Sovereign provider memory and activation commitments

- Add Apple Silicon DIT guards and an M3+ confidential hardware assessment.
- Verify pinned model weights in read-only anonymous memory and provide a bounded wired arena for sensitive buffers.
- Fence submitted GPU KV buffers through asynchronous zeroing before reuse or sandbox handoff.
- Generate signed TOPLOC activation commitments for opt-in auditable and canary requests.
