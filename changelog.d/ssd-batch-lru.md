### SSD cache eviction

- Reduce repeated index scans when reclaiming space from many SSD cache entries. Short passes still select victims without building a heap.
