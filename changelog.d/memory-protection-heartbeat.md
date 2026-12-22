### A Mac short of memory says so to the network

- While memory protection refuses new requests, the provider's heartbeat now says
  `draining`, so requests go to other Macs instead of being tried and refused
  again. Running requests, loaded models and local use are unaffected. Set
  `DARKBLOOM_OOM_CONTAINMENT_HEARTBEAT` to `0` for the previous heartbeat.
