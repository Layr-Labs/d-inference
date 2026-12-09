### A busy Mac no longer prices requests at a collapsed contended prefill rate

- Before an ordinary model has an isolated prefill rate of its own (right after it loads beside a busy model, until it
  prefills a prompt alone), deadline admission priced each request at the prefill rate measured under that load, with
  no lower bound. One slow sample, waits behind the other model included, could refuse almost every request for up to
  two minutes at a time. That rate now only ever lifts, and only when it exists:
  - to the fresh rate measured for prompts of the same size (`contended_size`);
  - to one eighth of this Mac's own last isolated rate for the same model, kept across restarts in
    `prefill_reference.json` in the provider's folder (owner-only; numbers and the model and hardware identity only)
    (`floor`);
  - else to one eighth of a shipped per-chip reference (`fleet_floor`); a chip with no entry gets none.
- Some requests that were refused at once are now admitted and may start later. The deadline decision's
  `prefill_rate_source` names each lift. A model's own isolated rate, once measured, decides as before.
- Nothing is remembered until a 0.10.25 provider has measured the model alone, including at the update to 0.10.25
  itself. `DARKBLOOM_TTFT_RATE_FLOOR=0` restores 0.10.24's admission exactly, with no file read or written; the
  LaunchAgent forwards it. `darkbloom unenroll`'s full exit removes the file.
