### Coordinator serving drafts only with catalog or embedded heads and exact acceptance

- A provider serving the coordinator no longer reads `mtp_drafter_path`,
  `mtp_acceptance` or `mtp_acceptance_by_model`. It drafts with the catalog
  assistant, verified against its catalog manifest, or the model's embedded
  head, and accepts drafts exactly, so every served answer follows the
  attested target model's distribution. One startup warning names a set
  drafter path and each `typical` acceptance value; the provider's config file
  is left as it is.
- The local server (`darkbloom start --local`) still honours all three.
- A local assistant's label (`local-…`) is now derived from its config and
  every weight file, so changing a weight file changes it.
