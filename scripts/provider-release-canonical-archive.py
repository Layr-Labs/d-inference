#!/usr/bin/env python3
"""Write, verify and digest deterministic provider release archives.

Provider release bundles are hashed into release-payload.json and addressed by
that hash in R2. Two builds of the same source must produce one archive digest.
This tool writes tar.gz archives with canonical bytes:

  - members in deterministic tree order: root './' first, then each directory
    before its children, sorted by path bytes
  - uid 0, gid 0, empty uname/gname, mtime fixed at 1980-01-01T00:00:00Z
  - modes normalized to 0755 for directories and executable files, 0644 for
    other files and 0777 for symbolic links
  - no AppleDouble, .DS_Store or other filesystem metadata entries
  - only safe relative symbolic links that resolve inside the archive root
  - PAX format only when a path or symlink target needs it, with no metadata PAX records
  - gzip with mtime 0, no embedded file name, fixed compression level 9

It never reads, writes or changes signing keys, keychains or certificates.

usage:
  provider-release-canonical-archive.py create --directory DIR --output FILE
  provider-release-canonical-archive.py verify --archive FILE
  provider-release-canonical-archive.py digest --directory DIR | --archive FILE
"""
import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path
import stat
import sys
import tarfile
import tempfile

SCHEMA = 1
CANONICAL_MTIME = 315532800  # 1980-01-01T00:00:00Z
FORBIDDEN_FILES = {".DS_Store"}
FORBIDDEN_PREFIXES = ("._",)
FORBIDDEN_DIRS = {".AppleDouble", ".fseventsd", ".Spotlight-V100", ".Trashes"}


class ArchiveError(ValueError):
    pass


def normalized_mode(kind, raw_mode):
    if kind == "dir":
        return 0o755
    if kind == "symlink":
        return 0o777
    return 0o755 if raw_mode & 0o111 else 0o644


def name_problem(rel):
    if not rel:
        return "is empty"
    if rel.startswith("/"):
        return "is absolute"
    if "\\" in rel:
        return "contains a backslash"
    for part in rel.split("/"):
        if part in ("", ".", ".."):
            return "has a non-canonical path component"
        if (part in FORBIDDEN_FILES or part in FORBIDDEN_DIRS
                or any(part.startswith(prefix) for prefix in FORBIDDEN_PREFIXES)):
            return "is filesystem metadata, not a build output"
    return None


def symlink_problem(rel, target, symlinks=None):
    if not target:
        return "has an empty target"
    if target.startswith("/"):
        return "is an absolute symbolic link"
    if "\\" in target:
        return "contains a backslash"
    symlinks = symlinks or {}
    parent = [] if "/" not in rel else rel.rsplit("/", 1)[0].split("/")
    queue = parent + target.split("/")
    stack = []
    expansions = 0
    while queue:
        part = queue.pop(0)
        if part in ("", "."):
            continue
        if part == "..":
            if not stack:
                return "escapes the archive root"
            stack.pop()
            continue
        candidate = "/".join(stack + [part])
        if candidate in symlinks:
            expansions += 1
            if expansions > 40:
                return "has a cyclic or too-deep symbolic link chain"
            linked = symlinks[candidate]
            if not linked:
                return "has an empty target"
            if linked.startswith("/"):
                return "is an absolute symbolic link"
            if "\\" in linked:
                return "contains a backslash"
            queue = linked.split("/") + queue
            continue
        stack.append(part)
    return None


def validate_symlinks(entries):
    symlinks = {entry["path"]: entry["target"] for entry in entries if entry["type"] == "symlink"}
    for entry in entries:
        if entry["type"] == "symlink":
            problem = symlink_problem(entry["path"], entry["target"], symlinks)
            if problem:
                raise ArchiveError(f"Refusing symbolic link {entry['path']}: {problem}")


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as source:
        for chunk in iter(lambda: source.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def path_key(rel):
    if not rel:
        return ()
    return tuple(part.encode("utf-8", "surrogateescape") for part in rel.split("/"))


def scan_directory(directory):
    root = Path(directory)
    if root.is_symlink() or not root.is_dir():
        raise ArchiveError(f"Archive input is not a directory: {root}")
    entries = []

    def visit(path, rel):
        raw_mode = stat.S_IMODE(path.lstat().st_mode)
        entries.append({
            "path": rel, "type": "dir", "mode": normalized_mode("dir", raw_mode),
            "raw_mode": raw_mode, "target": None, "sha256": None, "bytes": 0, "source": path,
        })
        for child in sorted(path.iterdir(), key=lambda entry: os.fsencode(entry.name)):
            child_rel = child.name if not rel else rel + "/" + child.name
            problem = name_problem(child_rel)
            if problem:
                raise ArchiveError(f"Refusing {child_rel}: {problem}")
            child_stat = child.lstat()
            if stat.S_ISLNK(child_stat.st_mode):
                target = os.readlink(child)
                problem = symlink_problem(child_rel, target)
                if problem:
                    raise ArchiveError(f"Refusing symbolic link {child_rel}: {problem}")
                entries.append({
                    "path": child_rel, "type": "symlink", "mode": 0o777,
                    "raw_mode": stat.S_IMODE(child_stat.st_mode), "target": target,
                    "sha256": None, "bytes": 0, "source": child,
                })
            elif stat.S_ISDIR(child_stat.st_mode):
                visit(child, child_rel)
            elif stat.S_ISREG(child_stat.st_mode):
                entries.append({
                    "path": child_rel, "type": "file",
                    "mode": normalized_mode("file", stat.S_IMODE(child_stat.st_mode)),
                    "raw_mode": stat.S_IMODE(child_stat.st_mode), "target": None,
                    "sha256": sha256_file(child), "bytes": child_stat.st_size, "source": child,
                })
            else:
                raise ArchiveError(f"Refusing special file {child_rel}")
    visit(root, "")
    entries.sort(key=lambda entry: path_key(entry["path"]))
    validate_symlinks(entries)
    return entries


def manifest(entries):
    rows = []
    for entry in sorted(entries, key=lambda item: item["path"].encode("utf-8", "surrogateescape")):
        if entry["path"] == "":
            continue
        row = {"mode": f"{entry['mode']:04o}", "path": entry["path"], "type": entry["type"]}
        if entry["type"] == "file":
            row["bytes"] = entry["bytes"]
            row["sha256"] = entry["sha256"]
        elif entry["type"] == "symlink":
            row["target"] = entry["target"]
        rows.append(row)
    encoded = json.dumps(rows, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("ascii")
    return hashlib.sha256(encoded).hexdigest(), len(rows)


def arcname(entry):
    if entry["path"] == "":
        return "./"
    name = "./" + entry["path"]
    return name + "/" if entry["type"] == "dir" else name


def tar_info(entry):
    info = tarfile.TarInfo(arcname(entry))
    info.type = {"file": tarfile.REGTYPE, "dir": tarfile.DIRTYPE, "symlink": tarfile.SYMTYPE}[entry["type"]]
    info.mode = entry["mode"]
    info.uid = 0
    info.gid = 0
    info.uname = ""
    info.gname = ""
    info.mtime = CANONICAL_MTIME
    info.pax_headers = {}
    if entry["type"] == "file":
        info.size = entry["bytes"]
    elif entry["type"] == "symlink":
        info.linkname = entry["target"]
        info.size = 0
    else:
        info.size = 0
    return info


def write_canonical_archive(directory, output):
    entries = scan_directory(directory)
    logical_digest, members = manifest(entries)
    output = Path(output)
    if output.exists():
        raise ArchiveError(f"Refusing to overwrite existing archive: {output}")
    with output.open("xb") as raw:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw, compresslevel=9, mtime=0) as compressed:
            with tarfile.open(fileobj=compressed, mode="w", format=tarfile.PAX_FORMAT,
                              encoding="utf-8") as archive:
                for entry in entries:
                    info = tar_info(entry)
                    if entry["type"] == "file":
                        with entry["source"].open("rb") as source:
                            if os.fstat(source.fileno()).st_size != entry["bytes"]:
                                raise ArchiveError(f"File changed while archiving: {entry['path']}")
                            archive.addfile(info, source)
                    else:
                        archive.addfile(info)
    return {
        "schema": SCHEMA, "command": "create",
        "archive_sha256": sha256_file(output), "archive_bytes": output.stat().st_size,
        "logical_sha256": logical_digest, "members": members,
    }


def gzip_header_problem(data):
    if len(data) < 10 or data[:2] != b"\x1f\x8b":
        return "is not gzip"
    if data[2] != 8:
        return "is not deflate gzip"
    if data[3] & 0x08:
        return "gzip header embeds a file name"
    if int.from_bytes(data[4:8], "little") != 0:
        return "gzip header mtime is not zero"
    return None


def parse_member_name(member):
    raw = member.name
    if raw in (".", "./"):
        rel = ""
    elif raw.startswith("./"):
        rel = raw[2:]
    else:
        raise ArchiveError(f"Member name is not './'-prefixed: {raw}")
    if member.isdir():
        rel = rel.rstrip("/")
    elif raw.endswith("/"):
        raise ArchiveError(f"Non-directory member has a trailing slash: {raw}")
    if rel:
        problem = name_problem(rel)
        if problem:
            raise ArchiveError(f"Refusing member {raw}: {problem}")
    elif not member.isdir():
        raise ArchiveError("Root member is not a directory")
    return rel


def read_archive(archive):
    archive = Path(archive)
    with archive.open("rb") as source:
        problem = gzip_header_problem(source.read(10))
    if problem:
        raise ArchiveError(f"Archive {problem}")
    entries = []
    previous = None
    root_seen = False
    directories = set()
    with gzip.open(archive, "rb") as compressed:
        with tarfile.open(fileobj=compressed, mode="r:", encoding="utf-8", errorlevel=2) as tar:
            for member in tar:
                rel = parse_member_name(member)
                if previous is None and rel != "":
                    raise ArchiveError("Archive has no root member './'")
                key = path_key(rel)
                if previous is not None and key == previous:
                    raise ArchiveError(f"Duplicate archive member: {member.name}")
                if previous is not None and key < previous:
                    raise ArchiveError(f"Archive members are not in canonical order: {member.name}")
                if rel == "":
                    if root_seen:
                        raise ArchiveError("Duplicate root member")
                    root_seen = True
                previous = key
                if member.uid != 0 or member.gid != 0 or member.uname != "" or member.gname != "":
                    raise ArchiveError(f"Member owner metadata is not empty: {member.name}")
                if member.mtime != CANONICAL_MTIME:
                    raise ArchiveError(f"Member mtime is not canonical: {member.name}")
                extra_pax = set(member.pax_headers) - {"path", "linkpath"}
                if extra_pax:
                    raise ArchiveError(f"Member has non-canonical PAX headers: {member.name}")
                parent = rel.rsplit("/", 1)[0] if "/" in rel else ""
                if rel and parent not in directories:
                    raise ArchiveError(f"Member parent directory is missing from the archive: {member.name}")
                if member.isdir():
                    kind = "dir"
                    if member.mode != 0o755:
                        raise ArchiveError(f"Directory mode is not canonical: {member.name}")
                    target, data_hash, size = None, None, 0
                    directories.add(rel)
                elif member.issym():
                    kind = "symlink"
                    if member.mode != 0o777:
                        raise ArchiveError(f"Symlink mode is not canonical: {member.name}")
                    target = member.linkname
                    data_hash, size = None, 0
                elif member.isfile():
                    kind = "file"
                    if member.mode not in (0o644, 0o755) or normalized_mode("file", member.mode) != member.mode:
                        raise ArchiveError(f"File mode is not canonical: {member.name}")
                    stream = tar.extractfile(member)
                    digest = hashlib.sha256()
                    size = 0
                    while True:
                        chunk = stream.read(1 << 20)
                        if not chunk:
                            break
                        size += len(chunk)
                        digest.update(chunk)
                    if size != member.size:
                        raise ArchiveError(f"Member size mismatch: {member.name}")
                    data_hash, target = digest.hexdigest(), None
                else:
                    raise ArchiveError(f"Unsupported archive member type: {member.name}")
                entries.append({
                    "path": rel, "type": kind, "mode": normalized_mode(kind, member.mode),
                    "raw_mode": member.mode, "target": target, "sha256": data_hash,
                    "bytes": size, "source": None,
                })
    if not root_seen:
        raise ArchiveError("Archive has no root member './'")
    validate_symlinks(entries)
    logical_digest, count = manifest(entries)
    return entries, logical_digest, count


def _extract_archive_members(archive, destination):
    destination = Path(destination)
    with gzip.open(archive, "rb") as compressed:
        with tarfile.open(fileobj=compressed, mode="r:", encoding="utf-8", errorlevel=2) as tar:
            for member in tar:
                rel = parse_member_name(member)
                if not rel:
                    continue
                target = destination / rel
                if member.isdir():
                    target.mkdir(mode=0o755, parents=False, exist_ok=True)
                elif member.issym():
                    target.parent.mkdir(mode=0o755, parents=False, exist_ok=True)
                    os.symlink(member.linkname, target)
                elif member.isfile():
                    target.parent.mkdir(mode=0o755, parents=False, exist_ok=True)
                    with target.open("xb") as output:
                        stream = tar.extractfile(member)
                        for chunk in iter(lambda: stream.read(1 << 20), b""):
                            output.write(chunk)
                    target.chmod(0o755 if member.mode == 0o755 else 0o644)


def extract_archive_to(archive, destination):
    read_archive(archive)
    _extract_archive_members(archive, destination)


def verify_archive(archive):
    archive = Path(archive)
    entries, logical_digest, members = read_archive(archive)
    with tempfile.TemporaryDirectory(prefix="canonical-archive-") as temporary:
        tree = Path(temporary) / "tree"
        tree.mkdir()
        _extract_archive_members(archive, tree)
        rebuilt = Path(temporary) / "rebuilt.tar.gz"
        write_canonical_archive(tree, rebuilt)
        if sha256_file(rebuilt) != sha256_file(archive) or rebuilt.stat().st_size != archive.stat().st_size:
            raise ArchiveError("Archive bytes are not canonical (member bytes, compression or metadata differ)")
    return {
        "schema": SCHEMA, "command": "verify", "canonical": True,
        "archive_sha256": sha256_file(archive), "archive_bytes": archive.stat().st_size,
        "logical_sha256": logical_digest, "members": members,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    create = commands.add_parser("create")
    create.add_argument("--directory", type=Path, required=True)
    create.add_argument("--output", type=Path, required=True)
    verify = commands.add_parser("verify")
    verify.add_argument("--archive", type=Path, required=True)
    digest = commands.add_parser("digest")
    digest.add_argument("--directory", type=Path)
    digest.add_argument("--archive", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "create":
            result = write_canonical_archive(args.directory, args.output)
        elif args.command == "verify":
            result = verify_archive(args.archive)
        else:
            if (args.directory is None) == (args.archive is None):
                raise ArchiveError("digest needs exactly one of --directory or --archive")
            if args.directory is not None:
                logical_digest, members = manifest(scan_directory(args.directory))
            else:
                _, logical_digest, members = read_archive(args.archive)
            result = {"schema": SCHEMA, "command": "digest",
                      "logical_sha256": logical_digest, "members": members}
    except (ArchiveError, OSError, tarfile.TarError, EOFError) as error:
        sys.exit(f"provider-release-canonical-archive: {error}")
    print(json.dumps(result, sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
