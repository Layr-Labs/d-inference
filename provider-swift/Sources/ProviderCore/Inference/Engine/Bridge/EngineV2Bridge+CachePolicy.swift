import MLXLMCommon

/// What a request's `RequestCachePolicy` changes in one submission, decided
/// in one place.
///
/// A `memory_only` text request keeps its prefix cache only on a slot with a
/// RAM-only tier (`MemoryOnlyCheckpointTier`), which is attached to single-Mac
/// complete-checkpoint slots without an engine-resident tier. Everywhere else
/// it runs with its cache off: the SSD tier is closed to it, and the
/// engine-resident tiers (resident blocks, the recurrent bank, a pair's ranks)
/// keep prefixes without the TTL and wipe a `memory_only` request needs. Either
/// way its receipt is minted in the memory-only range (`MemoryOnlyReceipt`), so
/// the SSD store hands every engine call made for it to the RAM-only tier, or
/// refuses it, and the bridge never registers SSD ready receipts or a donation
/// demand hint for it.
struct PrefixCacheSubmissionPolicy: Sendable, Equatable {
    let cachePolicy: RequestCachePolicy
    /// The slot has a RAM-only tier and the request is text on a single Mac.
    var memoryOnlyTierAvailable = false

    /// Stage, ready receipts and the donation demand hint use the SSD tier.
    var usesSSDTier: Bool { cachePolicy.permitsSSDTier }

    /// Stage and donation use the slot's RAM-only tier.
    var usesMemoryOnlyTier: Bool { !usesSSDTier && memoryOnlyTierAvailable }

    /// The `memory_only` marker passed into the SDK request. The SDK's
    /// `allowsSharedPrefixCache` gates every SDK cache path on `memoryOnly`,
    /// including the provider's complete-checkpoint store that hosts the private
    /// RAM-only tier. A slot offering that tier needs the store protocol, and
    /// the memory-only receipt range plus `usesMemoryOnlyTier` keep every call
    /// in the private tier; elsewhere `memoryOnly` closes every shared path
    /// independently of `prefixCacheEnabled`.
    var memoryOnly: Bool { cachePolicy == .memoryOnly && !usesMemoryOnlyTier }

    /// Media pre-span prefix keys live in the shared cache-key space, which
    /// only the SSD tier uses. A `memory_only` request never derives or uses
    /// them.
    var allowsMediaPrefixCacheKeys: Bool { usesSSDTier }

    func cacheEnabled(_ requested: Bool) -> Bool { requested && (usesSSDTier || usesMemoryOnlyTier) }
}
