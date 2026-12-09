#!/usr/bin/env python3
"""Build the sealed Metal pipelines that the provider bundle ships (T-068).

Input: provider-swift/sealed-pipelines/coverage.json and the recordings it
names (`darkbloom benchmark` with DARKBLOOM_MLX_RECORD_PIPELINES), and the
release mlx.metallib. For each target (a macOS major and its GPU
architectures) in the coverage, this runs the MLX tool (libs/mlx-swift/Source/Cmlx/mlx/scripts/sealed_pipelines.py), which
builds one Metal binary archive for each GPU architecture with `metal-tt`,
and the kernel pack of the generated kernel sources.

Output directory (the release lane stages it as
Darkbloom.app/Contents/Resources/darkbloom-mlx-sealed):

  manifest.json                        schema darkbloom-sealed-pipelines/1
  kernels.mlxpack                      the generated kernel sources, compiled
  <architecture>-macos<major>.sealedarchive
                                       ARCHIVE_MAGIC, then the Metal binary archive
  pagedattention.sealedmetallib         optional wrapped offline paged-attention library

A Metal binary archive is a Mach-O file for the GPU. The release checks
require each Mach-O file in the bundle to be a signed arm64 executable, so the
bundle holds each archive behind ARCHIVE_MAGIC, and the provider removes it.

The provider reads manifest.json (SealedMetalPipelines.swift). The build
fails when a declared target does not build: a release does not ship less
than its coverage declares.

  python3 scripts/build-sealed-pipelines.py --metallib mlx.metallib --out DIR
"""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
COVERAGE = REPO / "provider-swift/sealed-pipelines/coverage.json"
MLX_TOOL = REPO / "libs/mlx-swift/Source/Cmlx/mlx/scripts/sealed_pipelines.py"
COVERAGE_SCHEMA = "darkbloom-sealed-coverage/1"
MANIFEST_SCHEMA = "darkbloom-sealed-pipelines/1"
RECORDING_SCHEMA = "mlx-metal-pipelines/1"
# SealedMetalPipelines.archiveMagic in the provider.
ARCHIVE_MAGIC = b"DBMTLAR1"
# The kernel pack must load wherever mlx.metallib loads, so it has the same
# deployment target (scripts/fetch-metallib.sh).
METAL_DEPLOYMENT_TARGET = os.environ.get("MLX_METALLIB_DEPLOYMENT_TARGET", "26.2")


class BuildError(Exception):
    pass


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as source:
        for chunk in iter(lambda: source.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def load_coverage(path):
    """The coverage file, checked: every enforced target is built and every
    enforced model has a recording."""
    coverage = json.loads(Path(path).read_text())
    if coverage.get("schema") != COVERAGE_SCHEMA:
        raise BuildError(f"{path}: schema is not {COVERAGE_SCHEMA}")
    if coverage.get("uncovered") not in ("report", "enforce"):
        raise BuildError(f"{path}: uncovered must be report or enforce")
    targets = coverage.get("targets") or []
    built = set()
    for target in targets:
        major, architectures = target["macos_major"], target["architectures"]
        if not architectures:
            raise BuildError(f"{path}: macOS {major} has no architectures")
        for architecture in architectures:
            if (architecture, major) in built:
                raise BuildError(f"{path}: {architecture} on macOS {major} is listed twice")
            built.add((architecture, major))
    if not built:
        raise BuildError(f"{path}: no targets")
    recorded = set()
    for entry in coverage.get("recordings") or []:
        recording = Path(path).parent / entry["file"]
        if json.loads(recording.read_text()).get("schema") != RECORDING_SCHEMA:
            raise BuildError(f"{recording}: schema is not {RECORDING_SCHEMA}")
        recorded.add(entry["model"])
    if not recorded:
        raise BuildError(f"{path}: no recordings")
    for entry in coverage.get("enforce") or []:
        if (entry["architecture"], entry["macos_major"]) not in built:
            raise BuildError(f"{path}: enforce names a target that is not built: {entry}")
        missing = sorted(set(entry["models"]) - recorded)
        if missing:
            raise BuildError(f"{path}: enforce names models with no recording: {missing}")
        if not entry.get("evidence"):
            raise BuildError(f"{path}: enforce entry with no evidence: {entry}")
        replay = entry.get("nax_binary_archive_replay", False)
        if not isinstance(replay, bool):
            raise BuildError(f"{path}: nax_binary_archive_replay must be a boolean: {entry}")
        evidence = entry.get("nax_clean_cache_evidence")
        if replay and (not isinstance(evidence, str) or not evidence.strip()):
            raise BuildError(f"{path}: NAX replay requires nax_clean_cache_evidence: {entry}")
    return coverage


def run_mlx_tool(metallib, architectures, major, recordings, out):
    cmd = [sys.executable, str(MLX_TOOL), "build", "--metallib", str(metallib)]
    for architecture in architectures:
        cmd += ["--arch", architecture]
    cmd += ["--macos-version", f"{major}.0", "--metal-deployment-target", METAL_DEPLOYMENT_TARGET]
    cmd += ["--out", str(out)]
    cmd += [str(path) for path in recordings]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise BuildError(f"sealed_pipelines.py failed for macOS {major}:\n{proc.stdout}{proc.stderr}")


def run_paged_attention_compiler(source, metallib):
    air = metallib.with_suffix(".air")
    commands = [
        ["xcrun", "-sdk", "macosx", "metal", f"-mmacosx-version-min={METAL_DEPLOYMENT_TARGET}",
         "-c", str(source), "-o", str(air)],
        ["xcrun", "-sdk", "macosx", "metallib", str(air), "-o", str(metallib)],
    ]
    for command in commands:
        proc = subprocess.run(command, capture_output=True, text=True)
        if proc.returncode != 0:
            raise BuildError(f"{command[3]} failed for {source}:\n{proc.stdout}{proc.stderr}")


def build(arguments, run_tool=run_mlx_tool, compile_paged_attention=run_paged_attention_compiler):
    coverage_path = Path(arguments.coverage)
    coverage = load_coverage(coverage_path)
    out = Path(arguments.out)
    out.mkdir(parents=True, exist_ok=False)
    recordings = [coverage_path.parent / entry["file"] for entry in coverage["recordings"]]
    archives = []
    pack_sha = None
    paged_attention = None
    with tempfile.TemporaryDirectory() as tmp:
        for target in coverage["targets"]:
            major, architectures = target["macos_major"], target["architectures"]
            work = Path(tmp) / f"macos{major}"
            run_tool(arguments.metallib, architectures, major, recordings, work)
            # The kernel pack does not depend on the macOS major.
            sha = sha256(work / "kernels.mlxpack")
            if pack_sha is None:
                shutil.copy2(work / "kernels.mlxpack", out / "kernels.mlxpack")
                pack_sha = sha
            elif sha != pack_sha:
                raise BuildError("the kernel pack differs between macOS majors")
            for architecture in architectures:
                source = work / f"{architecture}.mtlarchive"
                if not source.is_file():
                    raise BuildError(f"no archive for {architecture} on macOS {major}")
                name = f"{architecture}-macos{major}.sealedarchive"
                (out / name).write_bytes(ARCHIVE_MAGIC + source.read_bytes())
                archives.append({
                    "architecture": architecture, "macos_major": major,
                    "file": name, "sha256": sha256(out / name),
                })
        if paged_source := getattr(arguments, "pagedattention_source", None):
            source = Path(paged_source)
            source_digest = sha256(source)
            metallib = Path(tmp) / "pagedattention.metallib"
            compile_paged_attention(source, metallib)
            data = metallib.read_bytes()
            if not data.startswith(b"MTLB"):
                raise BuildError("pagedattention.metallib is missing the MTLB header")
            if sha256(source) != source_digest:
                raise BuildError("pagedattention.metal changed during compilation")
            wrapped = out / "pagedattention.sealedmetallib"
            wrapped.write_bytes(ARCHIVE_MAGIC + data)
            paged_attention = {
                "file": wrapped.name, "sha256": sha256(wrapped), "source_sha256": source_digest,
            }
    manifest = {
        "schema": MANIFEST_SCHEMA,
        "mlx_metallib_sha256": sha256(arguments.metallib),
        "kernel_pack": {"file": "kernels.mlxpack", "sha256": pack_sha},
        "archives": archives,
        "enforce": [
            {"architecture": e["architecture"], "macos_major": e["macos_major"], "models": e["models"],
             "nax_binary_archive_replay": e.get("nax_binary_archive_replay", False)}
            for e in coverage.get("enforce") or []
        ],
        "uncovered": coverage["uncovered"],
        "metal_deployment_target": METAL_DEPLOYMENT_TARGET,
        "recorded_models": sorted(entry["model"] for entry in coverage["recordings"]),
    }
    if paged_attention is not None:
        manifest["paged_attention"] = paged_attention
    (out / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    for path in out.iterdir():
        os.chmod(path, 0o644)
    size = sum(path.stat().st_size for path in out.iterdir())
    print(f"{len(archives)} archives, {size} bytes in {out}")
    return manifest


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--metallib", required=True, help="the release mlx.metallib")
    parser.add_argument("--coverage", default=str(COVERAGE))
    parser.add_argument("--pagedattention-source", type=Path, help="the pagedattention.metal source to compile offline")
    parser.add_argument("--out", required=True, help="a new directory")
    arguments = parser.parse_args(argv)
    try:
        build(arguments)
    except (BuildError, OSError, KeyError, ValueError) as error:
        print(f"build-sealed-pipelines: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
