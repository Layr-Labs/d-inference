// Immutable engine-kind capabilities (`servesDistributedPair`,
// `acceptsTokenConstraints`, `tracksNativeShutdown`) are stored as
// `nonisolated let` properties on `EngineV2Bridge` in `EngineV2Bridge.swift`
// to avoid actor hops on every request.
