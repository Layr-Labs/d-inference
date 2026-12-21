### Flash-Next is unavailable on the network from 0.11.0 providers

- This is an availability regression from 0.10.28, which served Flash-Next using SSD offload. Release security rules prohibit SSD offload, and the memory-resident path remains unqualified after a proxy checkpoint failed to load. Release providers therefore withhold Flash-Next on every Mac, including Ultras.
- Any SSD exception in a point release requires a separate security decision by the release owner. Debug residency controls are unchanged.
