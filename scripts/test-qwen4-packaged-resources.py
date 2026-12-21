#!/usr/bin/env python3
"""Run the real Metal source accessors in a relocated app, without MLX or weights.

The paged-attention and native Qwen4 Metal sources are compiled into the binary
(MLXLMCommon's EmbeddedMetalSources). The probe must report their pinned digests
whatever `.metal` files are, or are not, around it: no process reads a kernel
source from a file.
"""
import hashlib
import os
from pathlib import Path
import plistlib
import platform
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
COMMON = ROOT / "libs/mlx-swift-lm/Libraries/MLXLMCommon"
BUNDLE = "mlx-swift-lm_MLXLMCommon.bundle"
PAGED = "ContinuousBatchingV2/Paged/pagedattention.metal"


class PackagedMetalSourcesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory(prefix="metal-packaged-sources-")
        cls.root = Path(cls.temporary.name)
        paged = hashlib.sha256((COMMON / PAGED).read_bytes()).hexdigest()
        main = cls.root / "main.swift"
        main.write_text('''import Foundation
import CryptoKit
import Darwin
do {
    try Qwen4ExpMetalHeaders.validateResources()
    let sources = [
        (Qwen4ExpMetalHeaders.gemm, "cc2597fad25939505da77537ff15e78eba2fccbdf14a0e636fb2d2ac0bb4bb6c"),
        (Qwen4ExpMetalHeaders.quantizedUtils, "36893d020956fec4b63f37855035dfebc317bd06a966de14c6372c9a2971ef28"),
        (Qwen4ExpMetalHeaders.quantized, "d39dae2a27d0352facbe0e07c97af1ba0782a923698ce3931a92417d9e527162"),
        (PagedAttentionResources.source, "PAGED_SHA256"),
    ]
    for (source, expected) in sources {
        let actual = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        guard actual == expected else { exit(2) }
    }
    guard EmbeddedMetalSourceDigests.pagedAttentionSHA256 == "PAGED_SHA256" else { exit(3) }
    print("metal-packaged-sources: ok")
} catch {
    FileHandle.standardError.write(Data("\\(error)\\n".utf8))
    exit(1)
}
'''.replace("PAGED_SHA256", paged))
        cls.binary = cls.root / "built-probe"
        swift = os.environ.get("PROVIDER_SWIFT")
        compiler = str(Path(swift).with_name("swiftc")) if swift else "swiftc"
        # The release toolchain exports its SDK for SwiftPM's wrapper. A direct
        # swiftc invocation must bind it explicitly as well; the host default
        # SDK can belong to a different Xcode than the selected CLT compiler.
        sdk = os.environ.get("PROVIDER_SDKROOT") or subprocess.check_output(
            ["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
        subprocess.run([
            compiler, "-O", "-sdk", sdk,
            "-target", f"{platform.machine()}-apple-macosx14.0",
            str(COMMON / "EmbeddedMetalSources.swift"),
            str(COMMON / "ContinuousBatchingV2/Paged/PagedAttentionResources.swift"),
            str(COMMON / "Qwen4ExpMetalResources.swift"),
            str(COMMON / "Qwen4ExpMetalHeaders.swift"), str(main),
            "-o", str(cls.binary),
        ], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.temporary.cleanup()

    def setUp(self):
        self.case = self.root / self._testMethodName
        self.app = self.case / "relocated/Darkbloom.app"
        self.executable = self.app / "Contents/MacOS/probe"
        self.executable.parent.mkdir(parents=True)
        shutil.copy2(self.binary, self.executable)
        (self.app / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleExecutable": "probe", "CFBundleIdentifier": "io.darkbloom.resource-test",
            "CFBundlePackageType": "APPL",
        }))
        self.cwd = self.case / "unrelated-working-directory"
        self.cwd.mkdir()

    def run_probe(self, executable=None):
        return subprocess.run([str(executable or self.executable)], cwd=self.cwd,
                              capture_output=True, text=True)

    def assert_ok(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("metal-packaged-sources: ok", result.stdout)

    def plant(self, bundle):
        """Writes different kernel sources where a file lookup would look."""
        (bundle / "Qwen4Metal").mkdir(parents=True)
        for name in ["gemm", "quantized_utils", "quantized"]:
            (bundle / "Qwen4Metal" / f"{name}.metal").write_text(f"// different {name}\n")
        (bundle / "pagedattention.metal").write_text(
            "namespace cbv2 { void paged_attention_part_impl() {} void paged_kv_write_impl() {} }\n")

    def test_relocated_app_without_any_metal_file(self):
        self.assert_ok(self.run_probe())

    def test_installer_symlink_resolves_to_the_app(self):
        link = self.case / "darkbloom"
        link.symlink_to(self.executable)
        self.assert_ok(self.run_probe(link))

    def test_files_beside_the_executable_are_never_read(self):
        for bundle in [self.app / "Contents/Resources" / BUNDLE, self.app / BUNDLE,
                       self.executable.parent / BUNDLE, self.cwd / ".build/release" / BUNDLE]:
            self.plant(bundle)
        (self.executable.parent / "pagedattention.metal").write_text("// different\n")
        self.assert_ok(self.run_probe())

    def test_unbundled_development_executable(self):
        executable = self.case / "development/probe"
        executable.parent.mkdir()
        shutil.copy2(self.binary, executable)
        self.plant(executable.parent / BUNDLE)
        self.assert_ok(self.run_probe(executable))


if __name__ == "__main__":
    unittest.main()
