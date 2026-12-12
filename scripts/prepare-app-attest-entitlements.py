#!/usr/bin/env python3
"""Prepare the provider CLI's signing entitlements from its base entitlements.

Keychain: the CLI holds the shared group every Darkbloom build holds (the
base's only group), then the group of its key epoch and environment, where it
keeps its keys, and from epoch 3 on the previous epoch's group, only to delete
the keys there (`KeychainAccessGroup` in provider-swift). The epoch is read from
that Swift source; the environment from the version, as the release build
chooses it (provider_release_identity.environment). A build of an earlier epoch
never names a later epoch's group, so securityd refuses it every key there. The
provisioning profile must grant `TEAMID.*` for it.

App Attest: shadow grants are added only when the distribution profile
authorizes them. APNs remains mandatory. A legacy profile keeps the release
operational and the provider reports not_configured on macOS 27. No
profile/secret is mutated here.
"""
import argparse
import plistlib
import re
from pathlib import Path

import provider_release_identity

ENVIRONMENT = "com.apple.developer.devicecheck.appattest-environment"
OPT_IN = "com.apple.developer.devicecheck.app-attest-opt-in"
KEYCHAIN_GROUPS = "keychain-access-groups"
TEAM = "SLDQ2GJ6TL"
SHARED_GROUP = TEAM + ".io.darkbloom.provider"
# ProviderCore.version as the release build stamps it: X.Y.Z, or X.Y.Z with a
# dev or staging marker and run number.
RELEASE_VERSION = re.compile(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[0-9A-Za-z.-]+)?")
# The source of KeychainAccessGroup.keyEpoch, the one place the epoch is set.
KEY_EPOCH_SOURCE = (Path(__file__).resolve().parent.parent
                    / "provider-swift/Sources/ProviderBuildEnvironment/KeychainAccessGroup.swift")
KEY_EPOCH_LINE = re.compile(r"^    public static let keyEpoch = ([0-9]+)$", re.MULTILINE)
# The entitlements the signed CLI must carry exactly as prepared (`--verify`).
VERIFIED = (ENVIRONMENT, OPT_IN, "com.apple.developer.aps-environment", KEYCHAIN_GROUPS)


def key_epoch(source=KEY_EPOCH_SOURCE):
    """`KeychainAccessGroup.keyEpoch`, read from its Swift source."""
    found = KEY_EPOCH_LINE.findall(Path(source).read_text())
    if len(found) != 1 or int(found[0]) < 2:
        raise ValueError(f"{source} must set exactly one keyEpoch of 2 or more")
    return int(found[0])


def build_environment(version):
    """The build environment the release build compiles for `version`."""
    if not isinstance(version, str) or not RELEASE_VERSION.fullmatch(version):
        raise ValueError("Not a release version: " + repr(version))
    return provider_release_identity.environment(version)


def key_group(environment, epoch):
    """`KeychainAccessGroup.keyGroup(environment:epoch:)`."""
    return SHARED_GROUP + ("" if environment == "prod" else "." + environment) + ".keys.e" + str(epoch)


def keychain_groups(base, version, epoch=None):
    """The current epoch's group, the shared group, and from epoch 3 on the previous epoch's."""
    if base.get(KEYCHAIN_GROUPS) != [SHARED_GROUP]:
        raise ValueError("The base entitlements must list exactly the shared keychain group " + SHARED_GROUP)
    epoch = key_epoch() if epoch is None else epoch
    environment = build_environment(version)
    groups = [key_group(environment, epoch), SHARED_GROUP]
    if epoch > 2:
        groups.append(key_group(environment, epoch - 1))
    return groups


def prepare(base, profile, version, epoch=None):
    result = dict(base)
    if result.get("com.apple.developer.aps-environment") != "production":
        raise ValueError("APNs production entitlement must remain enabled")
    result[KEYCHAIN_GROUPS] = keychain_groups(base, version, epoch)
    grants = profile.get("Entitlements", {})
    grant = grants.get(ENVIRONMENT)
    environment_authorized = grant in ("production", "*") if isinstance(grant, str) else (
        isinstance(grant, list) and "production" in grant)
    result.pop(ENVIRONMENT, None)
    result.pop(OPT_IN, None)
    if environment_authorized:
        result[ENVIRONMENT] = "production"
    # Mac Developer ID profiles can grant ONLY Opt-In, without the environment
    # entitlement. Preserve the granted type and request only the mode we use.
    opt_in = grants.get(OPT_IN)
    if opt_in == "CDhash":
        result[OPT_IN] = "CDhash"
    elif (isinstance(opt_in, list) and all(isinstance(mode, str) for mode in opt_in)
          and "CDhash" in opt_in):
        result[OPT_IN] = ["CDhash"]
    return result, OPT_IN in result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", type=Path)
    parser.add_argument("--profile", type=Path)
    parser.add_argument("--version", required=True, help="the release version the CLI was built with")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--verify", type=Path, help="Check an extracted signed-entitlements plist")
    parser.add_argument("--key-group", action="store_true", help="Print the version's key group and stop")
    args = parser.parse_args()
    if args.key_group:
        print(key_group(build_environment(args.version), key_epoch()))
        return
    if not (args.base and args.profile and args.output):
        parser.error("--base, --profile and --output are required")
    with args.base.open("rb") as source:
        base = plistlib.load(source)
    with args.profile.open("rb") as source:
        profile = plistlib.load(source)
    result, authorized = prepare(base, profile, args.version)
    if args.verify:
        with args.verify.open("rb") as source:
            signed = plistlib.load(source)
        for key in VERIFIED:
            if signed.get(key) != result.get(key):
                raise ValueError("Signed entitlement differs from prepared grant: " + key)
    else:
        with args.output.open("wb") as output:
            plistlib.dump(result, output)
    print("Keychain groups: " + ", ".join(result[KEYCHAIN_GROUPS]))
    print("App Attest shadow signing: " + ("macOS CDhash opt-in configured" if authorized else "macOS opt-in absent; existing APNs retained"))


if __name__ == "__main__":
    main()
