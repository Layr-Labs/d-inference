#!/bin/bash
# Sign (or, with --verify, only check) the isolated media decoder inside a
# staged Darkbloom.app with the Developer ID identity, before the app itself
# is signed: hardened runtime, timestamp, the identifier
# io.darkbloom.darkbloom-media-decoder, Enhanced Security V2 entitlements, and
# a parent launch constraint. The provider checks the file against that
# identifier and its own certificate before every spawn (MediaDecoderLauncher).
# The kernel starts the helper only from the provider's own Developer ID executable
# (io.darkbloom.provider of TEAM_ID), the pattern the cluster worker follows.
# A helper signed this way is therefore never run from a shell.
#
# The helper decodes HEIC, AVIF and H.264/HEVC/AV1 video for the provider with
# bundled software decoders in a deny-everything sandbox.
#
# This is the OWNER step: it needs the Developer ID certificate in a keychain.
#
# usage: sign-media-decoder.sh APP KEYCHAIN IDENTITY TEAM_ID ENTITLEMENTS
#        sign-media-decoder.sh --verify APP TEAM_ID
set -euo pipefail
verify_entitlements() {
  python3 -I -c '
import plistlib
import sys
from xml.parsers.expat import ExpatError

expected = {
    "com.apple.security.hardened-process": True,
    "com.apple.security.hardened-process.enhanced-security-version-string": "2",
    "com.apple.security.hardened-process.platform-restrictions-string": "2",
}
source = sys.argv[1] if len(sys.argv) > 1 else "signed media decoder"
try:
    if len(sys.argv) > 1:
        with open(source, "rb") as stream:
            value = plistlib.load(stream)
    else:
        value = plistlib.loads(sys.stdin.buffer.read())
except (OSError, ValueError, ExpatError) as error:
    sys.exit(f"::error::{source}: cannot read media decoder entitlements: {error}")
if not isinstance(value, dict) or value.keys() != expected.keys() or any(
    type(value[key]) is not type(required) or value[key] != required
    for key, required in expected.items()
):
    sys.exit(f"::error::{source}: expected exactly the media decoder Enhanced Security V2 entitlements")
' "$@"
}

name=darkbloom-media-decoder
identifier="io.darkbloom.$name"
verify_only=0
if [[ "${1:-}" == --verify ]]; then
  verify_only=1
  shift
  [[ $# == 2 ]] || { echo 'usage: sign-media-decoder.sh --verify APP TEAM_ID' >&2; exit 2; }
  app="$1"; team="$2"
else
  [[ $# == 5 ]] || { echo 'usage: sign-media-decoder.sh APP KEYCHAIN IDENTITY TEAM_ID ENTITLEMENTS' >&2; exit 2; }
  app="$1"; keychain="$2"; identity="$3"; team="$4"; entitlements="$5"
  [[ -f "$entitlements" && ! -L "$entitlements" ]] || { echo 'Missing regular media decoder entitlements file' >&2; exit 2; }
fi
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo 'TEAM_ID must be a ten-character Apple team identifier' >&2; exit 2; }
path="$app/Contents/Helpers/$name"
if [[ ! -f "$path" || -L "$path" || ! -s "$path" ]]; then
  echo "::error::Darkbloom.app/Contents/Helpers/$name is missing: the release must ship the media decoder" >&2
  exit 1
fi
if [[ "$verify_only" == 0 ]]; then
  verify_entitlements "$entitlements"
  constraint_dir="$(mktemp -d)"
  trap 'rm -rf "$constraint_dir"' EXIT
  # The parent's facts (Apple, "Defining launch environment and library
  # constraints"): this team's Developer ID executable signed as the provider.
  cat > "$constraint_dir/parent.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>signing-identifier</key>
	<string>io.darkbloom.provider</string>
	<key>team-identifier</key>
	<string>$team</string>
	<key>validation-category</key>
	<integer>6</integer>
</dict>
</plist>
PLIST
  codesign --force --options runtime --timestamp \
    --identifier "$identifier" \
    --entitlements "$entitlements" \
    --launch-constraint-parent "$constraint_dir/parent.plist" \
    --keychain "$keychain" --sign "$identity" "$path"
fi
# Team-only on purpose: release-time only; the provider verifies the helper
# against its own leaf certificate before each spawn.
codesign --verify --strict --verbose=2 \
  "-R=anchor apple generic and identifier \"$identifier\" and certificate leaf[subject.OU] = \"$team\"" \
  "$path"
# Require the hardened runtime and exactly the helper's Enhanced Security V2 entitlements.
flags="$(codesign --display --verbose=2 "$path" 2>&1 | sed -n 's/^CodeDirectory .*flags=\(0x[0-9a-f]*\).*/\1/p')"
[[ -n "$flags" && $(( flags & 0x10000 )) != 0 ]] || { echo "::error::$name is not signed with the hardened runtime" >&2; exit 1; }
codesign --display --entitlements - --xml "$path" | verify_entitlements
# The signature holds a parent launch constraint (code-signature slot 9,
# magic 0xfade8181) and no other launch or library constraint (slots 8, 10, 11).
python3 -I - "$path" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
assert data[:4] == bytes.fromhex("cffaedfe"), "not a thin 64-bit Mach-O file"
count, offset, slots = int.from_bytes(data[16:20], "little"), 32, None
for _ in range(count):
    command, size = (int.from_bytes(data[offset + i:offset + i + 4], "little") for i in (0, 4))
    if command == 0x1D:  # LC_CODE_SIGNATURE
        start, length = (int.from_bytes(data[offset + i:offset + i + 4], "little") for i in (8, 12))
        blob = data[start:start + length]
        assert blob[:4] == bytes.fromhex("fade0cc0"), "no embedded signature"
        slots = {}
        for index in range(int.from_bytes(blob[8:12], "big")):
            slot, at = (int.from_bytes(blob[12 + 8 * index + i:16 + 8 * index + i], "big") for i in (0, 4))
            slots[slot] = blob[at:at + 4]
    offset += size
assert slots is not None, "no code signature"
constraints = sorted(slot for slot in (8, 9, 10, 11) if slot in slots)
if constraints != [9] or slots[9] != bytes.fromhex("fade8181"):
    sys.exit(f"::error::darkbloom-media-decoder carries launch constraint slots {constraints}, expected only the parent (9)")
PY
echo "$name: verified $identifier with hardened runtime, Enhanced Security V2 entitlements, and a parent launch constraint"
