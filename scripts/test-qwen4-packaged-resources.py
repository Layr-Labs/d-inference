#!/usr/bin/env python3
"""Check embedded kernels and the installer's separate SwiftPM text resources."""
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
EXPECTED_SHA256 = {
    "pagedattention.metal": "d99096e5c6fc2b0bb0be802a34986d90ff1287416cd57a360d0980ac2ce95a65",
    "Qwen4Metal/gemm.metal": "cc2597fad25939505da77537ff15e78eba2fccbdf14a0e636fb2d2ac0bb4bb6c",
    "Qwen4Metal/quantized_utils.metal": "36893d020956fec4b63f37855035dfebc317bd06a966de14c6372c9a2971ef28",
    "Qwen4Metal/quantized.metal": "d39dae2a27d0352facbe0e07c97af1ba0782a923698ce3931a92417d9e527162",
}


class PackagedQwenResourcesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory(prefix="qwen-packaged-resources-")
        cls.root = Path(cls.temporary.name)
        main = cls.root / "main.swift"
        main.write_text('''import Foundation
import CryptoKit
import Darwin
do {
    try Qwen4ExpMetalHeaders.validateResources()
    let sources = [
        ("pagedattention.metal", PagedAttentionResources.source),
        ("Qwen4Metal/gemm.metal", Qwen4ExpMetalHeaders.gemm),
        ("Qwen4Metal/quantized_utils.metal", Qwen4ExpMetalHeaders.quantizedUtils),
        ("Qwen4Metal/quantized.metal", Qwen4ExpMetalHeaders.quantized),
    ]
    for (name, source) in sources {
        let actual = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        print(name, actual)
    }
} catch {
    FileHandle.standardError.write(Data("\\(error)\\n".utf8))
    exit(1)
}
''')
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
        self.bundle = self.app / "Contents/Resources" / BUNDLE
        self.cwd = self.case / "unrelated-working-directory"
        self.cwd.mkdir()

    def assert_embedded_sources(self, executable=None):
        result = subprocess.run([str(executable or self.executable)], cwd=self.cwd,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(dict(line.split() for line in result.stdout.splitlines()), EXPECTED_SHA256)

    def test_installer_stages_matching_metal_sources(self):
        binaries = self.case / "build"
        bundle = binaries / BUNDLE
        shutil.copytree(COMMON / "Resources/Qwen4Metal", bundle / "Qwen4Metal")
        shutil.copy2(COMMON / "ContinuousBatchingV2/Paged/pagedattention.metal", bundle)
        subprocess.run([ROOT / "scripts/stage-swiftpm-resource-bundles.sh", binaries,
                        self.app, self.case / "manifest.txt"], check=True)
        for name, expected in EXPECTED_SHA256.items():
            path = self.bundle / name
            self.assertFalse(path.is_symlink(), name)
            self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(), expected, name)
        self.assert_embedded_sources()

    def test_installer_symlink_resolves_to_the_app(self):
        link = self.case / "darkbloom"
        link.symlink_to(self.executable)
        self.assert_embedded_sources(link)

    def test_missing_bundle_ignores_cwd_and_app_root(self):
        for root in [self.cwd, self.app, self.cwd / ".build/release"]:
            for name in EXPECTED_SHA256:
                decoy = root / BUNDLE / name
                decoy.parent.mkdir(parents=True, exist_ok=True)
                decoy.write_text("unexpected fallback source")
        self.assert_embedded_sources()

    def test_empty_and_modified_resources_are_ignored(self):
        (self.bundle / "Qwen4Metal").mkdir(parents=True)
        (self.bundle / "Qwen4Metal/quantized.metal").write_text("")
        (self.bundle / "pagedattention.metal").write_text("modified")
        self.assert_embedded_sources()

    def test_external_resource_symlink_is_ignored(self):
        header = self.bundle / "Qwen4Metal/gemm.metal"
        header.parent.mkdir(parents=True)
        external = self.case / "outside.metal"
        external.write_text("unexpected external source")
        header.symlink_to(external)
        self.assert_embedded_sources()

    def test_unbundled_development_executable_still_works(self):
        executable = self.case / "development/probe"
        executable.parent.mkdir()
        shutil.copy2(self.binary, executable)
        self.assert_embedded_sources(executable)


if __name__ == "__main__":
    unittest.main()
