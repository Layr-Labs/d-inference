#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "usage: $0 <swift-bin-dir> <app-bundle> <manifest-output>" >&2
  exit 64
fi

bin_dir=$1
app_bundle=$2
manifest=$3

[[ -d "$bin_dir" ]] || { echo "Swift bin directory does not exist: $bin_dir" >&2; exit 1; }
[[ -d "$app_bundle" ]] || { echo "App bundle does not exist: $app_bundle" >&2; exit 1; }
resource_root="$app_bundle/Contents/Resources"
mkdir -p "$resource_root"

shopt -s nullglob
bundles=("$bin_dir"/*.bundle)
(( ${#bundles[@]} > 0 )) || {
  echo "No SwiftPM resource bundles found beside the built executable: $bin_dir" >&2
  exit 1
}

: > "$manifest"
normalized=""
cleanup_normalization() {
  if [[ -n "$normalized" && -d "$normalized" ]]; then
    rm -rf "$normalized"
  fi
}
trap cleanup_normalization EXIT

for source_bundle in "${bundles[@]}"; do
  [[ -d "$source_bundle" && ! -L "$source_bundle" ]] || {
    echo "SwiftPM resource bundle must be a real directory: $source_bundle" >&2
    exit 1
  }
  bundle_name=$(basename "$source_bundle")
  destination="$resource_root/$bundle_name"
  rm -rf "$destination"
  /usr/bin/ditto "$source_bundle" "$destination"
  [[ ! -e "$destination/Contents/MacOS" ]] || {
    echo "Resource bundle unexpectedly contains executable code: $bundle_name" >&2
    exit 1
  }
  # Swift Build emits Contents/Resources bundles; native SwiftPM also emits
  # flat resource bundles. Publish the existing flat signed-app contract in
  # either case, so the installer and strict updater seal one exact path.
  if [[ -d "$destination/Contents/Resources" ]]; then
    normalized=$(mktemp -d "$resource_root/.swiftpm-resource.XXXXXX")
    /usr/bin/ditto "$destination/Contents/Resources" "$normalized"
    if [[ -f "$destination/Contents/Info.plist" ]]; then
      cp -p "$destination/Contents/Info.plist" "$normalized/Info.plist"
    fi
    rm -rf "$destination"
    mv "$normalized" "$destination"
    normalized=""
  fi
  [[ -d "$destination" ]] || {
    echo "Failed to stage SwiftPM resource bundle: $bundle_name" >&2
    exit 1
  }
  printf '%s\n' "$bundle_name" >> "$manifest"
done

paged_resources=("$resource_root"/*.bundle/pagedattention.metal)
(( ${#paged_resources[@]} == 1 )) || {
  echo "Expected exactly one staged pagedattention.metal, found ${#paged_resources[@]}" >&2
  exit 1
}
# Runtime smoke exercises the embedded sources. Check the installer's text
# copies separately before marking the staged app ready for signing.
common="$resource_root/mlx-swift-lm_MLXLMCommon.bundle"
for source in "$common/pagedattention.metal" "$common"/Qwen4Metal/{gemm,quantized_utils,quantized}.metal; do
  [[ -f "$source" && -s "$source" && ! -L "$source" ]] || {
    echo "Expected a nonempty regular Metal source: $source" >&2
    exit 1
  }
done

# The license texts of the open-source code in the app (scripts/third-party-notices.py).
notices="$(cd "$(dirname "$0")/.." && pwd -P)/provider-swift/ThirdPartyNotices"
[[ -s "$notices/README.md" && -s "$notices/splash.txt" ]] || {
  echo "Third-party notices are missing: $notices" >&2
  exit 1
}
rm -rf "$resource_root/ThirdPartyNotices"
/usr/bin/ditto "$notices" "$resource_root/ThirdPartyNotices"
rm -rf "$resource_root/ThirdPartyNotices/kept"

capability_dir="$resource_root/darkbloom-runtime-capabilities"
mkdir -p "$capability_dir"
printf '1\n' > "$capability_dir/paged-kernel-v1"

LC_ALL=C sort -u "$manifest" -o "$manifest"
echo "Staged ${#bundles[@]} SwiftPM resource bundle(s) in Contents/Resources"
