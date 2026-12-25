#!/usr/bin/env python3
"""Tests for weight-file-parts.py."""
import hashlib
import importlib.util
import json
import random
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

TOOL = Path(__file__).with_name("weight-file-parts.py")
spec = importlib.util.spec_from_file_location("weight_file_parts", TOOL)
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)


def plain(data, chunk):
    """The three values straight from their definition."""
    digests = b"".join(hashlib.sha256(data[at:at + chunk]).digest() for at in range(0, len(data), chunk))
    head = b"darkbloom weight file parts v1\n" + len(data).to_bytes(8, "little") + chunk.to_bytes(8, "little")
    return len(data), hashlib.sha256(data).hexdigest(), hashlib.sha256(head + digests).hexdigest()


class WeightFilePartsTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.file = Path(self.folder.name) / "model.safetensors"

    def run_tool(self, size, sha256, aggregate=None):
        manifest = Path(self.folder.name) / "manifest.json"
        config = hashlib.sha256(b"{}").hexdigest()
        # Out of order: the aggregate combines the digests in path order.
        manifest.write_text(json.dumps({"files": [
            {"path": self.file.name, "size_bytes": size, "sha256": sha256},
            {"path": "config.json", "size_bytes": 2, "sha256": config}]}))
        published = hashlib.sha256(bytes.fromhex(config) + bytes.fromhex(sha256)).hexdigest()
        return subprocess.run(
            [sys.executable, "-B", str(TOOL), str(self.file), "--manifest", str(manifest),
             "--aggregate", aggregate or published],
            capture_output=True, text=True)

    def test_sums_follow_the_definition(self):
        for size in (1, 4096, 4097, 5 * 16384, 5 * 16384 + 9):
            data = random.Random(size).randbytes(size)
            self.file.write_bytes(data)
            self.assertEqual(tool.sums(self.file, 4096, 16384), plain(data, 4096))

    def test_the_value_the_swift_test_expects(self):
        # KnownWeightFileTests.thePartSumIsTheOneTheReleaseToolGives
        self.file.write_bytes(bytes(at % 251 for at in range(10_000)))
        self.assertEqual(
            tool.sums(self.file, 4096, 16384)[2],
            "6f219f68474db8b3add30bc537453bf77de1a7a7a3df2e00399d3fe8d08f60ae")

    def test_a_line_is_printed_only_for_the_published_file(self):
        data = random.Random(7).randbytes((2 << 20) + 5)
        self.file.write_bytes(data)
        size, sha256, parts = plain(data, 1 << 20)
        good = self.run_tool(size, sha256)
        self.assertEqual(good.returncode, 0)
        for value in (sha256, parts, f"{size:_}", "1_048_576"):
            self.assertIn(value, good.stdout)
        # Another file, another size, and a manifest that is not the published one.
        for wrong in ((size, "0" * 64), (size + 1, sha256), (size, sha256, "0" * 64)):
            refused = self.run_tool(*wrong)
            self.assertNotEqual(refused.returncode, 0)
            self.assertEqual(refused.stdout, "")


if __name__ == "__main__":
    unittest.main()
