### Two-Mac pairing and model copies check more

- Pairing protocol version 2: the six-digit code now covers everything each
  Mac commits to before it sees the other's nonce, and each Mac's known roster
  generation moves into its signed proof. Both Macs must run a release with
  version 2 to pair; a Mac on the earlier version is refused and nothing is
  stored. Pairings made earlier keep working.
- A pairing no longer stores the other Mac's self-reported hardware and boot
  posture. It is still shown once, beside the code, as reported and not
  verified.
- The cluster service refuses a request that reaches it over a pairing that
  is no longer this Mac's, instead of acting on it until its listener's next
  check. A lease of such a pairing no longer changes what this Mac records it
  may serve, and a model the leader asked this Mac to send stops at its next
  file.
- A model copy over the cable refuses resume offsets outside their files on
  both Macs, and the catalog manifest fetch stops as soon as its body passes
  1 MiB or its time limit passes.
