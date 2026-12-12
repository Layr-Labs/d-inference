#!/usr/bin/env python3
"""Offline tests of the sealed Metal pipelines in the release lane (T-068).

No Mac, no Metal toolchain: the MLX build tool is replaced by a fake that
writes the files it would write. The fixed readings check that the release
lane builds the archives before it stages the bundle, stages them, and checks
them in the final bundle.
"""

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


BUILD = load("build_sealed_pipelines", "scripts/build-sealed-pipelines.py")
VALIDATION = load("signing_validation", "scripts/provider-signing-validation.py")
RECORDING = {"schema": "mlx-metal-pipelines/1", "libraries": [], "pipelines": []}


def fake_tool(calls, pack=b"MLXKPACK fake"):
    def run(metallib, architectures, major, recordings, out):
        calls.append((architectures, major, [p.name for p in recordings]))
        out.mkdir(parents=True)
        (out / "kernels.mlxpack").write_bytes(pack)
        for architecture in architectures:
            (out / f"{architecture}.mtlarchive").write_bytes(f"{architecture}/{major}".encode())
    return run


class CoverageTests(unittest.TestCase):
    def write(self, tmp, **changes):
        coverage = {
            "schema": "darkbloom-sealed-coverage/1",
            "uncovered": "report",
            "targets": [
                {"macos_major": 26, "architectures": ["applegpu_g13g"]},
                {"macos_major": 27, "architectures": ["applegpu_g13g", "applegpu_g17s"]},
            ],
            "recordings": [{"model": "org/model-a", "file": "recordings/a.json"}],
            "enforce": [{"architecture": "applegpu_g17s", "macos_major": 27,
                         "models": ["org/model-a"], "evidence": "docs/x.md"}],
        }
        coverage.update(changes)
        (tmp / "recordings").mkdir(exist_ok=True)
        (tmp / "recordings/a.json").write_text(json.dumps(RECORDING))
        (tmp / "coverage.json").write_text(json.dumps(coverage))
        return tmp / "coverage.json"

    def test_build_writes_a_manifest_of_every_target(self):
        with tempfile.TemporaryDirectory() as raw:
            tmp = Path(raw)
            metallib = tmp / "mlx.metallib"
            metallib.write_bytes(b"MTLB metallib")
            calls = []
            arguments = SimpleNamespace(metallib=metallib, coverage=self.write(tmp), out=tmp / "out")
            manifest = BUILD.build(arguments, run_tool=fake_tool(calls))
            self.assertEqual([c[1] for c in calls], [26, 27])
            self.assertEqual(manifest["schema"], "darkbloom-sealed-pipelines/1")
            self.assertEqual(manifest["mlx_metallib_sha256"], BUILD.sha256(metallib))
            self.assertEqual(
                [(a["architecture"], a["macos_major"]) for a in manifest["archives"]],
                [("applegpu_g13g", 26), ("applegpu_g13g", 27), ("applegpu_g17s", 27)])
            for archive in manifest["archives"]:
                path = tmp / "out" / archive["file"]
                self.assertEqual(archive["sha256"], BUILD.sha256(path))
                # Wrapped: the bundle holds no GPU Mach-O file.
                self.assertTrue(path.read_bytes().startswith(BUILD.ARCHIVE_MAGIC))
                self.assertEqual(path.read_bytes()[len(BUILD.ARCHIVE_MAGIC):],
                                 f'{archive["architecture"]}/{archive["macos_major"]}'.encode())
            self.assertEqual(manifest["enforce"][0]["models"], ["org/model-a"])
            self.assertIs(manifest["enforce"][0]["nax_binary_archive_replay"], False)
            self.assertEqual(manifest["uncovered"], "report")
            on_disk = json.loads((tmp / "out/manifest.json").read_text())
            self.assertEqual(on_disk, manifest)

    def test_a_missing_archive_fails_the_build(self):
        with tempfile.TemporaryDirectory() as raw:
            tmp = Path(raw)
            (tmp / "mlx.metallib").write_bytes(b"MTLB")

            def partial(metallib, architectures, major, recordings, out):
                fake_tool([])(metallib, architectures[:1], major, recordings, out)

            arguments = SimpleNamespace(metallib=tmp / "mlx.metallib", coverage=self.write(tmp), out=tmp / "o")
            with self.assertRaises(BUILD.BuildError):
                BUILD.build(arguments, run_tool=partial)

    def test_enforce_needs_a_built_target_a_recording_and_evidence(self):
        with tempfile.TemporaryDirectory() as raw:
            tmp = Path(raw)
            for enforce in (
                [{"architecture": "applegpu_g16s", "macos_major": 27, "models": ["org/model-a"], "evidence": "x"}],
                [{"architecture": "applegpu_g17s", "macos_major": 27, "models": ["org/other"], "evidence": "x"}],
                [{"architecture": "applegpu_g17s", "macos_major": 27, "models": ["org/model-a"]}],
            ):
                with self.assertRaises(BUILD.BuildError):
                    BUILD.load_coverage(self.write(tmp, enforce=enforce))
            with self.assertRaises(BUILD.BuildError):
                BUILD.load_coverage(self.write(tmp, uncovered="off"))

    def test_the_shipped_coverage_is_valid(self):
        coverage = BUILD.load_coverage(BUILD.COVERAGE)
        self.assertTrue(coverage["recordings"])

    def test_nax_replay_requires_clean_cache_evidence(self):
        with tempfile.TemporaryDirectory() as raw:
            tmp = Path(raw)
            entry = {"architecture": "applegpu_g17s", "macos_major": 27, "models": ["org/model-a"],
                     "evidence": "docs/coverage.md", "nax_binary_archive_replay": True}
            for evidence in (None, "", " ", True):
                with self.subTest(evidence=evidence), self.assertRaisesRegex(BUILD.BuildError, "nax_clean_cache_evidence"):
                    BUILD.load_coverage(self.write(tmp, enforce=[dict(entry, nax_clean_cache_evidence=evidence)]))
            with self.assertRaisesRegex(BUILD.BuildError, "must be a boolean"):
                BUILD.load_coverage(self.write(tmp, enforce=[dict(entry, nax_binary_archive_replay="true")]))
            entry["nax_clean_cache_evidence"] = "docs/clean-cache.md"
            metallib = tmp / "mlx.metallib"
            metallib.write_bytes(b"MTLB")
            args = SimpleNamespace(metallib=metallib, coverage=self.write(tmp, enforce=[entry]), out=tmp / "out")
            manifest = BUILD.build(args, run_tool=fake_tool([]))
            self.assertIs(manifest["enforce"][0]["nax_binary_archive_replay"], True)

    def test_paged_attention_compiler_commands_use_release_deployment_target(self):
        with patch.object(BUILD.subprocess, "run", return_value=SimpleNamespace(returncode=0)) as run:
            BUILD.run_paged_attention_compiler(Path("pagedattention.metal"), Path("pagedattention.metallib"))
        commands = [call.args[0] for call in run.call_args_list]
        self.assertEqual(commands, [
            ["xcrun", "-sdk", "macosx", "metal", f"-mmacosx-version-min={BUILD.METAL_DEPLOYMENT_TARGET}",
             "-c", "pagedattention.metal", "-o", "pagedattention.air"],
            ["xcrun", "-sdk", "macosx", "metallib", "pagedattention.air", "-o", "pagedattention.metallib"],
        ])

    def test_paged_attention_build_and_stage(self):
        with tempfile.TemporaryDirectory() as raw:
            tmp = Path(raw)
            source = tmp / "pagedattention.metal"
            source.write_bytes(b"paged source")
            base = tmp / "mlx.metallib"
            base.write_bytes(b"MTLB")
            arguments = SimpleNamespace(
                metallib=base, coverage=self.write(tmp), out=tmp / "built",
                pagedattention_source=source)

            def compile_paged_attention(input_source, output):
                self.assertEqual(input_source, source)
                output.write_bytes(b"MTLB paged kernels")

            manifest = BUILD.build(arguments, run_tool=fake_tool([]), compile_paged_attention=compile_paged_attention)
            staged = tmp / "staged"
            VALIDATION.stage_sealed_pipelines(arguments.out, staged)
            paged = staged / "pagedattention.sealedmetallib"
            self.assertEqual(paged.read_bytes(), BUILD.ARCHIVE_MAGIC + b"MTLB paged kernels")
            self.assertEqual(manifest["paged_attention"], {
                "file": paged.name, "sha256": BUILD.sha256(paged), "source_sha256": BUILD.sha256(source),
            })
            built = arguments.out / paged.name
            built.unlink()
            built.symlink_to(paged)
            with self.assertRaisesRegex(ValueError, "not a regular file"):
                VALIDATION.stage_sealed_pipelines(arguments.out, tmp / "symlink")
            built.unlink()
            built.write_bytes(bytes.fromhex("cffaedfe13000001"))
            with self.assertRaisesRegex(ValueError, "Mach-O"):
                VALIDATION.stage_sealed_pipelines(arguments.out, tmp / "macho")

            arguments.out = tmp / "invalid"
            with self.assertRaisesRegex(BUILD.BuildError, "MTLB header"):
                BUILD.build(arguments, run_tool=fake_tool([]),
                            compile_paged_attention=lambda _source, output: output.write_bytes(b"invalid"))


class StagingTests(unittest.TestCase):
    def test_stage_copies_only_the_listed_files(self):
        with tempfile.TemporaryDirectory() as raw:
            tmp = Path(raw)
            source = tmp / "sealed"
            source.mkdir()
            manifest = {"schema": "darkbloom-sealed-pipelines/1",
                        "kernel_pack": {"file": "kernels.mlxpack", "sha256": "0" * 64},
                        "archives": [{"file": "applegpu_g17s-macos27.sealedarchive"}]}
            (source / "manifest.json").write_text(json.dumps(manifest))
            (source / "kernels.mlxpack").write_bytes(b"pack")
            (source / "applegpu_g17s-macos27.sealedarchive").write_bytes(BUILD.ARCHIVE_MAGIC + b"archive")
            VALIDATION.stage_sealed_pipelines(source, tmp / "app/Contents/Resources/darkbloom-mlx-sealed")
            staged = sorted(p.name for p in (tmp / "app/Contents/Resources/darkbloom-mlx-sealed").iterdir())
            self.assertEqual(staged, ["applegpu_g17s-macos27.sealedarchive", "kernels.mlxpack", "manifest.json"])
            (source / "stray.bin").write_bytes(b"x")
            with self.assertRaises(ValueError):
                VALIDATION.stage_sealed_pipelines(source, tmp / "again")
            (source / "stray.bin").unlink()
            # A bare archive is a GPU Mach-O file; the release checks refuse it.
            (source / "applegpu_g17s-macos27.sealedarchive").write_bytes(bytes.fromhex("cffaedfe13000001"))
            with self.assertRaises(ValueError):
                VALIDATION.stage_sealed_pipelines(source, tmp / "third")


class ReleaseLaneReadingTests(unittest.TestCase):
    """Fixed readings of the release action and workflow."""

    def setUp(self):
        self.action = (ROOT / ".github/actions/provider-release-build/action.yml").read_text()
        self.workflow = (ROOT / ".github/workflows/release-provider.yml").read_text()

    def step(self, text, name):
        return text.split(f"- name: {name}\n", 1)[1].split("\n    - name:", 1)[0]

    def test_archives_are_built_after_the_metallib_and_before_the_provider(self):
        order = [self.action.index(f"- name: {name}\n") for name in (
            "Build or validate source-matched metallib",
            "Build sealed Metal pipelines and pin their manifest",
            "Build optimized provider products")]
        self.assertEqual(order, sorted(order))
        step = self.step(self.action, "Build sealed Metal pipelines and pin their manifest")
        self.assertIn("if: inputs.lane == 'release'", step)
        self.assertIn('python3 scripts/build-sealed-pipelines.py --metallib "$METALLIB" --out "$OUT"', step)
        self.assertIn("--pagedattention-source libs/mlx-swift-lm/Libraries/MLXLMCommon/"
                      "ContinuousBatchingV2/Paged/pagedattention.metal", step)
        self.assertNotIn("cache-hit", step)

    def test_the_stamp_changes_only_the_pin_and_checks_it(self):
        step = self.step(self.action, "Build sealed Metal pipelines and pin their manifest")
        pin = ROOT / "provider-swift/Sources/ProviderCore/Security/SealedMetalPipelinesPin.swift"
        self.assertIn(f"SOURCE={pin.relative_to(ROOT)}", step)
        self.assertIn('DIGEST=$(shasum -a 256 "$OUT/manifest.json" | cut -d\' \' -f1)', step)
        # The unstamped line is checked before and the stamped line after.
        self.assertIn("grep -qx '    public static let pinnedManifestSHA256 = \"\"' \"$SOURCE\"", step)
        self.assertIn('grep -qx "    public static let pinnedManifestSHA256 = \\"$DIGEST\\"" "$SOURCE"', step)
        self.assertEqual(pin.read_text().count('    public static let pinnedManifestSHA256 = ""\n'), 1)

    def test_worker_pin_uses_the_same_manifest_digest(self):
        step = self.step(self.action, "Build sealed Metal pipelines and pin their manifest")
        pin = Path("libs/darkbloom-cluster-worker/Sources/DarkbloomClusterWorker/Startup/WorkerSealedMetalPipelinesPin.swift")
        self.assertIn(f"WORKER_SOURCE={pin}", step)
        self.assertIn("grep -qx '    static let pinnedManifestSHA256 = \"\"' \"$WORKER_SOURCE\"", step)
        self.assertIn(r'grep -qx "    static let pinnedManifestSHA256 = \"$DIGEST\"" "$WORKER_SOURCE"', step)
        self.assertEqual((ROOT / pin).read_text().count('    static let pinnedManifestSHA256 = ""\n'), 1)
        self.assertLess(self.action.index(step), self.action.index("- name: Build cluster helpers"))

    def test_the_bundle_stages_the_archives_that_the_provider_pins(self):
        stage = self.workflow.index("provider-signing-validation.py stage")
        self.assertIn("SEALED_PIPELINES: ${{ steps.build.outputs.sealed-pipelines-dir }}", self.workflow)
        self.assertIn('--sealed-pipelines "$SEALED_PIPELINES"', self.workflow[stage:stage + 600])
        self.assertIn("value: ${{ steps.sealed-pipelines.outputs.sealed_pipelines_dir }}", self.action)

    def test_the_final_bundle_must_hold_the_manifest_and_pack(self):
        self.assertIn("for sealed in manifest.json kernels.mlxpack; do", self.workflow)
        self.assertIn("Contents/Resources/darkbloom-mlx-sealed/$sealed", self.workflow)
        self.assertIn("Contents/Resources/darkbloom-mlx-sealed/pagedattention.sealedmetallib", self.workflow)

    def test_the_kernel_pack_has_the_metallib_deployment_target(self):
        fetch = (ROOT / "scripts/fetch-metallib.sh").read_text()
        self.assertIn('DEPLOYMENT_TARGET="${MLX_METALLIB_DEPLOYMENT_TARGET:-26.2}"', fetch)
        self.assertIn('"--metal-deployment-target", METAL_DEPLOYMENT_TARGET',
                      (ROOT / "scripts/build-sealed-pipelines.py").read_text())

    def test_the_provider_reads_what_the_lane_writes(self):
        swift = (ROOT / "provider-swift/Sources/ProviderCore/Security/SealedMetalPipelines.swift").read_text()
        self.assertIn(f'bundleDirectoryName = "{VALIDATION.SEALED_PIPELINES}"', swift)
        self.assertIn(f'manifestSchema = "{BUILD.MANIFEST_SCHEMA}"', swift)
        self.assertIn(f'archiveMagic = Data("{BUILD.ARCHIVE_MAGIC.decode()}".utf8)', swift)


if __name__ == "__main__":
    unittest.main()
