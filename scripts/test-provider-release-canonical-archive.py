#!/usr/bin/env python3
import gzip
import importlib.util
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/provider-release-canonical-archive.py"
SPEC = importlib.util.spec_from_file_location("canonical_archive", SCRIPT)
ARCHIVE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ARCHIVE)


def make_tree(root, *, mtime, mode_private=False, reverse=False):
    root = Path(root)
    root.mkdir(parents=True)
    files = [
        ("a.txt", "alpha\n", 0o600 if mode_private else 0o644),
        ("bin/run.sh", "#!/bin/sh\nexit 0\n", 0o700 if mode_private else 0o755),
        ("deep/" + "x" * 120 + "/file.txt", "long path\n", 0o644),
        ("caf\u00e9.txt", "unicode\n", 0o644),
    ]
    for relative, content, mode in (reversed(files) if reverse else files):
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        path.chmod(mode)
        os.utime(path, (mtime, mtime))
    (root / "empty").mkdir()
    os.utime(root / "empty", (mtime, mtime))
    (root / "bin/current").symlink_to("../a.txt")
    for path in root.rglob("*"):
        if not path.is_symlink():
            os.utime(path, (mtime, mtime))
    os.utime(root, (mtime, mtime))
    return root


def raw_tar_member(name, kind="file", data=b"", mode=None, uid=0, gid=0, uname="", gname="",
                   mtime=ARCHIVE.CANONICAL_MTIME, linkname="", pax_headers=None):
    info = tarfile.TarInfo(name)
    info.type = {"file": tarfile.REGTYPE, "dir": tarfile.DIRTYPE, "symlink": tarfile.SYMTYPE}[kind]
    info.uid, info.gid, info.uname, info.gname = uid, gid, uname, gname
    info.mtime = mtime
    if mode is None:
        mode = {"file": 0o644, "dir": 0o755, "symlink": 0o777}[kind]
    info.mode = mode
    info.linkname = linkname
    info.size = len(data) if kind == "file" else 0
    info.pax_headers = dict(pax_headers or {})
    return info, data


def write_raw_archive(path, members, *, gzip_mtime=0, gzip_name="", compresslevel=9, fmt=tarfile.PAX_FORMAT):
    with Path(path).open("xb") as raw:
        with gzip.GzipFile(filename=gzip_name, mode="wb", fileobj=raw,
                           compresslevel=compresslevel, mtime=gzip_mtime) as compressed:
            with tarfile.open(fileobj=compressed, mode="w", format=fmt, encoding="utf-8") as archive:
                for info, data in members:
                    source = io.BytesIO(data) if info.type == tarfile.REGTYPE else None
                    archive.addfile(info, source)


def valid_members(data=b"alpha\n"):
    return [
        raw_tar_member("./", "dir"),
        raw_tar_member("./a.txt", "file", data),
    ]


class CanonicalArchiveTests(unittest.TestCase):
    maxDiff = 2000

    def test_create_is_deterministic_across_mtimes_raw_modes_and_creation_order(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            first = make_tree(root / "first", mtime=1700000000, mode_private=False, reverse=False)
            second = make_tree(root / "second", mtime=1800000000, mode_private=True, reverse=True)
            first_result = ARCHIVE.write_canonical_archive(first, root / "first.tar.gz")
            second_result = ARCHIVE.write_canonical_archive(second, root / "second.tar.gz")
            self.assertEqual(first_result["archive_sha256"], second_result["archive_sha256"])
            self.assertEqual(first_result["logical_sha256"], second_result["logical_sha256"])
            self.assertEqual(first_result["archive_bytes"], second_result["archive_bytes"])
            self.assertEqual(first_result["members"], second_result["members"])
            self.assertEqual((root / "first.tar.gz").read_bytes(), (root / "second.tar.gz").read_bytes())
            self.assertTrue(ARCHIVE.verify_archive(root / "first.tar.gz")["canonical"])
            self.assertTrue(ARCHIVE.verify_archive(root / "second.tar.gz")["canonical"])

    def test_gzip_header_member_order_and_metadata_are_canonical(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tree = make_tree(root / "tree", mtime=1700000000)
            result = ARCHIVE.write_canonical_archive(tree, root / "out.tar.gz")
            data = (root / "out.tar.gz").read_bytes()
            self.assertEqual(ARCHIVE.gzip_header_problem(data), None)
            self.assertEqual(data[4:8], b"\0\0\0\0")
            self.assertFalse(data[3] & 0x08)
            with gzip.open(root / "out.tar.gz", "rb") as compressed:
                with tarfile.open(fileobj=compressed, mode="r:", encoding="utf-8") as archive:
                    members = list(archive)
            def logical(name):
                return "" if name in (".", "./") else name[2:].rstrip("/")
            names = [logical(member.name) for member in members]
            self.assertEqual(names[0], "")
            self.assertEqual(names, sorted(names, key=ARCHIVE.path_key))
            self.assertIn("bin/run.sh", names)
            self.assertIn("bin", names)
            self.assertIn("caf\u00e9.txt", names)
            for member in members:
                self.assertEqual((member.uid, member.gid, member.uname, member.gname), (0, 0, "", ""))
                self.assertEqual(member.mtime, ARCHIVE.CANONICAL_MTIME)
                self.assertFalse(set(member.pax_headers) - {"path"})
                if member.isdir():
                    self.assertEqual(member.mode, 0o755)
                elif member.issym():
                    self.assertEqual(member.mode, 0o777)
                elif member.name.endswith("run.sh"):
                    self.assertEqual(member.mode, 0o755)
                else:
                    self.assertEqual(member.mode, 0o644)
            self.assertEqual(result["members"], len(members) - 1)

    def test_verify_rejects_every_noncanonical_form(self):
        cases = [
            ("gzip-mtime", lambda: write_raw_archive(self.path, valid_members(), gzip_mtime=123),
             "mtime is not zero"),
            ("gzip-name", lambda: write_raw_archive(self.path, valid_members(), gzip_name="bundle.tar"),
             "file name"),
            ("gzip-level", lambda: write_raw_archive(self.path, valid_members(), compresslevel=1),
             "not canonical"),
            ("member-mtime", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir"),
                raw_tar_member("./a.txt", "file", b"alpha\n", mtime=ARCHIVE.CANONICAL_MTIME + 1),
            ]), "mtime"),
            ("uid", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir"),
                raw_tar_member("./a.txt", "file", b"alpha\n", uid=501),
            ]), "owner"),
            ("uname", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir"),
                raw_tar_member("./a.txt", "file", b"alpha\n", uname="runner"),
            ]), "owner"),
            ("mode", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir"),
                raw_tar_member("./a.txt", "file", b"alpha\n", mode=0o600),
            ]), "mode"),
            ("dir-mode", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir", mode=0o700),
                raw_tar_member("./a.txt", "file", b"alpha\n"),
            ]), "mode"),
            ("order", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir"),
                raw_tar_member("./z.txt", "file", b"z\n"),
                raw_tar_member("./a.txt", "file", b"alpha\n"),
            ]), "order"),
            ("missing-root", lambda: write_raw_archive(self.path, [
                raw_tar_member("./a.txt", "file", b"alpha\n"),
            ]), "no root"),
            ("duplicate", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir"),
                raw_tar_member("./a.txt", "file", b"alpha\n"),
                raw_tar_member("./a.txt", "file", b"beta\n"),
            ]), "Duplicate"),
            ("pax", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir"),
                raw_tar_member("./a.txt", "file", b"alpha\n", pax_headers={"comment": "x"}),
            ]), "PAX"),
            ("unsafe-name", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir"),
                raw_tar_member("../escape", "file", b"x"),
            ]), "not './'-prefixed"),
            ("metadata-name", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir"),
                raw_tar_member("./._a.txt", "file", b"x"),
            ]), "metadata"),
            ("appledouble-dir", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir"),
                raw_tar_member("./.AppleDouble/", "dir"),
            ]), "metadata"),
            ("symlink-chain-escape", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir"),
                raw_tar_member("./a", "symlink", linkname="."),
                raw_tar_member("./b", "symlink", linkname="a/../secret"),
            ]), "escapes"),
            ("symlink-escape", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir"),
                raw_tar_member("./link", "symlink", linkname="../../outside"),
            ]), "escapes"),
            ("missing-parent", lambda: write_raw_archive(self.path, [
                raw_tar_member("./", "dir"),
                raw_tar_member("./sub/a.txt", "file", b"x"),
            ]), "parent"),
            ("not-gzip", lambda: self.path.write_bytes(b"not gzip"), "not gzip"),
        ]
        for name, write, message in cases:
            with self.subTest(case=name), tempfile.TemporaryDirectory() as temporary:
                self.path = Path(temporary) / "bad.tar.gz"
                if name == "not-gzip":
                    self.path.write_bytes(b"not gzip")
                else:
                    write()
                with self.assertRaisesRegex(ARCHIVE.ArchiveError, message):
                    ARCHIVE.verify_archive(self.path)

    def test_create_accepts_canonical_bytes_after_metadata_changes_and_rejects_unsafe_entries(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tree = make_tree(root / "tree", mtime=1700000000)
            canonical = root / "canonical.tar.gz"
            ARCHIVE.write_canonical_archive(tree, canonical)
            with self.assertRaisesRegex(ARCHIVE.ArchiveError, "overwrite"):
                ARCHIVE.write_canonical_archive(tree, canonical)
            for relative in ["a.txt", "bin/run.sh"]:
                os.utime(tree / relative, (1900000000, 1900000000))
                (tree / relative).chmod(0o644 if relative == "a.txt" else 0o755)
            os.utime(tree, (1900000000, 1900000000))
            second = root / "second.tar.gz"
            ARCHIVE.write_canonical_archive(tree, second)
            self.assertEqual(canonical.read_bytes(), second.read_bytes())

            (tree / ".DS_Store").write_bytes(b"x")
            with self.assertRaisesRegex(ARCHIVE.ArchiveError, "metadata"):
                ARCHIVE.write_canonical_archive(tree, root / "blocked.tar.gz")
            (tree / ".DS_Store").unlink()
            (tree / "._a.txt").write_bytes(b"x")
            with self.assertRaisesRegex(ARCHIVE.ArchiveError, "metadata"):
                ARCHIVE.write_canonical_archive(tree, root / "blocked.tar.gz")
            (tree / "._a.txt").unlink()
            (tree / "bad\\name").write_bytes(b"x")
            with self.assertRaisesRegex(ARCHIVE.ArchiveError, "backslash"):
                ARCHIVE.write_canonical_archive(tree, root / "blocked.tar.gz")
            (tree / "bad\\name").unlink()
            (tree / "absolute").symlink_to("/etc/passwd")
            with self.assertRaisesRegex(ARCHIVE.ArchiveError, "absolute"):
                ARCHIVE.write_canonical_archive(tree, root / "blocked.tar.gz")
            (tree / "absolute").unlink()
            (tree / "escape").symlink_to("../outside")
            with self.assertRaisesRegex(ARCHIVE.ArchiveError, "escapes"):
                ARCHIVE.write_canonical_archive(tree, root / "blocked.tar.gz")
            (tree / "escape").unlink()
            (tree / "a").symlink_to(".")
            (tree / "b").symlink_to("a/../secret")
            with self.assertRaisesRegex(ARCHIVE.ArchiveError, "escapes"):
                ARCHIVE.write_canonical_archive(tree, root / "blocked.tar.gz")
            (tree / "a").unlink()
            (tree / "b").unlink()
            (tree / ".AppleDouble").mkdir()
            with self.assertRaisesRegex(ARCHIVE.ArchiveError, "metadata"):
                ARCHIVE.write_canonical_archive(tree, root / "blocked.tar.gz")
            (tree / ".AppleDouble").rmdir()
            (tree / "cycle").symlink_to("cycle")
            with self.assertRaisesRegex(ARCHIVE.ArchiveError, "cyclic"):
                ARCHIVE.write_canonical_archive(tree, root / "blocked.tar.gz")
            (tree / "cycle").unlink()
            if hasattr(os, "mkfifo"):
                os.mkfifo(tree / "fifo")
                with self.assertRaisesRegex(ARCHIVE.ArchiveError, "special file"):
                    ARCHIVE.write_canonical_archive(tree, root / "blocked.tar.gz")
                (tree / "fifo").unlink()

    def test_symlink_targets_and_long_unicode_paths_round_trip(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tree = make_tree(root / "tree", mtime=1700000000)
            (tree / "dirlink").symlink_to("bin")
            long_target = "deep/" + "x" * 120 + "/file.txt"
            (tree / "longlink").symlink_to(long_target)
            archive = root / "out.tar.gz"
            result = ARCHIVE.write_canonical_archive(tree, archive)
            verified = ARCHIVE.verify_archive(archive)
            self.assertEqual(verified["logical_sha256"], result["logical_sha256"])
            self.assertEqual(verified["members"], result["members"])
            extracted = root / "extracted"
            extracted.mkdir()
            ARCHIVE.extract_archive_to(archive, extracted)
            self.assertEqual((extracted / "a.txt").read_text(), "alpha\n")
            self.assertEqual(stat.S_IMODE((extracted / "bin/run.sh").stat().st_mode), 0o755)
            self.assertEqual(stat.S_IMODE((extracted / "a.txt").stat().st_mode), 0o644)
            self.assertEqual(os.readlink(extracted / "bin/current"), "../a.txt")
            self.assertEqual(os.readlink(extracted / "dirlink"), "bin")
            self.assertEqual(os.readlink(extracted / "longlink"), long_target)
            long_file = extracted / "deep" / ("x" * 120) / "file.txt"
            self.assertEqual(long_file.read_text(), "long path\n")
            self.assertEqual((extracted / "caf\u00e9.txt").read_text(), "unicode\n")
            self.assertFalse((extracted / "dirlink/bin").exists())

    def test_logical_digest_matches_directory_and_archive_and_tracks_content_mode_and_type(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tree = make_tree(root / "tree", mtime=1700000000)
            archive = root / "out.tar.gz"
            result = ARCHIVE.write_canonical_archive(tree, archive)
            directory_digest, directory_members = ARCHIVE.manifest(ARCHIVE.scan_directory(tree))
            archive_entries, archive_digest, archive_members = ARCHIVE.read_archive(archive)
            self.assertEqual(directory_digest, archive_digest)
            self.assertEqual(directory_digest, result["logical_sha256"])
            self.assertEqual(directory_members, archive_members)
            self.assertEqual(len(archive_entries), result["members"] + 1)

            (tree / "a.txt").chmod(0o600)
            self.assertEqual(ARCHIVE.manifest(ARCHIVE.scan_directory(tree))[0], directory_digest)
            (tree / "a.txt").chmod(0o755)
            self.assertNotEqual(ARCHIVE.manifest(ARCHIVE.scan_directory(tree))[0], directory_digest)
            (tree / "a.txt").chmod(0o644)
            (tree / "a.txt").write_text("changed\n")
            self.assertNotEqual(ARCHIVE.manifest(ARCHIVE.scan_directory(tree))[0], directory_digest)
            (tree / "a.txt").write_text("alpha\n")
            (tree / "bin/current").unlink()
            (tree / "bin/current").symlink_to("../caf\u00e9.txt")
            self.assertNotEqual(ARCHIVE.manifest(ARCHIVE.scan_directory(tree))[0], directory_digest)
            (tree / "bin/current").unlink()
            (tree / "bin/current").symlink_to("../a.txt")
            os.rename(tree / "a.txt", tree / "b.txt")
            self.assertNotEqual(ARCHIVE.manifest(ARCHIVE.scan_directory(tree))[0], directory_digest)

    def test_cli_create_verify_digest_and_failures(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tree = make_tree(root / "tree", mtime=1700000000)
            archive = root / "out.tar.gz"
            create = subprocess.run([sys.executable, str(SCRIPT), "create", "--directory", str(tree),
                                     "--output", str(archive)], capture_output=True, text=True, check=True)
            created = json.loads(create.stdout)
            self.assertEqual(created["command"], "create")
            self.assertEqual(created["archive_sha256"], ARCHIVE.sha256_file(archive))
            verify = subprocess.run([sys.executable, str(SCRIPT), "verify", "--archive", str(archive)],
                                    capture_output=True, text=True, check=True)
            self.assertTrue(json.loads(verify.stdout)["canonical"])
            digest_directory = json.loads(subprocess.run(
                [sys.executable, str(SCRIPT), "digest", "--directory", str(tree)],
                capture_output=True, text=True, check=True).stdout)
            digest_archive = json.loads(subprocess.run(
                [sys.executable, str(SCRIPT), "digest", "--archive", str(archive)],
                capture_output=True, text=True, check=True).stdout)
            self.assertEqual(digest_directory["logical_sha256"], digest_archive["logical_sha256"])
            self.assertEqual(digest_directory["logical_sha256"], created["logical_sha256"])

            bad = subprocess.run([sys.executable, str(SCRIPT), "create", "--directory", str(tree),
                                  "--output", str(archive)], capture_output=True, text=True)
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("overwrite", bad.stderr)
            missing = subprocess.run([sys.executable, str(SCRIPT), "verify", "--archive", str(root / "missing")],
                                     capture_output=True, text=True)
            self.assertNotEqual(missing.returncode, 0)
            both = subprocess.run([sys.executable, str(SCRIPT), "digest", "--directory", str(tree),
                                   "--archive", str(archive)], capture_output=True, text=True)
            self.assertNotEqual(both.returncode, 0)


if __name__ == "__main__":
    unittest.main()
