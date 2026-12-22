#!/usr/bin/env python3
"""Route component CI from a complete local Git diff, without GitHub API limits."""

import argparse
from fnmatch import fnmatchcase
import json
import os
from pathlib import Path
import re
import subprocess

from provider_release_cache.identity import dependency_file


COMPONENTS = ("provider", "cluster", "mimo_audio")
COMMON = (
    "Makefile", "mise.toml", ".gitmodules", ".github/workflows/darkbloom-route.yml",
    ".github/workflows/ci-dev.yml", ".github/workflows/ci-master.yml", ".github/workflows/provider-plan.yml",
    "scripts/ci-tested-tree.py", "scripts/test-ci-tested-tree.py",
    "scripts/ci-component-paths.py", "scripts/test-ci-component-paths.py",
)
PROVIDER = (
    "provider-swift/**", "libs/**", "fixtures/**", "handoff/TUI-wiring.md",
    ".github/workflows/provider-tests.yml", ".github/actions/provider-ci-build/**",
    ".github/actions/provider-ci-products/**", "scripts/ci-test-products.py", "scripts/ci-resource-sampler.py",
    "scripts/ci-disk-use.sh",
    "scripts/provider-ci-cold-retry.sh",
    "scripts/provider-ci-cache.py", "scripts/provider_ci_cache/**",
    "scripts/provider-release-cache.py", "scripts/provider_release_cache/**",
    "scripts/provider-release-swift.sh", "scripts/prepare-provider-release-toolchain.sh",
    "scripts/install-release-cmake.sh", "scripts/prepare-metal-toolchain.py",
    "scripts/fetch-metallib.sh", "scripts/stage-test-metallib.sh",
    "scripts/run-provider-tests.sh", "scripts/run-nested-suite.sh",
    "scripts/run-paged-kernel-tests.sh", "scripts/run-provider-test-watchdog.py",
    "scripts/run-exclusive-native-gpu-test.sh", "scripts/provider-test-shards.py",
    "scripts/provider-test-shard-weights.json",
    "scripts/cluster-test-plan.py", "scripts/cluster-stage-content-inventory.py",
    "scripts/prepare-mimo-*-fixtures.py", "scripts/verified_download_cache.py", "scripts/fixture_redirects.py",
    "scripts/verify-*-prompt-parity.sh",
    "scripts/prepare-prompt-fixtures.py", "scripts/test-prepare-prompt-fixtures.py",
    "scripts/verify-prompt-parity.sh", "scripts/test-qwen4-packaged-resources.py",
    "scripts/test-provider-profiles-unprivileged.py", "scripts/test-desktop-api.py", "scripts/install.sh",
    "scripts/test-install-atomic.sh", "scripts/entitlements*.plist", "scripts/report-provider-coverage.sh",
)


# Inputs of the cluster jobs (Cluster Runtime Tests,
# Cluster GPU Tests, Cluster Focused Checks): the cluster packages and the MLX
# pins they build, the provider sources their runner scripts compile (every
# Cluster, Distributed and NativePair source, and the files the runners name),
# the cluster plan and the shared build recipe. Every cluster input is also a
# provider input.
CLUSTER = (
    "libs/darkbloom-cluster/**", "libs/darkbloom-cluster-worker/**", "libs/darkbloom-process-hardening/**",
    "libs/mlx", "libs/mlx/**", "libs/mlx-swift", "libs/mlx-swift/**", "libs/mlx-swift-lm", "libs/mlx-swift-lm/**",
    "provider-swift/Package.swift", "provider-swift/Package.resolved",
    "provider-swift/Sources/*Cluster*", "provider-swift/Sources/*Distributed*",
    "provider-swift/Sources/*NativePair*",
    "provider-swift/Sources/ProviderCore/Protocol/ProviderExecutionRole.swift",
    "provider-swift/Sources/ProviderCore/Config/ProviderConfigFile.swift",
    "provider-swift/Sources/ProviderCore/Models/StreamingFileDownloadDelegate.swift",
    "provider-swift/Sources/ProviderCoreFoundation/Manifest.swift",
    # The console, diagnostics and placement flow runners compile it beside the placement sources.
    "provider-swift/Sources/ProviderCore/Diagnostics/GLM5NextGPULimitEligibility.swift",
    # The provider-side cluster runners and the fixture one of them reads; the
    # provider unit tests of cluster code run in the provider lane.
    "provider-swift/Tests/Cluster*Checks/**",
    "provider-swift/Tests/ProviderCoreTests/Fixtures/coordinator-wire/cluster_registration_vector.json",
    # The console, diagnostics and placement flow runners compile the build
    # environment; the console runner reads the wiring table.
    "provider-swift/Sources/ProviderBuildEnvironment/**", "handoff/TUI-wiring.md",
    ".github/workflows/provider-tests.yml", ".github/actions/provider-ci-build/**",
    ".github/actions/provider-ci-products/**", "scripts/ci-test-products.py", "scripts/ci-resource-sampler.py",
    "scripts/ci-disk-use.sh",
    "scripts/provider-ci-cold-retry.sh",
    "scripts/provider-ci-cache.py", "scripts/provider_ci_cache/**",
    "scripts/provider-release-cache.py", "scripts/provider_release_cache/**",
    "scripts/provider-release-swift.sh", "scripts/prepare-provider-release-toolchain.sh",
    "scripts/install-release-cmake.sh", "scripts/prepare-metal-toolchain.py",
    "scripts/fetch-metallib.sh", "scripts/stage-test-metallib.sh", "scripts/run-nested-suite.sh",
    "scripts/cluster-test-plan.py", "scripts/cluster-stage-content-inventory.py",
)



# Inputs of the MiMo audio gate in Provider Gates, which needs the
# 1.87 GB pinned audio codec: the MiMo, audio and media provider code, the MiMo
# tests, the MLX pins, the fixture scripts (the audio one runs the provider
# fixture generator with --audio-source) and the gate's recipe. Every one is
# also a provider input.
MIMO_AUDIO = (
    "provider-swift/Package.swift", "provider-swift/Package.resolved",
    "provider-swift/Sources/*MiMo*", "provider-swift/Sources/*Audio*", "provider-swift/Sources/*Media*",
    "provider-swift/Tests/ProviderCoreTests/MiMo/*",
    "libs/mlx", "libs/mlx/**", "libs/mlx-swift", "libs/mlx-swift/**", "libs/mlx-swift-lm", "libs/mlx-swift-lm/**",
    ".github/workflows/provider-tests.yml", "scripts/prepare-mimo-audio-fixtures.py",
    "scripts/prepare-mimo-provider-fixtures.py", "scripts/run-nested-suite.sh",
)


def matches(path, patterns):
    return any(fnmatchcase(path, pattern) for pattern in patterns)


def classify(paths):
    selected = {component: False for component in COMPONENTS}
    for path in paths:
        # Instructions and documentation are not executable dependencies, even
        # when they live alongside component sources.
        if path.startswith("docs/") or path.endswith("/AGENTS.md") or path == "AGENTS.md":
            continue
        if matches(path, COMMON):
            return dict.fromkeys(COMPONENTS, True)
        selected["provider"] |= matches(path, PROVIDER)
        selected["cluster"] |= matches(path, CLUSTER)
        selected["mimo_audio"] |= matches(path, MIMO_AUDIO)
    return selected


def git(*args):
    return subprocess.check_output(["git", *args])


def revision(value):
    if not isinstance(value, str) or not re.fullmatch(r"[0-9a-fA-F]{40}", value):
        raise ValueError("Expected a full Git commit SHA")
    return git("rev-parse", "--verify", value + "^{commit}").decode().strip()


RELEASE_BRANCHES = ("master", "main")


def full_run(event_name, event):
    """Master is the release line: pushes to it select every component (unless skipped by tested-tree)."""
    if event_name == "push":
        return event.get("ref") in tuple(f"refs/heads/{branch}" for branch in RELEASE_BRANCHES)
    return False


def diff_range(event_name, event):
    """The change's (base, head) commits, or None when every component runs."""
    if event_name == "workflow_dispatch" or full_run(event_name, event):
        return None
    if event_name == "pull_request":
        base = revision(event["pull_request"]["base"]["sha"])
        head = revision(event["pull_request"]["head"]["sha"])
        return git("merge-base", base, head).decode().strip(), head
    if event_name == "push":
        head = revision(event["after"])
        before = event["before"]
        if before == "0" * 40:
            return None  # New branch: no trustworthy previous snapshot; run all.
        return revision(before), head
    raise ValueError(f"Unsupported event: {event_name}")


def changed_paths(span):
    """The paths `span` (diff_range) changes, or None when every component runs."""
    if span is None:
        return None
    # Include both ends of moves and preserve whitespace/newlines in filenames.
    diff = git("diff", "--name-only", "--no-renames", "--ignore-submodules=none", "-z", *span, "--")
    return [os.fsdecode(path) for path in diff.split(b"\0") if path]


GITLINK_MODE = "160000"


def moves_dependency_tier(span):
    """Whether the change moves the Swift build cache's dependency tier.

    That tier (scripts/provider-ci-cache.py) hashes every gitlink and every
    dependency manifest (Package.swift, Package.resolved, .gitmodules), so its
    commit inputs change only when the diff changes a gitlink or such a file
    (the toolchain, which the cache key also binds, is not in the diff).
    Without a diff (every component runs) it may have moved.
    """
    if span is None:
        return True
    records = git("diff", "--raw", "--no-renames", "--ignore-submodules=none", "--no-abbrev", "-z",
                  *span, "--").split(b"\0")
    # `:<old mode> <new mode> <old id> <new id> <status>` and its path, per change.
    for record, path in zip(records[0::2], records[1::2]):
        modes = record.decode("ascii").lstrip(":").split()[:2]
        if GITLINK_MODE in modes or dependency_file(os.fsdecode(path)):
            return True
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--event-name", default=os.environ.get("GITHUB_EVENT_NAME"))
    parser.add_argument("--event-path", default=os.environ.get("GITHUB_EVENT_PATH"))
    parser.add_argument("--output", default=os.environ.get("GITHUB_OUTPUT"))
    args = parser.parse_args()
    event = json.loads(Path(args.event_path).read_text())
    span = diff_range(args.event_name, event)
    paths = changed_paths(span)
    # Pull requests and pushes select alike: a push diffs against the
    # branch's previous commit (`before`); without one, everything runs.
    # Master pushes and pull requests into master select everything.
    selected = dict.fromkeys(COMPONENTS, True) if paths is None else classify(paths)
    # Not a component: whether a dev push of a tested tree still builds the
    # provider lane to save its cache (provider-plan.yml).
    tier = moves_dependency_tier(span)
    output = "".join(f"{name}={str(enabled).lower()}\n" for name, enabled in selected.items())
    output += f"dependency_tier={str(tier).lower()}\n"
    if args.output:
        with open(args.output, "a") as destination:
            destination.write(output)
    print(output, end="")


if __name__ == "__main__":
    main()
