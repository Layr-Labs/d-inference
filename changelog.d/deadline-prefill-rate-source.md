### Deadline decisions record where the prefill rate came from

- A request's deadline decision in its terminal profile now carries `prefill_rate_source`: which rule set priced
  the prefill rate the admission projection used (the isolated average, an anchor floor, a fresh bucket, the contended
  rate, a native engine's evidence, a calibration, or none). The resolved rate is identical for every input;
  non-finite or non-positive rates are discarded first, as before. The coordinator
  stores the key once its matching change is deployed.
