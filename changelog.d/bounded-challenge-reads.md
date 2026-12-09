### A hung security tool no longer holds up an attestation challenge

- The challenge reply's security reads (`rdma_ctl status`, `csrutil authenticated-root status`, `diskutil info /`, and
  `csrutil status` when the kernel's SIP value can't be read) now each get at most 5 seconds, so a tool that never
  answers can't keep the reply past the coordinator's 30-second limit. A read that doesn't answer in time reports
  the setting as not confirmed, never as safe.
