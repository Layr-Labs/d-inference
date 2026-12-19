#!/usr/bin/env bash
# Compare a trusted base revision with the working tree, without building MLX.
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
base="$(git rev-parse --verify "${1:-origin/master}^{commit}")"
src=provider-swift/Sources/ProviderCore/KVCacheSSD
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
# The only MLX-dependent type referenced by the index supplies this constant.
# No checkpoint chain is traversed by the benchmark.
echo 'enum SSDCheckpointDeltaLayout { static let maximumChainFiles = 8 }' > "$out/Layout.swift"
git show "$base:$src/SSDBlockIndex.swift" > "$out/SSDBlockIndex.swift"
swiftc --version
for arm in before after; do
    if [[ "$arm" == before ]]; then
        echo "before $base"
        index="$out/SSDBlockIndex.swift"
    else
        echo "after (working tree)"
        index="$src/SSDBlockIndex.swift"
    fi
    flag=LEGACY_INDEX
    if grep -q "func finishEvictionPass(" "$index"; then flag=HAS_EVICTION_PASS; fi
    swiftc -O -swift-version 6 -warnings-as-errors -module-cache-path "$out/cache" \
        -D "$flag" "$index" "$out/Layout.swift" scripts/benchmarks/ssd-lru.swift -o "$out/bench"
    "$out/bench"
done
